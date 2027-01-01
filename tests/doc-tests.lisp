;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the deterministic Markdown documentation generator (#196, stage 2).
;;;
;;; The generator tests are pure: they drive drogen:doc-source-markdown on strings and
;;; read the Markdown text back. The driver tests write one temporary source file, drive
;;; drogen:cli-run in process, and read the files it writes, so the whole command line
;;; surface is exercised without a subprocess. Every temporary file and directory is
;;; removed again, whether the test passed or not.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun doc-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "doc test ~A failed: expected ~S but got ~S" label expected actual))
  (incf *check-count*)
  1)

(defun doc-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "doc test ~A failed: expected a true value" label))
  (incf *check-count*)
  1)

(defun doc-test-temp-path (label type)
  "A fresh unique temporary file path of TYPE for one doc test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-doc-test-~A-~D-~D.~A" label stamp attempt type)
          for path = (merge-pathnames name root)
          unless (probe-file path)
            do (return path))))

(defun doc-test-temp-directory (label)
  "A fresh unique temporary directory path for one doc test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-doc-test-~A-~D-~D" label stamp attempt)
          for path = (merge-pathnames (format nil "~A/" name) root)
          unless (probe-file path)
            do (return path))))

(defun doc-test-write (text path)
  "Write TEXT to PATH as UTF-8 and return PATH."
  (ensure-directories-exist path)
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun doc-test-delete-tree (path)
  "Remove the file or the whole directory tree under PATH, ignoring every error."
  (when (uiop:directory-exists-p path)
    (dolist (file (uiop:directory-files path))
      (ignore-errors (delete-file file)))
    (dolist (sub (uiop:subdirectories path))
      (doc-test-delete-tree sub))
    (ignore-errors (uiop:delete-empty-directory (uiop:ensure-directory-pathname path))))
  (when (probe-file path)
    (ignore-errors (delete-file path)))
  nil)

(defun doc-test-invoke (args)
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

(defun doc-test-source ()
  "A surface module with two exported functions, a struct, and one constant."
  (concatenate 'string
               "(module doc-demo (version \"0.1\") (exports sum point-total limit point)"
               " (imports)" (string #\Newline)
               "  (def-struct point (x i32) (y i32))" (string #\Newline)
               "  (def-const limit i32 42i32)" (string #\Newline)
               "  (def-fn sum ((a i32) (b i32)) -> i32 ! (pure) (i32.add a b))"
               (string #\Newline)
               "  (def-fn point-total ((p point)) -> i32 ! (pure) (field-get p point x))"
               (string #\Newline)
               ")" (string #\Newline)))

(defun doc-test-reader-error-source ()
  "A unit whose parentheses are unbalanced, so the reader reports a diagnostic."
  "(module doc-broken (version \"0.1\") (exports) (imports)\n")

;;; -------------------------------------------------------------------------------------
;;; The generator
;;; -------------------------------------------------------------------------------------

(defun doc-test-valid-module ()
  (multiple-value-bind (markdown diagnostics)
      (drogen:doc-source-markdown (doc-test-source) :file "doc.drg")
    (+ (doc-test-expect "a valid module reports no diagnostic" '() diagnostics)
       (doc-test-expect-true "the module heading names the module"
                             (search "# Module doc-demo" markdown))
       (doc-test-expect-true "no em dash appears in the output"
                             (null (search (string (code-char 8212)) markdown)))
       (doc-test-expect-true "the exports section is present"
                             (search "## Exports" markdown))
       (doc-test-expect-true "the fn signature carries its parameters"
                             (search "`sum(a i32, b i32) -> i32 ! (pure)`" markdown))
       (doc-test-expect-true "the fn signature carries its effects"
                             (search "! (pure)" markdown))
       (doc-test-expect-true "the struct lists its fields"
                             (search "- struct `point`: x i32, y i32" markdown))
       (doc-test-expect-true "the const lists its type"
                             (search "- const `limit`: `i32`" markdown))
       (doc-test-expect-true "exports are sorted alphabetically"
                             (< (search "`limit`" markdown)
                                (search "`point-total" markdown)
                                (search "`sum(" markdown))))))

(defun doc-test-reader-error ()
  (multiple-value-bind (markdown diagnostics)
      (drogen:doc-source-markdown (doc-test-reader-error-source) :file "broken.drg")
    (+ (doc-test-expect "a rejected unit produces no markdown" nil markdown)
       (doc-test-expect-true "a rejected unit returns reader diagnostics"
                             (not (null diagnostics))))))

(defun doc-test-deterministic ()
  (let ((first-run (drogen:doc-source-markdown (doc-test-source) :file "doc.drg"))
        (second-run (drogen:doc-source-markdown (doc-test-source) :file "doc.drg")))
    (doc-test-expect "two runs over the same source are byte identical"
                     first-run
                     second-run)))

;;; -------------------------------------------------------------------------------------
;;; The driver
;;; -------------------------------------------------------------------------------------

(defun doc-test-cli-generate ()
  (let ((path (doc-test-temp-path "generate" "drg"))
        (directory (doc-test-temp-directory "out")))
    (unwind-protect
         (progn
           (doc-test-write (doc-test-source) path)
           (multiple-value-bind (code out err)
               (doc-test-invoke (list "doc" (namestring path) "-o" (namestring directory)))
             (declare (ignore err))
             (let ((module-file (merge-pathnames "doc-demo.md" directory))
                   (index-file (merge-pathnames "index.md" directory)))
               (+ (doc-test-expect "doc exits 0 on a valid module" 0 code)
                  (doc-test-expect-true "doc writes the module file"
                                        (not (null (probe-file module-file))))
                  (doc-test-expect-true "doc writes the index file"
                                        (not (null (probe-file index-file))))
                  (doc-test-expect-true "doc reports the written files"
                                        (search "index.md" out))
                  (doc-test-expect-true "the index links the module file"
                                        (search "(doc-demo.md)"
                                                (uiop:read-file-string index-file)))))))
      (doc-test-delete-tree directory)
      (ignore-errors (delete-file path)))))

(defun doc-test-cli-usage ()
  (let ((path (doc-test-temp-path "usage" "drg"))
        (directory (doc-test-temp-directory "usage-out")))
    (unwind-protect
         (progn
           (doc-test-write (doc-test-source) path)
           (+ (multiple-value-bind (code out err)
                  (doc-test-invoke (list "doc" (namestring path)))
                (declare (ignore out err))
                (doc-test-expect "doc without -o exits 2" 2 code))
              (multiple-value-bind (code out err)
                  (doc-test-invoke (list "doc"))
                (declare (ignore out err))
                (doc-test-expect "doc without an input path exits 2" 2 code))
              (multiple-value-bind (code out err)
                  (doc-test-invoke (list "doc"
                                         (namestring (merge-pathnames
                                                      "drogen-doc-test-missing.drg"
                                                      (uiop:temporary-directory)))
                                         "-o" (namestring directory)))
                (declare (ignore out err))
                (doc-test-expect "doc of a missing path exits 2" 2 code))))
      (doc-test-delete-tree directory)
      (ignore-errors (delete-file path)))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-doc-tests ()
  (let ((*check-count* 0))
    (doc-test-valid-module)
    (doc-test-reader-error)
    (doc-test-deterministic)
    (doc-test-cli-generate)
    (doc-test-cli-usage)
    *check-count*))
