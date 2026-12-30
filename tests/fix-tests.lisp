;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the machine actionable repair edits and the fix engine (#79).
;;;
;;; The engine tests are pure: they drive fix-source and apply-text-edits on strings and
;;; on the conformance fixtures, so nothing on disk changes. The driver tests write one
;;; temporary source file, drive drogen:cli-run in process, and read the file back, so
;;; the single write of a --apply invocation is exercised without a subprocess. Every
;;; temporary file is removed again, whether the test passed or not.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun fix-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "fix test ~A failed: expected ~S but got ~S" label expected actual))
  (incf *check-count*)
  1)

(defun fix-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "fix test ~A failed: expected a true value" label))
  (incf *check-count*)
  1)

(defun fix-test-fixture-text (name)
  "The text of the conformance fixture NAME, resolved through ASDF."
  (uiop:read-file-string
   (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "fixtures")
                                   :name name
                                   :type "drg")
                    (asdf:system-source-directory "drogen/tests"))))

(defun fix-test-temp-file (label)
  "A fresh unique temporary file path for one fix test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-fix-test-~A-~D-~D.drg" label stamp attempt)
          for path = (merge-pathnames name root)
          unless (probe-file path)
            do (return path))))

(defun fix-test-write (text path)
  "Write TEXT to PATH as UTF-8 and return PATH."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun fix-test-read (path)
  "The UTF-8 text of PATH."
  (uiop:read-file-string path))

(defun fix-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun fix-test-has-code-p (diagnostics code)
  "True when DIAGNOSTICS holds a record whose code is CODE."
  (not (null (find code diagnostics
                   :key #'drogen:diagnostic-code :test #'string=))))

(defun fix-test-span (line col end-line end-col)
  "A span over the one based line and column range of the text under test.
   The edit engine resolves a span through its line and column coordinates, so the byte
   offsets of a hand built test span do not matter."
  (drogen::make-span "fix.drg" 0 0 line col end-line end-col))

(defun fix-test-edit (start-line start-col end-line end-col replacement)
  "A repair edit over the one based line and column range, with REPLACEMENT."
  (list :span (fix-test-span start-line start-col end-line end-col)
        :replacement replacement))

;;; -------------------------------------------------------------------------------------
;;; The edit engine
;;; -------------------------------------------------------------------------------------

(defun fix-test-apply-order ()
  "Non-overlapping edits apply cleanly in reverse offset order without shifting offsets."
  (let* ((text (concatenate 'string "aaa bbb ccc" (string #\Newline)
                            "(x y z)" (string #\Newline)))
         (first-edit (fix-test-edit 1 1 1 4 "XX"))
         (second-edit (fix-test-edit 1 9 1 12 "YYYYY"))
         (third-edit (fix-test-edit 2 2 2 3 "long-name")))
    (multiple-value-bind (fixed applied)
        (drogen:apply-text-edits text (list first-edit second-edit third-edit))
      (+ (fix-test-expect "three edits apply" 3 (length applied))
         (fix-test-expect "the last edit is applied first"
                          third-edit (first applied))
         (fix-test-expect "the first edit is applied last"
                          first-edit (third applied))
         (fix-test-expect "every offset stays exact"
                          (concatenate 'string "XX bbb YYYYY" (string #\Newline)
                                       "(long-name y z)" (string #\Newline))
                          fixed)
         (fix-test-expect "the same edits in another order agree"
                          fixed
                          (nth-value 0 (drogen:apply-text-edits
                                        text (list third-edit first-edit second-edit))))))
    (multiple-value-bind (fixed applied)
        (drogen:apply-text-edits text '())
      (+ (fix-test-expect "an empty edit list changes nothing" text fixed)
         (fix-test-expect "an empty edit list applies nothing" '() applied)))))

(defun fix-test-apply-conflicts ()
  "Overlapping edits are rejected deterministically and never corrupt the input."
  (let* ((text "(a b c)")
         (outer (fix-test-edit 1 1 1 5 "OUTER"))
         (inner (fix-test-edit 1 3 1 6 "INNER"))
         (head (fix-test-edit 1 1 1 1 "HEAD"))
         (head-again (fix-test-edit 1 1 1 1 "TAIL"))
         (touching (fix-test-edit 1 5 1 6 "!")))
    (+ (fix-test-expect "two overlapping edits are rejected"
                        (list nil nil)
                        (multiple-value-list
                         (drogen:apply-text-edits text (list outer inner))))
       (fix-test-expect "the rejection is order independent"
                        (list nil nil)
                        (multiple-value-list
                         (drogen:apply-text-edits text (list inner outer))))
       (fix-test-expect "two insertions at one point are rejected"
                        (list nil nil)
                        (multiple-value-list
                         (drogen:apply-text-edits text (list head head-again))))
       (fix-test-expect "edits that only touch do not conflict"
                        2
                        (length (nth-value 1 (drogen:apply-text-edits
                                              text (list outer touching)))))
       (fix-test-expect "a touching pair keeps every character"
                        "OUTER!c)"
                        (nth-value 0 (drogen:apply-text-edits
                                      text (list outer touching)))))))

;;; -------------------------------------------------------------------------------------
;;; DRG-E1005: the bare numeric literal of the conformance fixture
;;; -------------------------------------------------------------------------------------

(defun fix-test-bare-literal ()
  (let* ((source (fix-test-fixture-text "neg-bare-int"))
         (before (drogen:fix-diagnostics source :file "bare.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source source :file "bare.drg")
      (+ (fix-test-expect-true "the fixture is rejected by the reader"
                               (fix-test-has-code-p before "DRG-E1005"))
         (fix-test-expect-true "the bare literal is repaired" changed-p)
         (fix-test-expect "one edit is applied" 1 (length applied))
         (fix-test-expect "the edit appends the i32 suffix" "i32"
                          (getf (first applied) :replacement))
         (fix-test-expect-true "the repaired text carries the suffix"
                               (search "(return 1i32)" fixed))
         (fix-test-expect-true "the comments of the fixture survive"
                               (search ";; Negative conformance fixture" fixed))
         (fix-test-expect "no diagnostic remains" '() remaining)
         (fix-test-expect-true "the repaired text is accepted"
                               (null (drogen:fix-diagnostics fixed :file "bare.drg")))))
    (let* ((fixed (drogen:fix-source source :file "bare.drg"))
           (path (fix-test-temp-file "bare")))
      (unwind-protect
           (progn
             (fix-test-write fixed path)
             (+ (fix-test-expect "the repaired fixture passes drogen check"
                                 0
                                 (nth-value 0 (fix-test-invoke
                                               (list "check" (namestring path)))))))
        (ignore-errors (delete-file path))))))

;;; -------------------------------------------------------------------------------------
;;; DRG-E3004: the missing effect of a pure function
;;; -------------------------------------------------------------------------------------

(defparameter *fix-test-effect-surface*
  (concatenate 'string
               "(module fix-effect-demo" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports) (imports)" (string #\Newline)
               "  (def-fn load ((a i32)) -> i32 ! (pure)" (string #\Newline)
               "    (mem-load-i32 a)))" (string #\Newline))
  "A surface module whose pure function reads linear memory, so it is DRG-E3004.")

(defparameter *fix-test-effect-both*
  (concatenate 'string
               "(module fix-effect-both" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports) (imports)" (string #\Newline)
               "  (def-fn both ((a i32) (b i32)) -> i32 ! (pure)" (string #\Newline)
               "    (i32.add (i32.div-s a b) (mem-load-i32 a))))" (string #\Newline))
  "A surface module whose pure function needs two effects, alloc and panic.")

(defun fix-test-missing-surface-effect ()
  (let ((before (drogen:fix-diagnostics *fix-test-effect-surface* :file "eff.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source *fix-test-effect-surface* :file "eff.drg")
      (+ (fix-test-expect-true "the surface unit is DRG-E3004"
                               (fix-test-has-code-p before "DRG-E3004"))
         (fix-test-expect-true "the effect clause is repaired" changed-p)
         (fix-test-expect "one edit is applied" 1 (length applied))
         (fix-test-expect "the edit replaces the pure tag" "alloc"
                          (getf (first applied) :replacement))
         (fix-test-expect-true "the declaration now carries alloc"
                               (search "! (alloc)" fixed))
         (fix-test-expect-true "the repaired unit keeps its body"
                               (search "(mem-load-i32 a)" fixed))
         (fix-test-expect "no diagnostic remains" '() remaining)
         (fix-test-expect-true "the repaired unit reads and checks clean"
                               (null (drogen:fix-diagnostics fixed :file "eff.drg")))))))

(defun fix-test-missing-core-effect ()
  (let* ((source (fix-test-fixture-text "neg-pure-io"))
         (before (drogen:fix-diagnostics source :file "pure.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source source :file "pure.drg")
      (+ (fix-test-expect-true "the Core IR unit is DRG-E3004"
                               (fix-test-has-code-p before "DRG-E3004"))
         (fix-test-expect-true "the Core IR effect clause is repaired" changed-p)
         (fix-test-expect "one edit is applied" 1 (length applied))
         (fix-test-expect "the edit inserts the missing io tag" "io"
                          (getf (first applied) :replacement))
         (fix-test-expect-true "the Core IR clause now declares io"
                               (search "(effects io)" fixed))
         (fix-test-expect "no diagnostic remains" '() remaining)
         (fix-test-expect-true "the repaired Core IR unit checks clean"
                               (null (drogen:fix-diagnostics fixed :file "pure.drg")))))))

(defparameter *fix-test-effect-fs-env*
  (concatenate 'string
               "(module fix-effect-cap" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports) (imports)" (string #\Newline)
               "  (def-fn rd ((p i32) (out i32)) -> i32 ! (alloc)" (string #\Newline)
               "    (fs-read-file p 4i32 out 16i32)))" (string #\Newline))
  "A surface module whose alloc function calls an fs shim, so it is DRG-E3004.")

(defun fix-test-missing-fs-env-effects ()
  ;; The fs and env tags of docs/CAPABILITIES.md are repairable like alloc, and a repair
  ;; never drops the tags a declaration already carried.
  (let ((before (drogen:fix-diagnostics *fix-test-effect-fs-env* :file "cap.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source *fix-test-effect-fs-env* :file "cap.drg")
      (+ (fix-test-expect-true "the fs caller is DRG-E3004"
                               (fix-test-has-code-p before "DRG-E3004"))
         (fix-test-expect-true "the fs effect clause is repaired" changed-p)
         (fix-test-expect "one edit is applied" 1 (length applied))
         (fix-test-expect "the edit appends the missing fs tag"
                          " fs"
                          (getf (first applied) :replacement))
         (fix-test-expect-true "the declaration now carries the fs tag"
                               (search "! (alloc fs)" fixed))
         (fix-test-expect "no diagnostic remains" '() remaining)))))

(defun fix-test-missing-two-effects ()
  (let ((before (drogen:fix-diagnostics *fix-test-effect-both* :file "both.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source *fix-test-effect-both* :file "both.drg")
      (+ (fix-test-expect-true "both missing effects are reported"
                               (>= (length before) 2))
         (fix-test-expect-true "the two effects are repaired" changed-p)
         (fix-test-expect "one merged edit is applied" 1 (length applied))
         (fix-test-expect "the merged edit adds both tags in canonical order"
                          "alloc panic"
                          (getf (first applied) :replacement))
         (fix-test-expect-true "the declaration carries both tags"
                               (search "! (alloc panic)" fixed))
         (fix-test-expect "no diagnostic remains" '() remaining)))))

(defparameter *fix-test-unfixable*
  (concatenate 'string
               "(ir-module example/bad-effect" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (fns" (string #\Newline)
               "    (ir-fn main" (string #\Newline)
               "      (params)" (string #\Newline)
               "      (ret i32)" (string #\Newline)
               "      (effects nope)" (string #\Newline)
               "      (locals)" (string #\Newline)
               "      (body" (string #\Newline)
               "        (return 1i32))))" (string #\Newline)
               "  (exports))" (string #\Newline))
  "A Core IR unit with an unknown effect tag, which no repair can cover.")

(defun fix-test-unknown-effect-is-left-alone ()
  "A DRG-E3004 record that names no missing effect tag proposes no edit."
  (let* ((source *fix-test-unfixable*)
         (before (drogen:fix-diagnostics source :file "bad.drg")))
    (multiple-value-bind (fixed applied remaining changed-p)
        (drogen:fix-source source :file "bad.drg")
      (+ (fix-test-expect-true "an unknown effect tag is reported"
                               (fix-test-has-code-p before "DRG-E3004"))
         (fix-test-expect "no edit is proposed" '() applied)
         (fix-test-expect "the source is returned unchanged" source fixed)
         (fix-test-expect-true "the text did not change" (not changed-p))
         (fix-test-expect-true "the diagnostic remains"
                               (fix-test-has-code-p remaining "DRG-E3004"))))))

;;; -------------------------------------------------------------------------------------
;;; Canonical formatting drift
;;; -------------------------------------------------------------------------------------

(defparameter *fix-test-drift*
  (concatenate 'string
               "(module   fix-drift" (string #\Newline)
               "    (version \"0.1\")" (string #\Newline)
               "  (exports add)   (imports)" (string #\Newline)
               "  (def-fn add ((a i32) (b i32))   ->   i32   !   (pure)" (string #\Newline)
               "        (i32.add   a   b)))" (string #\Newline))
  "A clean surface module whose whitespace is not the canonical printing.")

(defun fix-test-formatting-drift ()
  (multiple-value-bind (fixed applied remaining changed-p)
      (drogen:fix-source *fix-test-drift* :file "drift.drg")
    (let ((canonical (drogen:print-program
                      (nth-value 0 (drogen:read-source *fix-test-drift*
                                                       :file "drift.drg")))))
      (+ (fix-test-expect-true "the drift is repaired" changed-p)
         (fix-test-expect "one formatting edit is applied" 1 (length applied))
         (fix-test-expect "the whole unit is replaced by its canonical form"
                          canonical fixed)
         (fix-test-expect "the result is clean" '() remaining)
         (fix-test-expect-true "the canonical form holds one line per form"
                               (search "(def-fn add ((a i32) (b i32)) -> i32 ! (pure) (i32.add a b))"
                                       fixed))
         (multiple-value-bind (again applied-again remaining-again changed-again)
             (drogen:fix-source fixed :file "drift.drg")
           (+ (fix-test-expect "a canonical unit is left unchanged" fixed again)
              (fix-test-expect "no edit is proposed twice" '() applied-again)
              (fix-test-expect "no diagnostic appears" '() remaining-again)
              (fix-test-expect-true "the second pass is a no-op" (not changed-again))
              (fix-test-expect "the repair is deterministic"
                               fixed
                               (nth-value 0 (drogen:fix-source *fix-test-drift*
                                                               :file "drift.drg")))))))))

;;; -------------------------------------------------------------------------------------
;;; Driver
;;; -------------------------------------------------------------------------------------

(defun fix-test-cli-dry-run-and-apply ()
  (let ((path (fix-test-temp-file "dry"))
        (source *fix-test-effect-surface*))
    (unwind-protect
         (progn
           (fix-test-write source path)
           (let ((name (namestring path)))
             (multiple-value-bind (code out err)
                 (fix-test-invoke (list "fix" name))
               (declare (ignore err))
               (let ((after (fix-test-read path)))
                 (+ (fix-test-expect "dry run exits 0 when a repair is proposed" 0 code)
                    (fix-test-expect-true "the dry run names the edit"
                                          (search "replace 4:36" out))
                    (fix-test-expect-true "the dry run reports a proposal"
                                          (search "1 edit proposed" out))
                    (fix-test-expect "the dry run leaves the file untouched"
                                     source after)))))
           (let ((name (namestring path)))
             (multiple-value-bind (code out err)
                 (fix-test-invoke (list "fix" name "--apply"))
               (declare (ignore err))
               (let ((after (fix-test-read path)))
                 (+ (fix-test-expect "apply exits 0" 0 code)
                    (fix-test-expect-true "apply reports the applied edit"
                                          (search "1 edit applied" out))
                    (fix-test-expect-true "the file carries the repaired effect"
                                          (search "! (alloc)" after))
                    (fix-test-expect "the file ends with one LF"
                                     10
                                     (char-code (char after (1- (length after)))))
                    (fix-test-expect-true "no carriage return is written"
                                          (null (position (code-char 13) after)))
                    (fix-test-expect "the repaired file passes drogen check"
                                     0
                                     (nth-value 0 (fix-test-invoke (list "check" name)))))))))
      (ignore-errors (delete-file path)))))

(defun fix-test-cli-json-and-usage ()
  (let ((path (fix-test-temp-file "json"))
        (source *fix-test-effect-surface*))
    (unwind-protect
         (progn
           (fix-test-write source path)
           (let ((name (namestring path)))
             (+ (multiple-value-bind (code out err)
                    (fix-test-invoke (list "fix" name "--format" "json"))
                  (declare (ignore err))
                  (+ (fix-test-expect "the json dry run exits 0" 0 code)
                     (fix-test-expect-true "the json dry run carries the code"
                                           (search "DRG-E3004" out))
                     (fix-test-expect-true "the json dry run carries the concrete edit"
                                           (search "\"replacement\": \"alloc\"" out))))
                (multiple-value-bind (code out err)
                    (fix-test-invoke (list "fix" name "--format" "sexp"))
                  (declare (ignore out))
                  (declare (ignore err))
                  (fix-test-expect "the sexp dry run exits 0" 0 code))
                (fix-test-expect "an unknown format is a usage error"
                                 2
                                 (nth-value 0 (fix-test-invoke
                                               (list "fix" name "--format" "yaml"))))
                (fix-test-expect "a missing file is a usage error"
                                 2
                                 (nth-value 0 (fix-test-invoke (list "fix"))))
                (fix-test-expect "an unreadable file is a usage error"
                                 2
                                 (nth-value 0 (fix-test-invoke
                                               (list "fix" (namestring (merge-pathnames "drogen-fix-test-absent.drg"
                                                                                        (uiop:temporary-directory))))))))))
      (ignore-errors (delete-file path)))))

(defun fix-test-cli-unfixable ()
  (let ((path (fix-test-temp-file "bad"))
        (source *fix-test-unfixable*))
    (unwind-protect
         (progn
           (fix-test-write source path)
           (let ((name (namestring path)))
             (multiple-value-bind (code out err)
                 (fix-test-invoke (list "fix" name))
               (declare (ignore err))
               (+ (fix-test-expect "an unfixable unit exits 1 on a dry run" 1 code)
                  (fix-test-expect-true "the dry run reports no proposal"
                                        (search "no repair proposed" out))
                  (multiple-value-bind (apply-code out-apply err-apply)
                      (fix-test-invoke (list "fix" name "--apply"))
                    (declare (ignore out-apply err-apply))
                    (+ (fix-test-expect "an unfixable unit exits 1 on apply"
                                        1 apply-code)
                       (fix-test-expect "the unfixable file is untouched"
                                        source (fix-test-read path))))))))
      (ignore-errors (delete-file path)))))

(defun fix-test-cli-clean-unit ()
  (let ((path (fix-test-temp-file "clean"))
        (source (concatenate 'string
                             "(module fix-clean (version \"0.1\") (exports) (imports)"
                             " (def-fn main ((a i32)) -> i32 ! (pure) a))"
                             (string #\Newline))))
    (unwind-protect
         (progn
           (fix-test-write source path)
           (multiple-value-bind (code out err)
               (fix-test-invoke (list "fix" (namestring path)))
             (declare (ignore err))
             (+ (fix-test-expect "a clean canonical unit exits 0" 0 code)
                (fix-test-expect-true "a clean canonical unit proposes nothing"
                                      (search "no repair proposed" out)))))
      (ignore-errors (delete-file path)))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-fix-tests ()
  (let ((*check-count* 0))
    (fix-test-apply-order)
    (fix-test-apply-conflicts)
    (fix-test-bare-literal)
    (fix-test-missing-surface-effect)
    (fix-test-missing-core-effect)
    (fix-test-missing-two-effects)
    (fix-test-missing-fs-env-effects)
    (fix-test-unknown-effect-is-left-alone)
    (fix-test-formatting-drift)
    (fix-test-cli-dry-run-and-apply)
    (fix-test-cli-json-and-usage)
    (fix-test-cli-unfixable)
    (fix-test-cli-clean-unit)
    *check-count*))
