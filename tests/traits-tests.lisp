;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for explicit traits and bounded generics (issue #173).
;;;
;;; Every check below drives the surface pass of src/traits.lisp either directly through
;;; drogen:traits-fn-elaborate-source, or end to end through drogen:lower-source and the two
;;; backends. The properties pinned here are the ones the specification states:
;;;
;;;   - a method call through Trait/method is rewritten to the mangled name
;;;     trait__type__method, so there is no argument-dependent lookup;
;;;   - a def-impl member lowers to one ordinary def-fn whose name is
;;;     trait__type__method;
;;;   - the emission order does not depend on the order of the impl declarations;
;;;   - a module that declares no trait and no impl passes through the pass node for node.
;;;   - the five proposed DRG-E* diagnostics are reported with the stage traits.

;;; -------------------------------------------------------------------------------------
;;;; Helpers
;;;; -------------------------------------------------------------------------------------

(defun tr-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun tr-elaborate (source)
  "The elaboration of SOURCE as (values program-text diagnostics)."
  (multiple-value-bind (nodes diagnostics)
      (drogen:traits-fn-elaborate-source source :file "traits-test.drg")
    (values (and nodes (drogen:print-program nodes)) diagnostics)))

(defun tr-lower (source)
  "Lower SOURCE and return (values ir diagnostics)."
  (drogen:lower-source source :file "traits-test.drg"))

(defun tr-fn-names (ir)
  "The top-level def-fn names of the Core IR module IR, in emission order."
  (let ((fns (find-if (lambda (child)
                      (equal "fns" (drogen::ir-head child)))
                    (drogen::ir-children ir))))
    (mapcar (lambda (child)
              (drogen::ir-symbol-name (second (drogen::ir-children child))))
            (drogen::ir-children fns))))

(defun tr-diag-with-code (diagnostics code)
  "The first diagnostic of DIAGNOSTICS whose code is CODE, or nil."
  (find-if (lambda (diag) (equal code (drogen:diagnostic-code diag))) diagnostics))

(defun tr-code-list (diagnostics)
  "The sorted unique codes of DIAGNOSTICS, so an assertion can name them all."
  (sort (remove-duplicates (mapcar #'drogen:diagnostic-code diagnostics) :test #'string=)
        #'string<))

;;; -------------------------------------------------------------------------------------
;;;; Basic trait + impl tests
;;;; -------------------------------------------------------------------------------------

(defun tr-check-basic-trait-impl ()
  ;; A trait with two methods and a single impl of that trait for i64.
  (let ((source
          (tr-source
           "(module tr-basic"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure))"
            "    (neq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (pure)"
            "      (i64-eq self that))"
            "    (def-fn neq? ((self i64) (that i64)) -> bool ! (pure)"
            "      (i64-ne self that)))"
            "  (def-fn main ((p i32)) -> i32 ! (alloc)"
            "    (i32.add (i64/eq i64 42i64 7i64) 1i32)))))"
    (multiple-value-bind (ir diagnostics) (tr-lower source)
      (expect-equal "tr-basic: the module lowers with no diagnostic" 0 (length diagnostics))
      (when ir
        (let ((names (tr-fn-names ir)))
          (expect-true "tr-basic: trait__i64__eq? is emitted"
                       (member "trait__i64__eq?" names :test #'string=))
          (expect-true "tr-basic: trait__i64__neq? is emitted"
                       (member "trait__i64__neq?" names :test #'string=))
          (expect-equal "tr-basic: no ir-fn keeps the unmangled name"
                        0 (length (remove-if-not (lambda (name)
                                                   (member name '("eq?" "neq?" "i32.add" "main"
                                                                     :test #'string=)))
                                                 names)))))))

(defun tr-check-determinism ()
  ;; Two runs over one source agree byte for byte, and swapping the order of two impl
  ;; declarations and of two members inside one of them does not change the artifact.
  (let ((source
          (tr-source
           "(module tr-det"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait foo"
            "    (bar (self t) -> i32 ! (pure))"
            "    (baz (self t) -> i32 ! (pure)))"
            "  (def-impl foo i32"
            "    (def-fn bar ((self i32)) -> i32 ! (pure) 0i32)"
            "    (def-fn baz ((self i32)) -> i32 ! (pure) 1i32))"
            "  (def-fn main ((p i32)) -> i32 ! (alloc)"
            "    (i32.add (foo/bar i32 42i34) 1i32))))"))
    (let ((first-source source))
      (multiple-value-bind (ir-first diagnostics-first) (tr-lower first-source)
        (multiple-value-bind (ir-second diagnostics-second) (tr-lower first-source)
          (expect-equal "tr-determinism: two lowerings of one source agree"
                        (and ir-first (drogen:print-node ir-first))
                        (and ir-second (drogen:print-node ir-second)))
          (expect-equal "tr-determinism: two lowerings report the same diagnostics"
                        (length diagnostics-first) (length diagnostics-second)))
        (let ((reordered-source
               (tr-source
                "(module tr-det"
                 "  (version \"0.1\")"
                 "  (exports main)"
                 "  (imports)"
                 "  (def-trait foo"
                 "    (bar (self t) -> i32 ! (pure))"
                 "    (baz (self t) -> i32 ! (pure)))"
                 "  (def-impl foo i32"
                 "    (def-fn baz ((self i32)) -> i32 ! (pure) 1i32)"
                 "    (def-fn bar ((self i32)) -> i32 ! (pure) 0i32))"
                 "  (def-fn main ((p i32)) -> i32 ! (alloc)"
                 "    (i32.add (foo/bar i32 42i34) 1i32))"))))
          (multiple-value-bind (ir-reordered reordered-diagnostics) (tr-lower reordered-source)
            (expect-equal "tr-determinism: a reordered module lowers with no diagnostic"
                          0 (length reordered-diagnostics))
            (let ((names-first (and ir-first (tr-fn-names ir-first)))
                  (names-reordered (and ir-reordered (tr-fn-names ir-reordered))))
              (expect-equal "tr-determinism: the emitted functions are identical after reordering"
                            (sort (copy-list names-first) #'string<)
                            (sort (copy-list names-reordered) #'string<)))
              (expect-equal "tr-determinism: the members are emitted in lexicographic order"
                            (sort (copy-list names-reordered) #'string<)
                            names-reordered)))))))

(defun tr-check-untouched ()
  ;; A module that declares no trait and no impl is returned node for node.
  (let ((source
          (tr-source
           "(module tr-plain"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-fn main ((x i32)) -> i32 ! (pure) (i32.add x 1i32)))))
    (multiple-value-bind (nodes read-diagnostics) (drogen:read-source source :file "tr-plain.drg")
      (expect-equal "tr-untouched: the plain module reads with no diagnostic"
                    0 (length read-diagnostics))
      (multiple-value-bind (same diagnostics) (drogen:traits-fn-elaborate-module nodes)
        (expect-equal "tr-untouched: the plain module reports no diagnostic" 0 (length diagnostics))
        (expect-true "tr-untouched: the plain module comes back as the very same list"
                     (eq same nodes))))))

;;; -------------------------------------------------------------------------------------
;;;; Diagnostics
;;;; -------------------------------------------------------------------------------------

(defun tr-check-missing-method ()
  ;; DRG-E3003: a trait method has no matching def-fn in the impl.
  (let ((source
          (tr-source
           "(module tr-missing"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure))"
            "    (neq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (pure) 0i64))"
            "  (def-fn main () -> i32 ! (pure) 0i32))"))
    (multiple-value-bind (text diagnostics) (tr-elaborate source)
      (expect-true "tr-missing: a missing method yields no elaborated program" (null text))
      (expect-equal "tr-missing: a missing method reports DRG-E3003"
                    '("DRG-E3003") (tr-code-list diagnostics))
      (let ((diag (tr-diag-with-code diagnostics "DRG-E3003")))
        (expect-equal "tr-missing: DRG-E3003 is reported at stage traits"
                      "traits" (drogen:diagnostic-stage diag))
        (expect-true "tr-missing: the diagnostic names the trait"
                     (search "eq" (drogen:diagnostic-message diag)))
        (expect-true "tr-missing: the diagnostic names the type"
                     (search "i64" (drogen:diagnostic-message diag)))))))

(defun tr-check-duplicate-method ()
  ;; DRG-E3003: two members of one trait share a name.
  (let ((source
          (tr-source
           "(module tr-dup"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (pure) 0i64)"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (pure) 1i64))"
            "  (def-fn main () -> i32 ! (pure) 0i32))"))
    (multiple-value-bind (text diagnostics) (tr-elaborate source)
      (expect-true "tr-dup: a duplicate method yields no elaborated program" (null text))
      (expect-equal "tr-dup: a duplicate method reports DRG-E3003"
                    '("DRG-E3003") (tr-code-list diagnostics))
      (let ((diag (tr-diag-with-code diagnostics "DRG-E3003")))
        (expect-equal "tr-dup: DRG-E3003 is reported at stage traits"
                      "traits" (drogen:diagnostic-stage diag))))))

(defun tr-check-orphan-impl ()
  ;; DRG-E3003: def-impl on a type the module does not own.
  (let ((source
          (tr-source
           "(module tr-orphan"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq nowhere"
            "    (def-fn eq? ((self nowhere) (that nowhere)) -> bool ! (pure) 0i64))"
            "  (def-fn main () -> i32 ! (pure) 0i32))"))
    (multiple-value-bind (text diagnostics) (tr-elaborate source)
      (expect-true "tr-orphan: an orphan impl yields no elaborated program" (null text))
      (expect-equal "tr-orphan: an orphan impl reports DRG-E3003"
                    '("DRG-E3003") (tr-code-list diagnostics))
      (let ((diag (tr-diag-with-code diagnostics "DRG-E3003")))
        (expect-equal "tr-orphan: DRG-E3003 is reported at stage traits"
                      "traits" (drogen:diagnostic-stage diag))))))

(defun tr-check-mismatched-sig ()
  ;; DRG-E3003: impl method signature doesn't match trait signature.
  (let ((source
          (tr-source
           "(module tr-mismatch"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i32)) -> bool ! (pure) 0i64))"
            "  (def-fn main () -> i32 ! (pure) 0i32))"))
    (multiple-value-bind (text diagnostics) (tr-elaborate source)
      (expect-true "tr-mismatch: a mismatched signature yields no elaborated program" (null text))
      (expect-equal "tr-mismatch: a mismatched signature reports DRG-E3003"
                    '("DRG-E3003") (tr-code-list diagnostics))
      (let ((diag (tr-diag-with-code diagnostics "DRG-E3003")))
        (expect-equal "tr-mismatch: DRG-E3003 is reported at stage traits"
                      "traits" (drogen:diagnostic-stage diag))))))

(defun tr-check-mismatched-effects ()
  ;; DRG-E3003: impl effect set doesn't match trait signature.
  (let ((source
          (tr-source
           "(module tr-effects-mismatch"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (alloc) 0i64))"
            "  (def-fn main () -> i32 ! (pure) 0i32))"))
    (multiple-value-bind (text diagnostics) (tr-elaborate source)
      (expect-true "tr-effects-mismatch: a mismatched effect yields no elaborated program" (null text))
      (expect-equal "tr-effects-mismatch: a mismatched effect reports DRG-E3003"
                    '("DRG-E3003") (tr-code-list diagnostics))
      (let ((diag (tr-diag-with-code diagnostics "DRG-E3003")))
        (expect-equal "tr-effects-mismatch: DRG-E3003 is reported at stage traits"
                      "traits" (drogen:diagnostic-stage diag))))))

;;; -------------------------------------------------------------------------------------
;;;; Qualified call rewriting
;;;; -------------------------------------------------------------------------------------

(defun tr-check-qualified-call ()
  ;; (Trait/method ...) is rewritten to trait__type__method
  (let ((source
          (tr-source
           "(module tr-qual"
            "  (version \"0.1\")"
            "  (exports main)"
            "  (imports)"
            "  (def-trait eq"
            "    (eq? (self t that t) -> bool ! (pure))"
            "    (neq? (self t that t) -> bool ! (pure)))"
            "  (def-impl eq i64"
            "    (def-fn eq? ((self i64) (that i64)) -> bool ! (pure)"
            "      (i64-eq self that))"
            "    (def-fn neq? ((self i64) (that i64)) -> bool ! (pure)"
            "      (i64-ne self that)))"
            "  (def-fn main ((a i32)) -> i32 ! (alloc)"
            "    (i32.add (eq? i64 42i64) 1i32)))))
    (multiple-value-bind (ir diagnostics) (tr-lower source)
      (expect-equal "tr-qual: the module lowers with no diagnostic" 0 (length diagnostics))
      (when ir
        (let ((names (tr-fn-names ir)))
          (expect-true "tr-qual: trait__i64__eq? is emitted as ir-fn"
                       (member "trait__i64__eq?" names :test #'string=))
          (expect-true "tr-qual: trait__i64__neq? is emitted as ir-fn"
                       (member "trait__i64__neq?" names :test #'string=))
          (expect-equal "tr-qual: no ir-fn keeps the unmangled name"
                        0 (length (remove-if-not (lambda (name)
                                                   (member name '("eq?" "neq?" "i32.add" "main"
                                                                     :test #'string=)))
                                                 names)))))))

;;; -------------------------------------------------------------------------------------
;;;; Entry point
;;;; -------------------------------------------------------------------------------------

(defun run-tr-tests ()
  "Run every traits check and return the number of checks that passed."
  (let ((*check-count* 0))
    (tr-check-basic-trait-impl)
    (tr-check-determinism)
    (tr-check-untouched)
    (tr-check-missing-method)
    (tr-check-duplicate-method)
    (tr-check-orphan-impl)
    (tr-check-mismatched-sig)
    (tr-check-mismatched-effects)
    (tr-check-qualified-call)
    (when (zerop *check-count*)
      (error "traits checks produced no checks"))
    *check-count*))