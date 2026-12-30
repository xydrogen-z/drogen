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
       (cli-test-expect-true "version text" (search "drogen 0.1.0-dev" out)))))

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
         (cli-test-expect-true "expand canonical" (search "(ir-module example/add" out))))
    (multiple-value-bind (code out err)
        (cli-test-invoke (list "expand" source "--trace"))
      (declare (ignore err))
      (+ (cli-test-expect "expand trace code" 0 code)
         (cli-test-expect-true "expand trace canonical" (search "(ir-module example/add" out))))))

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
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-cli-tests ()
  "Run the command line driver tests and return the number of checks performed."
  (+ (cli-test-version)
     (cli-test-check-json)
     (cli-test-check-sexp)
     (cli-test-format)
     (cli-test-expand)
     (cli-test-build)
     (cli-test-surface-example)
     (cli-test-usage)))
