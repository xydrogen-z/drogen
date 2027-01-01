;;;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; The optimization benchmark report of docs/SSA_OPTIMIZER.md section 8 for issue #189.
;;;
;;; Run it from the root of the repository:
;;;
;;;   sbcl --non-interactive --load scripts/opt-benchmark.lisp
;;;
;;; The script lowers every program of tests/bench, optimizes it at -O0 and at -O2, emits
;;; both backends at each level, and prints one table row per program with the exact byte
;;; length of the WebAssembly and the C99 artifact of each level. It then executes the
;;; WebAssembly artifact of both levels of every program under node and compares the two
;;; results, so a level that changed the value of a program is a reported failure rather
;;; than a silent win. The output holds no host path and no timestamp.

(require :asdf)
(push (truename ".") asdf:*central-registry*)
(asdf:load-system "drogen")

(in-package #:drogen)

(defparameter *opt-benchmark-programs*
  '(("int-loop" "sum-loop" "10")
    ("sum-calls" "sum-calls" "5")
    ("cse-chain" "compute" "3,4")
    ("trap-div" "div-by" "9,3"))
  "The benchmark programs of tests/bench: the file stem, the exported entry function, and
   the comma separated argument list of the call the run parity check makes.")

(defparameter *opt-benchmark-levels* '(:O0 :O2)
  "The two levels this report compares.")

(defparameter *opt-benchmark-reps* 20000
  "How many times the measured call runs inside one timed loop. The count is fixed, so
   the milliseconds column is a comparison of the two levels of one run and not a unit
   of any other machine.")

(defun opt-benchmark-read (path)
  "The whole text of the file at path."
  (with-open-file (stream path :external-format :utf-8)
    (let ((out (make-string-output-stream)))
      (loop for line = (read-line stream nil nil)
            while line
            do (write-string line out) (terpri out))
      (get-output-stream-string out))))

(defun opt-benchmark-build (ir level)
  "The (values wasm-bytes wasm-length c99-length) triple of one module at one level. The
   byte vector is nil when the WebAssembly backend rejected the module, and the lengths
   are nil whenever their own backend rejected it."
  (multiple-value-bind (optimized stats) (optimize-ir-pipeline ir :level level)
    (declare (ignore stats))
    (let ((wasm (emit-wasm-module optimized))
          (c (emit-c99-module optimized)))
      (values wasm
              (and wasm (length wasm))
              (and c (length c))))))

(defparameter *opt-benchmark-driver-js*
  (concatenate 'string
               "import fs from \"node:fs\";" (string #\Newline)
               "const argv = process.argv.slice(2);" (string #\Newline)
               "const bytes = fs.readFileSync(argv[0]);" (string #\Newline)
               "const name = argv[1];" (string #\Newline)
               "const raw = argv[2] || \"\";" (string #\Newline)
               "const reps = Number(argv[3] || \"1\");" (string #\Newline)
               "const args = raw.length === 0 ? [] : raw.split(\",\").map(Number);"
               (string #\Newline)
               "const { instance } = await WebAssembly.instantiate(bytes, {});"
               (string #\Newline)
               "const target = instance.exports[name];" (string #\Newline)
               "if (typeof target !== \"function\") {" (string #\Newline)
               "  console.error(\"opt-benchmark: \" + name + \" is not exported\");"
               (string #\Newline)
               "  process.exit(2);" (string #\Newline)
               "}" (string #\Newline)
               "let value = null;" (string #\Newline)
               "const start = process.hrtime.bigint();" (string #\Newline)
               "for (let k = 0; k < reps; k += 1) value = target(...args);"
               (string #\Newline)
               "const elapsed = Number(process.hrtime.bigint() - start) / 1e6;"
               (string #\Newline)
               "console.log(String(value) + \" \" + elapsed.toFixed(3));" (string #\Newline))
  "The node script the report writes to measure one exported function: it calls the
   export reps times, prints its result, and prints the elapsed milliseconds.")

(defun opt-benchmark-run-wasm (directory name entry args)
  "The (values result milliseconds) pair of running one exported function of one wasm
   file under node reps times, or (values nil nil) when node is absent or the run failed."
  (let ((node (or (uiop:getenv "NODE") "node")))
    (handler-case
        (let ((driver (merge-pathnames "drogen-bench-driver.js" directory))
              (file (merge-pathnames (format nil "~A.wasm" name) directory)))
          (with-open-file (stream driver :direction :output :if-exists :supersede
                                          :external-format :utf-8)
            (write-string *opt-benchmark-driver-js* stream))
          (let* ((out (uiop:run-program
                       (list node (namestring driver) (namestring file) entry args
                             (write-to-string *opt-benchmark-reps*))
                       :output :string :error-output :string :ignore-error-status t))
                 (text (string-trim '(#\Space #\Tab #\Newline #\Return) out))
                 (space (position #\Space text :from-end t)))
            (if space
                (values (subseq text 0 space)
                        (subseq text (1+ space) (length text)))
                (values text nil))))
      (error () (values nil nil)))))

(defun opt-benchmark-directory ()
  "A fresh scratch directory for the wasm artifacts of one report."
  (let ((directory (merge-pathnames
                    (make-pathname :directory (list :relative
                                                    (format nil "drogen-opt-bench-~D"
                                                            (get-universal-time))))
                    (uiop:temporary-directory))))
    (ensure-directories-exist directory)
    directory))

(defun opt-benchmark-report ()
  "Print the optimization benchmark table and return t when every parity check agreed."
  (let ((directory (opt-benchmark-directory))
        (parity t)
        (rows '()))
    (dolist (program *opt-benchmark-programs*)
      (destructuring-bind (name entry args) program
        (let ((results '()))
          (multiple-value-bind (ir diagnostics)
              (lower-source (opt-benchmark-read (format nil "tests/bench/~A.drg" name))
                            :file (format nil "~A.drg" name))
            (when diagnostics
              (setf parity nil))
            (when ir
              (dolist (level *opt-benchmark-levels*)
                (multiple-value-bind (bytes wasm-size c-size)
                    (opt-benchmark-build ir level)
                  (let* ((stem (format nil "~A-~(~A~)" name level))
                         (text nil)
                         (millis nil))
                    (when bytes
                      (with-open-file
                          (stream (merge-pathnames (format nil "~A.wasm" stem) directory)
                                  :direction :output :if-exists :supersede
                                  :element-type '(unsigned-byte 8))
                        (write-sequence bytes stream))
                      (multiple-value-setq (text millis)
                        (opt-benchmark-run-wasm directory stem entry args)))
                    (push text results)
                    (push (list name level wasm-size c-size text millis) rows))))))
          (unless (every (lambda (value) (equal value (first results))) results)
            (setf parity nil)))))

    (format t "~&program      level  wasm-bytes  c99-bytes  result  ms~%")
    (dolist (row (nreverse rows))
      (destructuring-bind (name level wasm-size c-size text millis) row
        (format t "~A~10T~A~12T~A~24T~A~36T~A~44T~A~%"
                name (string-upcase (symbol-name level))
                (or wasm-size 0) (or c-size 0) (or text "not-run")
                (or millis "n/a"))))
    (format t "~%runtime parity: ~A~%" (if parity "identical" "DIFFERENT"))
    parity))

(opt-benchmark-report)
