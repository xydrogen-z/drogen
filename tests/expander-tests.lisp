;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the deterministic hygienic macro expander (#24).
;;;
;;; Every check increments *check-count* on success and signals on failure, through the
;;; expect helpers of tests/reader-printer-tests.lisp, which loads earlier in the serial
;;; drogen/tests system.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun xp-source (form &rest more)
  "Join FORM and MORE into one module source text separated by newlines."
  (with-output-to-string (stream)
    (write-string form stream)
    (dolist (extra more)
      (write-char #\Newline stream)
      (write-string extra stream))))

(defun xp-trace-text (trace)
  "A stable textual image of an expansion trace, for determinism comparisons."
  (with-output-to-string (stream)
    (dolist (step trace)
      (format stream "step=~D macro=~A invocation=~D before=~A after=~A marks=~{~A~^,~}~%"
              (drogen:expansion-step-step-id step)
              (drogen:expansion-step-macro step)
              (drogen:expansion-step-invocation-id step)
              (drogen:expansion-step-before step)
              (drogen:expansion-step-after step)
              (drogen:expansion-step-marks-added step)))))

(defun xp-step-macros (trace)
  (mapcar #'drogen:expansion-step-macro trace))

;;; -------------------------------------------------------------------------------------
;;; Hygienic rename
;;; -------------------------------------------------------------------------------------

(defun xp-check-hygienic-let ()
  (let ((source (xp-source "(def-macro with-tmp (x) (let [(tmp 1i32)] (add tmp x)))"
                           "(with-tmp tmp)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (expect-equal "expander: hygienic let reports no diagnostics" 0 (length diags))
      (expect-equal "expander: def-macro is stripped from the output" 1 (length expanded))
      (expect-equal "expander: caller variable is not captured"
                    (format nil "(let [(tmp__m1 1i32)] (add tmp__m1 tmp))~%")
                    (drogen:print-program expanded))
      (expect-equal "expander: hygienic let records one step" 1 (length trace))
      (let ((step (first trace)))
        (expect-equal "expander: step id" 1 (drogen:expansion-step-step-id step))
        (expect-equal "expander: step macro" "with-tmp" (drogen:expansion-step-macro step))
        (expect-equal "expander: invocation id" 1 (drogen:expansion-step-invocation-id step))
        (expect-equal "expander: before text"
                      "(with-tmp tmp)"
                      (drogen:expansion-step-before step))
        (expect-equal "expander: after text"
                      "(let [(tmp__m1 1i32)] (add tmp__m1 tmp))"
                      (drogen:expansion-step-after step))
        (expect-equal "expander: marks added" '("m#1") (drogen:expansion-step-marks-added step))
        (expect-true "expander: step carries a source span"
                     (drogen::source-span-p (drogen:expansion-step-span step)))))))

;;; -------------------------------------------------------------------------------------
;;; Determinism and nesting
;;; -------------------------------------------------------------------------------------

(defun xp-check-determinism ()
  (let* ((source (xp-source "(def-macro wrap (x) (box x))"
                            "(def-macro twice (y) (wrap (wrap y)))"
                            "(twice 7i32)"))
         (first-run (multiple-value-list (drogen:expand-source source)))
         (second-run (multiple-value-list (drogen:expand-source source))))
    (expect-equal "expander: repeated expansion prints the same nodes"
                  (drogen:print-program (first first-run))
                  (drogen:print-program (first second-run)))
    (expect-equal "expander: repeated expansion produces the same trace"
                  (xp-trace-text (second first-run))
                  (xp-trace-text (second second-run)))
    (expect-equal "expander: repeated expansion produces the same diagnostics"
                  (length (third first-run))
                  (length (third second-run)))))

(defun xp-check-nested-expansion ()
  (let ((source (xp-source "(def-macro wrap (x) (box x))"
                           "(def-macro twice (y) (wrap (wrap y)))"
                           "(twice 7i32)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (expect-equal "expander: nested expansion reports no diagnostics" 0 (length diags))
      (expect-equal "expander: nested expansion output"
                    (format nil "(box (box 7i32))~%")
                    (drogen:print-program expanded))
      (expect-equal "expander: nested expansion step count" 3 (length trace))
      (expect-equal "expander: nested expansion step order"
                    '("twice" "wrap" "wrap")
                    (xp-step-macros trace))
      (expect-equal "expander: nested expansion step ids"
                    '(1 2 3)
                    (mapcar #'drogen:expansion-step-step-id trace))
      (expect-equal "expander: nested expansion invocation ids"
                    '(1 2 3)
                    (mapcar #'drogen:expansion-step-invocation-id trace))
      (expect-equal "expander: nested expansion marks"
                    '(("m#1") ("m#2") ("m#3"))
                    (mapcar #'drogen:expansion-step-marks-added trace)))))

;;; -------------------------------------------------------------------------------------
;;; Limits and failures
;;; -------------------------------------------------------------------------------------

(defun xp-check-depth-limit ()
  (let ((source (xp-source "(def-macro spin (x) (spin x))"
                           "(spin 1i32)")))
    (multiple-value-bind (expanded trace diags)
        (drogen:expand-source source :max-depth 4)
      (expect-true "expander: runaway macro reports DRG-E2002"
                   (has-code-p diags "DRG-E2002"))
      (expect-equal "expander: depth diagnostic stage"
                    "expander"
                    (drogen:diagnostic-stage (first diags)))
      (expect-equal "expander: depth diagnostic names the limit"
                    "max-depth"
                    (drogen:diagnostic-expected (first diags)))
      (expect-equal "expander: four steps are recorded before the depth limit"
                    4
                    (length trace))
      (expect-equal "expander: depth limit leaves the offending form"
                    (format nil "(spin 1i32)~%")
                    (drogen:print-program expanded)))))

(defun xp-check-step-limit ()
  (let ((source (xp-source "(def-macro spin (x) (spin x))"
                           "(spin 1i32)")))
    (multiple-value-bind (expanded trace diags)
        (drogen:expand-source source :max-depth 1000 :max-steps 3)
      (expect-true "expander: step limit reports DRG-E2002"
                   (has-code-p diags "DRG-E2002"))
      (expect-equal "expander: step diagnostic names the limit"
                    "max-steps"
                    (drogen:diagnostic-expected (first diags)))
      (expect-equal "expander: three steps are recorded before the step limit"
                    3
                    (length trace))
      (expect-equal "expander: step limit leaves the offending form"
                    (format nil "(spin 1i32)~%")
                    (drogen:print-program expanded)))))

(defun xp-check-unknown-macro ()
  (multiple-value-bind (expanded trace diags)
      (drogen:expand-source "(call-macro missing 1i32)")
    (expect-true "expander: unknown macro reports DRG-E2001"
                 (has-code-p diags "DRG-E2001"))
    (expect-equal "expander: unknown macro diagnostic stage"
                  "expander"
                  (drogen:diagnostic-stage (first diags)))
    (expect-equal "expander: unknown macro diagnostic found field"
                  "missing"
                  (drogen:diagnostic-found (first diags)))
    (expect-equal "expander: unknown macro records no step" 0 (length trace))
    (expect-equal "expander: unknown macro leaves the form in place"
                  (format nil "(call-macro missing 1i32)~%")
                  (drogen:print-program expanded))))

(defun xp-check-hygiene-violation ()
  (let ((source (xp-source "(def-macro bad (x) (unhygienic tmp))"
                           "(bad 1i32)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (declare (ignore expanded))
      (expect-true "expander: unhygienic marker reports DRG-E2003"
                   (has-code-p diags "DRG-E2003"))
      (expect-equal "expander: hygiene diagnostic stage"
                    "expander"
                    (drogen:diagnostic-stage (first diags)))
      (expect-equal "expander: hygiene diagnostic found field"
                    "tmp"
                    (drogen:diagnostic-found (first diags)))
      (expect-true "expander: hygiene diagnostic names the macro"
                   (not (null (search "bad" (drogen:diagnostic-message (first diags))))))
      (expect-equal "expander: hygiene violation still records its step"
                    1
                    (length trace))))
  (multiple-value-bind (expanded trace diags)
      (drogen:expand-source (xp-source "(def-macro one (x) x)" "(one)"))
    (declare (ignore expanded))
    (expect-true "expander: missing argument reports DRG-E2003"
                 (has-code-p diags "DRG-E2003"))
    (expect-equal "expander: missing argument found field"
                  "x"
                  (drogen:diagnostic-found (first diags)))
    (expect-equal "expander: missing argument still records its step"
                  1
                  (length trace))))

;;; -------------------------------------------------------------------------------------
;;; expand-module entry point
;;; -------------------------------------------------------------------------------------

(defun xp-check-expand-module ()
  (multiple-value-bind (nodes read-diags)
      (drogen:read-source (xp-source "(def-macro id (x) x)" "(id 5i32)"))
    (declare (ignore read-diags))
    (multiple-value-bind (expanded trace diags) (drogen:expand-module nodes)
      (expect-equal "expander: expand-module reports no diagnostics" 0 (length diags))
      (expect-equal "expander: expand-module output"
                    (format nil "5i32~%")
                    (drogen:print-program expanded))
      (expect-equal "expander: expand-module trace"
                    '("id")
                    (xp-step-macros trace)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-expander-tests ()
  "Run every expander check and return the number of checks that passed."
  (let ((*check-count* 0))
    (xp-check-hygienic-let)
    (xp-check-determinism)
    (xp-check-nested-expansion)
    (xp-check-depth-limit)
    (xp-check-step-limit)
    (xp-check-unknown-macro)
    (xp-check-hygiene-violation)
    (xp-check-expand-module)
    (when (zerop *check-count*)
      (error "expander checks produced no checks"))
    *check-count*))
