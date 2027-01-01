;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the deterministic source lint checks (#196, stage 1).
;;;
;;; The check tests are pure: they drive drogen:lint-source on strings and read the
;;; structured records back. The driver tests write one temporary source file, drive
;;; drogen:cli-run in process, and read the report it writes, so the whole command line
;;; surface is exercised without a subprocess. Every temporary file is removed again,
;;; whether the test passed or not.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun lint-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "lint test ~A failed: expected ~S but got ~S" label expected actual))
  (incf *check-count*)
  1)

(defun lint-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "lint test ~A failed: expected a true value" label))
  (incf *check-count*)
  1)

(defun lint-test-codes (diagnostics)
  "The diagnostic codes of DIAGNOSTICS, in the order they were reported."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun lint-test-count-code (diagnostics code)
  "How many records of DIAGNOSTICS carry CODE."
  (count code diagnostics :key #'drogen:diagnostic-code :test #'string=))

(defun lint-test-temp-file (label)
  "A fresh unique temporary file path for one lint test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-lint-test-~A-~D-~D.drg" label stamp attempt)
          for path = (merge-pathnames name root)
          unless (probe-file path)
            do (return path))))

(defun lint-test-write (text path)
  "Write TEXT to PATH as UTF-8 and return PATH."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun lint-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

;;; -------------------------------------------------------------------------------------
;;; Sources under test
;;; -------------------------------------------------------------------------------------

(defun lint-test-source (module-name exports fns)
  "A surface module text named MODULE-NAME that EXPORTS and holds the FN lines."
  (concatenate 'string
               "(module " module-name " (version \"0.1\") (exports " exports
               ") (imports)" (string #\Newline)
               fns
               ")" (string #\Newline)))

(defun lint-test-clean-source ()
  "A module whose let binding is used and whose function is exported."
  (lint-test-source "lint-clean" "sum"
                    (concatenate 'string
                                 "  (def-fn sum ((a i32) (b i32)) -> i32 ! (pure)"
                                 " (let [(total i32 a)] total))")))

(defun lint-test-unused-binding-source ()
  "A module whose let binds a name the body never reads."
  (lint-test-source "lint-unused" "sum"
                    (concatenate 'string
                                 "  (def-fn sum ((a i32) (b i32)) -> i32 ! (pure)"
                                 " (let [(extra i32 a)] b))")))

(defun lint-test-underscore-binding-source ()
  "A module whose unused let binding is prefixed with an underscore."
  (lint-test-source "lint-underscore" "sum"
                    (concatenate 'string
                                 "  (def-fn sum ((a i32) (b i32)) -> i32 ! (pure)"
                                 " (let [(_extra i32 a)] b))")))

(defun lint-test-unused-fn-source ()
  "A module with one private function that nothing references."
  (lint-test-source "lint-private" "main"
                    (concatenate 'string
                                 "  (def-fn helper ((a i32)) -> i32 ! (pure) a)"
                                 (string #\Newline)
                                 "  (def-fn main ((a i32)) -> i32 ! (pure) a)")))

(defun lint-test-used-fn-source ()
  "A module with one exported function and one private function main calls."
  (lint-test-source "lint-used" "main"
                    (concatenate 'string
                                 "  (def-fn helper ((a i32)) -> i32 ! (pure) a)"
                                 (string #\Newline)
                                 "  (def-fn main ((a i32)) -> i32 ! (pure) (helper a))")))

;;; -------------------------------------------------------------------------------------
;;; The lint checks
;;; -------------------------------------------------------------------------------------

(defun lint-test-clean-module ()
  (let ((diagnostics (drogen:lint-source (lint-test-clean-source)
                                         :file "lint.drg")))
    (lint-test-expect "a clean module reports nothing" '() (lint-test-codes diagnostics))))

(defun lint-test-unused-binding ()
  (let ((diagnostics (drogen:lint-source (lint-test-unused-binding-source)
                                         :file "lint.drg")))
    (+ (lint-test-expect "one unused binding warning"
                         1
                         (lint-test-count-code diagnostics "DRG-W5001"))
       (lint-test-expect "the unused binding warning is a warning"
                         :warning
                         (drogen:diagnostic-severity (first diagnostics)))
       (lint-test-expect "the unused binding warning is a lint record"
                         "lint"
                         (drogen:diagnostic-stage (first diagnostics)))
       (lint-test-expect-true "the unused binding warning carries a span"
                              (not (null (drogen:diagnostic-span (first diagnostics))))))))

(defun lint-test-underscore-binding ()
  (let ((diagnostics (drogen:lint-source (lint-test-underscore-binding-source)
                                         :file "lint.drg")))
    (lint-test-expect "an underscore binding is not reported"
                      '()
                      (lint-test-codes diagnostics))))

(defun lint-test-unused-private-fn ()
  (let ((diagnostics (drogen:lint-source (lint-test-unused-fn-source)
                                         :file "lint.drg")))
    (+ (lint-test-expect "one unused function warning"
                         1
                         (lint-test-count-code diagnostics "DRG-W5002"))
       (lint-test-expect "the unused function warning is a warning"
                         :warning
                         (drogen:diagnostic-severity (first diagnostics)))
       (lint-test-expect-true "the unused function warning names the function"
                              (search "helper" (drogen:diagnostic-message
                                                (first diagnostics)))))))

(defun lint-test-used-private-fn ()
  (let ((diagnostics (drogen:lint-source (lint-test-used-fn-source)
                                         :file "lint.drg")))
    (lint-test-expect "an exported and a called function are not reported"
                      '()
                      (lint-test-codes diagnostics))))

(defun lint-test-core-ir-unit ()
  (let ((diagnostics (drogen:lint-source
                      (concatenate 'string
                                   "(ir-module lint-core (version \"0.1\") (imports)"
                                   " (globals) (types) (fns) (exports))")
                      :file "lint.drg")))
    (lint-test-expect "a core ir unit reports nothing" '() (lint-test-codes diagnostics))))

;;; -------------------------------------------------------------------------------------
;;; The driver
;;; -------------------------------------------------------------------------------------

(defun lint-test-cli-formats ()
  (let ((path (lint-test-temp-file "formats")))
    (unwind-protect
         (progn
           (lint-test-write (lint-test-unused-binding-source) path)
           (let ((name (namestring path)))
             (multiple-value-bind (code out err)
                 (lint-test-invoke (list "lint" name "--format" "json"))
               (declare (ignore err))
               (+ (lint-test-expect "lint json exits 0 on a warning" 0 code)
                  (lint-test-expect-true "lint json reports the code"
                                         (search "DRG-W5001" out))
                  (lint-test-expect-true "lint json reports a warning severity"
                                         (search "\"severity\": \"warning\"" out))))
             (multiple-value-bind (code out err)
                 (lint-test-invoke (list "lint" name "--format" "sexp"))
               (declare (ignore err))
               (+ (lint-test-expect "lint sexp exits 0 on a warning" 0 code)
                  (lint-test-expect-true "lint sexp reports the code"
                                         (search "(code \"DRG-W5001\")" out))))
             (multiple-value-bind (code out err)
                 (lint-test-invoke (list "lint" name "--format" "text"))
               (declare (ignore err))
               (+ (lint-test-expect "lint text exits 0 on a warning" 0 code)
                  (lint-test-expect-true "lint text reports the code"
                                         (search "DRG-W5001" out))
                  (lint-test-expect-true "lint text reports one line per record"
                                         (= 1 (count #\Newline out)))))))
      (ignore-errors (delete-file path)))))

(defun lint-test-cli-strict-and-usage ()
  (let ((path (lint-test-temp-file "strict")))
    (unwind-protect
         (progn
           (lint-test-write (lint-test-unused-binding-source) path)
           (+ (multiple-value-bind (code out err)
                  (lint-test-invoke (list "lint" (namestring path) "--strict"))
                (declare (ignore out err))
                (lint-test-expect "lint --strict exits 1 on a warning" 1 code))
              (multiple-value-bind (code out err)
                  (lint-test-invoke (list "lint" (namestring path) "--strict"
                                          "--format" "text"))
                (declare (ignore out err))
                (lint-test-expect "lint --strict text exits 1 on a warning" 1 code))
              (multiple-value-bind (code out err)
                  (lint-test-invoke (list "lint"
                                          (namestring (merge-pathnames
                                                       "drogen-lint-test-missing.drg"
                                                       (uiop:temporary-directory)))))
                (declare (ignore out err))
                (lint-test-expect "lint of a missing path exits 2" 2 code))
              (multiple-value-bind (code out err)
                  (lint-test-invoke (list "lint"))
                (declare (ignore out err))
                (lint-test-expect "lint without a path exits 2" 2 code))
              (multiple-value-bind (code out err)
                  (lint-test-invoke (list "lint" (namestring path)
                                          "--format" "yaml"))
                (declare (ignore out err))
                (lint-test-expect "lint with a bad format exits 2" 2 code))))
      (ignore-errors (delete-file path)))))

(defun lint-test-cli-deterministic ()
  (let ((path (lint-test-temp-file "deterministic")))
    (unwind-protect
         (progn
           (lint-test-write (lint-test-unused-fn-source) path)
           (let ((args (list "lint" (namestring path) "--format" "json")))
             (multiple-value-bind (first-code first-out first-err)
                 (lint-test-invoke args)
               (declare (ignore first-err))
               (multiple-value-bind (second-code second-out second-err)
                   (lint-test-invoke args)
                 (declare (ignore second-err))
                 (+ (lint-test-expect "two json runs agree on the exit code"
                                      first-code second-code)
                    (lint-test-expect "two json runs are byte identical"
                                      first-out second-out))))))
      (ignore-errors (delete-file path)))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-lint-tests ()
  (let ((*check-count* 0))
    (lint-test-clean-module)
    (lint-test-unused-binding)
    (lint-test-underscore-binding)
    (lint-test-unused-private-fn)
    (lint-test-used-private-fn)
    (lint-test-core-ir-unit)
    (lint-test-cli-formats)
    (lint-test-cli-strict-and-usage)
    (lint-test-cli-deterministic)
    *check-count*))
