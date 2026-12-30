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
               "  expand <file> [--trace]" (string #\Newline)
               "  build <file> --target wasm|c|wat -o <out> [--diag-format json|sexp]"
               (string #\Newline)
               "  query <file> [--format json|sexp]" (string #\Newline))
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
  (member token '("--diag-format" "--target" "-o" "--format") :test #'string=))

(defun cli-positionals (args)
  "The positional tokens of ARGS, without option names and their values."
  (let ((result '())
        (skip nil))
    (dolist (arg args)
      (cond
        (skip (setf skip nil))
        ((not (stringp arg)) nil)
        ((cli-value-option-p arg) (setf skip t))
        ((and (> (length arg) 0) (char= (char arg 0) #\-)) nil)
        (t (push arg result))))
    (nreverse result)))

(defun cli-diag-format-ok-p (value)
  (or (string= value "json") (string= value "sexp")))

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

(defun cli-lower-surface (source file)
  "Lower SOURCE when it is a surface Drogen program.
   Returns (values t ir-node diagnostics) for a surface program, where ir-node is the
   validated (ir-module ...) node produced by lower-module and is nil whenever a
   diagnostic was recorded. Returns (values nil nil nil) for a Core IR unit, so the
   caller keeps the unchanged Core IR path for ir-module sources."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (if (or read-diagnostics (not (cli-surface-program-p nodes)))
        (values nil nil nil)
        (multiple-value-bind (ir lower-diagnostics) (lower-module nodes)
          (values t ir lower-diagnostics)))))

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
;;; expand
;;; -------------------------------------------------------------------------------------

(defun cli-write-trace (trace out)
  "Write the deterministic expansion trace TRACE to OUT as comment lines."
  (dolist (step trace)
    (format out ";; step ~D macro ~A invocation ~D~%"
            (expansion-step-step-id step)
            (expansion-step-macro step)
            (expansion-step-invocation-id step))
    (format out ";;   before ~A~%" (expansion-step-before step))
    (format out ";;   after ~A~%" (expansion-step-after step)))
  trace)

(defun cli-expand (args out err)
  "Expand the macros of the source in ARGS and write the result to OUT."
  (let ((file (first (cli-positionals args)))
        (trace-p (cli-flag-p args "--trace")))
    (if (null file)
        (cli-usage-error err "expand: missing input file")
        (let ((source (cli-read-file file)))
          (if (null source)
              (cli-no-file err "expand" file)
              (multiple-value-bind (nodes trace diagnostics)
                  (expand-source source :file file)
                (if diagnostics
                    (progn (cli-emit-diagnostics diagnostics err "json") 1)
                    (progn
                      (when trace-p
                        (cli-write-trace trace out))
                      (write-string (print-program nodes) out)
                      0))))))))

;;; -------------------------------------------------------------------------------------
;;; build
;;; -------------------------------------------------------------------------------------

(defun cli-build-wasm (source file output err diag-format)
  "Emit the WebAssembly MVP binary of SOURCE into OUTPUT."
  (multiple-value-bind (bytes diagnostics)
      (emit-wasm-source source :file file)
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (progn (write-wasm-file bytes output) 0))))

(defun cli-build-c99 (source file output err diag-format)
  "Emit the C99 translation unit of SOURCE into OUTPUT."
  (multiple-value-bind (text diagnostics)
      (emit-c99-source source :file file)
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (progn (write-c99-file text output) 0))))

(defun cli-build-wat (source file output err diag-format)
  "Read, validate, and emit the WebAssembly text of SOURCE into OUTPUT."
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
                 (emit-wat-module (first nodes))
               (if wat-diagnostics
                   (progn
                     (cli-emit-diagnostics wat-diagnostics err diag-format)
                     1)
                   (progn (cli-write-text-file text output) 0)))))))))

(defun cli-build-ir (ir output target err diag-format)
  "Validate the lowered Core IR node IR and emit TARGET into OUTPUT."
  (multiple-value-bind (ok diagnostics) (check-ir-module ir)
    (if (not ok)
        (progn (cli-emit-diagnostics diagnostics err diag-format) 1)
        (cond
          ((string= target "wasm")
           (multiple-value-bind (bytes emit-diagnostics) (emit-wasm-module ir)
             (if emit-diagnostics
                 (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                 (progn (write-wasm-file bytes output) 0))))
          ((string= target "c")
           (multiple-value-bind (text emit-diagnostics) (emit-c99-module ir)
             (if emit-diagnostics
                 (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                 (progn (write-c99-file text output) 0))))
          (t
           (multiple-value-bind (text emit-diagnostics) (emit-wat-module ir)
             (if emit-diagnostics
                 (progn (cli-emit-diagnostics emit-diagnostics err diag-format) 1)
                 (progn (cli-write-text-file text output) 0))))))))

(defun cli-build (args out err)
  "Build the source in ARGS for the requested target into the requested output file."
  (declare (ignore out))
  (let* ((file (first (cli-positionals args)))
         (target (cli-option-value args "--target"))
         (output (cli-option-value args "-o"))
         (diag-format (or (cli-option-value args "--diag-format") "json")))
    (cond
      ((null file) (cli-usage-error err "build: missing input file"))
      ((null target) (cli-usage-error err "build: missing --target wasm|c|wat"))
      ((null output) (cli-usage-error err "build: missing -o <out>"))
      ((not (member target '("wasm" "c" "wat") :test #'string=))
       (cli-usage-error err "build: --target must be wasm, c, or wat"))
      ((not (cli-diag-format-ok-p diag-format))
       (cli-usage-error err "build: --diag-format must be json or sexp"))
      (t
       (let ((source (cli-read-file file)))
         (cond
           ((null source) (cli-no-file err "build" file))
           (t
            (multiple-value-bind (surface-p ir lower-diagnostics)
                (cli-lower-surface source file)
              (cond
                ((not surface-p)
                 (cond
                   ((string= target "wasm")
                    (cli-build-wasm source file output err diag-format))
                   ((string= target "c")
                    (cli-build-c99 source file output err diag-format))
                   (t (cli-build-wat source file output err diag-format))))
                (lower-diagnostics
                 (cli-emit-diagnostics lower-diagnostics err diag-format)
                 1)
                (t (cli-build-ir ir output target err diag-format)))))))))))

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
      ((string= command "expand") (cli-expand rest out err))
      ((string= command "build") (cli-build rest out err))
      ((string= command "query") (cli-query rest out err))
      (t (cli-usage-error err (concatenate 'string "unknown command " command))))))

(defun main (&optional (args (uiop:command-line-arguments)))
  "Run the Drogen CLI on the command line ARGS and exit with the resulting code."
  (uiop:quit (cli-run args)))
