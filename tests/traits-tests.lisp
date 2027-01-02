;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for Stage-1 explicit traits (issue #173, docs/TRAITS.md).
;;;
;;; Verifies:
;;;   - def-trait and def-impl elaborate into mangled top-level def-fn records named
;;;     <trait>__<type>__<method>, lowering cleanly through both backends;
;;;   - qualified calls (trait/method type ...) rewrite to trait__type__method;
;;;   - emission order is lexicographic and invariant under source reordering;
;;;   - modules with no def-trait and no def-impl come back node for node;
;;;   - diagnostics DRG-E3003 and DRG-E3004 fire at stage traits for invalid inputs.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun tr-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun tr-elaborate (source)
  "Elaborate SOURCE and return (values program-text diagnostics)."
  (multiple-value-bind (nodes diagnostics)
      (drogen:traits-fn-elaborate-source source :file "traits-test.drg")
    (values (and nodes (drogen:print-program nodes)) diagnostics)))

(defun tr-lower (source)
  "Lower SOURCE and return (values ir diagnostics)."
  (drogen:lower-source source :file "traits-test.drg"))

(defun tr-fn-names (ir)
  "The top-level ir-fn names of Core IR module IR, in emission order."
  (let ((fns (find-if (lambda (child)
                        (equal "fns" (drogen::ir-head child)))
                      (drogen::ir-children ir))))
    (mapcar (lambda (child)
              (drogen::ir-symbol-name (second (drogen::ir-children child))))
            (drogen::ir-children fns))))

(defun tr-diag-with-code (diagnostics code)
  "The first diagnostic in DIAGNOSTICS whose code equals CODE, or nil."
  (find-if (lambda (diag) (equal code (drogen:diagnostic-code diag))) diagnostics))

(defun tr-code-list (diagnostics)
  "Sorted unique diagnostic codes in DIAGNOSTICS."
  (sort (remove-duplicates (mapcar #'drogen:diagnostic-code diagnostics) :test #'string=)
        #'string<))

;;; -------------------------------------------------------------------------------------
;;; Positive cases
;;; -------------------------------------------------------------------------------------

(defun tr-check-basic-trait-impl ()
  ;; A trait with two methods and a single impl for i64 lowers cleanly on both backends.
  (let ((source
          (tr-source
           "(module tr-basic"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure))"
           "    (is-neq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure)"
           "      (i64.eq self that))"
           "  (def-fn is-neq ((self i64) (that i64)) -> bool ! (pure)"
           "      (i64.ne self that)))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (eq/is-eq i64 42i64 42i64) 1i32 0i32)))")))
    (multiple-value-bind (ir diagnostics) (tr-lower source)
      (expect-equal "tr-basic: lowers with no diagnostic" 0 (length diagnostics))
      (expect-true "tr-basic: produces Core IR" (not (null ir)))
      (when ir
        (let ((names (tr-fn-names ir)))
          (expect-true "tr-basic: eq__i64__is-eq is emitted"
                       (member "eq__i64__is-eq" names :test #'string=))
          (expect-true "tr-basic: eq__i64__is-neq is emitted"
                       (member "eq__i64__is-neq" names :test #'string=))
          (expect-equal "tr-basic: no ir-fn keeps an unmangled method name"
                        0 (length (remove-if-not (lambda (name)
                                                   (member name '("is-eq" "is-neq")
                                                           :test #'string=))
                                                 names))))
        (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
          (expect-equal "tr-basic: wasm backend succeeds" 0 (length wasm-diags))
          (expect-true "tr-basic: wasm output is non-empty" (plusp (length wasm))))
        (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
          (expect-equal "tr-basic: c99 backend succeeds" 0 (length c99-diags))
          (expect-true "tr-basic: c99 output contains escaped eq__i64__is-eq"
                       (and (search "drg_fn_eq_x005f_x005fi64_x005f_x005fis_x002deq" c99) t)))))))

(defun tr-check-flat-param-syntax ()
  ;; docs/TRAITS.md section 2.1 flat parameter list (self t that t) is accepted.
  (let ((source
          (tr-source
           "(module tr-flat"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq (self t that t) -> bool ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure)"
           "      (i32.eq self that)))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (eq/is-eq i32 7i32 7i32) 1i32 0i32)))")))
    (multiple-value-bind (ir diagnostics) (tr-lower source)
      (expect-equal "tr-flat: lowers with no diagnostic" 0 (length diagnostics))
      (expect-true "tr-flat: produces Core IR" (not (null ir)))
      (when ir
        (expect-true "tr-flat: eq__i32__is-eq is emitted"
                     (member "eq__i32__is-eq" (tr-fn-names ir) :test #'string=))))))

(defun tr-check-determinism ()
  ;; Reordering def-impl declarations and methods inside them yields byte-identical IR.
  (let ((source-a
          (tr-source
           "(module tr-det"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait metric [t]"
           "    (alpha ((self t)) -> i32 ! (pure))"
           "    (beta ((self t)) -> i32 ! (pure)))"
           "  (def-impl metric i32"
           "    (def-fn alpha ((self i32)) -> i32 ! (pure) self)"
           "    (def-fn beta ((self i32)) -> i32 ! (pure) (i32.add self 1i32)))"
           "  (def-impl metric i64"
           "    (def-fn alpha ((self i64)) -> i32 ! (pure) (i64.to-i32-wrap self))"
           "    (def-fn beta ((self i64)) -> i32 ! (pure) 2i32))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (i32.add (metric/alpha i32 10i32) (metric/beta i64 0i64))))"))
        (source-b
          (tr-source
           "(module tr-det"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait metric [t]"
           "    (alpha ((self t)) -> i32 ! (pure))"
           "    (beta ((self t)) -> i32 ! (pure)))"
           "  (def-impl metric i64"
           "    (def-fn beta ((self i64)) -> i32 ! (pure) 2i32)"
           "    (def-fn alpha ((self i64)) -> i32 ! (pure) (i64.to-i32-wrap self)))"
           "  (def-impl metric i32"
           "    (def-fn beta ((self i32)) -> i32 ! (pure) (i32.add self 1i32))"
           "    (def-fn alpha ((self i32)) -> i32 ! (pure) self))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (i32.add (metric/alpha i32 10i32) (metric/beta i64 0i64))))")))
    (multiple-value-bind (ir-a diags-a) (tr-lower source-a)
      (multiple-value-bind (ir-b diags-b) (tr-lower source-b)
        (expect-equal "tr-det: source-a lowers with no diagnostic" 0 (length diags-a))
        (expect-equal "tr-det: source-b lowers with no diagnostic" 0 (length diags-b))
        (expect-equal "tr-det: reordered IR matches byte for byte"
                      (and ir-a (drogen:print-node ir-a))
                      (and ir-b (drogen:print-node ir-b)))
        (when ir-a
          (let ((trait-fns (remove-if-not (lambda (n) (search "__" n)) (tr-fn-names ir-a))))
            (expect-equal "tr-det: trait methods emitted in lexicographic order"
                          '("metric__i32__alpha"
                            "metric__i32__beta"
                            "metric__i64__alpha"
                            "metric__i64__beta")
                          trait-fns)))))))

(defun tr-check-untouched ()
  ;; A module with no def-trait and no def-impl returns the exact same list object.
  (let ((source
          (tr-source
           "(module tr-plain"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-fn main ((x i32)) -> i32 ! (pure) (i32.add x 1i32)))")))
    (multiple-value-bind (nodes read-diags) (drogen:read-source source :file "tr-plain.drg")
      (expect-equal "tr-untouched: reads cleanly" 0 (length read-diags))
      (multiple-value-bind (same diags) (drogen:traits-fn-elaborate-module nodes)
        (expect-equal "tr-untouched: no diagnostics" 0 (length diags))
        (expect-true "tr-untouched: exact eq list returned" (eq same nodes))))))

;;; -------------------------------------------------------------------------------------
;;; Negative cases (diagnostics)
;;; -------------------------------------------------------------------------------------

(defun tr-check-missing-method ()
  (let ((source
          (tr-source
           "(module tr-missing"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure))"
           "    (is-neq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-missing: produces no elaborated output" (null text))
      (expect-equal "tr-missing: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (let ((diag (tr-diag-with-code diags "DRG-E3003")))
        (expect-equal "tr-missing: stage is traits" "traits" (drogen:diagnostic-stage diag))
        (expect-true "tr-missing: mentions trait name" (and (search "eq" (drogen:diagnostic-message diag)) t))
        (expect-true "tr-missing: mentions type name" (and (search "i64" (drogen:diagnostic-message diag)) t))))))

(defun tr-check-duplicate-method ()
  (let ((source
          (tr-source
           "(module tr-dup"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that))"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-dup: produces no elaborated output" (null text))
      (expect-equal "tr-dup: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (expect-equal "tr-dup: stage is traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3003"))))))

(defun tr-check-duplicate-trait-method ()
  (let ((source
          (tr-source
           "(module tr-dup-sig"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure))"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-dup-sig: produces no elaborated output" (null text))
      (expect-equal "tr-dup-sig: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

(defun tr-check-missing-effect-in-trait ()
  (let ((source
          (tr-source
           "(module tr-no-eff"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-no-eff: produces no elaborated output" (null text))
      (expect-equal "tr-no-eff: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

(defun tr-check-orphan-impl ()
  (let ((source
          (tr-source
           "(module tr-orphan"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq nowhere"
           "    (def-fn is-eq ((self nowhere) (that nowhere)) -> bool ! (pure) #t))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-orphan: produces no elaborated output" (null text))
      (expect-equal "tr-orphan: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (expect-equal "tr-orphan: stage is traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3003"))))))

(defun tr-check-mismatched-sig ()
  (let ((source
          (tr-source
           "(module tr-mismatch"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i32)) -> bool ! (pure) #t))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-mismatch: produces no elaborated output" (null text))
      (expect-equal "tr-mismatch: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (expect-equal "tr-mismatch: stage is traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3003"))))))

(defun tr-check-mismatched-effects ()
  ;; Per docs/TRAITS.md section 3.2, an impl exceeding the trait's effect set is DRG-E3004.
  (let ((source
          (tr-source
           "(module tr-eff-mismatch"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (alloc) (i64.eq self that)))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-eff-mismatch: produces no elaborated output" (null text))
      (expect-equal "tr-eff-mismatch: reports DRG-E3004" '("DRG-E3004") (tr-code-list diags))
      (expect-equal "tr-eff-mismatch: stage is traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3004"))))))

(defun tr-check-missing-impl-call ()
  (let ((source
          (tr-source
           "(module tr-no-impl"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (eq/is-eq i32 1i32 2i32) 1i32 0i32)))")))
    (multiple-value-bind (text diags) (tr-elaborate source)
      (expect-true "tr-no-impl: produces no elaborated output" (null text))
      (expect-equal "tr-no-impl: reports DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-traits-tests ()
  "Run every Stage-1 traits check and return the number of checks that passed."
  (let ((*check-count* 0))
    (tr-check-basic-trait-impl)
    (tr-check-flat-param-syntax)
    (tr-check-determinism)
    (tr-check-untouched)
    (tr-check-missing-method)
    (tr-check-duplicate-method)
    (tr-check-duplicate-trait-method)
    (tr-check-missing-effect-in-trait)
    (tr-check-orphan-impl)
    (tr-check-mismatched-sig)
    (tr-check-mismatched-effects)
    (tr-check-missing-impl-call)
    (when (zerop *check-count*)
      (error "traits checks produced no checks"))
    *check-count*))
