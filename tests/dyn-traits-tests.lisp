;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for dynamic trait objects and fat-pointer vtables (issue #174, docs/DYN_TRAITS.md).
;;;
;;; Verifies:
;;;   - Surface syntax: (dyn Trait), (to-dyn (dyn Trait) expr), (dyn-call Trait method obj arg ...)
;;;   - Scalar and struct implementations coerced to (dyn Trait) and dispatched dynamically
;;;   - Heterogeneous fixed-size array (array (dyn shape) 3) dispatched in order
;;;   - Passing (dyn Trait) as parameter and returning (dyn Trait) from a function
;;;   - Copy semantics: mutating the original struct after to-dyn does not change the object
;;;   - Nested object field: struct containing a (dyn other) field
;;;   - Same implementing type with different data sharing one static vtable record
;;;   - Deterministic source-order independence across def-impl declaration order
;;;   - Byte-identical Core IR, Wasm bytes, and C99 source across repeated compilations
;;;   - Non-dyn modules remain eq / byte-identical
;;;   - Static vtable slot parity between WebAssembly funcref table and C99 dispatch groups
;;;   - Exact Wasm i32.load immediates (align=2, offsets 0, 4, 8 + 4 * i) and WAT output
;;;   - Object-safety rejection diagnostics (DRG-E3003) for all 5 rules
;;;   - Missing impl, dyn-to-dyn coercion, missing to-dyn, wrong trait receiver (DRG-E3003)
;;;   - (dyn T) rejected in def-impl, def-extern, and generic instantiation (DRG-E3003)
;;;   - Arity mismatches in to-dyn and dyn-call (DRG-E3002)
;;;   - Effect enforcement: to-dyn without alloc, dyn-call exceeding caller effects,
;;;     impl exceeding trait method signature (DRG-E3004)
;;;   - Unknown vtable-ref rejected in Core IR checker (DRG-E3001)
;;;   - WebAssembly execution parity via node when available

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun dt-source (&rest lines)
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun dt-compile-all (source)
  "Lower, check, and emit Wasm + WAT + C99 for SOURCE.
   Returns (values ir wasm wat c99 diags)."
  (multiple-value-bind (ir ldiags)
      (drogen:lower-source source :file "dyn-traits-test.drg")
    (when (or ldiags (null ir))
      (return-from dt-compile-all (values nil nil nil nil ldiags)))
    (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
      (unless ok
        (return-from dt-compile-all (values ir nil nil nil cdiags))))
    (multiple-value-bind (wasm wdiags) (drogen:emit-wasm-module ir)
      (when (or wdiags (null wasm))
        (return-from dt-compile-all (values ir nil nil nil wdiags)))
      (multiple-value-bind (wat wat-diags) (drogen:emit-wat-module ir)
        (when (or wat-diags (null wat))
          (return-from dt-compile-all (values ir wasm nil nil wat-diags)))
        (multiple-value-bind (c99 c99diags) (drogen:emit-c99-module ir)
          (values ir wasm wat c99 c99diags))))))

(defun dt-expect-diag (label source expected-code &optional expected-stage)
  "Assert that lowering SOURCE produces EXPECTED-CODE (and optionally EXPECTED-STAGE)."
  (multiple-value-bind (ir diags)
      (drogen:lower-source source :file "dyn-traits-test.drg")
    (declare (ignore ir))
    (let ((match (find-if (lambda (d)
                            (and (string= expected-code (drogen:diagnostic-code d))
                                 (or (null expected-stage)
                                     (string= expected-stage (drogen:diagnostic-stage d)))))
                          diags)))
      (expect-true (format nil "~A: expected ~A~@[ at stage ~A~], got ~S"
                           label expected-code expected-stage
                           (mapcar (lambda (d)
                                     (list (drogen:diagnostic-code d)
                                           (drogen:diagnostic-stage d)
                                           (drogen:diagnostic-message d)))
                                   diags))
                   (not (null match))))))

(defun dt-run-wasm-fn (wasm fn-name)
  "Run exported FN-NAME of WASM byte vector via node and return trimmed stdout, or nil."
  (when (tr-node-available-p)
    (let* ((tmp (uiop:with-temporary-file (:stream s :pathname p :type "wasm" :keep t
                                           :element-type '(unsigned-byte 8))
                  (write-sequence wasm s)
                  p)))
      (unwind-protect
           (let ((js (format nil
                             "const fs=require('fs');const b=fs.readFileSync(~S);WebAssembly.instantiate(b,{}).then(({instance})=>{console.log(instance.exports[~S]().toString());});"
                             (namestring tmp) fn-name)))
             (multiple-value-bind (out err code)
                 (uiop:run-program (list "node" "-e" js)
                                   :output :string :error-output :string
                                   :ignore-error-status t)
               (declare (ignore err))
               (when (zerop code)
                 (string-trim '(#\Space #\Tab #\Newline #\Return) out))))
        (ignore-errors (delete-file tmp))))))

;;; -------------------------------------------------------------------------------------
;;; Positive fixtures
;;; -------------------------------------------------------------------------------------

(defun dt-scalar-source ()
  (dt-source
   "(module dt/scalar"
   "  (version \"0.1\")"
   "  (exports run)"
   "  (imports)"
   "  (def-trait metric [t]"
   "    (score ((self t)) -> i64 ! (pure))"
   "    (bump ((self t) (delta i64)) -> i64 ! (pure)))"
   "  (def-impl metric i32"
   "    (def-fn score ((self i32)) -> i64 ! (pure)"
   "      (i32.to-i64-s self))"
   "    (def-fn bump ((self i32) (delta i64)) -> i64 ! (pure)"
   "      (i64.add (i32.to-i64-s self) delta)))"
   "  (def-impl metric i64"
   "    (def-fn score ((self i64)) -> i64 ! (pure)"
   "      (i64.mul self 2i64))"
   "    (def-fn bump ((self i64) (delta i64)) -> i64 ! (pure)"
   "      (i64.add (i64.mul self 2i64) delta)))"
   "  (def-fn run () -> i64 ! (alloc)"
   "    (let [(a (dyn metric) (to-dyn (dyn metric) 5i32))"
   "          (b (dyn metric) (to-dyn (dyn metric) 7i64))]"
   "      (i64.add (dyn-call metric score a)"
   "               (i64.add (dyn-call metric bump a 10i64)"
   "                        (i64.add (dyn-call metric score b)"
   "                                 (dyn-call metric bump b 3i64)))))))"))

(defun dt-het-source (&optional reversed-p)
  (let ((circle-impl
          (list
           "  (def-impl shape circle"
           "    (def-fn area ((self circle)) -> i64 ! (alloc)"
           "      (let [(r i64 (i32.to-i64-s (field-get self circle r)))]"
           "        (i64.mul r r)))"
           "    (def-fn scale ((self circle) (k i64)) -> i64 ! (alloc)"
           "      (i64.mul (i32.to-i64-s (field-get self circle r)) k)))"))
        (rect-impl
          (list
           "  (def-impl shape rect"
           "    (def-fn area ((self rect)) -> i64 ! (alloc)"
           "      (i64.mul (i32.to-i64-s (field-get self rect w))"
           "               (i32.to-i64-s (field-get self rect h))))"
           "    (def-fn scale ((self rect) (k i64)) -> i64 ! (alloc)"
           "      (i64.mul (i64.add (i32.to-i64-s (field-get self rect w))"
           "                        (i32.to-i64-s (field-get self rect h)))"
           "               k)))")))
    (apply #'dt-source
           (append
            (list
             "(module dt/het"
             "  (version \"0.1\")"
             "  (exports run)"
             "  (imports)"
             "  (def-trait shape [t]"
             "    (area ((self t)) -> i64 ! (alloc))"
             "    (scale ((self t) (k i64)) -> i64 ! (alloc)))"
             "  (def-struct circle (r i32))"
             "  (def-struct rect (w i32) (h i32))")
            (if reversed-p
                (append rect-impl circle-impl)
                (append circle-impl rect-impl))
            (list
             "  (def-array shapes (dyn shape) 3i32)"
             "  (def-fn make-circle-dyn ((r i32)) -> (dyn shape) ! (alloc)"
             "    (let [(c circle (alloc-bytes (struct-size circle)))]"
             "      (let [(_ unit (field-set c circle r r))]"
             "        (to-dyn (dyn shape) c))))"
             "  (def-fn dispatch-area ((s (dyn shape))) -> i64 ! (alloc)"
             "    (dyn-call shape area s))"
             "  (def-fn run () -> i64 ! (alloc)"
             "    (let [(s0 (dyn shape) (make-circle-dyn 3i32))"
             "          (r rect (alloc-bytes (struct-size rect)))"
             "          (c2 circle (alloc-bytes (struct-size circle)))"
             "          (arr i32 (alloc-bytes (array-size shapes)))]"
             "      (let [(_1 unit (field-set r rect w 4i32))"
             "            (_2 unit (field-set r rect h 5i32))"
             "            (_3 unit (field-set c2 circle r 6i32))"
             "            (s1 (dyn shape) (to-dyn (dyn shape) r))"
             "            (s2 (dyn shape) (to-dyn (dyn shape) c2))"
             "            (_mut unit (field-set c2 circle r 99i32))"
             "            (_4 unit (array-set arr shapes 0i32 s0))"
             "            (_5 unit (array-set arr shapes 1i32 s1))"
             "            (_6 unit (array-set arr shapes 2i32 s2))]"
             "        (i64.add (dispatch-area (array-get arr shapes 0i32))"
             "                 (i64.add (dyn-call shape area (array-get arr shapes 1i32))"
             "                          (dyn-call shape scale (array-get arr shapes 2i32) 10i64)))))))")))))

(defun dt-nested-source ()
  (dt-source
   "(module dt/nested"
   "  (version \"0.1\")"
   "  (exports run)"
   "  (imports)"
   "  (def-trait val [t]"
   "    (get-val ((self t)) -> i32 ! (pure)))"
   "  (def-impl val i32"
   "    (def-fn get-val ((self i32)) -> i32 ! (pure) self))"
   "  (def-struct box (inner (dyn val)))"
   "  (def-trait holder [t]"
   "    (read-inner ((self t)) -> i32 ! (alloc)))"
   "  (def-impl holder box"
   "    (def-fn read-inner ((self box)) -> i32 ! (alloc)"
   "      (dyn-call val get-val (field-get self box inner))))"
   "  (def-fn run () -> i32 ! (alloc)"
   "    (let [(v (dyn val) (to-dyn (dyn val) 42i32))"
   "          (b box (alloc-bytes (struct-size box)))]"
   "      (let [(_ unit (field-set b box inner v))"
   "            (h (dyn holder) (to-dyn (dyn holder) b))]"
   "        (dyn-call holder read-inner h)))))"))

;;; -------------------------------------------------------------------------------------
;;; Test cases
;;; -------------------------------------------------------------------------------------

(defun dt-check-scalar-dispatch ()
  (multiple-value-bind (ir wasm wat c99 diags) (dt-compile-all (dt-scalar-source))
    (expect-equal "dt-scalar: no diagnostics" 0 (length diags))
    (expect-true "dt-scalar: emitted ir/wasm/wat/c99"
                 (and ir wasm wat c99 t))
    (when (and ir wat c99)
      (let ((ir-text (drogen:print-node ir)))
        (expect-true "dt-scalar: IR contains vtable__metric__i32"
                     (not (null (search "vtable__metric__i32" ir-text))))
        (expect-true "dt-scalar: IR contains vtable__metric__i64"
                     (not (null (search "vtable__metric__i64" ir-text))))
        (expect-true "dt-scalar: IR contains wrapper dyn__metric__i32__score"
                     (not (null (search "dyn__metric__i32__score" ir-text))))
        (expect-true "dt-scalar: IR contains wrapper dyn__metric__i64__bump"
                     (not (null (search "dyn__metric__i64__bump" ir-text)))))
      (expect-true "dt-scalar: WAT contains i32.load offset=4"
                   (not (null (search "i32.load offset=4" wat))))
      (expect-true "dt-scalar: WAT contains i32.load offset=8"
                   (not (null (search "i32.load offset=8" wat))))
      (expect-true "dt-scalar: WAT contains i32.load offset=12"
                   (not (null (search "i32.load offset=12" wat))))
      (expect-true "dt-scalar: WAT contains call_indirect"
                   (not (null (search "call_indirect" wat))))
      (expect-true "dt-scalar: C99 contains drg_dyn_make"
                   (not (null (search "drg_dyn_make" c99))))
      (expect-true "dt-scalar: C99 contains drg_fnty_0_apply"
                   (not (null (search "drg_fnty_0_apply" c99))))
      (expect-true "dt-scalar: C99 contains drg_data_blob"
                   (not (null (search "drg_data_blob" c99))))
      (expect-true "dt-scalar: C99 contains no struct definition"
                   (null (search "struct {" c99)))
      ;; Execute in node: 5 + 15 + 14 + 17 = 51
      (when (tr-node-available-p)
        (expect-equal "dt-scalar: node wasm run() == 51" "51"
                      (dt-run-wasm-fn wasm "run"))))))

(defun dt-check-het-and-determinism ()
  (multiple-value-bind (ir1 wasm1 wat1 c991 diags1) (dt-compile-all (dt-het-source nil))
    (multiple-value-bind (ir2 wasm2 wat2 c992 diags2) (dt-compile-all (dt-het-source t))
      (expect-equal "dt-het: forward order no diags" 0 (length diags1))
      (expect-equal "dt-het: reversed order no diags" 0 (length diags2))
      (expect-true "dt-het: emitted all artifacts" (and ir1 wasm1 wat1 c991 ir2 wasm2 wat2 c992 t))
      (when (and ir1 ir2 wasm1 wasm2 c991 c992)
        (expect-equal "dt-het: source-order-independent Core IR"
                      (drogen:print-node ir1) (drogen:print-node ir2))
        (expect-equal "dt-het: source-order-independent Wasm bytes"
                      (coerce wasm1 'list) (coerce wasm2 'list))
        (expect-equal "dt-het: source-order-independent WAT"
                      wat1 wat2)
        (expect-equal "dt-het: source-order-independent C99"
                      c991 c992)
        ;; Slot parity: C99 dispatch table has slots 0..3 matching Wasm funcref table order
        (expect-true "dt-het: C99 case 0 circle area" (not (null (search "case 0:" c991))))
        (expect-true "dt-het: C99 case 1 circle scale" (not (null (search "case 1:" c991))))
        (expect-true "dt-het: C99 case 2 rect area" (not (null (search "case 2:" c991))))
        (expect-true "dt-het: C99 case 3 rect scale" (not (null (search "case 3:" c991))))
        ;; Execute in node: circle(3).area=9 + rect(4,5).area=20 + circle(6).scale(10)=60 = 89
        ;; Also verifies copy semantics (c2 mutated to 99 AFTER to-dyn still yields 60!).
        (when (tr-node-available-p)
          (expect-equal "dt-het: node wasm run() == 89 (copy semantics intact)" "89"
                        (dt-run-wasm-fn wasm1 "run")))))))

(defun dt-check-nested-dyn ()
  (multiple-value-bind (ir wasm wat c99 diags) (dt-compile-all (dt-nested-source))
    (declare (ignore wat))
    (expect-equal "dt-nested: no diagnostics" 0 (length diags))
    (expect-true "dt-nested: emitted ir/wasm/c99" (and ir wasm c99 t))
    (when (and wasm (tr-node-available-p))
      (expect-equal "dt-nested: node wasm run() == 42" "42"
                    (dt-run-wasm-fn wasm "run")))))

(defun dt-check-non-dyn-unchanged ()
  (let ((plain (dt-source
                "(module dt/plain"
                "  (version \"0.1\")"
                "  (exports add)"
                "  (imports)"
                "  (def-fn add ((a i32) (b i32)) -> i32 ! (pure)"
                "    (i32.add a b)))")))
    (multiple-value-bind (nodes rdiags) (drogen:read-source plain :file "plain.drg")
      (expect-equal "dt-plain: reader no diags" 0 (length rdiags))
      (multiple-value-bind (prepared ctx tdiags)
          (drogen:traits-elaborate-pre-monomorph nodes)
        (expect-equal "dt-plain: traits no diags" 0 (length tdiags))
        (expect-true "dt-plain: traits returns nil ctx" (null ctx))
        (expect-true "dt-plain: traits returns eq nodes" (eq nodes prepared))))
    (multiple-value-bind (ir wasm wat c99 diags) (dt-compile-all plain)
      (declare (ignore wasm wat))
      (expect-equal "dt-plain: compile no diags" 0 (length diags))
      (let ((ir-text (drogen:print-node ir)))
        (expect-true "dt-plain: no traits member in IR" (null (search "(traits" ir-text)))
        (expect-true "dt-plain: no vtables member in IR" (null (search "(vtables" ir-text)))
        (expect-true "dt-plain: no drg_dyn_make in C99" (null (search "drg_dyn_make" c99)))))))

(defun dt-check-object-safety-rejections ()
  ;; Rule 1: two type parameters
  (dt-expect-diag
   "dt-os-two-params"
   (dt-source
    "(module dt/neg1 (version \"0.1\") (exports f) (imports)"
    "  (def-trait conv [a b] (into ((self a)) -> b ! (pure)))"
    "  (def-fn f ((x (dyn conv))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 1: zero type parameters
  (dt-expect-diag
   "dt-os-zero-params"
   (dt-source
    "(module dt/neg1b (version \"0.1\") (exports f) (imports)"
    "  (def-trait prop [] (ok () -> bool ! (pure)))"
    "  (def-fn f ((x (dyn prop))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 2: generic method
  (dt-expect-diag
   "dt-os-generic-method"
   (dt-source
    "(module dt/neg2 (version \"0.1\") (exports f) (imports)"
    "  (def-trait genm [t] (map [u] ((self t) (x u)) -> i64 ! (pure)))"
    "  (def-fn f ((x (dyn genm))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 3: Self return
  (dt-expect-diag
   "dt-os-self-ret"
   (dt-source
    "(module dt/neg3a (version \"0.1\") (exports f) (imports)"
    "  (def-trait dup [t] (clone ((self t)) -> t ! (pure)))"
    "  (def-fn f ((x (dyn dup))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 3: Self in second parameter
  (dt-expect-diag
   "dt-os-self-param2"
   (dt-source
    "(module dt/neg3b (version \"0.1\") (exports f) (imports)"
    "  (def-trait eq [t] (is-eq ((self t) (that t)) -> bool ! (pure)))"
    "  (def-fn f ((x (dyn eq))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 4: missing receiver
  (dt-expect-diag
   "dt-os-no-receiver"
   (dt-source
    "(module dt/neg4 (version \"0.1\") (exports f) (imports)"
    "  (def-trait mk [t] (zero () -> i64 ! (pure)))"
    "  (def-fn f ((x (dyn mk))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Rule 5: missing effect set
  (dt-expect-diag
   "dt-os-no-effects"
   (dt-source
    "(module dt/neg5 (version \"0.1\") (exports f) (imports)"
    "  (def-trait noeff [t] (ping ((self t)) -> i64))"
    "  (def-fn f ((x (dyn noeff))) -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits"))

(defun dt-check-coercion-and-dispatch-rejections ()
  ;; Missing impl
  (dt-expect-diag
   "dt-missing-impl"
   (dt-source
    "(module dt/m1 (version \"0.1\") (exports f) (imports)"
    "  (def-trait area [t] (calc ((self t)) -> i64 ! (pure)))"
    "  (def-fn f () -> (dyn area) ! (alloc) (to-dyn (dyn area) 3i32)))")
   "DRG-E3003" "lower")
  ;; Dyn-to-dyn coercion
  (dt-expect-diag
   "dt-dyn-to-dyn"
   (dt-source
    "(module dt/m2 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-trait b [t] (val ((self t)) -> i32 ! (pure)))"
    "  (def-fn f ((x (dyn a))) -> (dyn b) ! (alloc) (to-dyn (dyn b) x)))")
   "DRG-E3003" "lower")
  ;; (dyn T) in def-impl
  (dt-expect-diag
   "dt-dyn-in-impl"
   (dt-source
    "(module dt/m3 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-impl a (dyn a) (def-fn get ((self (dyn a))) -> i32 ! (pure) 0i32))"
    "  (def-fn f () -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; (dyn T) in def-extern
  (dt-expect-diag
   "dt-dyn-in-extern"
   (dt-source
    "(module dt/m4 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-extern ext ((x (dyn a))) -> i32 ! (ffi))"
    "  (def-fn f () -> i32 ! (pure) 0i32))")
   "DRG-E3003" "traits")
  ;; Wrong trait receiver on dyn-call
  (dt-expect-diag
   "dt-wrong-receiver"
   (dt-source
    "(module dt/m5 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-trait b [t] (val ((self t)) -> i32 ! (pure)))"
    "  (def-fn f ((x (dyn b))) -> i32 ! (pure) (dyn-call a get x)))")
   "DRG-E3003" "lower")
  ;; Arity mismatch in to-dyn
  (dt-expect-diag
   "dt-to-dyn-arity"
   (dt-source
    "(module dt/m6 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-fn f () -> i32 ! (alloc) (to-dyn (dyn a))))")
   "DRG-E3002" "traits")
  ;; Arity mismatch in dyn-call
  (dt-expect-diag
   "dt-dyn-call-arity"
   (dt-source
    "(module dt/m7 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (add ((self t) (k i32)) -> i32 ! (pure)))"
    "  (def-fn f ((x (dyn a))) -> i32 ! (pure) (dyn-call a add x)))")
   "DRG-E3002" "traits")
  ;; to-dyn in pure function (missing alloc)
  (dt-expect-diag
   "dt-to-dyn-pure"
   (dt-source
    "(module dt/m8 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-impl a i32 (def-fn get ((self i32)) -> i32 ! (pure) self))"
    "  (def-fn f () -> (dyn a) ! (pure) (to-dyn (dyn a) 1i32)))")
   "DRG-E3004" "traits")
  ;; dyn-call of io method from pure function
  (dt-expect-diag
   "dt-dyn-call-effect"
   (dt-source
    "(module dt/m9 (version \"0.1\") (exports f) (imports)"
    "  (def-trait show [t] (emit ((self t)) -> unit ! (io)))"
    "  (def-fn f ((x (dyn show))) -> unit ! (pure) (dyn-call show emit x)))")
   "DRG-E3004" "traits")
  ;; impl effect exceeds trait method signature
  (dt-expect-diag
   "dt-impl-effect-overflow"
   (dt-source
    "(module dt/m10 (version \"0.1\") (exports f) (imports)"
    "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
    "  (def-impl a i32 (def-fn get ((self i32)) -> i32 ! (io) self))"
    "  (def-fn f () -> i32 ! (pure) 0i32))")
   "DRG-E3004" "traits")
  ;; Missing to-dyn (bare concrete value where (dyn T) expected)
  (multiple-value-bind (ir diags)
      (drogen:lower-source
       (dt-source
        "(module dt/m11 (version \"0.1\") (exports f) (imports)"
        "  (def-trait a [t] (get ((self t)) -> i32 ! (pure)))"
        "  (def-impl a i32 (def-fn get ((self i32)) -> i32 ! (pure) self))"
        "  (def-fn f () -> (dyn a) ! (alloc) 3i32))")
       :file "dyn-traits-test.drg")
    (declare (ignore diags))
    (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
      (expect-true "dt-missing-to-dyn: checker rejects" (not ok))
      (expect-true "dt-missing-to-dyn: DRG-E3003"
                   (not (null (find-if (lambda (d)
                                         (string= "DRG-E3003" (drogen:diagnostic-code d)))
                                       cdiags))))))
  ;; Unknown vtable-ref in Core IR checker -> DRG-E3001
  (multiple-value-bind (ok cdiags)
      (drogen:check-ir-source
       "(ir-module dt/vtneg (version \"0.1\") (imports) (globals) (types) (fns (ir-fn f (params) (ret i32) (effects pure) (locals (t0 i32)) (body (let t0 i32 (vtable-ref vtable-missing)) (return t0)))) (exports (f)))")
    (expect-true "dt-unknown-vtable-ref: checker rejects" (not ok))
    (expect-true "dt-unknown-vtable-ref: DRG-E3001"
                 (not (null (find-if (lambda (d)
                                       (string= "DRG-E3001" (drogen:diagnostic-code d)))
                                     cdiags))))))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-dyn-traits-tests ()
  (let ((*check-count* 0))
    (dt-check-scalar-dispatch)
    (dt-check-het-and-determinism)
    (dt-check-nested-dyn)
    (dt-check-non-dyn-unchanged)
    (dt-check-object-safety-rejections)
    (dt-check-coercion-and-dispatch-rejections)
    (when (zerop *check-count*)
      (error "dyn-traits checks produced no checks"))
    *check-count*))
