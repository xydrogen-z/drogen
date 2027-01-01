;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Command line driver tests (#26).
;;;
;;; Every test drives drogen:cli-run in process with captured output streams, so the
;;; whole driver is exercised without spawning a process and without calling uiop:quit.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun cli-test-fixture (name)
  "The pathname of the conformance fixture NAME, resolved through ASDF."
  (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "fixtures")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun cli-test-example (name)
  "The pathname of the surface example NAME, resolved through ASDF."
  (merge-pathnames (make-pathname :directory '(:relative "examples")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun cli-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun cli-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "cli test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun cli-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "cli test ~A failed: expected a true value" label))
  1)

;;; -------------------------------------------------------------------------------------
;;; Subcommand tests
;;; -------------------------------------------------------------------------------------

(defun cli-test-version ()
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "version"))
    (declare (ignore err))
    (+ (cli-test-expect "version code" 0 code)
       (cli-test-expect "version line" (format nil "drogen ~A~%" (drogen:version)) out)
       (cli-test-expect-true "version text" (search "drogen 0.3.0" out)))))

(defun cli-test-check-json ()
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "check" (namestring (cli-test-fixture "pos-add"))))
    (declare (ignore err))
    (+ (cli-test-expect "check pos-add code" 0 code)
       (cli-test-expect-true "check pos-add status" (search "\"status\": \"ok\"" out))))
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "check" (namestring (cli-test-fixture "neg-bare-int"))))
    (declare (ignore err))
    (+ (cli-test-expect "check neg-bare-int code" 1 code)
       (cli-test-expect-true "check neg-bare-int diagnostic" (search "DRG-E1005" out))
       (cli-test-expect-true "check neg-bare-int status" (search "\"status\": \"error\"" out)))))

(defun cli-test-check-sexp ()
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "check"
                             (namestring (cli-test-fixture "neg-type-mismatch"))
                             "--diag-format"
                             "sexp"))
    (declare (ignore err))
    (+ (cli-test-expect "check sexp code" 1 code)
       (cli-test-expect-true "check sexp diagnostic" (search "DRG-E3003" out))
       (cli-test-expect-true "check sexp status" (search "(status error)" out)))))

(defun cli-test-format ()
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "format" (namestring (cli-test-fixture "pos-add"))))
    (declare (ignore err))
    (+ (cli-test-expect "format code" 0 code)
       (cli-test-expect-true "format non-empty" (> (length out) 0))
       (cli-test-expect-true "format canonical" (search "(ir-module example/add" out)))))

(defun cli-test-expand ()
  (let ((source (namestring (cli-test-fixture "pos-add"))))
    (multiple-value-bind (code out err)
        (cli-test-invoke (list "expand" source))
      (declare (ignore err))
      (+ (cli-test-expect "expand code" 0 code)
         (cli-test-expect-true "expand non-empty" (> (length out) 0))
         (cli-test-expect-true "expand canonical" (search "(ir-module example/add" out))
         (cli-test-expect-true "expand default writes no trace"
                               (not (search "macro-trace" out)))
         (cli-test-expect-true "expand default writes no trace envelope"
                               (not (search "schema_version" out)))))
    (multiple-value-bind (code out err)
        (cli-test-invoke (list "expand" source "--trace"))
      (declare (ignore err))
      (+ (cli-test-expect "expand trace code" 0 code)
         (cli-test-expect-true "expand trace canonical" (search "(ir-module example/add" out))
         (cli-test-expect-true "expand trace defaults to the sexp trace"
                               (search "(macro-trace" out))))))

(defparameter *cli-test-trace-source*
  (concatenate 'string
               "(def-macro shape (a)" (string #\Newline)
               "  (rule" (string #\Newline)
               "    ((shape (some a)) (box a))" (string #\Newline)
               "    ((shape none) (zero))))" (string #\Newline)
               "(module demo" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (def-fn main (a i32) -> i32 ! (pure)" (string #\Newline)
               "    (shape (some 5i32))))" (string #\Newline))
  "A surface macro source used by the expand trace tests.")

(defun cli-test-expand-trace ()
  "Check --trace and --trace-format on a source that expands one macro call."
  (let* ((path (merge-pathnames "drogen-cli-trace-test.drg"
                                (uiop:temporary-directory)))
         (source (namestring path))
         (checks 0))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (unwind-protect
         (progn
           (with-open-file (stream path
                                   :direction :output
                                   :external-format :utf-8
                                   :if-exists :supersede
                                   :if-does-not-exist :create)
             (write-string *cli-test-trace-source* stream))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "expand" source "--trace" "--trace-format" "json"))
             (incf checks (cli-test-expect "expand trace json code" 0 code))
             (incf checks (cli-test-expect "expand trace json stderr" "" err))
             (incf checks (cli-test-expect-true "expand trace json schema version"
                                                (search "\"schema_version\": \"0.1\"" out)))
             (incf checks (cli-test-expect-true "expand trace json module"
                                                (search "\"module\": \"demo\"" out)))
             (incf checks (cli-test-expect-true "expand trace json status"
                                                (search "\"status\": \"ok\"" out)))
             (incf checks (cli-test-expect-true "expand trace json step id"
                                                (search "\"step_id\": 1" out)))
             (incf checks (cli-test-expect-true "expand trace json step after"
                                                (search "\"after\": \"(box 5i32)\"" out)))
             (incf checks (cli-test-expect-true "expand trace json marks"
                                                (search "\"marks_added\"" out)))
             (incf checks (cli-test-expect-true "expand trace json still prints the program"
                                                (search "(module demo" out))))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "expand" source "--trace" "--trace-format" "sexp"))
             (incf checks (cli-test-expect "expand trace sexp code" 0 code))
             (incf checks (cli-test-expect "expand trace sexp stderr" "" err))
             (incf checks (cli-test-expect-true "expand trace sexp head"
                                                (search "(macro-trace" out)))
             (incf checks (cli-test-expect-true "expand trace sexp status"
                                                (search "(status ok)" out)))
             (incf checks (cli-test-expect-true "expand trace sexp step id"
                                                (search "(step-id 1)" out)))
             (incf checks (cli-test-expect-true "expand trace sexp marks"
                                                (search "(marks-added (\"m#1\"))" out))))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "expand" source "--trace-format" "xml"))
             (declare (ignore out))
             (incf checks (cli-test-expect "expand invalid trace format code" 2 code))
             (incf checks (cli-test-expect-true "expand invalid trace format message"
                                                (search "--trace-format" err))))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "expand" source))
             (incf checks (cli-test-expect "expand plain code" 0 code))
             (incf checks (cli-test-expect "expand plain stderr" "" err))
             (incf checks (cli-test-expect-true "expand plain writes no trace"
                                                (not (search "macro-trace" out))))
             (incf checks (cli-test-expect-true "expand plain writes no envelope"
                                                (not (search "schema_version" out))))
             (incf checks (cli-test-expect-true "expand plain prints the expanded program"
                                                (search "(box 5i32)" out)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    checks))

(defun cli-test-build-target (target)
  "Build the pos-add fixture for TARGET into a temporary file and clean it up."
  (let* ((path (merge-pathnames (format nil "drogen-cli-test-~A.bin" target)
                                (uiop:temporary-directory)))
         (source (namestring (cli-test-fixture "pos-add")))
         (checks 0))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "build"
                                    source
                                    "--target"
                                    target
                                    "-o"
                                    (namestring path)))
           (declare (ignore out))
           (incf checks (cli-test-expect (format nil "build ~A code" target) 0 code))
           (incf checks (cli-test-expect (format nil "build ~A stderr" target) "" err))
           (let ((written (probe-file path)))
             (incf checks (cli-test-expect-true (format nil "build ~A file" target) written))
             (when written
               (incf checks
                     (cli-test-expect-true
                      (format nil "build ~A non-empty" target)
                      (> (with-open-file (stream written :element-type '(unsigned-byte 8))
                           (file-length stream))
                         0))))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    checks))

(defun cli-test-build ()
  (+ (cli-test-build-target "wasm")
     (cli-test-build-target "c")
     (cli-test-build-target "wat")))

(defun cli-test-max-mem-parse ()
  "The --max-mem value parser of issue #107 and the usage errors it reports."
  (let ((checks 0))
    (dolist (case '(;; text expected pages
                    ("1" 1)
                    ("4" 4)
                    ("16" 16)
                    ("1k" 1)
                    ("64k" 1)
                    ("65k" 2)
                    ("1m" 16)
                    ("2m" 32)))
      (multiple-value-bind (ok pages) (drogen::cli-parse-max-mem (first case))
        (incf checks (cli-test-expect-true (format nil "max-mem ~A ok" (first case)) ok))
        (incf checks (cli-test-expect (format nil "max-mem ~A pages" (first case))
                                     (second case) pages))))
    (dolist (text '("0" "-1" "abc" "" "4x" "m" "1.5" "99999999999999999999999"))
      (multiple-value-bind (ok pages) (drogen::cli-parse-max-mem text)
        (declare (ignore pages))
        (incf checks (cli-test-expect (format nil "max-mem ~S rejected" text) nil ok))))
    checks))

(defun cli-test-file-contains-p (path needle)
  "True when the file at PATH holds NEEDLE, a string or a byte vector."
  (cond
    ((stringp needle) (and (search needle (uiop:read-file-string path)) t))
    (t
     (with-open-file (stream path :element-type '(unsigned-byte 8))
       (let ((data (make-array (file-length stream)
                               :element-type '(unsigned-byte 8))))
         (read-sequence data stream)
         (and (search needle data) t))))))

(defun cli-test-max-mem-build (target needle)
  "Build the mem_grow_demo example for TARGET with --max-mem 4 and look for NEEDLE."
  (let* ((path (merge-pathnames (format nil "drogen-cli-maxmem-~A.bin" target)
                                (uiop:temporary-directory)))
         (source (namestring (cli-test-example "mem_grow_demo")))
         (checks 0))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "build" source "--target" target "-o" (namestring path)
                                    "--max-mem" "4"))
           (declare (ignore out))
           (incf checks (cli-test-expect (format nil "max-mem build ~A code" target) 0 code))
           (incf checks (cli-test-expect (format nil "max-mem build ~A stderr" target) "" err))
           (incf checks
                 (cli-test-expect-true (format nil "max-mem build ~A file" target)
                                       (probe-file path)))
           (when (probe-file path)
             (incf checks
                   (cli-test-expect-true
                    (format nil "max-mem build ~A carries the ceiling" target)
                    (cli-test-file-contains-p path needle)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    checks))

(defun cli-test-max-mem ()
  "The --max-mem option of issue #107 on build and run."
  (let ((checks 0))
    (incf checks (cli-test-max-mem-parse))
    ;; The wasm Memory section declares one page with a ceiling of 4 after --max-mem 4.
    (incf checks (cli-test-max-mem-build "wasm" (coerce #(1 1 1 4) '(vector (unsigned-byte 8)))))
    ;; The C99 unit writes the ceiling macro before it includes the runtime header.
    (incf checks (cli-test-max-mem-build "c" "#define DRG_MEM_MAX_PAGES 4u"))
    ;; An invalid --max-mem is a usage error on both build and run.
    (dolist (invocation (list (list "build" (namestring (cli-test-example "mem_grow_demo"))
                                    "--target" "wasm" "-o" "drogen-cli-none.wasm"
                                    "--max-mem" "0")
                              (list "run" (namestring (cli-test-example "mem_grow_demo"))
                                    "--max-mem" "nope")))
      (multiple-value-bind (code out err) (cli-test-invoke invocation)
        (declare (ignore out))
        (incf checks (cli-test-expect (format nil "max-mem invalid ~A code" (first invocation))
                                     2 code))
        (incf checks (cli-test-expect-true
                      (format nil "max-mem invalid ~A message" (first invocation))
                      (and (search "--max-mem" err) t)))))
    checks))

(defun cli-test-check-surface-example ()
  "Check the surface math_utils example through the CLI and return the checks done."
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "check" (namestring (cli-test-example "math_utils"))))
    (+ (cli-test-expect "check surface example code" 0 code)
       (cli-test-expect "check surface example stderr" "" err)
       (cli-test-expect-true "check surface example status"
                             (search "\"status\": \"ok\"" out)))))

(defun cli-test-build-surface-example (target)
  "Build the surface math_utils example for TARGET into a temporary file."
  (let* ((path (merge-pathnames (format nil "drogen-cli-example-~A.out" target)
                                (uiop:temporary-directory)))
         (source (namestring (cli-test-example "math_utils")))
         (checks 0))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "build"
                                    source
                                    "--target"
                                    target
                                    "-o"
                                    (namestring path)))
           (declare (ignore out))
           (incf checks (cli-test-expect (format nil "build surface ~A code" target) 0 code))
           (incf checks (cli-test-expect (format nil "build surface ~A stderr" target) "" err))
           (let ((written (probe-file path)))
             (incf checks
                   (cli-test-expect-true (format nil "build surface ~A file" target) written))
             (when written
               (incf checks
                     (cli-test-expect-true
                      (format nil "build surface ~A non-empty" target)
                      (> (with-open-file (stream written :element-type '(unsigned-byte 8))
                           (file-length stream))
                         0))))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    checks))

(defun cli-test-surface-example ()
  "Exercise check and build on the surface math_utils dogfood example."
  (+ (cli-test-check-surface-example)
     (cli-test-build-surface-example "wasm")
     (cli-test-build-surface-example "c")))

(defun cli-test-usage ()
  (+ (multiple-value-bind (code out err)
         (cli-test-invoke (list "bogus-subcommand"))
       (declare (ignore out))
       (+ (cli-test-expect "unknown command code" 2 code)
          (cli-test-expect-true "unknown command message" (search "unknown command" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "check"))
       (declare (ignore out err))
       (cli-test-expect "check without file code" 2 code))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "check" "tests/cli-test-no-such-file.drg"))
       (declare (ignore out err))
       (cli-test-expect "check missing file code" 2 code))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "build" (namestring (cli-test-fixture "pos-add")) "--target" "c"))
       (declare (ignore out err))
       (cli-test-expect "build without output code" 2 code))))

;;; -------------------------------------------------------------------------------------
;;; query (#78)
;;; -------------------------------------------------------------------------------------

(defun cli-test-write-temp (name text)
  "Write TEXT to a temporary file called NAME and return its namestring."
  (let ((path (merge-pathnames name (uiop:temporary-directory))))
    (with-open-file (stream path
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string text stream))
    (namestring path)))

(defun cli-test-json-member-text (text marker)
  "The JSON text that starts at MARKER in TEXT and ends after the first ] that closes it."
  (let ((start (search marker text)))
    (when start
      (let ((end (position #\] text :start (+ start (length marker)))))
        (when end (subseq text start (1+ end)))))))

(defun cli-test-query-function-text (text name)
  "The JSON function record called NAME inside TEXT, from its name to the next record."
  (let* ((marker (format nil "\"name\": ~S" name))
         (start (search marker text)))
    (when start
      (let ((next (search "\"name\":" text :start2 (+ start (length marker)))))
        (subseq text start (or next (length text)))))))

(defun cli-test-query-calls-text (text name)
  "The calls array of the JSON function record called NAME inside TEXT."
  (let ((record (cli-test-query-function-text text name)))
    (when record (cli-test-json-member-text record "\"calls\": ["))))

(defun cli-test-query-module-digest (text)
  "The module digest recorded in the JSON TEXT, or nil when it is absent."
  (let* ((marker "\"module_sha256\": \"")
         (start (search marker text)))
    (when start
      (let ((from (+ start (length marker))))
        (subseq text from (+ from 64))))))

(defun cli-test-query-function-digest (text name)
  "The digest of the JSON function record called NAME inside TEXT."
  (let ((record (cli-test-query-function-text text name)))
    (when record
      (let* ((marker "\"sha256\": \"")
             (start (search marker record)))
        (when start
          (let ((from (+ start (length marker))))
            (subseq record from (+ from 64))))))))

(defun cli-test-query-sha256 ()
  "Check the pure SHA-256 implementation against the FIPS 180-4 vectors."
  (+ (cli-test-expect "query sha256 empty"
                      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
                      (drogen:query-sha256-hex ""))
     (cli-test-expect "query sha256 abc"
                      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
                      (drogen:query-sha256-hex "abc"))
     (cli-test-expect "query sha256 two blocks"
                      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
                      (drogen:query-sha256-hex
                       "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"))))

(defun cli-test-query-json ()
  "Query the surface math_utils example in JSON and check its metadata record."
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "query" (namestring (cli-test-example "math_utils"))
                             "--format" "json"))
    (let ((exports (cli-test-json-member-text out "\"exports\": ["))
          (calls (cli-test-query-calls-text out "sum-of-squares")))
      (+ (cli-test-expect "query json code" 0 code)
         (cli-test-expect "query json stderr" "" err)
         (cli-test-expect-true "query json module name"
                               (search "\"module\": \"math-utils\"" out))
         (cli-test-expect-true "query json kind"
                               (search "\"kind\": \"surface\"" out))
         (cli-test-expect-true "query json module digest"
                               (search "\"module_sha256\": \"" out))
         (cli-test-expect-true "query json exports present" exports)
         (cli-test-expect-true "query json export square"
                               (and exports (search "\"square\"" exports)))
         (cli-test-expect-true "query json export clamp-positive"
                               (and exports (search "\"clamp-positive\"" exports)))
         (cli-test-expect-true "query json export sum-of-squares"
                               (and exports (search "\"sum-of-squares\"" exports)))
         (cli-test-expect-true "query json call graph edge"
                               (and calls (search "\"square\"" calls)))
         (cli-test-expect-true "query json call graph sorted"
                               (and calls
                                    (search "\"i32.add\"" calls)
                                    (< (search "\"i32.add\"" calls)
                                       (search "\"square\"" calls))))))))

(defun cli-test-query-reformatted-source ()
  "The math_utils module rewritten with new comments and different whitespace."
  (with-output-to-string (out)
    (write-line ";; a reformatted copy of the math_utils example" out)
    (write-line "(module   math-utils   ;; the module name is unchanged" out)
    (write-line "  (version \"0.1\")" out)
    (write-line "  (exports square clamp-positive sum-of-squares)" out)
    (write-line "  (imports)" out)
    (write-line "  ;; the first function keeps its canonical shape on one line" out)
    (write-line "  (def-fn square ((x i32)) -> i32 ! (pure) (i32.mul x x))" out)
    (write-line "  (def-fn clamp-positive ((x i32)) -> i32 ! (pure)" out)
    (write-line "    (if (i32.lt x 0i32) 0i32 x))" out)
    (write-line ";; an unindented function body and a trailing comment" out)
    (write-line "(def-fn sum-of-squares ((a i32) (b i32)) -> i32 ! (pure)" out)
    (write-line "  (let [(sa i32 (square a))" out)
    (write-line "        (sb i32 (square b))]" out)
    (write-line "    (i32.add sa sb)))) ;; end of module" out)))

(defun cli-test-query-digest-stability ()
  "Reformatting and commenting the example must not change any digest."
  (let ((path (cli-test-write-temp "drogen-query-reformatted.drg"
                                   (cli-test-query-reformatted-source))))
    (unwind-protect
         (multiple-value-bind (code-a out-a err-a)
             (cli-test-invoke (list "query" (namestring (cli-test-example "math_utils"))))
           (declare (ignore err-a))
           (multiple-value-bind (code-b out-b err-b)
               (cli-test-invoke (list "query" path))
             (declare (ignore err-b))
             (+ (cli-test-expect "query digest code original" 0 code-a)
                (cli-test-expect "query digest code reformatted" 0 code-b)
                (cli-test-expect "query digest identical record" out-a out-b)
                (cli-test-expect-true "query digest module value"
                                      (search (format nil "\"module_sha256\": ~S"
                                                      (cli-test-query-module-digest out-a))
                                              out-b))
                (cli-test-expect-true "query digest square value"
                                      (search (format nil "\"sha256\": ~S"
                                                      (cli-test-query-function-digest out-a "square"))
                                              out-b)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun cli-test-query-sexp ()
  "Query the example in S-expression format and read the result back."
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "query" (namestring (cli-test-example "math_utils"))
                             "--format" "sexp"))
    (multiple-value-bind (nodes diagnostics) (drogen:read-source out :file "query.sexp")
      (+ (cli-test-expect "query sexp code" 0 code)
         (cli-test-expect "query sexp stderr" "" err)
         (cli-test-expect "query sexp readable" nil diagnostics)
         (cli-test-expect "query sexp one form" 1 (length nodes))
         (cli-test-expect-true "query sexp head" (search "(query" out))
         (cli-test-expect-true "query sexp module" (search "module \"math-utils\"" out))
         (cli-test-expect-true "query sexp exports"
                               (search "exports (\"square\" \"clamp-positive\" \"sum-of-squares\")"
                                       out))
         (cli-test-expect-true "query sexp digest member" (search "module-sha256" out))))))

(defun cli-test-query-invalid ()
  "A source the reader rejects must exit 1 and report a structured diagnostic."
  (let ((path (cli-test-write-temp "drogen-query-invalid.drg" "(module broken")))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "query" path))
           (declare (ignore out))
           (+ (cli-test-expect "query invalid code" 1 code)
              (cli-test-expect-true "query invalid diagnostic" (search "DRG-E" err))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun cli-test-query-usage ()
  "Query usage errors must exit 2 without touching the output stream."
  (+ (multiple-value-bind (code out err)
         (cli-test-invoke (list "query"))
       (declare (ignore out err))
       (cli-test-expect "query without file code" 2 code))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "query"
                                (namestring (cli-test-example "math_utils"))
                                "--format"
                                "bogus"))
       (declare (ignore out err))
       (cli-test-expect "query bad format code" 2 code))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "query" "tests/query-test-no-such-file.drg"))
       (declare (ignore out err))
       (cli-test-expect "query missing file code" 2 code))))

(defun cli-test-query-unsafe-source (effects body)
  "The surface module source text of one function that declares EFFECTS and lowers BODY."
  (format nil "(module demo/unsafe~%  (version \"0.1\")~%  (exports raw-word)~%  (imports)~%  (def-fn raw-word ((p i32)) -> i32 ! (~A) ~A))~%"
          effects body))

(defun cli-test-query-plain-source ()
  "The surface module source text of one pure function that uses no unsafe operation."
  (format nil "(module demo/plain~%  (version \"0.1\")~%  (exports id)~%  (imports)~%  (def-fn id ((p i32)) -> i32 ! (pure) p))~%"))

(defun cli-test-query-unsafe-tail (json)
  "The text of the unsafe member of issue #181 in the JSON record TEXT, or nil."
  (let ((start (search "\"unsafe\": {" json)))
    (and start (subseq json start))))

(defun cli-test-query-unsafe ()
  "The unsafe member of issue #181 in the query record of a module."
  (let* ((source (cli-test-query-unsafe-source "unsafe" "(unsafe p)"))
         (plain (cli-test-query-plain-source)))
    (multiple-value-bind (json diags) (drogen:query-source source :file "unsafe.drg")
      (multiple-value-bind (again again-diags) (drogen:query-source source :file "unsafe.drg")
        (multiple-value-bind (sexp sexp-diags)
            (drogen:query-source source :file "unsafe.drg" :format "sexp")
          (multiple-value-bind (clean clean-diags)
              (drogen:query-source plain :file "plain.drg")
            (let ((tail (cli-test-query-unsafe-tail json)))
              (+ (cli-test-expect "query unsafe reports no diagnostics" nil diags)
                 (cli-test-expect "query unsafe reports no diagnostics twice" nil again-diags)
                 (cli-test-expect "query unsafe sexp reports no diagnostics" nil sexp-diags)
                 (cli-test-expect "query clean reports no diagnostics" nil clean-diags)
                 (cli-test-expect-true "query unsafe member is present" tail)
                 (cli-test-expect-true "query unsafe lists the blocks"
                                       (and tail (search "\"blocks\"" tail)))
                 (cli-test-expect-true "query unsafe names the enclosing function"
                                       (and tail (search "\"function\": \"raw-word\"" tail)))
                 (cli-test-expect-true "query unsafe lists the function"
                                       (and tail (search "\"functions\"" tail)))
                 (cli-test-expect-true "query unsafe names the function in the function list"
                                       (and tail (search "\"name\": \"raw-word\"" tail)))
                 (cli-test-expect-true "query unsafe renders the declared effect set"
                                       (and tail (search "\"effects\"" tail)))
                 (cli-test-expect-true "query unsafe keeps the block head out of the call graph"
                                       (search "\"calls\": []" json))
                 (cli-test-expect "query unsafe is deterministic in json" json again)
                 (cli-test-expect-true "query unsafe member is present in sexp"
                                       (search "unsafe (blocks" sexp))
                 (cli-test-expect-true "query unsafe sexp names the block"
                                       (search "(function \"raw-word\"" sexp))
                 (cli-test-expect-true "query clean omits the unsafe member"
                                       (not (search "\"unsafe\": {" clean)))
                 ;; Every (unsafe ...) form of the module has its own entry, a nested one
                 ;; included, and the entries come out in source order.
                 (multiple-value-bind (nested nested-diags)
                     (drogen:query-source
                      (cli-test-query-unsafe-source "unsafe" "(unsafe (unsafe p))")
                      :file "nested.drg")
                   (+ (cli-test-expect "query unsafe nested reports no diagnostics"
                                       nil nested-diags)
                      (cli-test-expect "query unsafe nested lists both blocks" 2
                                       (let ((count 0)
                                             (start 0))
                                         (loop for found = (search "\"kinds\"" nested
                                                                   :start2 start)
                                               while found
                                               do (incf count)
                                                  (setf start (+ found 6)))
                                         count))))))))))))

(defun cli-test-query-unsafe-kinds ()
  "The operation kinds of docs/CAPABILITIES.md section 8.2 inside a query block."
  (let* ((cast-source
          (format nil "(module demo/unsafe-cast~%  (version \"0.1\")~%  (exports cast-word)~%  (imports)~%  (def-fn cast-word ((p (ptr i32))) -> i32 ! (unsafe) (unsafe (unsafe-cast i32 p))))~%"))
         (index-source
          (format nil "(module demo/unchecked~%  (version \"0.1\")~%  (exports peek)~%  (imports)~%  (def-array words i32 4i32)~%  (def-fn peek ((p i32)) -> i32 ! (alloc unsafe) (unsafe (unchecked-get p words 1i32))))~%"))
         (both-source
          (format nil "(module demo/unsafe-both~%  (version \"0.1\")~%  (exports mix)~%  (imports)~%  (def-array words i32 4i32)~%  (def-fn mix ((p i32) (q (ptr i32))) -> i32 ! (alloc unsafe) (unsafe (unchecked-get p words (unsafe-cast i32 q)))))~%")))
    (multiple-value-bind (cast cast-diags)
        (drogen:query-source cast-source :file "unsafe-cast.drg")
      (multiple-value-bind (index index-diags)
          (drogen:query-source index-source :file "unchecked.drg")
        (multiple-value-bind (both both-diags)
            (drogen:query-source both-source :file "unsafe-both.drg")
          (+ (cli-test-expect "query unsafe cast reports no diagnostics"
                              nil cast-diags)
             (cli-test-expect "query unchecked index reports no diagnostics"
                              nil index-diags)
             (cli-test-expect "query unsafe both reports no diagnostics"
                              nil both-diags)
             (let ((cast-tail (cli-test-query-unsafe-tail cast))
                   (index-tail (cli-test-query-unsafe-tail index))
                   (both-tail (cli-test-query-unsafe-tail both)))
               (cli-test-expect-true "query unsafe cast reports the raw pointer cast kind"
                                     (and cast-tail
                                          (search "\"kinds\"" cast-tail)
                                          (search "\"raw-pointer-cast\"" cast-tail)))
               (cli-test-expect-true "query unchecked index reports the unchecked index kind"
                                     (and index-tail
                                          (search "\"unchecked-index\"" index-tail)))
               (cli-test-expect-true "query unsafe both lists one kind per operation"
                                     (and both-tail
                                          (search "\"raw-pointer-cast\"" both-tail)
                                          (search "\"unchecked-index\"" both-tail)
                                          (< (search "\"raw-pointer-cast\"" both-tail)
                                             (search "\"unchecked-index\"" both-tail))))
               (cli-test-expect-true "query unsafe reports the kind only inside the unsafe member"
                                     (let ((member (search "\"unsafe\": {" cast))
                                           (kind (search "\"raw-pointer-cast\"" cast)))
                                       (and member kind (< member kind)))))))))))

(defun cli-test-query ()
  "Run the query subcommand tests and return the checks performed."
  (+ (cli-test-query-sha256)
     (cli-test-query-json)
     (cli-test-query-digest-stability)
     (cli-test-query-sexp)
     (cli-test-query-invalid)
     (cli-test-query-usage)
     (cli-test-query-unsafe)
     (cli-test-query-unsafe-kinds)))

;;; -------------------------------------------------------------------------------------
;;; run (#81)
;;; -------------------------------------------------------------------------------------
;;; The usage and invalid source tests stay in process, because they never reach node or a
;;; C compiler. The live execution tests are the only ones that spawn a process, and each
;;; is guarded by checking that the tool it needs is on PATH, so the suite still passes on
;;; a machine without node or without a C compiler.

(defun cli-test-program-on-path-p (name)
  "True when an executable called NAME can be found on PATH."
  (let ((path (uiop:getenv "PATH")))
    (when (and path (> (length path) 0))
      (not (null
            (some (lambda (directory)
                    (let ((base (merge-pathnames (make-pathname :name name :type nil)
                                                 (uiop:ensure-directory-pathname directory))))
                      (or (probe-file (namestring base))
                          (probe-file (concatenate 'string (namestring base) ".exe")))))
                  (uiop:split-string path
                                     :separator (if (uiop:os-windows-p) ";" ":"))))))))

(defun cli-test-c-compiler ()
  "The name of the first C compiler available on PATH, or nil when there is none."
  (find-if #'cli-test-program-on-path-p '("cc" "gcc" "clang")))

(defun cli-test-run-usage ()
  "Run usage errors must exit 2 without writing to the standard output stream."
  (+ (multiple-value-bind (code out err)
         (cli-test-invoke (list "run"))
       (declare (ignore err))
       (+ (cli-test-expect "run without file code" 2 code)
          (cli-test-expect "run without file output" "" out)))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "run"
                                (namestring (cli-test-example "math_utils"))
                                "--target"
                                "wat"))
       (declare (ignore out))
       (+ (cli-test-expect "run bad target code" 2 code)
          (cli-test-expect-true "run bad target message" (search "--target" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "run" "tests/cli-test-no-such-file.drg"))
       (declare (ignore out err))
       (cli-test-expect "run missing file code" 2 code))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "run"
                                (namestring (cli-test-example "math_utils"))
                                "--fn"
                                "no-such-export"))
       (declare (ignore out))
       (+ (cli-test-expect "run missing export code" 2 code)
          (cli-test-expect-true "run missing export message" (search "no-such-export" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "run"
                                (namestring (cli-test-example "math_utils"))
                                "--fn"
                                "square"
                                "--args"
                                "1,2"))
       (declare (ignore out))
       (+ (cli-test-expect "run wrong arity code" 2 code)
          (cli-test-expect-true "run wrong arity message" (search "square" err))))))

(defun cli-test-run-invalid-source ()
  "A rejected source must exit 1 with a structured diagnostic and no execution."
  (let ((path (cli-test-write-temp "drogen-run-invalid.drg" "(module broken")))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "run" path "--fn" "square"))
           (declare (ignore out))
           (+ (cli-test-expect "run invalid source code" 1 code)
              (cli-test-expect-true "run invalid source diagnostic" (search "DRG-E" err))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun cli-test-run-invalid-source-sexp ()
  "The diagnostic of a rejected source honours --diag-format sexp."
  (multiple-value-bind (code out err)
      (cli-test-invoke (list "run"
                             (namestring (cli-test-fixture "neg-type-mismatch"))
                             "--diag-format"
                             "sexp"))
    (declare (ignore out))
    (+ (cli-test-expect "run sexp invalid code" 1 code)
       (cli-test-expect-true "run sexp invalid diagnostic" (search "(status error)" err)))))

(defun cli-test-run-wasm ()
  "Execute the math_utils sum-of-squares through the wasm target when node is present."
  (if (cli-test-program-on-path-p "node")
      (multiple-value-bind (code out err)
          (cli-test-invoke (list "run"
                                 (namestring (cli-test-example "math_utils"))
                                 "--target"
                                 "wasm"
                                 "--fn"
                                 "sum-of-squares"
                                 "--args"
                                 "3,4"))
        (+ (cli-test-expect "run wasm code" 0 code)
           (cli-test-expect "run wasm stderr" "" err)
           (cli-test-expect "run wasm value" (format nil "25~%") out)))
      (cli-test-expect-true "run wasm skipped without node" t)))

(defun cli-test-run-native ()
  "Execute the math_utils square through the C target when a C compiler is present."
  (if (cli-test-c-compiler)
      (multiple-value-bind (code out err)
          (cli-test-invoke (list "run"
                                 (namestring (cli-test-example "math_utils"))
                                 "--target"
                                 "c"
                                 "--fn"
                                 "square"
                                 "--args"
                                 "7"))
        (+ (cli-test-expect "run c code" 0 code)
           (cli-test-expect "run c stderr" "" err)
           (cli-test-expect "run c value"
                            "49"
                            (string-trim '(#\Space #\Tab #\Newline #\Return) out))))
      (cli-test-expect-true "run c skipped without a compiler" t)))

(defun cli-test-run ()
  "Run the run subcommand tests and return the checks performed."
  (+ (cli-test-run-usage)
     (cli-test-run-invalid-source)
     (cli-test-run-invalid-source-sexp)
     (cli-test-run-wasm)
     (cli-test-run-native)))


(defun cli-test-opt-level-option ()
  "The optimization level option group of docs/SSA_OPTIMIZER.md section 2.1."
  (let ((checks 0))
    (labels ((parse-level (args)
               (multiple-value-bind (ok level)
                   (drogen::cli-opt-level-option args)
                 (if ok level :invalid))))
      (incf checks (cli-test-expect "opt level: absent means O0"
                                    :O0 (parse-level '())))
      (incf checks (cli-test-expect "opt level: -O0"
                                    :O0 (parse-level '("-O0"))))
      (incf checks (cli-test-expect "opt level: -O1"
                                    :O1 (parse-level '("-O1"))))
      (incf checks (cli-test-expect "opt level: -O2"
                                    :O2 (parse-level '("-O2"))))
      (incf checks (cli-test-expect "opt level: -Os"
                                    :Os (parse-level '("-Os"))))
      (incf checks (cli-test-expect "opt level: --opt-level 0"
                                    :O0 (parse-level '("--opt-level" "0"))))
      (incf checks (cli-test-expect "opt level: --opt-level 1"
                                    :O1 (parse-level '("--opt-level" "1"))))
      (incf checks (cli-test-expect "opt level: --opt-level 2"
                                    :O2 (parse-level '("--opt-level" "2"))))
      (incf checks (cli-test-expect "opt level: --opt-level s"
                                    :Os (parse-level '("--opt-level" "s"))))
      (incf checks (cli-test-expect "opt level: the last option wins"
                                    :O1 (parse-level '("-O2" "--opt-level" "1"))))
      (incf checks (cli-test-expect "opt level: a repeated level is not an error"
                                    :O2 (parse-level '("-O2" "-O2"))))
      (incf checks (cli-test-expect "opt level: a bad --opt-level value is rejected"
                                    :invalid (parse-level '("--opt-level" "9"))))
      (incf checks (cli-test-expect "opt level: --opt-level needs a value"
                                    :invalid (parse-level '("--opt-level"))))
      (incf checks (cli-test-expect "opt level: an unknown -O spelling is rejected"
                                    :invalid (parse-level '("-O9"))))
      (incf checks (cli-test-expect "opt level: --opt-level is a value option"
                                    t (not (null (drogen::cli-value-option-p
                                                  "--opt-level"))))))
    checks))

(defun cli-test-opt-level-build ()
  "Build one fixture at every optimizing level and once with a rejected level."
  (let* ((source (namestring (cli-test-fixture "pos-add")))
         (path (merge-pathnames "drogen-cli-test-opt.wat"
                                (uiop:temporary-directory)))
         (checks 0))
    (when (probe-file path)
      (ignore-errors (delete-file path)))
    (unwind-protect
         (progn
           (dolist (level '("-O1" "-O2" "-Os"))
             (multiple-value-bind (code out err)
                 (cli-test-invoke (list "build" source "--target" "wat" "-o"
                                        (namestring path) level "--no-cache"))
               (declare (ignore out))
               (incf checks (cli-test-expect (format nil "opt build ~A code" level)
                                             0 code))
               (incf checks (cli-test-expect (format nil "opt build ~A stderr" level)
                                             "" err))
               (incf checks (cli-test-expect-true
                             (format nil "opt build ~A writes a file" level)
                             (not (null (probe-file path)))))))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "build" source "--target" "wat" "-o"
                                      (namestring path) "--opt-level" "9"))
             (declare (ignore out))
             (incf checks (cli-test-expect "opt build: a bad level exits 2" 2 code))
             (incf checks (cli-test-expect-true
                           "opt build: a bad level reports a usage error"
                           (search "opt-level" err)))
             (incf checks (cli-test-expect-true
                           "opt build: a bad level prints the usage text"
                           (search "usage: drogen" err)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    checks))

(defun cli-test-opt-level-commands ()
  "run and test accept the level flags and reject a bad one."
  (let ((source (namestring (cli-test-fixture "pos-add")))
        (checks 0))
    (multiple-value-bind (code out err)
        (cli-test-invoke (list "run" source "--target" "wasm" "--fn" "main" "-O9"))
      (declare (ignore out))
      (incf checks (cli-test-expect "opt commands: run rejects a bad level" 2 code))
      (incf checks (cli-test-expect-true "opt commands: run explains the level options"
                                         (search "opt-level" err))))
    (multiple-value-bind (code out err)
        (cli-test-invoke (list "test" source "-O9"))
      (declare (ignore out))
      (incf checks (cli-test-expect "opt commands: test rejects a bad level" 2 code))
      (incf checks (cli-test-expect-true "opt commands: test explains the level options"
                                         (search "opt-level" err))))
    checks))

(defun cli-test-file-bytes (path)
  "The bytes of PATH as a list, or nil when PATH cannot be read."
  (handler-case
      (with-open-file (stream path :element-type '(unsigned-byte 8))
        (loop for byte = (read-byte stream nil nil)
              while byte collect byte))
    (error () nil)))

(defun cli-test-opt-level-o0-parity ()
  "A build with no level flag and a build with an explicit -O0 emit the same bytes."
  (let* ((source (namestring (cli-test-fixture "pos-add")))
         (plain (namestring (merge-pathnames "drogen-cli-test-o0-none.bin"
                                             (uiop:temporary-directory))))
         (explicit (namestring (merge-pathnames "drogen-cli-test-o0-explicit.bin"
                                                (uiop:temporary-directory))))
         (checks 0))
    (dolist (path (list plain explicit))
      (when (probe-file path)
        (ignore-errors (delete-file path))))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "build" source "--target" "wat" "-o" plain
                                      "--no-cache"))
             (declare (ignore out))
             (incf checks (cli-test-expect "opt O0 parity: default build code" 0 code))
             (incf checks (cli-test-expect "opt O0 parity: default build stderr" "" err)))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "build" source "--target" "wat" "-o" explicit
                                      "-O0" "--no-cache"))
             (declare (ignore out))
             (incf checks (cli-test-expect "opt O0 parity: -O0 build code" 0 code))
             (incf checks (cli-test-expect "opt O0 parity: -O0 build stderr" "" err)))
           (let ((plain-bytes (cli-test-file-bytes plain))
                 (explicit-bytes (cli-test-file-bytes explicit)))
             (incf checks (cli-test-expect-true "opt O0 parity: both builds wrote a file"
                                                (and plain-bytes explicit-bytes)))
             (incf checks (cli-test-expect "opt O0 parity: -O0 is byte for byte the default"
                                           plain-bytes explicit-bytes))))
      (dolist (path (list plain explicit))
        (when (probe-file path)
          (ignore-errors (delete-file path)))))
    checks))

(defun cli-test-opt-levels ()
  "The optimization level option group of issue #189 and the checks it drives."
  (+ (cli-test-opt-level-option)
     (cli-test-opt-level-build)
     (cli-test-opt-level-commands)
     (cli-test-opt-level-o0-parity)))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-cli-tests ()
  "Run the command line driver tests and return the number of checks performed."
  (+ (cli-test-version)
     (cli-test-check-json)
     (cli-test-check-sexp)
     (cli-test-format)
     (cli-test-expand)
     (cli-test-expand-trace)
     (cli-test-build)
     (cli-test-max-mem)
     (cli-test-surface-example)
     (cli-test-query)
     (cli-test-usage)
     (cli-test-run)
     (cli-test-opt-levels)))
