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
;;; Multi clause pattern matching (#71)
;;; -------------------------------------------------------------------------------------

(defun xp-check-rule-clauses ()
  (let ((source (xp-source
                 (xp-source "(def-macro shape (a)"
                            "  (rule"
                            "    ((shape (some a)) (box a))"
                            "    ((shape none) (zero))))")
                 "(shape (some 5i32))"
                 "(shape none)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (expect-equal "expander: rule clauses report no diagnostics" 0 (length diags))
      (expect-equal "expander: first matching rule wins and later rules apply otherwise"
                    (format nil "(box 5i32)~%(zero)~%")
                    (drogen:print-program expanded))
      (expect-equal "expander: one step per rule clause invocation"
                    2
                    (length trace))
      (expect-equal "expander: rule clause step ids"
                    '(1 2)
                    (mapcar #'drogen:expansion-step-step-id trace))
      (expect-equal "expander: rule clause trace macros"
                    '("shape" "shape")
                    (xp-step-macros trace))
      (expect-equal "expander: rule clause before text of the first step"
                    "(shape (some 5i32))"
                    (drogen:expansion-step-before (first trace)))
      (expect-equal "expander: rule clause after text of the first step"
                    "(box 5i32)"
                    (drogen:expansion-step-after (first trace))))))

(defun xp-check-rule-order-and-repetition ()
  (let ((source (xp-source
                 (xp-source "(def-macro pick (a)"
                            "  (rule"
                            "    ((pick a) (first a))"
                            "    ((pick a) (second a))))")
                 "(pick 1i32)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (declare (ignore trace))
      (expect-equal "expander: conflicting rules take the first one" 0 (length diags))
      (expect-equal "expander: first rule of two identical patterns wins"
                    (format nil "(first 1i32)~%")
                    (drogen:print-program expanded))))
  (let ((source (xp-source
                 (xp-source "(def-macro same (a b)"
                            "  (rule"
                            "    ((same a a) (equal a))"
                            "    ((same a b) (different a b))))")
                 "(same 1i32 1i32)"
                 "(same 1i32 2i32)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (declare (ignore trace))
      (expect-equal "expander: repeated pattern variable reports no diagnostics"
                    0
                    (length diags))
      (expect-equal "expander: repeated pattern variable requires structurally equal nodes"
                    (format nil "(equal 1i32)~%(different 1i32 2i32)~%")
                    (drogen:print-program expanded)))))

(defun xp-check-rule-hygiene ()
  (let ((source (xp-source
                 (xp-source "(def-macro hyg (a)"
                            "  (rule"
                            "    ((hyg a) (let [(tmp 1i32)] (add tmp a)))))")
                 "(hyg tmp)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (expect-equal "expander: rule template hygiene reports no diagnostics"
                    0
                    (length diags))
      (expect-equal "expander: rule template binding is renamed and the caller keeps its name"
                    (format nil "(let [(tmp__m1 1i32)] (add tmp__m1 tmp))~%")
                    (drogen:print-program expanded))
      (expect-equal "expander: rule template hygiene records one step" 1 (length trace))
      (expect-equal "expander: rule template marks"
                    '("m#1")
                    (drogen:expansion-step-marks-added (first trace))))))

(defun xp-check-rule-no-match ()
  (let ((source (xp-source
                 (xp-source "(def-macro shape (a)"
                            "  (rule ((shape (some a)) (box a))))")
                 "(shape none)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (expect-true "expander: unmatched invocation reports DRG-E2001"
                   (has-code-p diags "DRG-E2001"))
      (expect-equal "expander: unmatched invocation diagnostic stage"
                    "expander"
                    (drogen:diagnostic-stage (first diags)))
      (expect-equal "expander: unmatched invocation diagnostic found field"
                    "shape"
                    (drogen:diagnostic-found (first diags)))
      (expect-equal "expander: unmatched invocation records no step" 0 (length trace))
      (expect-equal "expander: unmatched invocation leaves the form in place"
                    (format nil "(shape none)~%")
                    (drogen:print-program expanded)))))

;;; -------------------------------------------------------------------------------------
;;; Trace records and serialization (#71)
;;; -------------------------------------------------------------------------------------

(defun xp-check-trace-depth ()
  (let ((source (xp-source "(def-macro wrap (x) (box x))"
                           "(def-macro twice (y) (wrap (wrap y)))"
                           "(twice 7i32)")))
    (multiple-value-bind (expanded trace diags) (drogen:expand-source source)
      (declare (ignore expanded diags))
      (expect-equal "expander: trace records the expansion depth of every step"
                    '(1 2 3)
                    (mapcar #'drogen:expansion-step-depth trace)))))

(defun xp-trace-document (source)
  "The (values module trace diagnostics) of SOURCE after one expansion pass."
  (multiple-value-bind (nodes read-diags) (drogen:read-source source)
    (declare (ignore read-diags))
    (multiple-value-bind (expanded trace diags) (drogen:expand-module nodes)
      (values (drogen:trace-module-name expanded) trace diags))))

(defun xp-check-trace-json ()
  (let ((source (xp-source "(def-macro wrap (x) (box x))"
                           "(module demo (version \"0.1\") (wrap 7i32))")))
    (multiple-value-bind (module trace diags) (xp-trace-document source)
      (let ((json (drogen:format-expansion-trace-json trace
                                                      :module module
                                                      :diagnostics diags))
            (again (drogen:format-expansion-trace-json trace
                                                       :module module
                                                       :diagnostics diags)))
        (expect-true "expander: json trace envelope schema version"
                     (search "\"schema_version\": \"0.1\"" json))
        (expect-true "expander: json trace envelope module name"
                     (search "\"module\": \"demo\"" json))
        (expect-true "expander: json trace envelope status ok"
                     (search "\"status\": \"ok\"" json))
        (expect-true "expander: json trace records the depth"
                     (search "\"depth\": 1" json))
        (expect-true "expander: json trace records the marks added"
                     (search "\"m#1\"" json))
        (expect-equal "expander: json trace is byte identical across runs" json again)
        (expect-equal "expander: json trace ends with one newline"
                      #\Newline
                      (char json (1- (length json))))))))

(defun xp-check-trace-status-error ()
  (multiple-value-bind (nodes read-diags) (drogen:read-source "(call-macro missing 1i32)")
    (declare (ignore read-diags))
    (multiple-value-bind (expanded trace diags) (drogen:expand-module nodes)
      (declare (ignore expanded))
      (let ((json (drogen:format-expansion-trace-json trace :module "demo" :diagnostics diags))
            (sexp (drogen:format-expansion-trace-sexp trace :module "demo" :diagnostics diags)))
        (expect-true "expander: json trace status is error when a diagnostic was emitted"
                     (search "\"status\": \"error\"" json))
        (expect-true "expander: sexp trace status is error when a diagnostic was emitted"
                     (search "(status error)" sexp))))))

(defun xp-check-trace-sexp ()
  (let ((source (xp-source "(def-macro wrap (x) (box x))"
                           "(module demo (version \"0.1\") (wrap 7i32))")))
    (multiple-value-bind (module trace diags) (xp-trace-document source)
      (let ((sexp (drogen:format-expansion-trace-sexp trace
                                                      :module module
                                                      :diagnostics diags)))
        (expect-true "expander: sexp trace head" (search "(macro-trace" sexp))
        (expect-true "expander: sexp trace schema version"
                     (search "(schema-version \"0.1\")" sexp))
        (expect-true "expander: sexp trace module"
                     (search "(module \"demo\")" sexp))
        (expect-true "expander: sexp trace status ok" (search "(status ok)" sexp))
        (expect-true "expander: sexp trace step id" (search "(step-id 1)" sexp))
        (expect-true "expander: sexp trace marks added"
                     (search "(marks-added (\"m#1\"))" sexp))
        (expect-equal "expander: sexp trace ends with one newline"
                      #\Newline
                      (char sexp (1- (length sexp))))))))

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
    (xp-check-rule-clauses)
    (xp-check-rule-order-and-repetition)
    (xp-check-rule-hygiene)
    (xp-check-rule-no-match)
    (xp-check-trace-depth)
    (xp-check-trace-json)
    (xp-check-trace-status-error)
    (xp-check-trace-sexp)
    (xp-check-expand-module)
    (when (zerop *check-count*)
      (error "expander checks produced no checks"))
    *check-count*))
