;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Command line driver (#26).
;;;
;;; The driver is a pure function of its argument list: cli-run never calls uiop:quit,
;;; writes every byte of user facing output to the explicit OUT and ERR streams, and
;;; returns the process exit code as an integer. main is the only entry point that quits.
;;;
;;; Exit codes:
;;;   0  the command succeeded and every diagnostic list was clean
;;;   1  the source was rejected, or a compiler stage reported a diagnostic
;;;   2  invalid usage, unknown command, missing flag, or unreadable input file
;;;
;;; The query subcommand of #78 reports the content addressed metadata record of one
;;; source unit: the module name, its surface kind, the SHA-256 digest of the canonical
;;; module AST, the declared exports, and one record per function with its own digest,
;;; signature, declared effects, and sorted callee names.

;;; -------------------------------------------------------------------------------------
;;; Usage
;;; -------------------------------------------------------------------------------------

(defparameter *cli-usage-text*
  (concatenate 'string
               "usage: drogen <command> [options]" (string #\Newline)
               "  version" (string #\Newline)
               "  format <file>" (string #\Newline)
               "  check <file> [--diag-format json|sexp]" (string #\Newline)
               "  fix <file> [--apply] [--format json|sexp|text]" (string #\Newline)
               "  expand <file> [--trace] [--trace-format json|sexp]" (string #\Newline)
               "  build <file> --target wasm|c|c-lib|wat|elf64|native -o <out> [--max-mem <pages>]"
               " [--max-fuel <ticks>] [--diag-format json|sexp]" (string #\Newline)
               "        [--contracts check|strip] [--emit-sourcemap <path>]"
               " [--debug] [--emit-debug <path>] [--debug-level 0|1|2]"
               " [--public-name <name>]"
               " [--actor-quantum <n>] [--actor-seed <n>] [--actor-trace <path>]"
               " [-O0|-O1|-O2|-Os|--opt-level 0|1|2|s]"
               " [--opt-report [<path>]]"
               " [--no-cache] [--cache-dir <dir>]"
               (string #\Newline)
               "  query <file> [--format json|sexp]" (string #\Newline)
               "  lint <file|dir> [--format json|sexp|text] [--strict]" (string #\Newline)
               "  doc <file|dir> -o <out-dir>" (string #\Newline)
               "  bindgen <header.h> -o <out.drg>|--stdout [--module <name>]"
               " [--prefix <string>] [--export-symbols]" (string #\Newline)
               "        [--allow <name>] [--deny <name>] [--diag-format json|sexp]"
               " [--stdin-name <path>]" (string #\Newline)
               "  pkg verify [<dir>] [--format json|sexp]" (string #\Newline)
               "  mcp" (string #\Newline)
               "  lsp" (string #\Newline)
               "  run <file> [--target wasm|c|native] [--fn <name>] [--args <v1,v2,...>]"
               " [--max-mem <pages>] [--max-fuel <ticks>] [--diag-format json|sexp]"
               " [--contracts check|strip] [--debug]" (string #\Newline)
               "        [-O0|-O1|-O2|-Os|--opt-level 0|1|2|s]" (string #\Newline)
               "  test <file> [--target wasm|c] [--format json|sexp|text]"
               " [--max-mem <pages>] [--contracts check|strip] [--debug]" (string #\Newline)
               "        [-O0|-O1|-O2|-Os|--opt-level 0|1|2|s]" (string #\Newline)
               "        [--coverage] [--coverage-out <path>]" (string #\Newline))
  "The one line per command usage summary written to ERR on a usage error.")

;;; -------------------------------------------------------------------------------------
;;; Argument helpers
;;; -------------------------------------------------------------------------------------

(defun cli-option-value (args name)
  "The token that follows option NAME in ARGS, or NIL when NAME is absent."
  (let ((rest (member name args :test #'string=)))
    (when (and rest (consp (cdr rest)))
      (second rest))))

(defun cli-flag-p (args name)
  "True when the flag NAME appears in ARGS."
  (not (null (member name args :test #'string=))))

(defun cli-value-option-p (token)
  "True when TOKEN is an option that consumes the next token as its value."
  (member token '("--diag-format" "--trace-format" "--target" "-o" "--format" "--fn"
                  "--args" "--max-mem" "--max-fuel" "--cache-dir" "--contracts"
                  "--emit-sourcemap" "--emit-debug" "--debug-level" "--coverage-out"
                  "--public-name" "--opt-level"
                  "--actor-quantum" "--actor-seed" "--actor-trace")
          :test #'string=))

(defun cli-positionals (args)
  "The positional tokens of ARGS, without option names and their values."
  (let ((result '())
        (rest args))
    (loop while rest do
      (let ((arg (first rest))
            (tail (rest rest)))
        (cond
          ((not (stringp arg)) (setf rest tail))
          ((string= arg "--opt-report")
           ;; --opt-report takes an optional path when followed by a non-flag token
           (if (and tail (stringp (first tail))
                    (not (and (> (length (first tail)) 0)
                              (char= (char (first tail) 0) #\-))))
               (setf rest (rest tail))
               (setf rest tail)))
          ((cli-value-option-p arg)
           (setf rest (if tail (rest tail) tail)))
          ((and (> (length arg) 0) (char= (char arg 0) #\-))
           (setf rest tail))
          (t
           (push arg result)
           (setf rest tail)))))
    (nreverse result)))

(defun cli-opt-report-option (args)
  "Parse the optional --opt-report [<path>] option of ARGS.
   Returns (values present-p path), where path is nil when the report goes to stdout."
  (let ((rest (member "--opt-report" args :test #'string=)))
    (if (null rest)
        (values nil nil)
        (let ((next (second rest)))
          (if (and (stringp next)
                   (> (length next) 0)
                   (not (char= (char next 0) #\-)))
              (values t next)
              (values t nil))))))

(defun cli-diag-format-ok-p (value)
  (or (string= value "json") (string= value "sexp")))

(defun cli-contracts-option (args)
  "Parse the --contracts option of ARGS into a lowering mode.
   Returns (values ok mode), where mode is :check when the option is absent, :check for
   check, :strip for strip, and ok is nil when the option is present without a usable
   value."
  (if (not (cli-flag-p args "--contracts"))
      (values t :check)
      (let ((value (cli-option-value args "--contracts")))
        (cond
          ((null value) (values nil nil))
          ((string= value "check") (values t :check))
          ((string= value "strip") (values t :strip))
          (t (values nil nil))))))

(defun cli-contracts-text (mode)
  "The cache key text of a contract lowering mode."
  (cond ((eq mode :strip) "strip")
        (t "check")))

(defun cli-debug-level-option (args)
  "Parse the --debug-level option of ARGS into an integer level in {0, 1, 2}.
   Returns (values ok level), defaulting to 0 when the option is absent."
  (if (not (cli-flag-p args "--debug-level"))
      (values t 0)
      (let ((value (cli-option-value args "--debug-level")))
        (cond
          ((null value) (values nil nil))
          ((string= value "0") (values t 0))
          ((string= value "1") (values t 1))
          ((string= value "2") (values t 2))
          (t (values nil nil))))))

(defun cli-debug-lines-from-sourcemap (source file output base-c)
  "Derive the C99 #line alist ((fn-name line . posix-rel-path) ...) from SOURCEMAP
   computed over SOURCE and BASE-C (#192)."
  (let* ((norm-file (debug-normalize-path file))
         (norm-out (debug-normalize-path output))
         (sm (and source
                  (build-sourcemap source
                                   :file norm-file
                                   :target "c"
                                   :output-file norm-out
                                   :text base-c))))
    (when sm
      (mapcar (lambda (m)
                (cons (sourcemap-mapping-fn m)
                      (cons (sourcemap-mapping-source-line m) norm-file)))
              (sourcemap-sort-mappings (sourcemap-mappings sm))))))

(defun cli-debug-side-path (output emit-debug-path)
  "The destination path for the debug side file of OUTPUT."
  (or emit-debug-path
      (concatenate 'string (string output) ".debug.json")))

(defparameter *cli-opt-level-short-spellings*
  '(("-O0" . "0") ("-O1" . "1") ("-O2" . "2") ("-Os" . "s"))
  "The four short optimization level spellings of docs/SSA_OPTIMIZER.md section 2.1 and the
   value token each one names.")

(defun cli-opt-level-keyword (value)
  "The level keyword the value token VALUE names, or nil when VALUE names no level.
   The value token is 0, 1, 2, or s, and the keywords are :O0, :O1, :O2, and :Os."
  (cond
    ((not (stringp value)) nil)
    ((string= value "0") :O0)
    ((string= value "1") :O1)
    ((string= value "2") :O2)
    ((string-equal value "s") :Os)
    (t nil)))

(defun cli-opt-level-option (args)
  "Parse the optimization level option group of ARGS into one level keyword.
   Returns (values ok level), where level is one of the four keywords :O0, :O1, :O2, or
   :Os, and :O0 when no level option is present. -O0, -O1, -O2, and -Os are the short
   spellings and --opt-level <value> is the long one; when several level options are
   given the last one wins, exactly as docs/SSA_OPTIMIZER.md section 2.1 requires. ok is
   nil when a level option carries no usable value, and the caller then reports a usage
   error."
  (let ((text :none)
        (rest args))
    (loop while rest do
      (let ((arg (first rest))
            (tail (rest rest)))
        (cond
          ((not (stringp arg))
           (setf rest tail))
          ((assoc arg *cli-opt-level-short-spellings* :test #'string=)
           (setf text (cdr (assoc arg *cli-opt-level-short-spellings* :test #'string=)))
           (setf rest tail))
          ((string= arg "--opt-level")
           (let ((value (first tail)))
             (setf text (if (stringp value) value :bad))
             (setf rest (if tail (rest tail) tail))))
          ((and (> (length arg) 1) (string= "-O" (subseq arg 0 2)))
           (setf text :bad)
           (setf rest tail))
          (t (setf rest tail)))))
    (if (eq text :none)
        (values t :O0)
        (let ((level (cli-opt-level-keyword text)))
          (if level (values t level) (values nil nil))))))

(defun cli-opt-level-text (level)
  "The canonical cache key text of one optimization level, per section 2.4."
  (case level
    (:O1 "O1")
    (:O2 "O2")
    (:Os "Os")
    (t "O0")))

(defun cli-optimize-ir (ir level &key collect-report)
  "Optimize one Core IR module node IR with the pipeline of docs/SSA_OPTIMIZER.md
   section 4 and BCE/escape (#190) at LEVEL. Returns (values optimized report-plist) when
   COLLECT-REPORT is true, or optimized otherwise. :O0 returns IR itself unchanged."
  (cond
    ((null ir)
     (if collect-report
         (values ir (opt-empty-report-plist :O0 nil))
         ir))
    ((eq (or level :O0) :O0)
     (if collect-report
         (values ir (opt-empty-report-plist :O0 ir))
         ir))
    (t
     (multiple-value-bind (optimized stats report)
         (optimize-ir-pipeline-with-report ir :level level)
       (declare (ignore stats))
       (if collect-report
           (values optimized report)
           optimized)))))

(defparameter *cli-default-max-mem-pages* 16
  "The linear memory page ceiling a build uses when --max-mem is absent: sixteen 64 KiB
  pages, one MiB. It is the same default the WebAssembly Memory section and the C99 runtime
  header declare, so a build without the flag reads the same on both backends.")

(defparameter *cli-max-mem-page-limit* 65536
  "The largest page ceiling a linear memory can declare, which is the 65536 page limit the
  WebAssembly specification puts on a 32 bit memory, four GiB.")

(defun cli-parse-max-mem (text)
  "Parse one --max-mem value into a linear memory page count.
   A plain integer is a count of 64 KiB pages, a value that ends in k is a size in KiB,
   and a value that ends in m is a size in MiB. A size that is not a whole number of pages
   is rounded up, so the ceiling is never lower than the size that was asked for, every
   value has to be a positive number, and a value past the 65536 page limit of a 32 bit
   linear memory is rejected. Returns (values ok pages)."
  (let* ((trimmed (and (stringp text) (string-trim " " text)))
         (length (and trimmed (length trimmed))))
    (if (or (null trimmed) (= length 0))
        (values nil nil)
        (let* ((last (char trimmed (1- length)))
               (unit (cond ((char-equal last #\k) :k)
                           ((char-equal last #\m) :m)
                           (t nil)))
               (digits (if unit (subseq trimmed 0 (1- length)) trimmed))
               (count (handler-case (parse-integer digits) (error () nil))))
          (if (or (null count) (not (plusp count)))
              (values nil nil)
              (let* ((bytes (case unit
                              (:k (* count 1024))
                              (:m (* count 1048576))
                              (t (* count 65536))))
                     (pages (max 1 (ceiling bytes 65536))))
                (if (> pages *cli-max-mem-page-limit*)
                    (values nil nil)
                    (values t pages))))))))

(defun cli-parse-max-fuel (text)
  "Parse one --max-fuel value into a fuel budget of ticks (#96).
   The value has to be a positive decimal integer: the meter charges one tick per function
   entry and per loop iteration, so a budget of zero would trap before the program could
   do any work and is rejected like any other invalid value. Returns (values ok ticks)."
  (let ((trimmed (and (stringp text) (string-trim " " text))))
    (if (or (null trimmed) (= (length trimmed) 0))
        (values nil nil)
        (let ((count (handler-case (parse-integer trimmed) (error () nil))))
          (if (and (integerp count) (plusp count))
              (values t count)
              (values nil nil))))))

;;; -------------------------------------------------------------------------------------
;;; Stream helpers
;;; -------------------------------------------------------------------------------------

(defun cli-usage (err)
  "Write the usage summary to ERR and return the usage exit code."
  (write-string *cli-usage-text* err)
  2)

(defun cli-usage-error (err message)
  "Write MESSAGE and the usage summary to ERR and return the usage exit code."
  (write-string "drogen: " err)
  (write-string message err)
  (terpri err)
  (write-string *cli-usage-text* err)
  2)

(defun cli-no-file (err command file)
  "Report that FILE could not be read and return the usage exit code."
  (write-string "drogen: " err)
  (write-string command err)
  (write-string ": cannot read file " err)
  (write-string file err)
  (terpri err)
  2)

(defun cli-emit-diagnostics (diagnostics stream diag-format)
  "Write DIAGNOSTICS to STREAM in the requested DIAG-FORMAT and return the string."
  (let ((text (if (string= diag-format "sexp")
                  (format-diagnostics-sexp diagnostics)
                  (format-diagnostics-json diagnostics))))
    (write-string text stream)
    text))

(defun cli-max-mem-pages (args command err)
  "The page ceiling the --max-mem option of ARGS names, or the default when it is absent.
   Returns (values ok pages), where ok is nil for a value cli-parse-max-mem rejected."
  (declare (ignore command err))
  (let ((value (cli-option-value args "--max-mem")))
    (cond
      ((null value) (values t *cli-default-max-mem-pages*))
      (t (cli-parse-max-mem value)))))

(defun cli-max-fuel (args)
  "The fuel budget the --max-fuel option of ARGS names, or NIL when it is absent.
   Returns (values ok ticks), where ok is nil for a value cli-parse-max-fuel rejected and
   ticks is NIL for a build that is not metered."
  (let ((value (cli-option-value args "--max-fuel")))
    (if (null value) (values t nil) (cli-parse-max-fuel value))))

(defun cli-parse-nonneg-int (text)
  "Parse a non-negative decimal integer string. Returns (values ok value)."
  (let ((trimmed (and (stringp text) (string-trim " " text))))
    (if (or (null trimmed) (= (length trimmed) 0))
        (values nil nil)
        (let ((count (handler-case (parse-integer trimmed) (error () nil))))
          (if (and (integerp count) (>= count 0))
              (values t count)
              (values nil nil))))))

(defun cli-actor-quantum (args)
  "Parse --actor-quantum <n> (positive integer) from ARGS. Returns (values ok n)."
  (if (not (cli-flag-p args "--actor-quantum"))
      (values t nil)
      (let ((value (cli-option-value args "--actor-quantum")))
        (cli-parse-max-fuel value))))

(defun cli-actor-seed (args)
  "Parse --actor-seed <n> (non-negative integer) from ARGS. Returns (values ok n)."
  (if (not (cli-flag-p args "--actor-seed"))
      (values t nil)
      (let ((value (cli-option-value args "--actor-seed")))
        (cli-parse-nonneg-int value))))

(defun cli-actor-trace (args)
  "Parse --actor-trace <path> from ARGS. Returns (values ok path)."
  (if (not (cli-flag-p args "--actor-trace"))
      (values t nil)
      (let ((value (cli-option-value args "--actor-trace")))
        (if (and (stringp value) (> (length value) 0))
            (values t value)
            (values nil nil)))))

(defun cli-read-file (path)
  "The UTF-8 text of PATH, or NIL when PATH is missing or unreadable."
  (when (stringp path)
    (let ((truename (probe-file path)))
      (when truename
        (handler-case
            (uiop:read-file-string truename)
          (error () nil))))))

(defun cli-write-text-file (text path)
  "Write TEXT to PATH as a UTF-8 file and return PATH."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun cli-form-count-diagnostic (stage forms)
  "The diagnostic reported when a single module source holds FORMS top level forms."
  (make-diagnostic
   :severity :error
   :code "DRG-E4001"
   :stage stage
   :expected "exactly one ir-module form"
   :found (format nil "~D top level forms" forms)
   :message "The command expects exactly one ir-module per source unit."
   :repair-hint "write exactly one ir-module in the source text"))

;;; -------------------------------------------------------------------------------------
;;; Surface program detection (#37)
;;; -------------------------------------------------------------------------------------

(defun cli-node-head (node)
  "The head symbol name of the list NODE, or nil when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun cli-surface-program-p (nodes)
  "True when NODES is a surface Drogen program rather than a Core IR module.
   A program is surface when any top level form is headed by module or def-macro, so a
   macro definition that precedes the module form is recognized as surface too."
  (not (null (some (lambda (node)
                     (member (cli-node-head node)
                             '("module" "def-macro")
                             :test #'string=))
                   nodes))))

(defun cli-surface-module-imports (nodes)
  "The (imports ...) entries of the surface module form of NODES, or nil.
   A module that holds one or more import entries is linked by the loader of issue #69;
   a module with an empty (imports) member keeps the unchanged single-module path."
  (let ((module (find-if (lambda (node)
                           (equal "module" (cli-node-head node)))
                         nodes)))
    (when module
      (let ((imports (find-if (lambda (child)
                                (and (node-list-p child)
                                     (equal "imports" (cli-node-head child))))
                              (cddr (node-children module)))))
        (when imports (rest (node-children imports)))))))

(defun cli-lower-surface (source file &key (contracts :check))
  "Lower SOURCE when it is a surface Drogen program.
   Returns (values t ir-node diagnostics) for a surface program, where ir-node is the
   validated (ir-module ...) node produced by lower-module and is nil whenever a
   diagnostic was recorded. Returns (values nil nil nil) for a Core IR unit, so the
   caller keeps the unchanged Core IR path for ir-module sources. A surface module with
   a non-empty (imports ...) member is loaded and linked by the multi-module loader of
   issue #69 instead, and its entry module names and exports are preserved. CONTRACTS is
   :check or :strip and selects whether contract clauses lower to trap checks or are
   removed."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (if (or read-diagnostics (not (cli-surface-program-p nodes)))
        (values nil nil nil)
        (let ((*lower-contracts-mode* contracts))
          (if (cli-surface-module-imports nodes)
              (multiple-value-bind (ir module-diagnostics) (load-linked-program file)
                (values t ir module-diagnostics))
              (multiple-value-bind (ir lower-diagnostics) (lower-module nodes)
                (values t ir lower-diagnostics)))))))

;;; -------------------------------------------------------------------------------------
;;; version
;;; -------------------------------------------------------------------------------------

(defun cli-version (out)
  "Write the version line to OUT and return 0."
  (format out "drogen ~A~%" (version))
  0)

;;; -------------------------------------------------------------------------------------
;;; format
;;; -------------------------------------------------------------------------------------

(defun cli-format (args out err)
  "Print the canonical surface form of the source in ARGS to OUT."
  (let ((file (first (cli-positionals args))))
    (if (null file)
        (cli-usage-error err "format: missing input file")
        (let ((source (cli-read-file file)))
          (if (null source)
              (cli-no-file err "format" file)
              (multiple-value-bind (nodes diagnostics)
                  (read-source source :file file)
                (if diagnostics
                    (progn (cli-emit-diagnostics diagnostics err "json") 1)
                    (progn (write-string (print-program nodes) out) 0))))))))

;;; -------------------------------------------------------------------------------------
;;; check
;;; -------------------------------------------------------------------------------------

(defun cli-check (args out err)
  "Validate the source in ARGS and write the diagnostic envelope to OUT."
  (let* ((file (first (cli-positionals args)))
         (diag-format (or (cli-option-value args "--diag-format") "json")))
    (cond
      ((null file) (cli-usage-error err "check: missing input file"))
      ((not (cli-diag-format-ok-p diag-format))
       (cli-usage-error err "check: --diag-format must be json or sexp"))
      (t
       (let ((source (cli-read-file file)))
         (if (null source)
             (cli-no-file err "check" file)
             (multiple-value-bind (surface-p ir lower-diagnostics)
                 (cli-lower-surface source file)
               (if (not surface-p)
                   (multiple-value-bind (ok diagnostics)
                       (check-ir-source source :file file)
                     (cli-emit-diagnostics diagnostics out diag-format)
                     (if ok 0 1))
                   (if lower-diagnostics
                       (progn
                         (cli-emit-diagnostics lower-diagnostics out diag-format)
                         1)
                       (multiple-value-bind (ok diagnostics) (check-ir-module ir)
                         (cli-emit-diagnostics diagnostics out diag-format)
                         (if ok 0 1)))))))))))

;;; -------------------------------------------------------------------------------------
;;; fix (#79)
;;; -------------------------------------------------------------------------------------
;;; The fix subcommand proposes the safe repairs of one source unit and, with --apply,
;;; writes the repaired text back. Without --apply it never writes anything. The repairs
;;; themselves are the pure engine of src/fix.lisp: the driver owns the one write and the
;;; one report. Exit code 0 when the unit is clean or at least one repair is proposed or
;;; applied, 1 when diagnostics remain that no repair covers, and 2 on invalid usage or
;;; an unreadable file.

(defun cli-fix-edit-line (edit)
  "The deterministic one line text summary of the repair EDIT."
  (let* ((span (getf edit :span))
         (insert-p (= (source-span-byte-start span) (source-span-byte-end span))))
    (format nil "  ~A ~D:~D ~S"
            (if insert-p "insert" "replace")
            (source-span-line-start span)
            (source-span-col-start span)
            (getf edit :replacement))))

(defun cli-fix-clean-p (diagnostics)
  "True when DIAGNOSTICS holds no record of severity error."
  (not (some (lambda (diag) (eq (diagnostic-severity diag) :error)) diagnostics)))

(defun cli-fix-report-text (applied apply-p file remaining out err)
  "Write the text report of one fix invocation to OUT and any remaining diagnostics to ERR."
  (cond
    (apply-p
     (format out "drogen fix: ~D edit~:P applied to ~A~%" (length applied) file))
    ((null applied)
     (format out "drogen fix: no repair proposed for ~A~%" file))
    (t
     (format out "drogen fix: ~D edit~:P proposed for ~A (dry run, pass --apply to write)~%"
             (length applied) file)))
  (dolist (edit applied)
    (write-string (cli-fix-edit-line edit) out)
    (terpri out))
  (when (and apply-p remaining)
    (format err "drogen fix: ~D diagnostic~:P remain~%" (length remaining)))
  (length applied))

(defun cli-fix (args out err)
  "Propose the safe repairs of the source in ARGS, and write them with --apply.
The repairs are the concrete edits of the structured repair hints, the effect clause
edits computed from the DRG-E3004 records, and the canonical formatting rewrite of a
clean unit. With --format json or sexp the diagnostic envelope of docs/DIAGNOSTICS.md is
written to OUT instead of the text report: the envelope of the current text on a dry
run, and the envelope of the repaired text after --apply."
  (let* ((file (first (cli-positionals args)))
         (apply-p (cli-flag-p args "--apply"))
         (record-format (or (cli-option-value args "--format") "text")))
    (cond
      ((null file) (cli-usage-error err "fix: missing input file"))
      ((not (member record-format '("json" "sexp" "text") :test #'string=))
       (cli-usage-error err "fix: --format must be json, sexp, or text"))
      (t
       (let ((source (cli-read-file file)))
         (if (null source)
             (cli-no-file err "fix" file)
             (multiple-value-bind (fixed applied remaining changed-p)
                 (fix-source source :file file)
               (let ((reported (if apply-p remaining (fix-diagnostics source :file file))))
                 (when (and apply-p changed-p)
                   (cli-write-text-file fixed file))
                 (if (string= record-format "text")
                     (cli-fix-report-text applied apply-p file remaining out err)
                     (cli-emit-diagnostics reported out record-format))
                 (cond
                   (apply-p (if (cli-fix-clean-p remaining) 0 1))
                   ((or (cli-fix-clean-p reported) applied) 0)
                   (t 1))))))))))

;;; -------------------------------------------------------------------------------------
;;; expand
;;; -------------------------------------------------------------------------------------

(defun cli-write-trace (trace nodes diagnostics format out)
  "Write the deterministic expansion trace TRACE to OUT in FORMAT.
   FORMAT is json for the envelope of docs/MACROS.md section 5.1 and sexp for its
   S-expression mirror. NODES supplies the module name and DIAGNOSTICS the status."
  (let ((module (trace-module-name nodes)))
    (write-string (if (string= format "sexp")
                      (format-expansion-trace-sexp trace :module module
                                                          :diagnostics diagnostics)
                      (format-expansion-trace-json trace :module module
                                                         :diagnostics diagnostics))
                  out))
  trace)

(defun cli-expand (args out err)
  "Expand the macros of the source in ARGS and write the result to OUT.
   With --trace the deterministic expansion trace is written first, in the format
   named by --trace-format (json, or sexp when the option is absent)."
  (let ((file (first (cli-positionals args)))
        (trace-p (cli-flag-p args "--trace"))
        (trace-format (or (cli-option-value args "--trace-format") "sexp")))
    (cond
      ((null file)
       (cli-usage-error err "expand: missing input file"))
      ((not (cli-diag-format-ok-p trace-format))
       (cli-usage-error err "expand: --trace-format must be json or sexp"))
      (t
       (let ((source (cli-read-file file)))
         (if (null source)
             (cli-no-file err "expand" file)
             (multiple-value-bind (nodes trace diagnostics)
                 (expand-source source :file file)
               (if diagnostics
                   (progn (cli-emit-diagnostics diagnostics err "json") 1)
                   (progn
                     (when trace-p
                       (cli-write-trace trace nodes '() trace-format out))
                     (write-string (print-program nodes) out)
                     0)))))))))

;;; -------------------------------------------------------------------------------------
;;; build
;;; -------------------------------------------------------------------------------------

(defun cli-build-wasm (source file output err diag-format &optional
                       (max-mem-pages *cli-default-max-mem-pages*) max-fuel
                       &key actor-quantum actor-seed actor-trace)
  "Emit the WebAssembly MVP binary of SOURCE into OUTPUT, metered at MAX-FUEL when given."
  (multiple-value-bind (bytes diagnostics)
      (emit-wasm-source source :file file :max-mem-pages max-mem-pages :max-fuel max-fuel
                               :actor-quantum actor-quantum
                               :actor-seed actor-seed
                               :actor-trace (not (null actor-trace)))
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (progn (write-wasm-file bytes output) 0))))

(defun cli-build-c99 (source file output err diag-format &optional
                      (max-mem-pages *cli-default-max-mem-pages*) max-fuel
                      &key actor-quantum actor-seed actor-trace debug-p ir-sink)
  "Emit the C99 translation unit of SOURCE into OUTPUT, metered at MAX-FUEL when given.
   When DEBUG-P is true, emit #line directives derived from src/sourcemap.lisp (#192)."
  (multiple-value-bind (text diagnostics)
      (emit-c99-source source :file file :max-mem-pages max-mem-pages :max-fuel max-fuel
                              :actor-quantum actor-quantum
                              :actor-seed actor-seed
                              :actor-trace (not (null actor-trace)))
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (progn
          (when ir-sink
            (multiple-value-bind (nodes read-diags) (read-source source :file file)
              (when (and (null read-diags) (= (length nodes) 1))
                (setf (car ir-sink) (first nodes)))))
          (if (not debug-p)
              (progn (write-c99-file text output) 0)
              (let ((debug-lines (cli-debug-lines-from-sourcemap source file output text)))
                (multiple-value-bind (debug-text debug-diags)
                    (emit-c99-source source :file file
                                            :max-mem-pages max-mem-pages
                                            :max-fuel max-fuel
                                            :actor-quantum actor-quantum
                                            :actor-seed actor-seed
                                            :actor-trace (not (null actor-trace))
                                            :debug-lines debug-lines)
                  (if debug-diags
                      (progn (cli-emit-diagnostics debug-diags err diag-format) 1)
                      (progn (write-c99-file debug-text output) 0)))))))))

(defun cli-build-native (source file output err diag-format
                         &optional max-fuel debug-p (debug-level 0))
  "Emit the deterministic x86-64 ELF64 object of SOURCE into OUTPUT, metered at MAX-FUEL.
   When DEBUG-P is true, embed deterministic DWARF v5 debug sections (#192)."
  (if (not debug-p)
      (multiple-value-bind (bytes diagnostics)
          (emit-native-source source :file file :max-fuel max-fuel)
        (if diagnostics
            (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
            (progn (write-native-file bytes output) 0)))
      (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
        (cond
          (read-diagnostics
           (cli-emit-diagnostics read-diagnostics err diag-format)
           1)
          ((/= (length nodes) 1)
           (cli-emit-diagnostics
            (list (cli-form-count-diagnostic "backend-native" (length nodes)))
            err
            diag-format)
           1)
          (t
           (let* ((ir (first nodes))
                  (debug-builder
                    (lambda (obj-input)
                      (debug-build-elf-dwarf-sections
                       source ir obj-input
                       :file file
                       :debug-level debug-level))))
             (multiple-value-bind (bytes diagnostics)
                 (emit-native-module ir :max-fuel max-fuel
                                        :debug-builder debug-builder)
               (if diagnostics
                   (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
                   (progn (write-native-file bytes output) 0)))))))))

(defun cli-build-wat (source file output err diag-format &optional max-fuel)
  "Read, validate, and emit the WebAssembly text of SOURCE into OUTPUT, metered at
   MAX-FUEL when given."
  (multiple-value-bind (nodes read-diagnostics)
      (read-source source :file file)
    (cond
      (read-diagnostics
       (cli-emit-diagnostics read-diagnostics err diag-format)
       1)
      ((/= (length nodes) 1)
       (cli-emit-diagnostics
        (list (cli-form-count-diagnostic "backend-wasm" (length nodes)))
        err
        diag-format)
       1)
      (t
       (multiple-value-bind (ok check-diagnostics)
           (check-ir-module (first nodes))
         (if (not ok)
             (progn (cli-emit-diagnostics check-diagnostics err diag-format) 1)
             (multiple-value-bind (text wat-diagnostics)
                 (emit-wat-module (first nodes) :max-fuel max-fuel)
               (if wat-diagnostics
                   (progn
                     (cli-emit-diagnostics wat-diagnostics err diag-format)
                     1)
                   (progn (cli-write-text-file text output) 0)))))))))

(defun cli-build-c-lib-artifact-paths (output)
  "The (values header-path unit-path) of one c-lib output stem OUTPUT.
   The exporter writes the public header and its companion library unit beside each
   other, per docs/BINDGEN.md section 4.1."
  (let ((stem (string output)))
    (values (concatenate 'string stem ".h")
            (concatenate 'string stem ".c"))))

(defun cli-build-c-lib-ir (ir output err diag-format max-mem-pages max-fuel public-name)
  "Emit the c-lib artifacts of the Core IR module IR into the stem OUTPUT.
   The build writes the public header and the companion C99 library unit of
   docs/BINDGEN.md section 4.5 and returns the exit code of the command. PUBLIC-NAME is
   the --public-name option and defaults to the module name of the source."
  (multiple-value-bind (ok check-diagnostics) (check-ir-module ir)
    (if (not ok)
        (progn (cli-emit-diagnostics check-diagnostics err diag-format) 1)
        (multiple-value-bind (header unit diagnostics)
            (emit-c-lib-module ir
                               :public-name (or public-name (c-lib-module-name ir))
                               :output output
                               :max-mem-pages max-mem-pages
                               :max-fuel max-fuel)
          (if diagnostics
              (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
              (multiple-value-bind (header-path unit-path)
                  (cli-build-c-lib-artifact-paths output)
                (cli-write-text-file header header-path)
                (cli-write-text-file unit unit-path)
                0))))))

(defun cli-build-c-lib-source (source file output err diag-format max-mem-pages max-fuel
                               public-name)
  "Read, validate, and emit the c-lib artifacts of the Core IR SOURCE into OUTPUT."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (cond
      (read-diagnostics
       (cli-emit-diagnostics read-diagnostics err diag-format)
       1)
      ((/= (length nodes) 1)
       (cli-emit-diagnostics
        (list (cli-form-count-diagnostic "backend-native" (length nodes)))
        err
        diag-format)
       1)
      (t (cli-build-c-lib-ir (first nodes) output err diag-format max-mem-pages max-fuel
                             public-name)))))

(defun cli-build-ir (ir output target err diag-format &optional
                     (max-mem-pages *cli-default-max-mem-pages*) max-fuel &key (opt :O0)
                       report-sink actor-quantum actor-seed actor-trace
                       debug-p (debug-level 0) source file ir-sink)
  "Validate the lowered Core IR node IR, optimize it at the OPT level when that level is
   not the default :O0, and emit TARGET into OUTPUT, metered at MAX-FUEL when given.
   When REPORT-SINK is a cons cell, its car is populated with the report plist.
   When DEBUG-P is true on target c, emit #line directives derived from src/sourcemap.lisp.
   When DEBUG-P is true on target elf64 or native, embed deterministic DWARF v5 sections."
  (multiple-value-bind (ok diagnostics) (check-ir-module ir)
    (if (not ok)
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (multiple-value-bind (opt-ir report)
            (cli-optimize-ir ir opt :collect-report (not (null report-sink)))
          (when report-sink (setf (car report-sink) report))
          (when ir-sink (setf (car ir-sink) opt-ir))
          (cond
            ((string= target "wasm")
             (multiple-value-bind (bytes emit-diagnostics)
                 (emit-wasm-module opt-ir :max-mem-pages max-mem-pages :max-fuel max-fuel
                                          :actor-quantum actor-quantum
                                          :actor-seed actor-seed
                                          :actor-trace (not (null actor-trace)))
               (if emit-diagnostics
                   (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                   (progn (write-wasm-file bytes output) 0))))
            ((string= target "c")
             (multiple-value-bind (text emit-diagnostics)
                 (emit-c99-module opt-ir :max-mem-pages max-mem-pages :max-fuel max-fuel
                                         :actor-quantum actor-quantum
                                         :actor-seed actor-seed
                                         :actor-trace (not (null actor-trace)))
               (if emit-diagnostics
                   (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                   (if (not debug-p)
                       (progn (write-c99-file text output) 0)
                       (let ((debug-lines (cli-debug-lines-from-sourcemap
                                           source file output text)))
                         (multiple-value-bind (debug-text debug-diags)
                             (emit-c99-module opt-ir :max-mem-pages max-mem-pages
                                                     :max-fuel max-fuel
                                                     :actor-quantum actor-quantum
                                                     :actor-seed actor-seed
                                                     :actor-trace (not (null actor-trace))
                                                     :debug-lines debug-lines)
                           (if debug-diags
                               (progn (cli-emit-diagnostics debug-diags err diag-format) 1)
                               (progn (write-c99-file debug-text output) 0))))))))
            ((or (string= target "elf64") (string= target "native"))
             (let ((debug-builder
                     (when debug-p
                       (lambda (obj-input)
                         (debug-build-elf-dwarf-sections
                          source opt-ir obj-input
                          :file file
                          :debug-level debug-level)))))
               (multiple-value-bind (bytes emit-diagnostics)
                   (emit-native-module opt-ir :max-fuel max-fuel
                                              :debug-builder debug-builder)
                 (if emit-diagnostics
                     (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                     (progn (write-native-file bytes output) 0)))))
            (t
             (multiple-value-bind (text emit-diagnostics)
                 (emit-wat-module opt-ir :max-fuel max-fuel)
               (if emit-diagnostics
                   (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                   (progn (cli-write-text-file text output) 0)))))))))

(defun cli-build-core-ir (source file target output err diag-format max-mem-pages
                          max-fuel opt public-name &optional report-sink
                          &key actor-quantum actor-seed actor-trace
                               debug-p (debug-level 0) ir-sink)
  "Read, validate, and emit the Core IR source SOURCE for TARGET into OUTPUT at the OPT
   optimization level of issue #189. It is the optimizing companion of the unchanged
   cli-build-wasm, cli-build-c99, and cli-build-wat paths, which stay the :O0 path."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (cond
      (read-diagnostics
       (cli-emit-diagnostics read-diagnostics err diag-format)
       1)
      ((/= (length nodes) 1)
       (cli-emit-diagnostics
        (list (cli-form-count-diagnostic "backend-wasm" (length nodes)))
        err
        diag-format)
       1)
      ((string= target "c-lib")
       (multiple-value-bind (opt-ir report)
           (cli-optimize-ir (first nodes) opt :collect-report (not (null report-sink)))
         (when report-sink (setf (car report-sink) report))
         (when ir-sink (setf (car ir-sink) opt-ir))
         (cli-build-c-lib-ir opt-ir output err diag-format
                             max-mem-pages max-fuel public-name)))
      (t (cli-build-ir (first nodes) output target err diag-format max-mem-pages max-fuel
                       :opt opt :report-sink report-sink
                       :actor-quantum actor-quantum
                       :actor-seed actor-seed
                       :actor-trace actor-trace
                       :debug-p debug-p
                       :debug-level debug-level
                       :source source
                       :file file
                       :ir-sink ir-sink)))))

(defun cli-build-compile (source file target output err diag-format max-mem-pages
                          &optional max-fuel &key (contracts :check) public-name
                            (opt :O0) report-sink actor-quantum actor-seed actor-trace
                            debug-p (debug-level 0) ir-sink)
  "Compile SOURCE for TARGET into OUTPUT without consulting the build cache, with
   MAX-MEM-PAGES as the linear memory page ceiling of the emitted artifact, MAX-FUEL as
   the deterministic fuel budget when it is given, CONTRACTS as the contract lowering
   mode, PUBLIC-NAME as the public library name of a c-lib build, and OPT as the
   optimization level of issue #189. The default :O0 compiles the module unchanged."
  (multiple-value-bind (surface-p ir lower-diagnostics)
      (cli-lower-surface source file :contracts contracts)
    (cond
      ((not surface-p)
       (cond
         ((or (not (eq (or opt :O0) :O0)) report-sink)
          (cli-build-core-ir source file target output err diag-format max-mem-pages
                             max-fuel opt public-name report-sink
                             :actor-quantum actor-quantum
                             :actor-seed actor-seed
                             :actor-trace actor-trace
                             :debug-p debug-p
                             :debug-level debug-level
                             :ir-sink ir-sink))
         ((string= target "wasm")
          (cli-build-wasm source file output err diag-format max-mem-pages max-fuel
                          :actor-quantum actor-quantum
                          :actor-seed actor-seed
                          :actor-trace actor-trace))
         ((string= target "c")
          (cli-build-c99 source file output err diag-format max-mem-pages max-fuel
                         :actor-quantum actor-quantum
                         :actor-seed actor-seed
                         :actor-trace actor-trace
                         :debug-p debug-p
                         :ir-sink ir-sink))
         ((or (string= target "elf64") (string= target "native"))
          (cli-build-native source file output err diag-format max-fuel
                            debug-p debug-level))
         ((string= target "c-lib")
          (cli-build-c-lib-source source file output err diag-format max-mem-pages max-fuel
                                  public-name))
         (t (cli-build-wat source file output err diag-format max-fuel))))
      (lower-diagnostics
       (cli-emit-diagnostics lower-diagnostics err diag-format)
       1)
      ((string= target "c-lib")
       (multiple-value-bind (opt-ir report)
           (cli-optimize-ir ir opt :collect-report (not (null report-sink)))
         (when report-sink (setf (car report-sink) report))
         (when ir-sink (setf (car ir-sink) opt-ir))
         (cli-build-c-lib-ir opt-ir output err diag-format max-mem-pages
                             max-fuel public-name)))
      (t (cli-build-ir ir output target err diag-format max-mem-pages max-fuel
                       :opt opt :report-sink report-sink
                       :actor-quantum actor-quantum
                       :actor-seed actor-seed
                       :actor-trace actor-trace
                       :debug-p debug-p
                       :debug-level debug-level
                       :source source
                       :file file
                       :ir-sink ir-sink)))))

(defun cli-build-cache-directory (args)
  "The build cache directory of one invocation: the value of --cache-dir when it is
   given, and the default cache directory otherwise."
  (or (cli-option-value args "--cache-dir") (cache-default-directory)))

(defun cli-copy-bytes-file (from to)
  "Copy the bytes of the file FROM onto the file TO and return TO, or NIL when FROM
   cannot be read. The copy is byte for byte, so a cached artifact is reproduced
   exactly."
  (let ((bytes (cache-read-bytes from)))
    (when bytes
      (cache-write-bytes bytes to))))

(defun cli-source-multi-module-p (source file)
  "True when SOURCE is a surface program with a non-empty (imports ...) member.
   Such a program links several files, so the content addressed build cache key of the
   entry file alone would be stale when an imported file changes; the driver compiles a
   multi-module program without consulting the cache instead."
  (multiple-value-bind (nodes diagnostics) (read-source source :file file)
    (and (null diagnostics)
         (not (null (cli-surface-module-imports nodes))))))

(defun cli-write-sourcemap (source file target output path)
  "Build the deterministic source map of the emitted OUTPUT and write it to PATH.
   SOURCE is the source text, FILE its path, and TARGET wasm, c, or wat. Returns PATH,
   or NIL when the emitted artifact could not be read or the source was rejected."
  (let* ((wasm-p (string= target "wasm"))
         (wasm-bytes (and wasm-p (cache-read-bytes output)))
         (text (and (not wasm-p) (cli-read-file output)))
         (map (build-sourcemap source
                               :file file
                               :target target
                               :output-file output
                               :wasm-bytes wasm-bytes
                               :text text)))
    (when map
      (cli-write-text-file (emit-sourcemap-json map) path))))

(defun cli-write-debug-side-file (source file target output path debug-level ir)
  "Build and write the deterministic JSON debug side file to PATH (#192).
   On wasm, no debug section or side file is emitted per docs/DEBUG_INFO.md section 2."
  (when (string= target "wasm")
    (return-from cli-write-debug-side-file nil))
  (let* ((artifact-path (if (string= target "c-lib")
                            (nth-value 1 (cli-build-c-lib-artifact-paths output))
                            output))
         (map-target (if (string= target "c-lib") "c" target))
         (text (cli-read-file artifact-path))
         (norm-file (debug-normalize-path file))
         (norm-out (debug-normalize-path artifact-path))
         (sm (build-sourcemap source
                              :file norm-file
                              :target map-target
                              :output-file norm-out
                              :text text)))
    (when sm
      (let ((bundle (build-debug-bundle source sm
                                        :debug-level debug-level
                                        :ir ir)))
        (cli-write-text-file (emit-debug-info-json bundle) path)))))

(defun cli-build (args out err)
  "Build the source in ARGS for the requested target into the requested output file.
   The build consults the content addressed build cache of src/cache.lisp unless
   --no-cache is given: a cache hit copies the stored artifact onto -o, and a cache miss
   compiles and then stores the emitted bytes under the key of this build. The key
   covers the source, the target, the compiler version, the --max-mem page ceiling, and
   the --max-fuel metering budget, so a different ceiling or a different budget is always
   a different key. A rejected build is never stored,
   and the bytes of a hit are the bytes of the miss, so caching never changes the
   output of drogen build. A multi-module program with a non-empty (imports ...) member
   is compiled without the cache, because its key would not cover the imported files.
   A c-lib build writes two files, the public header and its companion library unit of
   docs/BINDGEN.md section 4, so it is never stored under the one artifact key.
   Passing --debug bypasses the build cache and emits deterministic debug info (#192)."
  (multiple-value-bind (opt-report-p opt-report-path) (cli-opt-report-option args)
   (let* ((file (first (cli-positionals args)))
          (target (cli-option-value args "--target"))
          (output (cli-option-value args "-o"))
          (public-name (cli-option-value args "--public-name"))
          (diag-format (or (cli-option-value args "--diag-format") "json"))
          (emit-map-p (cli-flag-p args "--emit-sourcemap"))
          (emit-map-path (cli-option-value args "--emit-sourcemap"))
          (debug-p (cli-flag-p args "--debug"))
          (emit-debug-p (cli-flag-p args "--emit-debug"))
          (emit-debug-path (cli-option-value args "--emit-debug"))
          (actor-opts-p (or (cli-flag-p args "--actor-quantum")
                            (cli-flag-p args "--actor-seed")
                            (cli-flag-p args "--actor-trace")))
          (cache-p (and (not emit-map-p) (not opt-report-p) (not actor-opts-p)
                        (not debug-p)
                        (not (cli-flag-p args "--no-cache"))
                        (not (equal target "c-lib"))))
          (cache-dir (cli-build-cache-directory args)))
     (multiple-value-bind (contracts-ok contracts) (cli-contracts-option args)
       (multiple-value-bind (opt-ok opt) (cli-opt-level-option args)
        (multiple-value-bind (debug-level-ok debug-level) (cli-debug-level-option args)
         (cond
          ((null file) (cli-usage-error err "build: missing input file"))
          ((null target) (cli-usage-error err "build: missing --target wasm|c|c-lib|wat|elf64|native"))
          ((null output) (cli-usage-error err "build: missing -o <out>"))
          ((not (member target '("wasm" "c" "c-lib" "wat" "elf64" "native") :test #'string=))
           (cli-usage-error err "build: --target must be wasm, c, c-lib, wat, elf64, or native"))
          ((not (cli-diag-format-ok-p diag-format))
           (cli-usage-error err "build: --diag-format must be json or sexp"))
          ((not contracts-ok)
           (cli-usage-error err "build: --contracts must be check or strip"))
          ((not opt-ok)
           (cli-usage-error err
                            "build: -O0|-O1|-O2|-Os or --opt-level 0|1|2|s is required"))
          ((not debug-level-ok)
           (cli-usage-error err "build: --debug-level must be 0, 1, or 2"))
          ((and emit-debug-p (not debug-p))
           (cli-usage-error err "build: --emit-debug requires --debug"))
          ((and emit-debug-p (null emit-debug-path))
           (cli-usage-error err "build: --emit-debug requires a path"))
          ((and emit-map-p (null emit-map-path))
           (cli-usage-error err "build: --emit-sourcemap requires a path"))
          ((and emit-map-p (string= target "c-lib"))
           (cli-usage-error err
                            "build: --emit-sourcemap is not supported with --target c-lib"))
          ((and emit-map-p (or (string= target "elf64") (string= target "native")))
           (cli-usage-error err
                            "build: --emit-sourcemap is not supported with --target elf64|native"))
          (t
           (multiple-value-bind (max-mem-ok max-mem-pages)
               (cli-max-mem-pages args "build" err)
             (multiple-value-bind (max-fuel-ok max-fuel) (cli-max-fuel args)
               (multiple-value-bind (aq-ok actor-quantum) (cli-actor-quantum args)
                 (multiple-value-bind (as-ok actor-seed) (cli-actor-seed args)
                   (multiple-value-bind (at-ok actor-trace) (cli-actor-trace args)
                     (cond
                       ((not max-mem-ok)
                        (cli-usage-error err "build: --max-mem must be a positive page count"))
                       ((not max-fuel-ok)
                        (cli-usage-error err "build: --max-fuel must be a positive tick count"))
                       ((not aq-ok)
                        (cli-usage-error err "build: --actor-quantum must be a positive integer"))
                       ((not as-ok)
                        (cli-usage-error err "build: --actor-seed must be a non-negative integer"))
                       ((not at-ok)
                        (cli-usage-error err "build: --actor-trace requires a path"))
                       (t
                        (let ((source (cli-read-file file)))
                          (cond
                            ((null source) (cli-no-file err "build" file))
                            (t
                             (let* ((key (and cache-p
                                              (not (cli-source-multi-module-p source file))
                                              (cache-key source target
                                                         :max-mem max-mem-pages
                                                         :max-fuel max-fuel
                                                         :contracts (cli-contracts-text contracts)
                                                         :opt (cli-opt-level-text opt))))
                                    (hit (and key (cache-lookup cache-dir key target))))
                               (if (and hit (cli-copy-bytes-file hit output))
                                   0
                                   (let* ((report-sink (and opt-report-p (list nil)))
                                          (ir-sink (and debug-p (list nil)))
                                          (code (cli-build-compile source file target output err
                                                                   diag-format max-mem-pages
                                                                   max-fuel
                                                                   :contracts contracts
                                                                   :opt opt
                                                                   :public-name public-name
                                                                   :report-sink report-sink
                                                                   :actor-quantum actor-quantum
                                                                   :actor-seed actor-seed
                                                                   :actor-trace actor-trace
                                                                   :debug-p debug-p
                                                                   :debug-level debug-level
                                                                   :ir-sink ir-sink)))
                                     (when (and emit-map-p (= code 0))
                                       (cli-write-sourcemap source file target output
                                                            emit-map-path))
                                     (when (and debug-p (= code 0)
                                                (not (member target '("wasm" "elf64" "native")
                                                             :test #'string=)))
                                       (cli-write-debug-side-file
                                        source file target output
                                        (cli-debug-side-path output emit-debug-path)
                                        debug-level
                                        (car ir-sink)))
                                     (when (and opt-report-p (= code 0) (car report-sink))
                                       (let ((json (format-opt-report-json (car report-sink))))
                                         (if opt-report-path
                                             (cli-write-text-file json opt-report-path)
                                             (write-string json out))))
                                     (when (and key (= code 0))
                                       (let ((bytes (cache-read-bytes output)))
                                         (when bytes
                                           (ignore-errors
                                            (cache-store cache-dir key target bytes)))))
                                     code)))))))))))))))))))))

;;; -------------------------------------------------------------------------------------
;;; query (#78)
;;; -------------------------------------------------------------------------------------

(defun cli-query (args out err)
  "Write the content addressed metadata record of the source in ARGS to OUT.
Exit code 0 when the source was accepted, 1 when the reader or the query rejected it,
and 2 on invalid usage."
  (let* ((file (first (cli-positionals args)))
         (record-format (or (cli-option-value args "--format") "json")))
    (cond
      ((null file) (cli-usage-error err "query: missing input file"))
      ((not (cli-diag-format-ok-p record-format))
       (cli-usage-error err "query: --format must be json or sexp"))
      (t
       (let ((source (cli-read-file file)))
         (if (null source)
             (cli-no-file err "query" file)
             (multiple-value-bind (text diagnostics)
                 (query-source source :file file :format record-format)
               (if diagnostics
                   (progn (cli-emit-diagnostics diagnostics err "json") 1)
                   (progn (write-string text out) 0)))))))))

;;; -------------------------------------------------------------------------------------
;;; lint (#196)
;;; -------------------------------------------------------------------------------------
;;; The lint subcommand reports the stage 1 lint warnings of src/lint.lisp for one source
;;; file or for every .drg file under one directory. The JSON envelope is the default, the
;;; S-expression mirror and a concise file:line:col report are available with --format.
;;; Warnings alone never fail the command: the exit code is 1 only when a record of
;;; severity error exists or when --strict is given and a warning was reported, and 2 on
;;; invalid usage or a missing path.

(defun cli-lint-text-line (diag)
  "The concise one line text report of the lint diagnostic DIAG."
  (let ((span (diagnostic-span diag)))
    (format nil "~A:~D:~D: ~A ~A~%"
            (if span (or (source-span-file span) "<input>") "<input>")
            (if span (or (source-span-line-start span) 1) 1)
            (if span (or (source-span-col-start span) 1) 1)
            (diagnostic-code diag)
            (diagnostic-message diag))))

(defun cli-lint-warning-p (diagnostics)
  "True when DIAGNOSTICS holds a record of severity warning."
  (not (null (some (lambda (diag) (eq (diagnostic-severity diag) :warning))
                   diagnostics))))

(defun cli-lint-path-p (path)
  "True when PATH names an existing directory or an existing file."
  (or (uiop:directory-exists-p path)
      (not (null (probe-file path)))))

(defun cli-lint (args out err)
  "Lint the source file or directory named in ARGS and write the report to OUT.
Exit code 0 when the unit is clean or only carries warnings, 1 when an error was
reported or when --strict is given and a warning exists, and 2 on invalid usage or a
missing path."
  (let* ((path (first (cli-positionals args)))
         (record-format (or (cli-option-value args "--format") "json"))
         (strict (cli-flag-p args "--strict")))
    (cond
      ((null path) (cli-usage-error err "lint: missing input file"))
      ((not (member record-format '("json" "sexp" "text") :test #'string=))
       (cli-usage-error err "lint: --format must be json, sexp, or text"))
      ((not (cli-lint-path-p path))
       (cli-no-file err "lint" path))
      (t
       (multiple-value-bind (diagnostics ok) (lint-path path)
         (if (string= record-format "text")
             (dolist (diag diagnostics)
               (write-string (cli-lint-text-line diag) out))
             (cli-emit-diagnostics diagnostics out record-format))
         (if (or (not ok) (and strict (cli-lint-warning-p diagnostics))) 1 0))))))

;;; -------------------------------------------------------------------------------------
;;; doc (#196)
;;; -------------------------------------------------------------------------------------
;;; The doc subcommand writes deterministic Markdown documentation for one source file or
;;; for every .drg file under one directory: one <module-name>.md per module and an
;;; index.md that links them in sorted order. The exit code is 0 on success, 1 when the
;;; reader reported a diagnostic, and 2 on invalid usage or a missing input path.

(defun cli-doc (args out err)
  "Generate Markdown documentation for the source path named in ARGS under -o OUT-DIR.
Exit code 0 when every unit was read, 1 when the reader reported a diagnostic, and 2 on
invalid usage or a missing input path."
  (let* ((path (first (cli-positionals args)))
         (out-dir (cli-option-value args "-o")))
    (cond
      ((null path) (cli-usage-error err "doc: missing input file"))
      ((or (null out-dir) (string= out-dir ""))
       (cli-usage-error err "doc: missing -o <out-dir>"))
      ((not (cli-lint-path-p path))
       (cli-no-file err "doc" path))
      (t
       (multiple-value-bind (written diagnostics) (generate-docs path out-dir)
         (dolist (file written)
           (write-string file out)
           (terpri out))
         (if diagnostics
             (progn
               (dolist (diag diagnostics)
                 (write-string (cli-lint-text-line diag) err))
               1)
             0))))))

;;; -------------------------------------------------------------------------------------
;;; pkg (#102)
;;; -------------------------------------------------------------------------------------
;;; The pkg verify subcommand checks a package directory against its manifest and its
;;; lockfile, as specified by docs/PACKAGES.md. It never writes anything: it digests every
;;; declared entrypoint and path dependency again and reports a structured DRG-E5xxx
;;; diagnostic for every deviation. Exit code 0 when the package verified, 1 when a
;;; manifest, lockfile, path, or digest was rejected, and 2 on invalid usage or when the
;;; named directory does not exist.

(defun cli-pkg-verify (args out err)
  "Verify the package directory named in ARGS and write the diagnostic envelope to OUT."
  (let* ((positionals (cli-positionals args))
         (directory (or (second positionals) "."))
         (diag-format (or (cli-option-value args "--format") "json")))
    (cond
      ((not (cli-diag-format-ok-p diag-format))
       (cli-usage-error err "pkg verify: --format must be json or sexp"))
      ((not (pkg-directory-p directory))
       (cli-no-file err "pkg verify" directory))
      (t
       (multiple-value-bind (ok diagnostics) (verify-package directory)
         (cli-emit-diagnostics diagnostics out diag-format)
         (if ok 0 1))))))

(defun cli-pkg (args out err)
  "Dispatch the pkg subcommands. Only verify is defined by docs/PACKAGES.md."
  (let ((subcommand (first (cli-positionals args))))
    (cond
      ((null subcommand) (cli-usage-error err "pkg: missing subcommand"))
      ((string= subcommand "verify") (cli-pkg-verify args out err))
      (t (cli-usage-error err (concatenate 'string "pkg: unknown subcommand " subcommand))))))

;;; -------------------------------------------------------------------------------------
;;; mcp (#103)
;;; -------------------------------------------------------------------------------------
;;; The mcp subcommand hands the process over to the Model Context Protocol tool server of
;;; src/mcp/server.lisp: it reads newline delimited JSON-RPC 2.0 requests from the standard
;;; input and writes every response line to the standard output until end of file.

(defun cli-mcp (args out err)
  "Serve the MCP tool server on the standard streams and return 0."
  (declare (ignore args out err))
  (mcp-serve *standard-input* *standard-output*)
  0)

;;; -------------------------------------------------------------------------------------
;;; lsp (#195)
;;; -------------------------------------------------------------------------------------
;;; The lsp subcommand hands the process over to the Language Server Protocol server of
;;; src/lsp/server.lisp: it reads Content-Length framed JSON-RPC 2.0 messages from the
;;; standard input and writes framed responses and notifications to the standard output
;;; until the connection ends. Its exit status is the one docs/LSP.md section 1.1 lists,
;;; and it takes no arguments.

(defun cli-lsp (args out err)
  "Serve the LSP server on the standard streams and return its exit status."
  (declare (ignore out))
  (if args
      (cli-usage-error err "lsp: unexpected arguments")
      (lsp-serve *standard-input* *standard-output* err)))

;;; -------------------------------------------------------------------------------------
;;; run (#81)
;;; -------------------------------------------------------------------------------------
;;; The run subcommand compiles a source unit and executes one exported function of it in
;;; a single command. It never mutates the source and never leaves anything behind:
;;; every artifact of one invocation lives in a freshly allocated scratch directory that
;;; is removed again by unwind-protect, whether the invocation succeeded or not.

(defparameter *cli-run-driver-js*
  (concatenate 'string
               "import fs from \"node:fs\";" (string #\Newline)
               "const argv = process.argv.slice(2);" (string #\Newline)
               "const file = argv[0];" (string #\Newline)
               "const name = argv[1];" (string #\Newline)
               "const raw = argv[2] || \"\";" (string #\Newline)
               "const args = raw.length === 0 ? [] : raw.split(\",\").map(Number);"
               (string #\Newline)
               "const bytes = fs.readFileSync(file);" (string #\Newline)
               "const { instance } = await WebAssembly.instantiate(bytes, {});"
               (string #\Newline)
               "const target = instance.exports[name];" (string #\Newline)
               "if (typeof target !== \"function\") {" (string #\Newline)
               "  console.error(\"drogen run: \" + name + \" is not exported\");"
               (string #\Newline)
               "  process.exit(2);" (string #\Newline)
               "}" (string #\Newline)
               "console.log(target(...args));" (string #\Newline))
  "The node script the wasm target of run writes into its scratch directory.")

(defun cli-run-temp-root ()
  "The base directory under which run allocates its scratch directory."
  (let ((configured (or (uiop:getenv "TMPDIR") (uiop:getenv "TEMP") (uiop:getenv "TMP"))))
    (if (and configured (> (length configured) 0))
        (uiop:ensure-directory-pathname configured)
        (uiop:temporary-directory))))

(defun cli-run-make-temp-directory ()
  "Create and return a fresh unique scratch directory for one run invocation."
  (let ((root (cli-run-temp-root))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-run-~D-~D" stamp attempt)
          for directory = (merge-pathnames (make-pathname :directory (list :relative name)) root)
          unless (probe-file directory)
            do (ensure-directories-exist directory)
               (return directory))))

(defun cli-run-delete-directory (directory)
  "Delete DIRECTORY and every file under it, ignoring every error."
  (ignore-errors
    (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))

(defun cli-run-execute (command output-path error-path)
  "Run COMMAND, capturing its output streams into the given files.
   Returns (values code output-text error-text), where code is nil when COMMAND could not
   be started at all."
  (let ((output (namestring output-path))
        (failure (namestring error-path)))
    (dolist (path (list output failure))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    (handler-case
        (let ((code (uiop:run-program command
                                      :output output
                                      :error-output failure
                                      :ignore-error-status t)))
          (values (or code 0)
                  (or (cli-read-file output) "")
                  (or (cli-read-file failure) "")))
      (error () (values nil nil nil)))))

(defun cli-run-program-text (command last-output-path last-error-path)
  "Run COMMAND and return (values ok out-text err-text)."
  (multiple-value-bind (code out-text err-text)
      (cli-run-execute command last-output-path last-error-path)
    (if (and code (= code 0))
        (values t out-text err-text)
        (values nil out-text (if code err-text "")))))

(defun cli-run-parse-args (text)
  "Parse the comma separated integer list TEXT of --args.
   Returns (values ok values), where ok is nil when TEXT is malformed."
  (let ((trimmed (and text (string-trim " " text))))
    (if (or (null trimmed) (string= trimmed ""))
        (values t '())
        (let ((parts (uiop:split-string trimmed :separator ",")))
          (if (every (lambda (part)
                       (handler-case (integerp (parse-integer (string-trim " " part)))
                         (error () nil)))
                     parts)
              (values t (mapcar (lambda (part) (parse-integer (string-trim " " part))) parts))
              (values nil '()))))))

(defun cli-run-ir-child (node head)
  "The child node of NODE whose own head symbol is HEAD, or nil."
  (when (node-list-p node)
    (find-if (lambda (child) (equal (cli-node-head child) head))
             (rest (node-children node)))))

(defun cli-run-ir-exports (ir)
  "The exported surface names of the validated ir-module node IR."
  (let ((node (cli-run-ir-child ir "exports")))
    (if (null node)
        '()
        (remove nil
                (mapcar (lambda (child)
                          (and (node-list-p child)
                               (node-symbol-name (first (node-children child)))))
                        (rest (node-children node)))))))

(defun cli-run-ir-function (ir name)
  "The parameter names and return type of the function NAME in IR.
   Returns (values names return-type found-p). found-p is nil when IR has no function
   NAME; a zero argument function is found and yields an empty parameter list."
  (let ((fns (cli-run-ir-child ir "fns")))
    (when fns
      (dolist (fn (rest (node-children fns)))
        (when (and (node-list-p fn)
                   (equal (cli-node-head fn) "ir-fn")
                   (equal (node-symbol-name (second (node-children fn))) name))
          (let ((params (cli-run-ir-child fn "params"))
                (ret (cli-run-ir-child fn "ret")))
            (return-from cli-run-ir-function
              (values (mapcar (lambda (param)
                                (and (node-list-p param)
                                     (node-symbol-name (first (node-children param)))))
                              (if params (rest (node-children params)) '()))
                      (and ret (node-symbol-name (second (node-children ret))))
                      t))))))
    (values nil nil nil)))

(defun cli-run-check-source (source file &key (contracts :check) (opt :O0))
  "Validate SOURCE and return (values ir diagnostics).
   ir is the validated (ir-module ...) node, or nil when any diagnostic was recorded.
   CONTRACTS is the contract lowering mode and OPT the optimization level of issue #189."
  (multiple-value-bind (surface-p ir lower-diagnostics)
      (cli-lower-surface source file :contracts contracts)
    (if surface-p
        (if lower-diagnostics
            (values nil lower-diagnostics)
            (multiple-value-bind (ok diagnostics) (check-ir-module ir)
              (values (and ok (cli-optimize-ir ir opt)) diagnostics)))
        (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
          (cond
            (read-diagnostics (values nil read-diagnostics))
            ((/= (length nodes) 1)
             (values nil (list (cli-form-count-diagnostic "cli-run" (length nodes)))))
            (t (multiple-value-bind (ok diagnostics) (check-ir-module (first nodes))
                 (values (and ok (cli-optimize-ir (first nodes) opt)) diagnostics))))))))

(defun cli-run-message (err message)
  "Write the concise run message MESSAGE to ERR and return the usage exit code."
  (write-string "drogen: run: " err)
  (write-string message err)
  (terpri err)
  2)

(defun cli-run-include-directory ()
  "The include directory of this drogen installation, or nil when it is unknown."
  (let ((root (ignore-errors (asdf:system-source-directory "drogen"))))
    (when root
      (let ((directory (merge-pathnames (make-pathname :directory '(:relative "include")) root)))
        (when (probe-file directory)
          (uiop:ensure-directory-pathname directory))))))

(defun cli-run-wasm (ir fn-name arg-values out err &optional
                     (max-mem-pages *cli-default-max-mem-pages*) max-fuel)
  "Emit IR as WebAssembly, run FN-NAME on ARG-VALUES with node, and write the result.
   MAX-FUEL meters the module before emission when it is given, so a metered program that
   runs out of budget traps instead of hanging."
  (multiple-value-bind (bytes emit-diagnostics)
      (emit-wasm-module ir :max-mem-pages max-mem-pages :max-fuel max-fuel)
    (if emit-diagnostics
        (progn (cli-emit-diagnostics emit-diagnostics err "json") 1)
        (let ((directory (cli-run-make-temp-directory)))
          (unwind-protect
               (let* ((wasm-path (merge-pathnames "module.wasm" directory))
                      (script-path (merge-pathnames "driver.mjs" directory))
                      (stdout-path (merge-pathnames "stdout.txt" directory))
                      (stderr-path (merge-pathnames "stderr.txt" directory)))
                 (write-wasm-file bytes wasm-path)
                 (cli-write-text-file *cli-run-driver-js* script-path)
                 (multiple-value-bind (ok out-text err-text)
                     (cli-run-program-text
                      (list "node"
                            (namestring script-path)
                            (namestring wasm-path)
                            fn-name
                            (format nil "~{~D~^,~}" arg-values))
                      stdout-path
                      stderr-path)
                   (cond
                     ((null ok)
                      (if (string= err-text "")
                          (cli-run-message err "cannot run node")
                          (progn (write-string err-text err) (terpri err) 1)))
                     ((not (string= out-text "")) (write-string out-text out) 0)
                     (t 0))))
            (cli-run-delete-directory directory))))))

(defun cli-run-c-return-text (return-type call)
  "The C99 statement text that prints the value of CALL of RETURN-TYPE."
  (cond
    ((equal return-type "unit") (format nil "  ~A;~%" call))
    ((member return-type '("f32" "f64") :test #'string=)
     (format nil "  printf(\"%g\\n\", (double)(~A));~%" call))
    (t (format nil "  printf(\"%lld\\n\", (long long)(~A));~%" call))))

(defun cli-run-c-driver-text (fn-name arg-values return-type unit-name)
  "The C99 driver translation unit that calls FN-NAME of the emitted UNIT-NAME."
  (let ((call (format nil "drg_fn_~A(~{~D~^, ~})" (c99-safe-name fn-name) arg-values)))
    (concatenate 'string
                 "/* Generated by drogen run; removed again when the run ends. */"
                 (string #\Newline)
                 ;; The unit comes first, so a #define of DRG_MEM_MAX_PAGES it carries from
                 ;; --max-mem is in place before include/drogen_rt.h is read. The unit
                 ;; includes the header itself, so the second include is a no-op.
                 "#include \"" unit-name "\"" (string #\Newline)
                 "#include \"drogen_rt.h\"" (string #\Newline)
                 "#include <stdio.h>" (string #\Newline)
                 (string #\Newline)
                 "int main(void) {" (string #\Newline)
                 (cli-run-c-return-text return-type call)
                 "  return 0;" (string #\Newline)
                 "}" (string #\Newline))))

(defun cli-run-c-compile-and-run (directory out err &key debug-p)
  "Compile the driver in DIRECTORY with the first available C compiler and run it.
   Returns 0 when the call succeeded, 1 when the compilation or the call failed, and 2
   when no C compiler is available at all. Passes -g when DEBUG-P is true (#192)."
  (let* ((driver (namestring (merge-pathnames "driver.c" directory)))
         (exe (namestring (merge-pathnames (if (uiop:os-windows-p) "prog.exe" "prog")
                                           directory)))
         (include (cli-run-include-directory))
         (stdout-path (merge-pathnames "stdout.txt" directory))
         (stderr-path (merge-pathnames "stderr.txt" directory))
         (compiled nil)
         (compile-error ""))
    (dolist (compiler '("cc" "gcc" "clang"))
      (unless (or compiled (not (string= compile-error "")))
        (let* ((command (append (list compiler "-std=c99")
                               (if debug-p (list "-g") '())
                               (if include (list "-I" (namestring include)) '())
                               (list "-o" exe driver)))
               (code nil)
               (err-text ""))
          (multiple-value-bind (run-code out-text error-text)
              (cli-run-execute command stdout-path stderr-path)
            (declare (ignore out-text))
            (setf code run-code err-text (or error-text "")))
          (cond
            ((null code) nil)
            ((= code 0) (setf compiled t))
            (t (setf compile-error err-text))))))
    (cond
      (compiled
       (multiple-value-bind (ok out-text err-text)
           (cli-run-program-text (list exe) stdout-path stderr-path)
         (cond
           ((not ok)
            (write-string err-text err)
            (terpri err)
            1)
           ((not (string= out-text "")) (write-string out-text out) 0)
           (t 0))))
      ((string= compile-error "")
       (cli-run-message err "no C compiler found on PATH"))
      (t
       (write-string compile-error err)
       (terpri err)
       1))))

(defun cli-run-native (ir fn-name arg-values return-type out err &optional
                       (max-mem-pages *cli-default-max-mem-pages*) max-fuel
                       debug-p source file)
  "Emit IR as C99, compile it with a tiny driver, and execute FN-NAME. MAX-FUEL meters the
   module before emission when it is given. Passes #line and -g when DEBUG-P is true."
  (multiple-value-bind (text emit-diagnostics)
      (emit-c99-module ir :max-mem-pages max-mem-pages :max-fuel max-fuel)
    (if emit-diagnostics
        (progn (cli-emit-diagnostics emit-diagnostics err "json") 1)
        (let ((final-text text))
          (when (and debug-p source)
            (let ((debug-lines (cli-debug-lines-from-sourcemap source file "unit.c" text)))
              (multiple-value-bind (debug-text debug-diags)
                  (emit-c99-module ir :max-mem-pages max-mem-pages :max-fuel max-fuel
                                      :debug-lines debug-lines)
                (when (and (null debug-diags) debug-text)
                  (setf final-text debug-text)))))
          (let ((directory (cli-run-make-temp-directory)))
            (unwind-protect
                 (progn
                   (cli-write-text-file final-text (merge-pathnames "unit.c" directory))
                   (cli-write-text-file (cli-run-c-driver-text fn-name arg-values return-type "unit.c")
                                        (merge-pathnames "driver.c" directory))
                   (cli-run-c-compile-and-run directory out err :debug-p debug-p))
              (cli-run-delete-directory directory)))))))

(defun cli-run-direct-native-driver-text (fn-name arg-values return-type param-types)
  "The minimal C99 driver that links against a direct-emitted ELF64 .o and runs FN-NAME."
  (let* ((sym (c99-function-id fn-name))
         (c-type (lambda (ty)
                   (cond ((member ty '("i64") :test #'string=) "int64_t")
                         ((member ty '("u64") :test #'string=) "uint64_t")
                         ((member ty '("u32") :test #'string=) "uint32_t")
                         ((member ty '("f32") :test #'string=) "float")
                         ((member ty '("f64") :test #'string=) "double")
                         ((member ty '("unit") :test #'string=) "void")
                         (t "int32_t"))))
         (proto-params (if param-types
                           (format nil "~{~A~^, ~}" (mapcar c-type param-types))
                           "void"))
         (call (format nil "~A(~{~D~^, ~})" sym arg-values)))
    (concatenate 'string
                 "/* Generated by drogen run --target native; removed when the run ends. */"
                 (string #\Newline)
                 "#include <stdint.h>" (string #\Newline)
                 "#include <stdio.h>" (string #\Newline)
                 "#include <stdlib.h>" (string #\Newline)
                 (string #\Newline)
                 "extern uint8_t *drg_mem_base;" (string #\Newline)
                 "extern uint64_t drg_mem_size;" (string #\Newline)
                 "static uint8_t drg_mem_buf[65536];" (string #\Newline)
                 (format nil "extern ~A ~A(~A);~%" (funcall c-type return-type) sym proto-params)
                 (string #\Newline)
                 "void drg_native_trap(const char *msg) {" (string #\Newline)
                 "  fprintf(stderr, \"drogen trap: %s\\n\", msg ? msg : \"trap\");" (string #\Newline)
                 "  exit(1);" (string #\Newline)
                 "}" (string #\Newline)
                 (string #\Newline)
                 "int main(void) {" (string #\Newline)
                 "  drg_mem_base = drg_mem_buf;" (string #\Newline)
                 "  drg_mem_size = sizeof(drg_mem_buf);" (string #\Newline)
                 (cli-run-c-return-text return-type call)
                 "  return 0;" (string #\Newline)
                 "}" (string #\Newline))))

(defun cli-run-direct-native (ir fn-name arg-values return-type param-types out err
                              &optional max-fuel debug-p source file)
  "Emit IR directly to an ELF64 .o, link it with a tiny C99 driver, and run FN-NAME.
   When DEBUG-P is true, embed deterministic DWARF v5 debug sections (#192)."
  (let ((debug-builder
          (when (and debug-p source)
            (lambda (obj-input)
              (debug-build-elf-dwarf-sections source ir obj-input :file file)))))
    (multiple-value-bind (bytes emit-diagnostics)
        (emit-native-module ir :max-fuel max-fuel :debug-builder debug-builder)
      (if emit-diagnostics
          (progn (cli-emit-diagnostics emit-diagnostics err "json") 1)
          (let ((directory (cli-run-make-temp-directory)))
            (unwind-protect
                 (let* ((obj (namestring (merge-pathnames "unit.o" directory)))
                        (drv (namestring (merge-pathnames "driver.c" directory)))
                        (exe (namestring (merge-pathnames "prog" directory)))
                        (stdout-path (merge-pathnames "stdout.txt" directory))
                        (stderr-path (merge-pathnames "stderr.txt" directory))
                        (linked nil)
                        (link-err ""))
                   (write-native-file bytes obj)
                   (cli-write-text-file
                    (cli-run-direct-native-driver-text fn-name arg-values return-type param-types)
                    drv)
                   (dolist (compiler '("cc" "gcc" "clang"))
                     (unless (or linked (not (string= link-err "")))
                       (multiple-value-bind (code out-text error-text)
                           (cli-run-execute (list compiler "-std=c99" "-o" exe drv obj)
                                            stdout-path stderr-path)
                         (declare (ignore out-text))
                         (cond
                           ((null code) nil)
                           ((= code 0) (setf linked t))
                           (t (setf link-err (or error-text "")))))))
                   (cond
                     (linked
                      (multiple-value-bind (ok out-text err-text)
                          (cli-run-program-text (list exe) stdout-path stderr-path)
                        (cond
                          ((not ok) (write-string err-text err) (terpri err) 1)
                          ((not (string= out-text "")) (write-string out-text out) 0)
                          (t 0))))
                     ((string= link-err "")
                      (cli-run-message err "no C linker found on PATH"))
                     (t (write-string link-err err) (terpri err) 1)))
              (cli-run-delete-directory directory)))))))

(defun cli-run-command (args out err)
  "Compile the source in ARGS and execute one exported function of it, writing the
   returned value to OUT. Exit code 0 when the call succeeded, 1 when the source was
   rejected, and 2 on invalid usage or an unusable invocation."
  (let* ((file (first (cli-positionals args)))
         (target (or (cli-option-value args "--target") "wasm"))
         (fn-name (or (cli-option-value args "--fn") "main"))
         (diag-format (or (cli-option-value args "--diag-format") "json"))
         (debug-p (cli-flag-p args "--debug")))
    (multiple-value-bind (contracts-ok contracts) (cli-contracts-option args)
     (multiple-value-bind (opt-ok opt) (cli-opt-level-option args)
      (cond
        ((null file) (cli-usage-error err "run: missing input file"))
        ((not (member target '("wasm" "c" "native" "elf64") :test #'string=))
         (cli-usage-error err "run: --target must be wasm, c, native, or elf64"))
        ((not (cli-diag-format-ok-p diag-format))
         (cli-usage-error err "run: --diag-format must be json or sexp"))
        ((not contracts-ok)
         (cli-usage-error err "run: --contracts must be check or strip"))
        ((not opt-ok)
         (cli-usage-error err
                          "run: -O0|-O1|-O2|-Os or --opt-level 0|1|2|s is required"))
        (t
         (multiple-value-bind (args-ok arg-values)
             (cli-run-parse-args (cli-option-value args "--args"))
           (multiple-value-bind (max-mem-ok max-mem-pages)
               (cli-max-mem-pages args "run" err)
             (multiple-value-bind (max-fuel-ok max-fuel) (cli-max-fuel args)
               (cond
                 ((not max-mem-ok)
                  (cli-usage-error err "run: --max-mem must be a positive page count"))
                 ((not max-fuel-ok)
                  (cli-usage-error err "run: --max-fuel must be a positive tick count"))
                 ((not args-ok)
                  (cli-usage-error err "run: --args must be a comma separated integer list"))
                 (t
                  (let ((source (cli-read-file file)))
                    (cond
                      ((null source) (cli-no-file err "run" file))
                      (t
                       (multiple-value-bind (ir check-diagnostics)
                           (cli-run-check-source source file :contracts contracts
                                                          :opt opt)
                         (if (null ir)
                             (progn (cli-emit-diagnostics check-diagnostics err diag-format) 1)
                             (multiple-value-bind (params return-type found-p)
                                 (cli-run-ir-function ir fn-name)
                               (cond
                                 ((not (member fn-name (cli-run-ir-exports ir) :test #'string=))
                                  (cli-run-message
                                   err
                                   (concatenate 'string "function " fn-name
                                                " is not an export of the module")))
                                 ((not found-p)
                                  (cli-run-message
                                   err
                                   (concatenate 'string "module has no function " fn-name)))
                                 ((/= (length params) (length arg-values))
                                  (cli-run-message
                                   err
                                   (format nil "function ~A takes ~D argument~:P but ~D were given"
                                           fn-name (length params) (length arg-values))))
                                 ((or (string= target "native") (string= target "elf64"))
                                  (let* ((fns-node (cli-run-ir-child ir "fns"))
                                         (fn-node (and fns-node
                                                       (find-if (lambda (fn)
                                                                  (and (node-list-p fn)
                                                                       (equal (cli-node-head fn) "ir-fn")
                                                                       (equal (node-symbol-name
                                                                               (second (node-children fn)))
                                                                              fn-name)))
                                                                (rest (node-children fns-node)))))
                                         (params-node (and fn-node (cli-run-ir-child fn-node "params")))
                                         (ptypes (when params-node
                                                   (mapcar (lambda (p)
                                                             (c99-type-text (second (node-children p))))
                                                           (rest (node-children params-node))))))
                                    (cli-run-direct-native ir fn-name arg-values return-type
                                                           ptypes out err max-fuel
                                                           debug-p source file)))
                                 ((string= target "c")
                                  (cli-run-native ir fn-name arg-values return-type out err
                                                  max-mem-pages max-fuel
                                                  debug-p source file))
                                 (t (cli-run-wasm ir fn-name arg-values out err
                                                  max-mem-pages max-fuel))))))))))))))))))))

;;; -------------------------------------------------------------------------------------
;;; test (#80)
;;; -------------------------------------------------------------------------------------
;;; The test subcommand runs every (def-test name expr) block of a source unit. The
;;; extraction, the synthesized test module, and the report belong to src/test-runner.lisp;
;;; the driver only owns the usage checks and the executor that runs one wrapper through
;;; the same backend probe the run subcommand uses.

(defun cli-test-executor (target max-mem-pages &key (opt :O0) debug-p)
  "The executor the test runner calls to run one wrapper function of the synthesized test
   module. It returns (values :pass detail) when the wrapper returned true and
   (values :fail detail) when it returned false or could not be executed at all. OPT is
   the optimization level of issue #189 applied to the synthesized module."
  (lambda (ir fn-name)
    (let ((out (make-string-output-stream))
          (err (make-string-output-stream))
          (ir (cli-optimize-ir ir opt)))
      (let ((code (if (string= target "c")
                      (cli-run-native ir fn-name '() "bool" out err max-mem-pages nil debug-p)
                      (cli-run-wasm ir fn-name '() out err max-mem-pages))))
        (if (/= code 0)
            (values :error (string-trim '(#\Newline #\Space #\Return)
                                        (get-output-stream-string err)))
            (let ((text (string-trim '(#\Newline #\Space #\Return)
                                     (get-output-stream-string out))))
              (if (string= text "1")
                  (values :pass "")
                  (values :fail ""))))))))

(defun cli-test-coverage-option (args)
  "Parse the coverage options of ARGS.
   Returns (values ok enabled out-path): ENABLED is true when --coverage or
   --coverage-out was given, OUT-PATH is the path named by --coverage-out or nil when the
   report goes to standard output, and OK is nil when --coverage-out carries no usable
   value."
  (cond
    ((not (cli-flag-p args "--coverage-out"))
     (values t (cli-flag-p args "--coverage") nil))
    (t (let ((value (cli-option-value args "--coverage-out")))
         (if (and (stringp value)
                  (> (length value) 0)
                  (not (and (> (length value) 1) (string= "--" (subseq value 0 2)))))
             (values t t value)
             (values nil nil nil))))))

(defun cli-test-coverage-write (path text err)
  "Write the coverage report TEXT to PATH. Returns t on success and nil after one line on
   ERR when the report could not be written."
  (handler-case
      (progn
        (ensure-directories-exist path)
        (cli-write-text-file text path)
        t)
    (error (condition)
      (format err "drogen: test: cannot write ~A: ~A~%" path condition)
      nil)))

(defun cli-test-coverage-emit (source file coverage-out out err)
  "Write the deterministic coverage report of SOURCE read as FILE.
   The report goes to COVERAGE-OUT when it names a path and to OUT otherwise. Returns t
   when the report was written and nil when COVERAGE-OUT could not be written."
  (let ((report (test-coverage-json source :file file)))
    (if coverage-out
        (cli-test-coverage-write coverage-out report err)
        (progn (write-string report out) t))))

(defun cli-test (args out err)
  "Run every def-test block of the source in ARGS and write the test report to OUT.
The report is the human readable one by default and the JSON or S-expression one with
--format. Structured diagnostics of a rejected source are written to ERR. With
--coverage the deterministic drogen-coverage/v1 JSON report of the executed unit is
appended to OUT after the test report, and with --coverage-out <path> it is written to
that path instead. Exit code 0 when every test passed, 1 when any test failed or the
source was rejected, and 2 on invalid usage or an unreadable file."
  (let* ((file (first (cli-positionals args)))
         (target (or (cli-option-value args "--target") "wasm"))
         (record-format (or (cli-option-value args "--format") "text"))
         (debug-p (cli-flag-p args "--debug")))
    (multiple-value-bind (contracts-ok contracts) (cli-contracts-option args)
     (multiple-value-bind (opt-ok opt) (cli-opt-level-option args)
      (multiple-value-bind (coverage-ok coverage-p coverage-out)
          (cli-test-coverage-option args)
        (cond
          ((null file) (cli-usage-error err "test: missing input file"))
          ((not (member target '("wasm" "c") :test #'string=))
           (cli-usage-error err "test: --target must be wasm or c"))
          ((not (member record-format '("json" "sexp" "text") :test #'string=))
           (cli-usage-error err "test: --format must be json, sexp, or text"))
          ((not contracts-ok)
           (cli-usage-error err "test: --contracts must be check or strip"))
          ((not opt-ok)
           (cli-usage-error err
                            "test: -O0|-O1|-O2|-Os or --opt-level 0|1|2|s is required"))
          ((not coverage-ok)
           (cli-usage-error err "test: --coverage-out needs a file path"))
          (t
           (multiple-value-bind (max-mem-ok max-mem-pages)
               (cli-max-mem-pages args "test" err)
             (if (not max-mem-ok)
                 (cli-usage-error err "test: --max-mem must be a positive page count")
                 (let ((source (cli-read-file file)))
                   (cond
                     ((null source) (cli-no-file err "test" file))
                     (t
                      (multiple-value-bind (report diagnostics code)
                          (run-module-tests source
                                            :file file
                                            :format record-format
                                            :contracts contracts
                                            :executor (cli-test-executor
                                                       target max-mem-pages :opt opt
                                                       :debug-p debug-p))
                        (write-string report out)
                        (when diagnostics
                          (cli-emit-diagnostics diagnostics err
                                                (if (string= record-format "sexp")
                                                    "sexp"
                                                    "json")))
                        (if (and coverage-p
                                 (not (cli-test-coverage-emit source file
                                                              coverage-out out err)))
                            2
                            code))))))))))))))

;;; -------------------------------------------------------------------------------------
;;; Public entry points
;;; -------------------------------------------------------------------------------------

(defun cli-run (args &key (out *standard-output*) (err *error-output*))
  "Run the Drogen command line driver on ARGS and return the process exit code.
The driver never quits and never touches *standard-output* or *error-output* directly,
so an in-process caller can capture every byte of output. Returns 0 when the command
succeeded, 1 when a stage reported a diagnostic, and 2 on invalid usage."
  (let ((command (first args))
        (rest (cdr args)))
    (cond
      ((null command) (cli-usage err))
      ((string= command "version") (cli-version out))
      ((string= command "format") (cli-format rest out err))
      ((string= command "check") (cli-check rest out err))
      ((string= command "fix") (cli-fix rest out err))
      ((string= command "expand") (cli-expand rest out err))
      ((string= command "build") (cli-build rest out err))
      ((string= command "query") (cli-query rest out err))
      ((string= command "lint") (cli-lint rest out err))
      ((string= command "doc") (cli-doc rest out err))
      ((string= command "bindgen") (cli-bindgen rest out err))
      ((string= command "pkg") (cli-pkg rest out err))
      ((string= command "mcp") (cli-mcp rest out err))
      ((string= command "lsp") (cli-lsp rest out err))
      ((string= command "run") (cli-run-command rest out err))
      ((string= command "test") (cli-test rest out err))
      (t (cli-usage-error err (concatenate 'string "unknown command " command))))))

(defun main (&optional (args (uiop:command-line-arguments)))
  "Run the Drogen CLI on the command line ARGS and exit with the resulting code."
  (uiop:quit (cli-run args)))
