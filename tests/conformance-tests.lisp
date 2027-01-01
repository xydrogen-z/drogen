;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; End-to-end conformance harness (#11).
;;;
;;; Every fixture under tests/conformance/fixtures is read from its .drg source text and
;;; pushed through the public pipeline, which is read-source, check-ir-module, and
;;; emit-wasm-module reached through emit-wasm-source.
;;;
;;; Positive fixtures, named pos-*.drg, must validate cleanly and emit a well framed
;;; WebAssembly MVP module whose bytes are identical across two runs, and the same source
;;; must also emit a C99 translation unit through emit-c99-source that is identical across
;;; two runs. The two halves are what the parity obligation of docs/POINTER_ARITH.md
;;; section 7.4 asks of every conformance fixture: no backend may refuse a program the
;;; other one accepts.
;;;
;;; Negative fixtures, named neg-*.drg, must be rejected with the exact diagnostic code
;;; stored in the matching neg-*.expected file.
;;;
;;; The harness reuses the wasm magic and section walkers of tests/wasm-backend-tests.lisp
;;; and the expect helpers of tests/reader-printer-tests.lisp. Both files load earlier in
;;; the serial drogen/tests system.

;;; -------------------------------------------------------------------------------------
;;; Fixture discovery
;;; -------------------------------------------------------------------------------------

(defun conformance-fixture-directory ()
  "The conformance fixture directory, resolved through ASDF so it is cwd independent."
  (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "fixtures"))
                   (asdf:system-source-directory "drogen/tests")))

(defun conformance-fixture-files (prefix)
  "Every .drg fixture whose file name starts with prefix, sorted by file name."
  (let ((matches '()))
    (dolist (path (uiop:directory-files (conformance-fixture-directory) "*.drg"))
      (let ((name (file-namestring path)))
        (when (and (>= (length name) (length prefix))
                   (string= prefix (subseq name 0 (length prefix))))
          (push path matches))))
    (sort (nreverse matches)
          #'string<
          :key #'file-namestring)))

(defun conformance-read-file (path)
  "The UTF-8 text of one fixture file."
  (uiop:read-file-string path :external-format :utf-8))

(defun conformance-trim (text)
  "Text without surrounding whitespace, used for the .expected snapshot value."
  (string-trim '(#\Space #\Tab #\Newline #\Return #\Page) text))

;;; -------------------------------------------------------------------------------------
;;; Positive fixtures
;;; -------------------------------------------------------------------------------------

(defun conformance-check-positive (path)
  "Run one positive fixture through the whole pipeline and verify determinism."
  (let* ((name (file-namestring path))
         (source (conformance-read-file path))
         (label (format nil "conformance ~A" name)))
    (multiple-value-bind (bytes diagnostics)
        (drogen:emit-wasm-source source :file name)
      (expect-equal (format nil "~A: no diagnostics" label) 0 (length diagnostics))
      (expect-true (format nil "~A: emits a simple byte vector" label)
                   (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
                        (> (length bytes) 8)))
      (expect-true (format nil "~A: starts with the wasm magic and version 1" label)
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true (format nil "~A: section lengths sum to the module length" label) ok)
        (expect-true (format nil "~A: carries at least one section" label)
                     (> (length sections) 0))
        (expect-true (format nil "~A: every section id is a known MVP section" label)
                     (every (lambda (id) (member id '(1 2 3 4 5 6 7 8 9 10 11 12)))
                            (wasm-section-ids sections))))
      (multiple-value-bind (again again-diagnostics)
          (drogen:emit-wasm-source source :file name)
        (expect-equal (format nil "~A: second run diagnostics" label) 0
                      (length again-diagnostics))
        (expect-true (format nil "~A: byte identical across two runs" label)
                     (equalp bytes again))))
    ;; The strict C99 build of the same fixture must accept it as well, so a primitive
    ;; that only one backend can lower is a conformance failure.
    (multiple-value-bind (text c99-diagnostics)
        (drogen:emit-c99-source source :file name)
      (expect-equal (format nil "~A: no C99 diagnostics~@[ (~{~A~^, ~})~]" label
                            (mapcar #'drogen:diagnostic-code c99-diagnostics))
                    0 (length c99-diagnostics))
      (expect-true (format nil "~A: emits a C99 translation unit" label)
                   (and (stringp text) (> (length text) 0)))
      (multiple-value-bind (again again-diagnostics)
          (drogen:emit-c99-source source :file name)
        (expect-equal (format nil "~A: second C99 run diagnostics" label) 0
                      (length again-diagnostics))
        (expect-true (format nil "~A: the C99 unit is identical across two runs" label)
                     (and (stringp again) (string= text again))))))
  t)

;;; -------------------------------------------------------------------------------------
;;; Negative fixtures
;;; -------------------------------------------------------------------------------------

(defun conformance-check-negative (path)
  "Run one negative fixture and compare the first diagnostic code to its snapshot."
  (let* ((name (file-namestring path))
         (expected-path (make-pathname :defaults path :type "expected"))
         (source (conformance-read-file path))
         (expected (conformance-trim (conformance-read-file expected-path)))
         (label (format nil "conformance ~A" name)))
    (expect-true (format nil "~A: the expected snapshot is not empty" label)
                 (> (length expected) 0))
    (multiple-value-bind (bytes diagnostics)
        (drogen:emit-wasm-source source :file name)
      (expect-true (format nil "~A: no bytes emitted" label) (null bytes))
      (expect-true (format nil "~A: diagnostics reported" label) (> (length diagnostics) 0))
      (expect-equal (format nil "~A: diagnostic code matches the snapshot" label)
                    expected
                    (drogen:diagnostic-code (first diagnostics)))
      (expect-true (format nil "~A: the diagnostic carries a source span" label)
                   (not (null (drogen:diagnostic-span (first diagnostics)))))))
  t)

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-conformance-tests ()
  "Run every conformance fixture, print the fixture count summary, and return true."
  (let ((*check-count* 0)
        (positives (conformance-fixture-files "pos-"))
        (negatives (conformance-fixture-files "neg-")))
    (when (and (null positives) (null negatives))
      (error "conformance fixtures not found in ~A" (conformance-fixture-directory)))
    (dolist (path positives)
      (conformance-check-positive path))
    (dolist (path negatives)
      (conformance-check-negative path))
    (format t "conformance tests passed: ~D positive, ~D negative~%"
            (length positives) (length negatives))
    (when (zerop *check-count*)
      (error "conformance fixtures produced no checks"))
    t))
