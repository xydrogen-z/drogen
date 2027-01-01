;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the built-in def-test blocks and the test runner (#80).
;;;
;;; The extraction and stripping tests are pure: they drive the reader, the lowerer, and
;;; the test runner on strings. The driver tests write one temporary source file, drive
;;; drogen:cli-run in process, and read the report back, so the whole command is exercised
;;; without a subprocess. The two live tests execute the tested example through node and
;;; through a C compiler, and each of them is guarded by a check that the tool it needs is
;;; on PATH, so the suite still passes on a machine without node or without a compiler.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun test-runner-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "test runner test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun test-runner-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "test runner test ~A failed: expected a true value" label))
  1)

(defun test-runner-temp-file (name)
  "A fresh unique temporary file path called NAME."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for file = (format nil "drogen-test-~A-~D-~D.drg" name stamp attempt)
          for path = (merge-pathnames file root)
          unless (probe-file path)
            do (return path))))

(defun test-runner-write-temp (name text)
  "Write TEXT to a fresh temporary source file and return its pathname."
  (let ((path (test-runner-temp-file name)))
    (with-open-file (stream path
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string text stream))
    path))

(defun test-runner-example-source ()
  "The text of the tested surface example."
  (uiop:read-file-string (cli-test-example "tested_math")))

(defun test-runner-module-source (tests)
  "One small module whose only function is main, followed by the def-test members TESTS."
  (concatenate 'string
               "(module small" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports main)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn main () -> i32 ! (pure) 1i32)" (string #\Newline)
               tests
               ")" (string #\Newline)))

(defun test-runner-count (needle text)
  "The number of non overlapping occurrences of NEEDLE in TEXT."
  (let ((count 0)
        (start 0)
        (length (length needle)))
    (loop for position = (search needle text :start2 start)
          while position
          do (incf count)
             (setf start (+ position length)))
    count))

(defun test-runner-codes (diagnostics)
  "The diagnostic codes of DIAGNOSTICS in order."
  (mapcar #'drogen:diagnostic-code diagnostics))

;;; -------------------------------------------------------------------------------------
;;; Extraction
;;; -------------------------------------------------------------------------------------

(defun test-runner-extract-order ()
  "Extraction keeps the declaration order of the blocks and names every test."
  (let ((source (test-runner-module-source
                 (concatenate 'string
                              "  (def-test first (i32.eq 1i32 1i32))" (string #\Newline)
                              "  (def-test second (i32.eq 2i32 2i32))" (string #\Newline)
                              "  (def-test third (i32.eq 3i32 3i32))" (string #\Newline)))))
    (multiple-value-bind (nodes read-diagnostics)
        (drogen:read-source source :file "order.drg")
      (multiple-value-bind (tests diagnostics)
          (drogen:extract-module-tests nodes)
        (+ (test-runner-expect "read order source" 0 (length read-diagnostics))
           (test-runner-expect "order extraction diagnostics" 0 (length diagnostics))
           (test-runner-expect "order extraction names"
                               '("first" "second" "third")
                               (mapcar #'first tests))
           (test-runner-expect "order extraction bodies"
                               '("(i32.eq 1i32 1i32)"
                                 "(i32.eq 2i32 2i32)"
                                 "(i32.eq 3i32 3i32)")
                               (mapcar (lambda (test)
                                         (drogen:print-node (second test)))
                                       tests)))))))

(defun test-runner-extract-duplicate ()
  "A repeated test name is rejected with one deterministic diagnostic and no tests."
  (let ((source (test-runner-module-source
                 (concatenate 'string
                              "  (def-test twice (i32.eq 1i32 1i32))" (string #\Newline)
                              "  (def-test twice (i32.eq 2i32 2i32))" (string #\Newline)))))
    (multiple-value-bind (nodes read-diagnostics)
        (drogen:read-source source :file "duplicate.drg")
      (declare (ignore read-diagnostics))
      (multiple-value-bind (tests diagnostics)
          (drogen:extract-module-tests nodes)
        (+ (test-runner-expect "duplicate extraction tests" '() tests)
           (test-runner-expect "duplicate extraction codes" '("DRG-E3003")
                               (test-runner-codes diagnostics))
           (test-runner-expect-true "duplicate extraction message"
                                    (search "twice" (drogen:diagnostic-message
                                                     (first diagnostics))))
           (test-runner-expect-true "duplicate extraction line"
                                    (= 7 (drogen:source-span-line-start
                                          (drogen:diagnostic-span (first diagnostics))))))))))

(defun test-runner-extract-malformed ()
  "A def-test member of the wrong arity is rejected with DRG-E3003."
  (let ((source (test-runner-module-source
                 (concatenate 'string
                              "  (def-test only-a-name)" (string #\Newline)))))
    (multiple-value-bind (nodes read-diagnostics)
        (drogen:read-source source :file "malformed.drg")
      (declare (ignore read-diagnostics))
      (multiple-value-bind (tests diagnostics)
          (drogen:extract-module-tests nodes)
        (+ (test-runner-expect "malformed extraction tests" '() tests)
           (test-runner-expect "malformed extraction codes" '("DRG-E3003")
                               (test-runner-codes diagnostics)))))))

;;; -------------------------------------------------------------------------------------
;;; Production stripping
;;; -------------------------------------------------------------------------------------

(defun test-runner-strip-lower ()
  "The lowered module of a tested source names no test and keeps every declaration."
  (multiple-value-bind (ir lower-diagnostics)
      (drogen:lower-source (test-runner-example-source) :file "tested_math.drg")
    (declare (ignore lower-diagnostics))
    (let ((text (drogen:print-program (list ir))))
      (+ (test-runner-expect-true "strip lowers the tested module" ir)
         (test-runner-expect "strip keeps every function" 3
                             (test-runner-count "(ir-fn " text))
         (test-runner-expect-true "strip drops every test wrapper"
                                  (not (search "__drg_test_" text)))
         (test-runner-expect-true "strip drops the exports of the wrappers"
                                  (not (search "test-square-positive" text)))))))

(defun test-runner-strip-build ()
  "The emitted wat and C text of a tested source carry no test symbol."
  (let ((wat (merge-pathnames "drogen-test-strip.wat" (uiop:temporary-directory)))
        (c (merge-pathnames "drogen-test-strip.c" (uiop:temporary-directory)))
        (file (namestring (cli-test-example "tested_math"))))
    (unwind-protect
         (multiple-value-bind (wat-code wat-out wat-err)
             (cli-test-invoke (list "build" file "--target" "wat" "-o" (namestring wat)
                                    "--no-cache"))
           (declare (ignore wat-out wat-err))
           (multiple-value-bind (c-code c-out c-err)
               (cli-test-invoke (list "build" file "--target" "c" "-o" (namestring c)
                                      "--no-cache"))
             (declare (ignore c-out c-err))
             (+ (test-runner-expect "strip wat build code" 0 wat-code)
                (test-runner-expect "strip c build code" 0 c-code)
                (test-runner-expect-true "strip wat output exists" (probe-file wat))
                (test-runner-expect-true "strip c output exists" (probe-file c))
                (test-runner-expect-true "strip wat text has no test symbol"
                                         (not (search "__drg_test_"
                                                      (uiop:read-file-string wat))))
                (test-runner-expect-true "strip c text has no test symbol"
                                         (not (search "__drg_test_"
                                                      (uiop:read-file-string c)))))))
      (dolist (path (list wat c))
        (when (probe-file path)
          (ignore-errors (delete-file path)))))))

;;; -------------------------------------------------------------------------------------
;;; Driver
;;; -------------------------------------------------------------------------------------

(defun test-runner-example-wasm ()
  "The tested example passes every block on the wasm target when node is present."
  (if (cli-test-program-on-path-p "node")
      (multiple-value-bind (code out err)
          (cli-test-invoke (list "test"
                                 (namestring (cli-test-example "tested_math"))
                                 "--target" "wasm"
                                 "--format" "json"))
        (+ (test-runner-expect "wasm example code" 0 code)
           (test-runner-expect "wasm example stderr" "" err)
           (test-runner-expect-true "wasm example status" (search "\"status\": \"ok\"" out))
           (test-runner-expect-true "wasm example passed" (search "\"passed\": 4" out))
           (test-runner-expect-true "wasm example failed" (search "\"failed\": 0" out))
           (test-runner-expect-true "wasm example first test"
                                    (search "\"name\": \"test-square-positive\"" out))))
      (test-runner-expect-true "wasm example skipped without node" t)))

(defun test-runner-example-c ()
  "The tested example passes every block on the C target when a compiler is present."
  (if (cli-test-c-compiler)
      (multiple-value-bind (code out err)
          (cli-test-invoke (list "test"
                                 (namestring (cli-test-example "tested_math"))
                                 "--target" "c"))
        (+ (test-runner-expect "c example code" 0 code)
           (test-runner-expect "c example stderr" "" err)
           (test-runner-expect-true "c example first line"
                                    (search (format nil "PASS test-square-positive~%") out))
           (test-runner-expect-true "c example summary"
                                    (search "drogen test: 4 passed, 0 failed, 4 total" out))))
      (test-runner-expect-true "c example skipped without a compiler" t)))

(defun test-runner-failing-report ()
  "A failing block exits 1 and reports status error and failed 1 in every format."
  (let ((path (test-runner-write-temp
               "failing"
               (test-runner-module-source
                (concatenate 'string
                             "  (def-test good (i32.eq 1i32 1i32))" (string #\Newline)
                             "  (def-test bad (i32.eq 1i32 2i32))" (string #\Newline))))))
    (unwind-protect
         (+ (multiple-value-bind (code out err)
                (cli-test-invoke (list "test" (namestring path) "--format" "json"))
              (+ (test-runner-expect "failing json code" 1 code)
                 (test-runner-expect "failing json stderr" "" err)
                 (test-runner-expect-true "failing json status"
                                          (search "\"status\": \"error\"" out))
                 (test-runner-expect-true "failing json passed"
                                          (search "\"passed\": 1" out))
                 (test-runner-expect-true "failing json failed"
                                          (search "\"failed\": 1" out))
                 (test-runner-expect-true "failing json first test"
                                          (search "\"name\": \"good\"" out))
                 (test-runner-expect-true "failing json order"
                                          (< (search "\"name\": \"good\"" out)
                                             (search "\"name\": \"bad\"" out)))))
            (multiple-value-bind (code out err)
                (cli-test-invoke (list "test" (namestring path) "--format" "sexp"))
              (+ (test-runner-expect "failing sexp code" 1 code)
                 (test-runner-expect "failing sexp stderr" "" err)
                 (test-runner-expect-true "failing sexp status" (search "(status error)" out))
                 (test-runner-expect-true "failing sexp failed" (search "(failed 1)" out))
                 (test-runner-expect-true "failing sexp test line"
                                          (search "(name \"bad\")" out))))
            (multiple-value-bind (code out err)
                (cli-test-invoke (list "test" (namestring path)))
              (+ (test-runner-expect "failing text code" 1 code)
                 (test-runner-expect "failing text stderr" "" err)
                 (test-runner-expect-true "failing text pass line"
                                          (search (format nil "PASS good~%") out))
                 (test-runner-expect-true "failing text fail line"
                                          (search (format nil "FAIL bad~%") out))
                 (test-runner-expect-true "failing text summary"
                                          (search "drogen test: 1 passed, 1 failed" out)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun test-runner-non-bool-body ()
  "A test body whose type is not bool is rejected by the checker with DRG-E3003."
  (let ((path (test-runner-write-temp
               "nonbool"
               (test-runner-module-source
                (concatenate 'string "  (def-test bad 42i32)" (string #\Newline))))))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "test" (namestring path) "--format" "json"))
           (+ (test-runner-expect "non-bool code" 1 code)
              (test-runner-expect-true "non-bool report status"
                                       (search "\"status\": \"error\"" out))
              (test-runner-expect-true "non-bool report counts no test"
                                       (search "\"passed\": 0" out))
              (test-runner-expect-true "non-bool diagnostic code" (search "DRG-E3003" err))
              (test-runner-expect-true "non-bool diagnostic type"
                                       (search "\"expected\": \"bool\"" err))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun test-runner-duplicate-command ()
  "The driver rejects a module whose test names repeat, with DRG-E3003 on stderr."
  (let ((path (test-runner-write-temp
               "duplicate"
               (test-runner-module-source
                (concatenate 'string
                             "  (def-test twice (i32.eq 1i32 1i32))" (string #\Newline)
                             "  (def-test twice (i32.eq 2i32 2i32))" (string #\Newline))))))
    (unwind-protect
         (multiple-value-bind (code out err)
             (cli-test-invoke (list "test" (namestring path) "--format" "sexp"))
           (+ (test-runner-expect "duplicate command code" 1 code)
              (test-runner-expect-true "duplicate command report"
                                       (search "(status error)" out))
              (test-runner-expect-true "duplicate command diagnostic"
                                       (search "(code \"DRG-E3003\")" err))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun test-runner-usage ()
  "Every usage error of the test subcommand exits 2 without writing to stdout."
  (+ (multiple-value-bind (code out err)
         (cli-test-invoke (list "test"))
       (+ (test-runner-expect "test without file code" 2 code)
          (test-runner-expect "test without file output" "" out)
          (test-runner-expect-true "usage text lists the test command"
                                   (search "test <file>" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "test"
                                (namestring (cli-test-example "tested_math"))
                                "--target"
                                "wat"))
       (declare (ignore out))
       (+ (test-runner-expect "test bad target code" 2 code)
          (test-runner-expect-true "test bad target message" (search "--target" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "test"
                                (namestring (cli-test-example "tested_math"))
                                "--format"
                                "yaml"))
       (declare (ignore out))
       (+ (test-runner-expect "test bad format code" 2 code)
          (test-runner-expect-true "test bad format message" (search "--format" err))))
     (multiple-value-bind (code out err)
         (cli-test-invoke (list "test" "tests/cli-test-no-such-file.drg"))
       (declare (ignore out))
       (+ (test-runner-expect "test missing file code" 2 code)
          (test-runner-expect-true "test missing file message" (search "cannot read" err))))))

;;; -------------------------------------------------------------------------------------
;;; Coverage (#196, stage 3)
;;; -------------------------------------------------------------------------------------

(defun test-runner-coverage-source ()
  "One module whose first function a test reaches and whose second function nothing does."
  (concatenate 'string
               "(module cov-sample" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports square)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn square ((x i32)) -> i32 ! (pure) (i32.mul x x))" (string #\Newline)
               "  (def-fn unused ((x i32)) -> i32 ! (pure) (i32.add x x))" (string #\Newline)
               "  (def-test test-square (i32.eq (square 5i32) 25i32)))" (string #\Newline)))

(defun test-runner-coverage-report ()
  "The coverage report names the covered and the uncovered function and counts lines."
  (let ((report (drogen:test-coverage-json (test-runner-coverage-source)
                                           :file "units/cov-sample.drg")))
    (+ (test-runner-expect-true "coverage schema"
                                (search "\"schema\": \"drogen-coverage/v1\"" report))
       (test-runner-expect-true "coverage relative path"
                                (search "\"path\": \"units/cov-sample.drg\"" report))
       (test-runner-expect-true "coverage lines total"
                                (search "\"lines_total\": 3" report))
       (test-runner-expect-true "coverage lines covered"
                                (search "\"lines_covered\": 2" report))
       (test-runner-expect-true "coverage functions total"
                                (search "\"functions_total\": 2" report))
       (test-runner-expect-true "coverage functions covered"
                                (search "\"functions_covered\": 1" report))
       (test-runner-expect-true "coverage covered function"
                                (search "\"covered\": true" report))
       (test-runner-expect-true "coverage uncovered function"
                                (search "\"covered\": false" report))
       (test-runner-expect-true "coverage functions sort by name"
                                (< (search "\"name\": \"square\"" report)
                                   (search "\"name\": \"unused\"" report)))
       (test-runner-expect-true "coverage uncovered line"
                                (search (format nil "\"uncovered_lines\": [~%        6~%")
                                        report))
       (test-runner-expect-true "coverage totals count one file"
                                (search "\"files\": 1" report)))))

(defun test-runner-coverage-deterministic ()
  "Two coverage reports of one source are byte identical and carry no host path."
  (let* ((source (test-runner-coverage-source))
         (first (drogen:test-coverage-json source :file "/host/units/cov-sample.drg"))
         (second (drogen:test-coverage-json source :file "/host/units/cov-sample.drg")))
    (+ (test-runner-expect "two coverage runs are byte identical" first second)
       (test-runner-expect-true "coverage absolute path is reduced to its file name"
                                (search "\"path\": \"cov-sample.drg\"" first))
       (test-runner-expect-true "coverage report names no host directory"
                                (not (search "/host/units" first))))))

(defun test-runner-coverage-command ()
  "The driver appends the coverage report with --coverage and writes it with
--coverage-out."
  (let ((path (test-runner-write-temp "coverage" (test-runner-coverage-source)))
        (report-path (merge-pathnames
                      (format nil "drogen-test-coverage-report-~D.json"
                              (get-universal-time))
                      (uiop:temporary-directory))))
    (unwind-protect
         (let ((name (namestring path)))
           (+ (multiple-value-bind (code out err)
                  (cli-test-invoke (list "test" name "--coverage"))
                (declare (ignore err))
                (+ (test-runner-expect-true "coverage command runs"
                                            (member code '(0 1)))
                   (test-runner-expect-true "coverage command schema"
                                            (search "\"schema\": \"drogen-coverage/v1\""
                                                    out))
                   (test-runner-expect-true "coverage command names the file"
                                            (search (format nil "\"path\": \"~A\""
                                                            (file-namestring path))
                                                    out))))
              (multiple-value-bind (code out err)
                  (cli-test-invoke (list "test" name
                                         "--coverage-out" (namestring report-path)))
                (declare (ignore err))
                (+ (test-runner-expect-true "coverage-out command runs"
                                            (member code '(0 1)))
                   (test-runner-expect-true "coverage-out keeps standard output free"
                                            (not (search "drogen-coverage" out)))
                   (test-runner-expect-true "coverage-out writes the report"
                                            (and (probe-file report-path)
                                                 (search "\"schema\": \"drogen-coverage/v1\""
                                                         (uiop:read-file-string
                                                          report-path))))))
              (multiple-value-bind (code out err)
                  (cli-test-invoke (list "test" name "--coverage-out"))
                (declare (ignore out))
                (+ (test-runner-expect "coverage-out without a path code" 2 code)
                   (test-runner-expect-true "coverage-out without a path message"
                                            (search "--coverage-out" err))))))
      (dolist (file (list path report-path))
        (when (probe-file file)
          (ignore-errors (delete-file file)))))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-test-runner-tests ()
  (+ (test-runner-extract-order)
     (test-runner-extract-duplicate)
     (test-runner-extract-malformed)
     (test-runner-strip-lower)
     (test-runner-strip-build)
     (test-runner-example-wasm)
     (test-runner-example-c)
     (test-runner-failing-report)
     (test-runner-non-bool-body)
     (test-runner-duplicate-command)
     (test-runner-usage)
     (test-runner-coverage-report)
     (test-runner-coverage-deterministic)
     (test-runner-coverage-command)))
