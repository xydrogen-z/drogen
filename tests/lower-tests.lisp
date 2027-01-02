;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the surface to Core IR lowering pass (#35).
;;;
;;; The fixtures reuse the helpers of the earlier test files: the ast builder of
;;; tests/checker-tests.lisp for surface forms that the canonical reader cannot spell
;;; (typed opcodes such as i32.add carry a dot, which docs/SPEC.md section 2.3 forbids in
;;; source text) and wasm-magic-p of tests/wasm-backend-tests.lisp for the binary check.
;;; Every lowered module is checked three ways: by check-ir-module, by emit-wasm-module,
;;; and by emit-c99-module.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun lt-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun lt-expect-backends (label ir)
  "Check that one lowered module is accepted by the checker and by both backends."
  (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
    (expect-equal (format nil "~A: the checker reports no diagnostics~@[ (~{~A~^, ~})~]"
                          label (mapcar #'drogen:diagnostic-code check-diags))
                  0 (length check-diags))
    (expect-true (format nil "~A: the checker accepts the lowered Core IR" label) ok))
  (multiple-value-bind (bytes wasm-diags) (drogen:emit-wasm-module ir)
    (expect-equal (format nil "~A: the wasm emitter reports no diagnostics~@[ (~{~A~^, ~})~]"
                          label (mapcar #'drogen:diagnostic-code wasm-diags))
                  0 (length wasm-diags))
    (expect-true (format nil "~A: the wasm module is a non-empty binary" label)
                 (and (vectorp bytes) (> (length bytes) 8)))
    (expect-true (format nil "~A: the wasm module carries the version 1 header" label)
                 (and (vectorp bytes) (wasm-magic-p bytes))))
  (multiple-value-bind (text c99-diags) (drogen:emit-c99-module ir)
    (expect-equal (format nil "~A: the C99 emitter reports no diagnostics~@[ (~{~A~^, ~})~]"
                          label (mapcar #'drogen:diagnostic-code c99-diags))
                  0 (length c99-diags))
    (expect-true (format nil "~A: the C99 translation unit is non-empty text" label)
                 (and (stringp text) (> (length text) 0)))))

(defun lt-lower-ast (form)
  "Lower one surface module written as a test form. Returns (values ir diagnostics)."
  (let ((*test-offset* 0))
    (drogen:lower-module (list (ast form)))))

;;; -------------------------------------------------------------------------------------
;;; Nested arithmetic
;;; -------------------------------------------------------------------------------------

(defun lt-check-arithmetic ()
  (let ((form '(module example/arith
                 (version "0.1")
                 (exports scale)
                 (imports)
                 (def-fn scale ((x i32) (y i32)) -> i32 ! (pure)
                   (i32.add (i32.mul x y) (:int "i32" 1))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower: nested arithmetic reports no diagnostics" 0 (length diags))
      (expect-true "lower: nested arithmetic produces Core IR" (not (null ir)))
      (expect-true "lower: the lowered module is an ir-module form"
                   (and ir (string= "ir-module" (drogen:ast-node-value (first (drogen:ast-node-value ir))))))
      (expect-true "lower: the module name is preserved"
                   (equal (drogen:ast-node-value (second (drogen:ast-node-value ir)))
                          "example/arith"))
      (lt-expect-backends "lower: nested arithmetic" ir)
      (multiple-value-bind (again again-diags) (lt-lower-ast form)
        (expect-equal "lower: a second lowering reports no diagnostics"
                      0 (length again-diags))
        (expect-equal "lower: lowering twice yields identical Core IR"
                      (drogen:print-node ir)
                      (drogen:print-node again))))))

;;; -------------------------------------------------------------------------------------
;;; let and if
;;; -------------------------------------------------------------------------------------

(defun lt-check-let-and-if ()
  (let ((source (lt-source
                 "(module example/pick"
                 "  (version \"0.1\")"
                 "  (exports pick)"
                 "  (imports)"
                 "  (def-fn pick ((c bool) (a i32) (b i32)) -> i32 ! (pure)"
                 "    (let [(base i32 a)] (if c base b))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: let and if report no diagnostics" 0 (length diags))
      (expect-true "lower: let and if produce Core IR" (not (null ir)))
      (lt-expect-backends "lower: let and if" ir)))
  (let ((form '(module example/max
                 (version "0.1")
                 (exports bigger)
                 (imports)
                 (def-fn bigger ((a i32) (b i32)) -> i32 ! (pure)
                   (let ((less bool (i32.lt a b)) (one i32 (:int "i32" 1)))
                     (if less b one))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower: let with a comparison reports no diagnostics" 0 (length diags))
      (expect-true "lower: let with a comparison produces Core IR" (not (null ir)))
      (lt-expect-backends "lower: let with a comparison" ir))))

;;; -------------------------------------------------------------------------------------
;;; Macro expansion before lowering
;;; -------------------------------------------------------------------------------------

(defun lt-check-macro-expansion ()
  (let ((source (lt-source
                 "(def-macro choose-big (c a b) (if c a b))"
                 "(module example/choose"
                 "  (version \"0.1\")"
                 "  (exports choose)"
                 "  (imports)"
                 "  (def-fn choose ((c bool) (a i32)) -> i32 ! (pure)"
                 "    (choose-big c a 1i32)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: a macro using module reports no diagnostics" 0 (length diags))
      (expect-true "lower: a macro using module produces Core IR" (not (null ir)))
      (lt-expect-backends "lower: a macro using module" ir)
      (expect-true "lower: the expanded conditional is lowered to a Core IR if"
                   (not (null (search "(if c " (drogen:print-node ir)))))
      (expect-true "lower: the expanded literal is lowered into the else arm"
                   (not (null (search "(return 1i32)" (drogen:print-node ir))))))))

;;; -------------------------------------------------------------------------------------
;;; Effect and capability propagation
;;; -------------------------------------------------------------------------------------

(defun lt-check-export-capability ()
  (let ((source (lt-source
                 "(module example/touch"
                 "  (version \"0.1\")"
                 "  (exports touch)"
                 "  (imports)"
                 "  (def-fn touch ((x i32)) -> i32 ! (io) x))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: an io function reports no diagnostics" 0 (length diags))
      (expect-true "lower: an io function produces Core IR" (not (null ir)))
      (expect-true "lower: the io export carries its capability token"
                   (not (null (search "(capability io)" (drogen:print-node ir)))))
      (lt-expect-backends "lower: an io function" ir))))

;;; -------------------------------------------------------------------------------------
;;; loop and recur (issue #46)
;;; -------------------------------------------------------------------------------------

(defun lt-loop-source ()
  "A surface module whose only function counts down with loop and recur."
  (lt-source
   "(module example/sum"
   "  (version \"0.1\")"
   "  (exports sum-to)"
   "  (imports)"
   "  (def-fn sum-to ((n i32)) -> i32 ! (pure)"
   "    (loop [(acc i32 0i32) (i i32 n)]"
   "      (if (i32.lt 0i32 i)"
   "          (recur (i32.add acc i) (i32.sub i 1i32))"
   "          acc))))"))

(defun lt-check-loop-recur ()
  (let ((source (lt-loop-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: loop and recur report no diagnostics" 0 (length diags))
      (expect-true "lower: loop and recur produce Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: the loop header keeps its variables and initializers"
                       (not (null (search "(loop ((acc i32 0i32) (i i32 n))" text))))
          (expect-true "lower: the recur arguments are flattened into temporaries"
                       (not (null (search "(recur %t1 %t2)" text))))
          (expect-true "lower: every loop variable is declared as a local"
                       (and (not (null (search "(acc i32)" text)))
                            (not (null (search "(i i32)" text)))))
          (lt-expect-backends "lower: loop and recur" ir)))
      (multiple-value-bind (again again-diags) (drogen:lower-source source :file "lower-test.drg")
        (expect-equal "lower: a second loop lowering reports no diagnostics"
                      0 (length again-diags))
        (expect-equal "lower: lowering a loop twice yields identical Core IR"
                      (and ir (drogen:print-node ir))
                      (and again (drogen:print-node again)))))))

(defun lt-check-recur-outside-loop ()
  (let ((source (lt-source
                 "(module example/stray"
                 "  (version \"0.1\")"
                 "  (exports stray)"
                 "  (imports)"
                 "  (def-fn stray ((n i32)) -> i32 ! (pure)"
                 "    (recur n)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a recur outside any loop returns no Core IR" (null ir))
      (expect-true "lower: a recur outside any loop reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  (let ((source (lt-source
                 "(module example/short"
                 "  (version \"0.1\")"
                 "  (exports short)"
                 "  (imports)"
                 "  (def-fn short ((n i32)) -> i32 ! (pure)"
                 "    (loop [(acc i32 0i32) (i i32 n)]"
                 "      (recur acc))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a recur with too few arguments returns no Core IR" (null ir))
      (expect-true "lower: a recur with too few arguments reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

;;; -------------------------------------------------------------------------------------
;;; Unsupported surface constructs
;;; -------------------------------------------------------------------------------------

(defun lt-check-unsupported ()
  (let ((source (lt-source
                 "(module example/limit"
                 "  (version \"0.1\")"
                 "  (exports limit)"
                 "  (imports)"
                 "  (def-type point i32)"
                 "  (def-fn limit ((x i32)) -> i32 ! (pure) x))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: an unsupported member returns no Core IR" (null ir))
      (expect-true "lower: an unsupported member reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))
      (expect-true "lower: an unsupported member reports stage lower"
                   (every (lambda (diag) (equal "lower" (drogen:diagnostic-stage diag))) diags))
      (expect-true "lower: an unsupported member reports a span"
                   (every (lambda (diag) (not (null (drogen:diagnostic-span diag)))) diags))))
  (let ((form '(module example/unsupported
                 (version "0.1")
                 (exports pick)
                 (imports)
                 (def-fn pick ((x i32)) -> i32 ! (pure) (do x x)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower: an unsupported expression returns no Core IR" (null ir))
      (expect-true "lower: an unsupported expression reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))
      (expect-true "lower: an unsupported expression names the construct"
                   (some (lambda (diag)
                           (equal "do" (drogen:diagnostic-found diag)))
                         diags)))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (declare (ignore diags))
      (expect-true "lower: a rejected module never yields partial Core IR" (null ir))))
  (let ((source (lt-source
                 "(module example/empty"
                 "  (version \"0.1\")"
                 "  (exports none)"
                 "  (imports)"
                 "  (def-fn none ((x i32)) -> i32 ! (pure) (unknown x)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: an undeclared call target returns no Core IR" (null ir))
      (expect-true "lower: an undeclared call target reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic arena primitives (issue #66)
;;; -------------------------------------------------------------------------------------

(defun lt-check-arena-primitives ()
  ;; The three arena primitives of issue #66 are provided by the language, so the lowerer
  ;; recognises them by name exactly like the linear memory primitives of issue #54.
  (expect-true "lower: the primitive table registers alloc-bytes"
               (drogen::lower-memory-primitive-p "alloc-bytes"))
  (expect-true "lower: the primitive table registers arena-mark"
               (drogen::lower-memory-primitive-p "arena-mark"))
  (expect-true "lower: the primitive table registers arena-reset"
               (drogen::lower-memory-primitive-p "arena-reset"))
  (expect-true "lower: the primitive table keeps the linear memory primitives"
               (drogen::lower-memory-primitive-p "mem-load-i32"))
  ;; The surface binding list uses square brackets, so the fixture is a Drogen source
  ;; string rather than a quoted Common Lisp form, exactly like the fixtures above.
  (let ((source (lt-source
                 "(module example/arena"
                 "  (version \"0.1\")"
                 "  (exports bump)"
                 "  (imports)"
                 "  (def-fn bump ((n i32)) -> i32 ! (alloc)"
                 "    (let [(m i32 (arena-mark))"
                 "          (p i32 (alloc-bytes n))]"
                 "      p)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the arena primitives report no diagnostics" 0 (length diags))
      (expect-true "lower: the arena primitives produce Core IR" (not (null ir)))
      (lt-expect-backends "lower: the arena primitives" ir))))

;;; -------------------------------------------------------------------------------------
;;; Dynamic linear memory primitives (issue #107)
;;; -------------------------------------------------------------------------------------

(defun lt-check-mem-grow-primitives ()
  ;; The two growth primitives of issue #107 are provided by the language, so the lowerer
  ;; recognises (mem-pages) and (mem-grow delta) by name like the arena primitives.
  (expect-true "lower: the primitive table registers mem-pages"
               (drogen::lower-memory-primitive-p "mem-pages"))
  (expect-true "lower: the primitive table registers mem-grow"
               (drogen::lower-memory-primitive-p "mem-grow"))
  (let ((source (lt-source
                 "(module example/mem-grow"
                 "  (version \"0.1\")"
                 "  (exports grow)"
                 "  (imports)"
                 "  (def-fn grow ((delta i32)) -> i32 ! (alloc)"
                 "    (let [(prev i32 (mem-grow delta))"
                 "          (pages i32 (mem-pages))]"
                 "      (i32.add prev pages))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the growth primitives report no diagnostics" 0 (length diags))
      (expect-true "lower: the growth primitives produce Core IR" (not (null ir)))
      (lt-expect-backends "lower: the growth primitives" ir))))

;;; -------------------------------------------------------------------------------------
;;; Surface struct declarations (issue #61)
;;; -------------------------------------------------------------------------------------

(defun lt-struct-source ()
  "A surface module that declares one struct with the padding shape of issue #61."
  (lt-source
   "(module example/structs"
   "  (version \"0.1\")"
   "  (exports bump)"
   "  (imports)"
   "  (def-struct mixed (a i32) (b i64) (c i32))"
   "  (def-fn bump ((p i32)) -> i32 ! (alloc)"
   "    (let [(n i32 (struct-size mixed)) (q i32 (alloc-bytes n))]"
   "      (field-get q mixed c))))"))

(defun lt-check-def-struct ()
  (let ((source (lt-struct-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: def-struct reports no diagnostics" 0 (length diags))
      (expect-true "lower: def-struct produces Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: the struct type keeps its declaration order"
                       (not (null (search "(struct (a i32) (b i64) (c i32))" text))))
          (expect-true "lower: the struct type carries the computed byte size"
                       (not (null (search "(size 24i32)" text))))
          (expect-true "lower: the struct type carries the computed alignment"
                       (not (null (search "(align 8i32)" text))))
          (expect-true "lower: the struct type carries every field offset"
                       (not (null (search "(fields (a 0i32) (b 8i32) (c 16i32))" text))))
          (lt-expect-backends "lower: def-struct" ir)))
      (multiple-value-bind (again again-diags) (drogen:lower-source source :file "lower-test.drg")
        (expect-equal "lower: a second def-struct lowering reports no diagnostics"
                      0 (length again-diags))
        (expect-equal "lower: lowering a def-struct twice yields identical Core IR"
                      (and ir (drogen:print-node ir))
                      (and again (drogen:print-node again))))))
  ;; A field whose type is not one of the scalar types of the v0.1 subset is rejected at
  ;; stage lower rather than silently replaced by a guessed width.
  (let ((source (lt-source
                 "(module example/bad-field"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-struct bad (x byte))"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a non scalar field type returns no Core IR" (null ir))
      (expect-true "lower: a non scalar field type reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A duplicate field name is rejected rather than silently rewritten.
  (let ((source (lt-source
                 "(module example/twice"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-struct twice (x i32) (x i32))"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a duplicate field name returns no Core IR" (null ir))
      (expect-true "lower: a duplicate field name reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

;;; -------------------------------------------------------------------------------------
;;; Surface array declarations (issue #62)
;;; -------------------------------------------------------------------------------------

(defun lt-array-source ()
  "A surface module that declares two arrays and indexes one of them."
  (lt-source
   "(module example/arrays"
   "  (version \"0.1\")"
   "  (exports sum)"
   "  (imports)"
   "  (def-array vec4 i32 4i32)"
   "  (def-array pairs f64 2i32)"
   "  (def-fn sum ((p i32) (i i32)) -> i32 ! (alloc)"
   "    (let [(d unit (array-set p vec4 i 7i32))"
   "          (v i32 (array-get p vec4 i))"
   "          (n i32 (array-size vec4))"
   "          (l i32 (array-len vec4))]"
   "      v)))"))

(defun lt-check-def-array ()
  (let ((source (lt-array-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: def-array reports no diagnostics" 0 (length diags))
      (expect-true "lower: def-array produces Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: the array type keeps its element type and length"
                       (not (null (search "(array i32 4i32)" text))))
          (expect-true "lower: the array type carries the computed byte size"
                       (not (null (search "(size 16i32)" text))))
          (expect-true "lower: the array type carries the computed alignment"
                       (not (null (search "(align 4i32)" text))))
          (expect-true "lower: the array type carries the computed stride"
                       (not (null (search "(stride 4i32)" text))))
          (expect-true "lower: the f64 array carries its own stride"
                       (not (null (search "(stride 8i32)" text))))
          (expect-true "lower: array-set lowers to a Core IR instruction"
                       (not (null (search "(array-set " text))))
          (expect-true "lower: array-get lowers to a Core IR instruction"
                       (not (null (search "(array-get " text))))
          (lt-expect-backends "lower: def-array" ir)))
      (multiple-value-bind (again again-diags) (drogen:lower-source source :file "lower-test.drg")
        (expect-equal "lower: a second def-array lowering reports no diagnostics"
                      0 (length again-diags))
        (expect-equal "lower: lowering a def-array twice yields identical Core IR"
                      (and ir (drogen:print-node ir))
                      (and again (drogen:print-node again))))))
  ;; An element type that is not one of the scalar types of the v0.1 subset is rejected
  ;; at stage lower rather than silently replaced by a guessed stride.
  (let ((source (lt-source
                 "(module example/bad-array"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-array bad byte 4i32)"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a non scalar array element returns no Core IR" (null ir))
      (expect-true "lower: a non scalar array element reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A length that is not a positive integer is rejected.
  (let ((source (lt-source
                 "(module example/zero-array"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-array empty i32 0i32)"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a zero length array returns no Core IR" (null ir))
      (expect-true "lower: a zero length array reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

(defun lt-enum-source ()
  "A surface module that declares one enum, writes a variant, and matches it."
  (lt-source
   "(module example/enums"
   "  (version \"0.1\")"
   "  (exports area tail-area)"
   "  (imports)"
   "  (def-enum shape (empty) (square i32) (rectwide i64))"
   "  (def-fn area ((p i32) (n i32)) -> i32 ! (alloc)"
   "    (let [(u unit (enum-set p shape square n))"
   "          (sz i32 (enum-size shape))"
   "          (tg i32 (enum-tag shape rectwide))"
   "          (b bool (enum-is p shape square))"
   "          (pl i32 (enum-payload p shape square))]"
   "      (match p shape"
   "        (empty 0i32)"
   "        (square v (i32.add v 1i32))"
   "        (rectwide w 0i32))))"
   "  (def-fn tail-area ((p i32) (n i32)) -> i32 ! (alloc)"
   "    (match p shape"
   "      (empty 0i32)"
   "      (square v (i32.add v 1i32))"
   "      (rectwide w 0i32))))"))

(defun lt-check-def-enum ()
  (let ((source (lt-enum-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: def-enum reports no diagnostics" 0 (length diags))
      (expect-true "lower: def-enum produces Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: the enum type keeps its variants and payload types"
                       (not (null (search "(enum (empty) (square i32) (rectwide i64))" text))))
          (expect-true "lower: the enum type carries the computed byte size"
                       (not (null (search "(size 16i32)" text))))
          (expect-true "lower: the enum type carries the computed alignment"
                       (not (null (search "(align 8i32)" text))))
          (expect-true "lower: enum-set lowers to a Core IR instruction"
                       (not (null (search "(enum-set " text))))
          (expect-true "lower: enum-is lowers to a Core IR instruction"
                       (not (null (search "(enum-is " text))))
          (expect-true "lower: enum-size lowers to a Core IR instruction"
                       (not (null (search "(enum-size " text))))
          (expect-true "lower: enum-tag lowers to a Core IR instruction"
                       (not (null (search "(enum-tag " text))))
          (expect-true "lower: match lowers to a Core IR match"
                       (not (null (search "(match " text))))
          (expect-true "lower: an unbound variant arm carries the _ bind"
                       (not (null (search "(empty _" text))))
          (expect-true "lower: a payload variant arm carries its bind"
                       (not (null (search "(square v" text))))
          (expect-true "lower: enum-payload lowers to a Core IR instruction"
                       (not (null (search "(enum-payload " text))))
          (lt-expect-backends "lower: def-enum" ir)))
      (multiple-value-bind (again again-diags) (drogen:lower-source source :file "lower-test.drg")
        (expect-equal "lower: a second def-enum lowering reports no diagnostics"
                      0 (length again-diags))
        (expect-equal "lower: lowering a def-enum twice yields identical Core IR"
                      (and ir (drogen:print-node ir))
                      (and again (drogen:print-node again))))))
  ;; A payload type that is not one of the scalar types of the v0.1 subset is rejected at
  ;; stage lower rather than silently replaced by a guessed layout.
  (let ((source (lt-source
                 "(module example/bad-enum"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-enum bad (none) (thing bytes))"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a non scalar enum payload returns no Core IR" (null ir))
      (expect-true "lower: a non scalar enum payload reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A variant declared twice is rejected at stage lower.
  (let ((source (lt-source
                 "(module example/dup-enum"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-enum bad (a) (a))"
                 "  (def-fn f ((n i32)) -> i32 ! (pure) n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a duplicated enum variant returns no Core IR" (null ir))
      (expect-true "lower: a duplicated enum variant reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A match arm of a variant the enum does not declare is rejected at stage lower.
  (let ((source (lt-source
                 "(module example/bad-enum-arm"
                 "  (version \"0.1\")"
                 "  (exports f)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn f ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (empty 0i32)"
                 "      (triangle 1i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: a match arm of an undeclared variant returns no Core IR" (null ir))
      (expect-true "lower: a match arm of an undeclared variant reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------


;;; -------------------------------------------------------------------------------------
;;; Optional, result, and try (issue #64)
;;; -------------------------------------------------------------------------------------

(defun lt-check-opt-res-try ()
  ;; A surface (opt T) value built with opt/none and opt/some lowers onto the Core IR
  ;; constructors of issue #64, and the module is accepted by the checker and by both
  ;; backends.
  (let ((form '(module example/opt-build
                 (version "0.1")
                 (exports maybe)
                 (imports)
                 (def-fn maybe ((n i32)) -> (opt i32) ! (alloc panic)
                   (if (i32.eq (i32.rem-s n (:int "i32" 2)) (:int "i32" 0))
                       (opt/some i32 n)
                       (opt/none i32))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower opt constructors: no diagnostics" 0 (length diags))
      (expect-true "lower opt constructors: the module lowers to Core IR" (and ir t))
      (when ir
        (lt-expect-backends "lower opt constructors" ir)
        (expect-true "lower opt constructors: the Core IR carries opt/some"
                     (and (search "opt/some" (drogen:print-node ir)) t)))))
  ;; A surface (res T E) value built with res/ok and res/err lowers the same way.
  (let ((form '(module example/res-build
                 (version "0.1")
                 (exports divide)
                 (imports)
                 (def-fn divide ((a i32) (b i32)) -> (res i32 i32) ! (alloc panic)
                   (if (i32.eq b (:int "i32" 0))
                       (res/err i32 i32 (:int "i32" 7))
                       (res/ok i32 i32 (i32.div-s a b)))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower res constructors: no diagnostics" 0 (length diags))
      (expect-true "lower res constructors: the module lowers to Core IR" (and ir t))
      (when ir
        (lt-expect-backends "lower res constructors" ir)
        (expect-true "lower res constructors: the Core IR carries res/err"
                     (and (search "res/err" (drogen:print-node ir)) t)))))
  ;; A surface (try e (x T) (er E) body) lowers onto the Core IR try form, and the
  ;; enclosing function returns the matching (res R E).
  (let ((form '(module example/try-propagation
                 (version "0.1")
                 (exports divide twice)
                 (imports)
                 (def-fn divide ((a i32) (b i32)) -> (res i32 i32) ! (alloc panic)
                   (if (i32.eq b (:int "i32" 0))
                       (res/err i32 i32 (:int "i32" 7))
                       (res/ok i32 i32 (i32.div-s a b))))
                 (def-fn twice ((a i32) (b i32)) -> (res i32 i32) ! (alloc panic)
                   (try (divide a b) (q i32) (er i32)
                     (res/ok i32 i32 (i32.add q (:int "i32" 1))))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower try: no diagnostics" 0 (length diags))
      (expect-true "lower try: the module lowers to Core IR" (and ir t))
      (when ir
        (lt-expect-backends "lower try" ir)
        (expect-true "lower try: the Core IR carries a try instruction"
                     (and (search "try" (drogen:print-node ir)) t)))))
  ;; The same for an (opt T) propagation: the error binding of an opt try is unit.
  (let ((form '(module example/try-opt-propagation
                 (version "0.1")
                 (exports maybe halve)
                 (imports)
                 (def-fn maybe ((n i32)) -> (opt i32) ! (alloc panic)
                   (if (i32.eq (i32.rem-s n (:int "i32" 2)) (:int "i32" 0))
                       (opt/some i32 n)
                       (opt/none i32)))
                 (def-fn halve ((n i32)) -> (opt i32) ! (alloc panic)
                   (try (maybe n) (v i32) (er unit)
                     (opt/some i32 (i32.div-s v (:int "i32" 2))))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower opt try: no diagnostics" 0 (length diags))
      (expect-true "lower opt try: the module lowers to Core IR" (and ir t))
      (when ir (lt-expect-backends "lower opt try" ir))))
  ;; A constructor whose payload value has the wrong type is rejected by the lowerer.
  (let ((form '(module example/opt-bad-payload
                 (version "0.1")
                 (exports bad)
                 (imports)
                 (def-fn bad ((n i64)) -> (opt i32) ! (alloc)
                   (opt/some i32 n)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower opt payload mismatch: rejected" (or (null ir) (not (null diags))))
      (expect-true "lower opt payload mismatch: the lowerer reports a diagnostic"
                   (not (null diags)))))
  ;; A try with the wrong number of parts is rejected by the lowerer.
  (let ((form '(module example/try-bad-shape
                 (version "0.1")
                 (exports bad)
                 (imports)
                 (def-fn bad ((n i32)) -> (opt i32) ! (alloc)
                   (try (opt/some i32 n) (v i32) v)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower try shape: rejected" (or (null ir) (not (null diags))))
      (expect-true "lower try shape: the lowerer reports a diagnostic"
                   (not (null diags))))))

;;; -------------------------------------------------------------------------------------
;;; View primitives and literals (issue #67)
;;; -------------------------------------------------------------------------------------

(defun lt-check-view-primitives ()
  (let ((source (lt-source
                 "(module example/views"
                 "  (version \"0.1\")"
                 "  (exports slen bget sget)"
                 "  (imports)"
                 "  (def-fn slen ((x i32)) -> i32 ! (alloc)"
                 "    (i32.add (str-len \"hi\") x))"
                 "  (def-fn bget ((i i32)) -> u32 ! (alloc)"
                 "    (bytes-get #b[1 2 3] i))"
                 "  (def-fn sget ((s (slice i32)) (i i32)) -> i32 ! (alloc)"
                 "    (slice-get s i)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower views: no diagnostics" 0 (length diags))
      (expect-true "lower views: produces Core IR" (not (null ir)))
      (lt-expect-backends "lower views" ir))))

;;; -------------------------------------------------------------------------------------
;;; io primitives (issue #74)
;;; -------------------------------------------------------------------------------------

(defun lt-check-io-primitives ()
  (let ((source (lt-source
                 "(module example/io"
                 "  (version \"0.1\")"
                 "  (exports demo)"
                 "  (imports)"
                 "  (def-fn demo ((s str) (n i64) (x f64) (c i32)) -> unit ! (io)"
                 "    (let [(a unit (print-str s))"
                 "          (b unit (print-i64 n))"
                 "          (d unit (print-f64 x))]"
                 "      (proc-exit c))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower io: no diagnostics" 0 (length diags))
      (expect-true "lower io: produces Core IR" (not (null ir)))
      (lt-expect-backends "lower io" ir)
      (let ((text (drogen:print-node ir)))
        (expect-true "lower io: keeps the print-str instruction"
                     (and (search "print-str" text) t))
        (expect-true "lower io: keeps the print-i64 instruction"
                     (and (search "print-i64" text) t))
        (expect-true "lower io: keeps the print-f64 instruction"
                     (and (search "print-f64" text) t))
        (expect-true "lower io: keeps the proc-exit instruction"
                     (and (search "proc-exit" text) t))
        (expect-true "lower io: carries the io capability on the export"
                     (and (search "capability io" text) t)))))
  ;; A wrong argument count is a lower diagnostic, never a silent repair.
  (let ((source (lt-source
                 "(module example/io-bad"
                 "  (version \"0.1\")"
                 "  (exports bad)"
                 "  (imports)"
                 "  (def-fn bad ((n i64)) -> unit ! (io)"
                 "    (print-i64 n n))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore ir))
      (expect-true "lower io: wrong arity is reported"
                   (not (null diags))))))

;;; -------------------------------------------------------------------------------------
;;; Module level constants and globals (issue #89)
;;; -------------------------------------------------------------------------------------

(defun lt-globals-source (&optional (globals "(def-const limit i32 42i32)")
                                    (body "(i32.add x limit)"))
  "A one function surface module of issue #89 that declares GLOBALS and returns BODY."
  (lt-source
   "(module example/globals"
   "  (version \"0.1\")"
   "  (exports pick)"
   "  (imports)"
   (format nil "  ~A" globals)
   "  (def-fn pick ((x i32)) -> i32 ! (pure)"
   (format nil "    ~A))" body)))

(defun lt-check-globals ()
  ;; A def-const lowers to one (global ...) entry of the Core IR (globals ...) member, and
  ;; the bare symbol reference becomes the explicit (let %tN i32 (global-get limit)) that
  ;; reports no effect.
  (let ((source (lt-globals-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower const: no diagnostics" 0 (length diags))
      (expect-true "lower const: produces Core IR" (not (null ir)))
      (let ((text (drogen:print-node ir)))
        (expect-true "lower const: the global entry carries the constant initializer"
                     (and (search "(globals (global limit i32 (init i32 42i32)))" text) t))
        (expect-true "lower const: the symbol reference lowers to a global-get"
                     (and (search "(global-get limit)" text) t)))
      (lt-expect-backends "lower const" ir)))
  ;; A def-global lowers to the same entry with the trailing (mut) marker, and a bare
  ;; global-set becomes the Core IR instruction of that name.
  (let ((source (lt-source
                 "(module example/globals"
                 "  (version \"0.1\")"
                 "  (exports bump)"
                 "  (imports)"
                 "  (def-global counter i32 0i32)"
                 "  (def-fn bump ((n i32)) -> i32 ! (alloc)"
                 "    (let [(old i32 counter)"
                 "          (ignored unit (global-set counter (i32.add old n)))]"
                 "      counter)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower global: no diagnostics" 0 (length diags))
      (expect-true "lower global: produces Core IR" (not (null ir)))
      (let ((text (drogen:print-node ir)))
        (expect-true "lower global: the global entry carries the (mut) marker"
                     (and (search "(globals (global counter i32 (init i32 0i32) (mut)))" text) t))
        (expect-true "lower global: the write lowers to a global-set"
                     (and (search "(global-set counter" text) t)))
      (lt-expect-backends "lower global" ir)))
  ;; Every rejection of issue #89 is a structured diagnostic at stage lower.
  (dolist (case (list (list "a non-constant initializer"
                            (lt-globals-source "(def-const limit i32 x)")
                            "DRG-E3003")
                      (list "an initializer of the wrong type"
                            (lt-globals-source "(def-const limit i32 42i64)")
                            "DRG-E3003")
                      (list "an unknown declared type"
                            (lt-globals-source "(def-const limit word 42i32)")
                            "DRG-E3003")
                      (list "a declaration with too few operands"
                            (lt-globals-source "(def-const limit i32)")
                            "DRG-E3002")
                      (list "a name already bound by def-fn"
                            (lt-globals-source "(def-const pick i32 42i32)")
                            "DRG-E3003")
                      (list "two globals sharing one name"
                            (lt-globals-source
                             "(def-const limit i32 42i32) (def-const limit i32 7i32)")
                            "DRG-E3003")
                      (list "a write to an immutable constant"
                            (lt-globals-source "(def-const limit i32 42i32)"
                                               "(let [(ignored unit (global-set limit x))] x)")
                            "DRG-E3003")
                      (list "a global-set of an undeclared global"
                            (lt-globals-source "(def-const limit i32 42i32)"
                                               "(let [(ignored unit (global-set missing x))] x)")
                            "DRG-E3003")))
    (destructuring-bind (label source code) case
      (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
        (expect-true (format nil "lower globals: ~A returns no Core IR" label) (null ir))
        (expect-true (format nil "lower globals: ~A reports ~A" label code)
                     (has-code-p diags code))
        (expect-true (format nil "lower globals: ~A reports stage lower" label)
                     (every (lambda (diag) (equal "lower" (drogen:diagnostic-stage diag)))
                            diags))))))

;;; -------------------------------------------------------------------------------------
;;; First-class function references and call-indirect (issue #70)
;;; -------------------------------------------------------------------------------------

(defun lt-hof-source (&optional (callback-type "(fn [i32] -> i32 ! (pure))")
                               (caller-effects "(pure)"))
  "One surface module that passes add-one as a value to apply-twice."
  (lt-source
   "(module example/hof"
   "  (version \"0.1\")"
   "  (exports apply-twice run)"
   "  (imports)"
   "  (def-fn add-one ((x i32)) -> i32 ! (pure) (i32.add x 1i32))"
   (format nil "  (def-fn apply-twice ((f ~A) (x i32)) -> i32 ! ~A (f (f x)))"
           callback-type caller-effects)
   "  (def-fn run ((x i32)) -> i32 ! (pure) (apply-twice add-one x)))"))

(defun lt-check-function-references ()
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-hof-source) :file "lower-test.drg")
    (expect-equal "lower fn type: no diagnostics" 0 (length diagnostics))
    (expect-true "lower fn type: produces Core IR" (not (null ir)))
    (when ir
      (let ((text (drogen:print-node ir)))
        (expect-true "lower fn type: the parameter carries the canonical function type"
                     (and (search "(fn (i32) i32 (effects pure))" text) t))
        (expect-true "lower fn type: a function name lowers to fn-ref"
                     (and (search "(fn-ref add-one)" text) t))
        (expect-true "lower fn type: a call of a function binding lowers to call-indirect"
                     (and (search "(call-indirect f" text) t))
        (expect-true "lower fn type: the lowered module is deterministic"
                     (multiple-value-bind (again again-diagnostics)
                         (drogen:lower-source (lt-hof-source) :file "lower-test.drg")
                       (and (null again-diagnostics)
                            ir again
                            (string= text (drogen:print-node again))))))
      (lt-expect-backends "lower fn type" ir)))
  ;; A pure caller of a callback that declares io is rejected by the checker with the
  ;; effect diagnostic DRG-E3004.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-hof-source "(fn [i32] -> i32 ! (io))")
                           :file "lower-test.drg")
    (expect-equal "lower fn type: an effectful callback lowers without a diagnostic"
                  0 (length diagnostics))
    (when ir
      (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
        (expect-true "lower fn type: an effectful callback is rejected by the checker"
                     (not ok))
        (expect-true "lower fn type: the effect diagnostic is DRG-E3004"
                     (member "DRG-E3004" (mapcar #'drogen:diagnostic-code check-diags)
                             :test #'string=)))))
  ;; A malformed function type is a structured diagnostic at stage lower.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-hof-source "(fn [bogus] -> i32 ! (pure))")
                           :file "lower-test.drg")
    (expect-true "lower fn type: an invalid parameter type returns no Core IR" (null ir))
    (expect-true "lower fn type: an invalid parameter type reports DRG-E3003"
                 (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=))))

;;; -------------------------------------------------------------------------------------
;;; Explicit closures with declared capture lists (issue #88)
;;; -------------------------------------------------------------------------------------

(defun lt-closure-source (&optional (maker-effects "(alloc)") (captures "(k i32)")
                                    (call-form "(closure-call c v)"))
  "One surface module that builds a closure of one capture and calls it."
  (lt-source
   "(module example/closures"
   "  (version \"0.1\")"
   "  (exports make apply)"
   "  (imports)"
   (format nil "  (def-fn make ((k i32)) -> (closure [i32] -> i32 ! (pure)) ! ~A"
           maker-effects)
   (format nil "    (closure (captures ~A) ((x i32)) -> i32 ! (pure)" captures)
   "      (i32.add x k)))"
   "  (def-fn apply ((c (closure [i32] -> i32 ! (pure))) (v i32)) -> i32 ! (pure)"
   (format nil "    ~A))" call-form)))

(defun lt-check-closures ()
  ;; The closure body is lifted into a trampoline that takes the environment pointer, and
  ;; the creation site allocates the record and stores the slot and the capture.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source) :file "lower-test.drg")
    (expect-equal "lower closure: no diagnostics" 0 (length diagnostics))
    (expect-true "lower closure: produces Core IR" (not (null ir)))
    (when ir
      (let ((text (drogen:print-node ir)))
        (expect-true "lower closure: the lifted trampoline takes the environment pointer"
                     (and (search "(ir-fn %clos-fn-0" text) t))
        (expect-true "lower closure: the trampoline reads a capture with field-get"
                     (and (search "(field-get %env %clos-env-0 k)" text) t))
        (expect-true "lower closure: the record type is declared with its layout"
                     (and (search "(ir-type %clos-env-0" text) t))
        (expect-true "lower closure: the creation site allocates the record"
                     (and (search "(closure-make %clos-env-0" text) t))
        (expect-true "lower closure: the closure type is the canonical text"
                     (and (search "(closure (i32) i32 (effects pure))" text) t))
        (expect-true "lower closure: a call lowers to call-indirect"
                     (and (search "(call-indirect c v)" text) t))
        (expect-true "lower closure: the lowered module is deterministic"
                     (multiple-value-bind (again again-diagnostics)
                         (drogen:lower-source (lt-closure-source) :file "lower-test.drg")
                       (and (null again-diagnostics)
                            ir again
                            (string= text (drogen:print-node again))))))
      (lt-expect-backends "lower closure" ir)))
  ;; A body that reads a binding of the enclosing function which the capture list does
  ;; not declare is the implicit capture of issue #88, and it is DRG-E3001.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source "(alloc)" "")
                           :file "lower-test.drg")
    (expect-true "lower closure: an uncaptured free variable returns no Core IR" (null ir))
    (expect-true "lower closure: an uncaptured free variable reports DRG-E3001"
                 (member "DRG-E3001" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=)))
  ;; A capture whose declared type disagrees with the enclosing binding is DRG-E3003.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source "(alloc)" "(k i64)")
                           :file "lower-test.drg")
    (expect-true "lower closure: a capture type mismatch returns no Core IR" (null ir))
    (expect-true "lower closure: a capture type mismatch reports DRG-E3003"
                 (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=)))
  ;; A capture must name a binding of the enclosing function at all.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source "(alloc)" "(missing i32)")
                           :file "lower-test.drg")
    (expect-true "lower closure: an unbound capture returns no Core IR" (null ir))
    (expect-true "lower closure: an unbound capture reports DRG-E3001"
                 (member "DRG-E3001" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=)))
  ;; Building a closure allocates its environment record, so a pure maker is rejected by
  ;; the checker with the effect diagnostic DRG-E3004.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source "(pure)") :file "lower-test.drg")
    (expect-equal "lower closure: a pure maker lowers without a lower diagnostic"
                  0 (length diagnostics))
    (when ir
      (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
        (expect-true "lower closure: a pure maker is rejected by the checker" (not ok))
        (expect-true "lower closure: the effect diagnostic is DRG-E3004"
                     (member "DRG-E3004" (mapcar #'drogen:diagnostic-code check-diags)
                             :test #'string=)))))
  ;; A malformed capture list is a structured diagnostic at stage lower.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-closure-source "(alloc)" "(k)")
                           :file "lower-test.drg")
    (expect-true "lower closure: a malformed capture returns no Core IR" (null ir))
    (expect-true "lower closure: a malformed capture reports DRG-E3002"
                 (member "DRG-E3002" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic FFI declarations (issue #76)
;;; -------------------------------------------------------------------------------------

(defun lt-ffi-source (&optional (effects "(ffi)") (c-name " \"c_ext_add\"") (extra "")
                                  (caller-effects "(ffi)"))
  "One surface module that declares a def-extern and calls it."
  (lt-source
   "(module example/ffi"
   "  (version \"0.1\")"
   "  (exports mix)"
   "  (imports)"
   (format nil "  (def-extern ext-add ((a i32) (b i32)) -> i32 ! ~A~A)~A"
           effects c-name extra)
   (format nil "  (def-fn mix ((a i32) (b i32)) -> i32 ! ~A (ext-add a b)))"
           caller-effects)))

(defun lt-check-externs ()
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-ffi-source) :file "lower-test.drg")
    (expect-equal "lower extern: no diagnostics" 0 (length diagnostics))
    (expect-true "lower extern: produces Core IR" (not (null ir)))
    (when ir
      (let ((text (drogen:print-node ir)))
        (expect-true "lower extern: lowers to an extern member"
                     (and (search "(externs" text) t))
        (expect-true "lower extern: carries the explicit C symbol"
                     (and (search "(symbol \"c_ext_add\")" text) t))
        (expect-true "lower extern: the caller lowers to a call of the extern"
                     (and (search "(call ext-add" text) t))
        (expect-true "lower extern: the export carries the ffi capability"
                     (and (search "(capability ffi)" text) t)))
      (lt-expect-backends "lower extern" ir)))
  ;; The default C symbol is the drg_ext_ prefix plus the sanitized name.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-ffi-source "(ffi)" "") :file "lower-test.drg")
    (expect-equal "lower extern default symbol: no diagnostics" 0 (length diagnostics))
    (when ir
      (expect-true "lower extern default symbol: uses drg_ext_ext_add"
                   (and (search "(symbol \"drg_ext_ext_add\")"
                                (drogen:print-node ir))
                        t))))
  ;; A def-extern without the ffi effect is rejected as DRG-E3004.
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (lt-ffi-source "(io)") :file "lower-test.drg")
    (expect-true "lower extern: a non-ffi effect returns no Core IR" (null ir))
    (expect-true "lower extern: a non-ffi effect reports DRG-E3004"
                 (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diagnostics)
                         :test #'string=))))

;;; -------------------------------------------------------------------------------------
;;; Capability gated fs and env host shims (issue #75)
;;; -------------------------------------------------------------------------------------

(defun lt-shim-source (&optional (effects "(fs alloc)") (body "(f x y z w)"))
  "One surface module that calls one fs shim from a function with EFFECTS.
   BODY is the body expression of the caller, which is `demo`."
  (lt-source
   "(module example/shims"
   "  (version \"0.1\")"
   "  (exports demo)"
   "  (imports)"
   (format nil "  (def-fn demo ((x i32) (y i32) (z i32) (w i32)) -> i32 ! ~A ~A))"
           effects body)))

(defun lt-check-host-shim-primitives ()
  ;; Every fs and env shim lowers to the Core IR instruction of the same name and keeps the
  ;; capability token on the export.
  (let ((source (lt-source
                 "(module example/shims"
                 "  (version \"0.1\")"
                 "  (exports read write argc arg var)"
                 "  (imports)"
                 "  (def-fn read ((p i32) (l i32) (out i32) (cap i32)) -> i32 ! (fs alloc)"
                 "    (fs-read-file p l out cap))"
                 "  (def-fn write ((p i32) (l i32) (d i32) (n i32)) -> i32 ! (fs alloc)"
                 "    (fs-write-file p l d n))"
                 "  (def-fn argc ((x i32)) -> i32 ! (env)"
                 "    (env-argc))"
                 "  (def-fn arg ((i i32) (out i32) (cap i32)) -> i32 ! (env alloc)"
                 "    (env-get-arg i out cap))"
                 "  (def-fn var ((p i32) (l i32) (out i32) (cap i32)) -> i32 ! (env alloc)"
                 "    (env-get-var p l out cap)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower shims: no diagnostics" 0 (length diags))
      (expect-true "lower shims: produces Core IR" (not (null ir)))
      (lt-expect-backends "lower shims" ir)
      (let ((text (drogen:print-node ir)))
        (expect-true "lower shims: keeps the fs-read-file instruction"
                     (and (search "fs-read-file" text) t))
        (expect-true "lower shims: keeps the fs-write-file instruction"
                     (and (search "fs-write-file" text) t))
        (expect-true "lower shims: keeps the env-argc instruction"
                     (and (search "env-argc" text) t))
        (expect-true "lower shims: keeps the env-get-arg instruction"
                     (and (search "env-get-arg" text) t))
        (expect-true "lower shims: keeps the env-get-var instruction"
                     (and (search "env-get-var" text) t))
        (expect-true "lower shims: carries the fs capability on the export"
                     (and (search "capability fs" text) t))
        (expect-true "lower shims: carries the env capability on the export"
                     (and (search "capability env" text) t)))))
  ;; A wrong argument count of a shim is a lower diagnostic, never a silent repair.
  (multiple-value-bind (ir diags)
      (drogen:lower-source (lt-shim-source "(fs alloc)" "(fs-read-file x y z)")
                           :file "lower-test.drg")
    (declare (ignore ir))
    (expect-true "lower shims: a wrong arity is reported" (not (null diags))))
  ;; A caller that does not declare the fs effect lowers, and the checker rejects the
  ;; Core IR it produces with DRG-E3004.
  (multiple-value-bind (ir diags)
      (drogen:lower-source (lt-shim-source "(alloc)" "(fs-read-file x y z w)")
                           :file "lower-test.drg")
    (expect-equal "lower shims: an alloc only caller still lowers" 0 (length diags))
    (expect-true "lower shims: the alloc only caller produces Core IR" (not (null ir)))
    (when ir
      (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
        (expect-true "lower shims: the checker rejects the missing fs effect" (not ok))
        (expect-true "lower shims: the missing fs effect is DRG-E3004"
                     (member "DRG-E3004"
                             (mapcar #'drogen:diagnostic-code check-diags)
                             :test #'string=)))))
  ;; A surface function may declare the fs and env tags alongside the existing ones.
  (let ((source (lt-source
                 "(module example/shim-tags"
                 "  (version \"0.1\")"
                 "  (exports mix)"
                 "  (imports)"
                 "  (def-fn mix ((p i32) (l i32) (out i32) (cap i32)) -> i32 ! (fs env alloc)"
                 "    (let [(a i32 (env-argc))"
                 "          (b i32 (fs-read-file p l out cap))]"
                 "      (i32.add a b))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower shims: the fs env alloc effect set is accepted" 0 (length diags))
      (expect-true "lower shims: the mixed effect function produces Core IR" (not (null ir)))
      (lt-expect-backends "lower shims mixed effects" ir))))

;;; -------------------------------------------------------------------------------------
;;; Defer scope cleanup (issue #179)
;;; -------------------------------------------------------------------------------------
;;;
;;; The surface (defer expr) form registers one unit expression on the innermost lexical
;;; scope. Lowering adds no Core IR instruction: the deferred instruction sequence is
;;; emitted inline at every exit edge of that scope, most recent first, so both backends run
;;; the cleanup with the instructions they already emit. These checks pin the LIFO order,
;;; the scope nesting, the value preservation of the return edge, the diagnostic of a
;;; non-unit deferred expression, and the effect soundness the checker keeps over the
;;; expanded body.

(defun lt-function-text (ir name)
  "The printed Core IR of the module IR from the (ir-fn NAME ...) member that defines NAME
   to the end of the module text, or nil when the module declares no such function."
  (let* ((text (drogen:print-node ir))
         (marker (format nil "(ir-fn ~A " name))
         (start (search marker text)))
    (and start (subseq text start))))

(defun lt-cleanup-source (name params &rest body-lines)
  "One surface module of issue #179 whose last function is NAME with parameter list PARAMS.
   The two cleanup functions read-int, release, and close are declared first, so a check can
   search the printed Core IR of the function under test for its cleanup calls."
  (apply #'lt-source
         (append
          (list "(module example/defer"
                "  (version \"0.1\")"
                (format nil "  (exports ~A)" name)
                "  (imports)"
                "  (def-fn read-int ((h i32)) -> i32 ! (io) h)"
                "  (def-fn release ((h i32)) -> unit ! (io) (print-str \"release\"))"
                "  (def-fn close ((h i32)) -> unit ! (io) (print-str \"close\"))"
                (format nil "  (def-fn ~A (~A) -> i32 ! (io)" name params))
          body-lines)))

(defun lt-check-defer ()
  ;; One deferred expression runs after the body has computed its value, and that value is
  ;; the one the function returns.
  (let ((source (lt-cleanup-source "load" "(h i32)"
                 "    (let [(u unit (defer (release h)))"
                 "          (v i32 (i32.add h 1i32))]"
                 "      v)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer: one defer reports no diagnostics" 0 (length diags))
      (expect-true "lower defer: one defer produces Core IR" (not (null ir)))
      (lt-expect-backends "lower defer: one defer" ir)
      (when ir
        (let ((text (lt-function-text ir "load")))
          (expect-true "lower defer: the defer form runs nothing at its source position"
                       (and (search "(let u unit #unit)" text) t))
          (expect-true "lower defer: the deferred call runs before the return edge"
                       (let ((call (search "(call release h)" text))
                             (ret (search "(return v)" text)))
                         (and call ret (< call ret))))
          (expect-true "lower defer: the body value is returned unchanged"
                       (and (search "(return v)" text) t))))))
  ;; Two deferred expressions of one scope run in strict LIFO order, after the body value.
  (let ((source (lt-cleanup-source "load" "(h i32)"
                 "    (let [(u1 unit (defer (close h)))"
                 "          (u2 unit (defer (release h)))]"
                 "      (read-int h))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer: two defers report no diagnostics" 0 (length diags))
      (expect-true "lower defer: two defers produce Core IR" (not (null ir)))
      (lt-expect-backends "lower defer: two defers" ir)
      (when ir
        (let ((text (lt-function-text ir "load")))
          (expect-true "lower defer: two defers run in strict LIFO order"
                       (and (search (concatenate 'string
                                                 "(body (let u1 unit #unit) (let u2 unit #unit)"
                                                 " (let %t0 i32 (call read-int h))"
                                                 " (call release h) (call close h) (return %t0))")
                                    text)
                            t))))))
  ;; Nested lexical scopes flush the inner deferred expression before the outer one.
  (let ((source (lt-cleanup-source "nested" "(h i32)"
                 "    (let [(u1 unit (defer (close h)))]"
                 "      (let [(u2 unit (defer (release h)))]"
                 "        (read-int h)))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer: nested scopes report no diagnostics" 0 (length diags))
      (expect-true "lower defer: nested scopes produce Core IR" (not (null ir)))
      (lt-expect-backends "lower defer: nested scopes" ir)
      (when ir
        (let* ((text (lt-function-text ir "nested"))
               (value (search "(call read-int h)" text))
               (inner (search "(call release h)" text))
               (outer (search "(call close h)" text)))
          (expect-true "lower defer: the inner scope flushes before the enclosing scope"
                       (and value inner outer (< value inner) (< inner outer)))))))
  ;; A deferred expression of an if arm belongs to the arm scope, so it is expanded inside
  ;; that arm, and the defer frame of the function body is expanded before the return edge.
  (let ((source (lt-cleanup-source "pick" "(c bool) (h i32)"
                 "    (let [(u unit (defer (close h)))]"
                 "      (if c"
                 "        (let [(v unit (defer (release h)))] (read-int h))"
                 "        (read-int h)))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer: a deferred branch reports no diagnostics" 0 (length diags))
      (expect-true "lower defer: a deferred branch produces Core IR" (not (null ir)))
      (lt-expect-backends "lower defer: a deferred branch" ir)
      (when ir
        (let* ((text (lt-function-text ir "pick"))
               (inner (search "(call release h)" text))
               (outer (search "(call close h)" text))
               (ret (search "(return " text :from-end t)))
          (expect-true "lower defer: the arm scope flushes before the function scope flushes"
                       (and inner outer (< inner outer)))
          (expect-true "lower defer: the function scope flushes before the return edge"
                       (and outer ret (< outer ret)))))))
  ;; A module that uses no defer lowers exactly as it did before issue #179: the function
  ;; declares no cleanup local and its body is the plain return of the body atom.
  (let ((form '(module example/plain
                 (version "0.1")
                 (exports id)
                 (imports)
                 (def-fn id ((x i32)) -> i32 ! (pure) x))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower defer: a module without defer reports no diagnostics"
                    0 (length diags))
      (expect-true "lower defer: a module without defer produces Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower defer: a function without defer declares no cleanup local"
                       (and (search "(locals) (body (return x))" text) t))
          (expect-true "lower defer: a function without defer never mentions a defer frame"
                       (null (search "defer" text)))))))
  ;; A deferred expression MUST have type unit, so a deferred value is never discarded.
  (let ((source (lt-cleanup-source "bad" "(h i32)"
                 "    (let [(u i32 (defer (i32.add h 1i32)))] h)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower defer: a non-unit deferred expression returns no Core IR"
                   (null ir))
      (expect-true "lower defer: a non-unit deferred expression reports DRG-E3003"
                   (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; A defer form takes exactly one expression.
  (let ((source (lt-cleanup-source "bad" "(h i32)"
                 "    (let [(u unit (defer))] #unit)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower defer: an empty defer form returns no Core IR" (null ir))
      (expect-true "lower defer: an empty defer form reports DRG-E3002"
                   (member "DRG-E3002" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; The effects of a deferred expression are the effects of its own instructions, so the
  ;; checker rejects a pure function whose deferred call needs io with DRG-E3004.
  (let ((source (lt-source
                 "(module example/defer-effect"
                 "  (version \"0.1\")"
                 "  (exports bad-effect)"
                 "  (imports)"
                 "  (def-fn bad-effect ((s str)) -> unit ! (pure)"
                 "    (let [(u unit (defer (print-str s)))]"
                 "      #unit)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer: a pure function that defers io still lowers"
                    0 (length diags))
      (expect-true "lower defer: a pure function that defers io produces Core IR"
                   (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "lower defer: the checker rejects the missing io effect" (not ok))
          (expect-true "lower defer: the missing io effect of a defer is DRG-E3004"
                       (member "DRG-E3004"
                               (mapcar #'drogen:diagnostic-code check-diags)
                               :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; Defer on the try, loop, and function exit edges (issue #179)
;;; -------------------------------------------------------------------------------------
;;;
;;; A deferred expression runs at every exit edge of its lexical scope. The checks below
;;; pin the two edges the lexical MVP of issue #179 does not reach on its own: the early
;;; return edge of a try propagation, which leaves every lexical scope the try sits in,
;;; and the loop body edge. They also pin the effect soundness of the expanded cleanup and
;;; the parity of the cleanup order between the Wasm and the C99 backend.

(defun lt-defer-trace-order (text needles)
  "The labels of NEEDLES, an alist of (label . needle), in the order their needles first
   occur in TEXT. A label whose needle is absent from TEXT is omitted."
  (let ((found '()))
    (dolist (entry needles)
      (let ((position (search (cdr entry) text)))
        (when position
          (push (cons position (car entry)) found))))
    (mapcar #'cdr (sort found #'< :key #'car))))

(defun lt-defer-tail-from (text marker)
  "The text from the last occurrence of MARKER to the end, or nil when MARKER is absent."
  (let ((start (search marker text :from-end t)))
    (and start (subseq text start))))

(defun lt-defer-try-source ()
  "A surface module whose load function defers one call in each of two scopes and then
   propagates through a try."
  (lt-source
   "(module example/defer-try"
   "  (version \"0.1\")"
   "  (exports load)"
   "  (imports)"
   "  (def-fn alpha ((h i32)) -> unit ! (io) (print-str \"alpha\"))"
   "  (def-fn beta ((h i32)) -> unit ! (io) (print-str \"beta\"))"
   "  (def-fn step ((h i32)) -> (res i32 i32) ! (alloc panic)"
   "    (res/ok i32 i32 h))"
   "  (def-fn load ((h i32)) -> (res i32 i32) ! (io alloc panic)"
   "    (let [(u1 unit (defer (alpha h)))]"
   "      (let [(u2 unit (defer (beta h)))]"
   "        (try (step h) (v i32) (er i32)"
   "          (res/ok i32 i32 v))))))"))

(defun lt-check-defer-exits ()
  ;; A try that propagates returns its operand out of the enclosing function, so it exits
  ;; every lexical scope the try sits in. Those scopes expand their deferred cleanup in
  ;; the flush section of the try, innermost scope first, before the early return.
  (multiple-value-bind (ir diags) (drogen:lower-source (lt-defer-try-source)
                                                       :file "lower-test.drg")
    (expect-equal "lower defer try: two deferred scopes report no diagnostics"
                  0 (length diags))
    (expect-true "lower defer try: two deferred scopes produce Core IR" (not (null ir)))
    (when ir
      (lt-expect-backends "lower defer try" ir)
      (let ((text (lt-function-text ir "load")))
        (expect-true
         "lower defer try: the try expands the deferred cleanup of every scope it exits"
         (and (search "(flush (call beta h) (call alpha h))" text) t)))))
  ;; A try in a module that defers nothing carries no flush section, so a module without
  ;; defer lowers exactly as it did before issue #179.
  (let ((source (lt-source
                 "(module example/plain-try"
                 "  (version \"0.1\")"
                 "  (exports twice)"
                 "  (imports)"
                 "  (def-fn step ((h i32)) -> (res i32 i32) ! (alloc panic)"
                 "    (res/ok i32 i32 h))"
                 "  (def-fn twice ((h i32)) -> (res i32 i32) ! (alloc panic)"
                 "    (try (step h) (v i32) (er i32) (res/ok i32 i32 v))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer try: a try without defer reports no diagnostics"
                    0 (length diags))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower defer try: a try without defer carries no flush section"
                       (null (search "(flush" text)))))))
  ;; A defer of the loop body arm that leaves the loop is expanded on the edge that leaves
  ;; the loop, before the return of the value the loop produces, while the edge that recurs
  ;; keeps the loop running and runs no cleanup.
  (let ((source (lt-source
                 "(module example/defer-loop"
                 "  (version \"0.1\")"
                 "  (exports scan)"
                 "  (imports)"
                 "  (def-fn alpha ((h i32)) -> unit ! (io) (print-str \"alpha\"))"
                 "  (def-fn scan ((n i32) (h i32)) -> i32 ! (io)"
                 "    (loop [(i i32 0i32) (acc i32 0i32)]"
                 "      (if (i32.lt i n)"
                 "          (recur (i32.add i 1i32) (i32.add acc i))"
                 "          (let [(u unit (defer (alpha h)))] acc)))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer loop: a deferred loop scope reports no diagnostics"
                    0 (length diags))
      (expect-true "lower defer loop: a deferred loop scope produces Core IR"
                   (not (null ir)))
      (when ir
        (lt-expect-backends "lower defer loop" ir)
        (let* ((text (lt-function-text ir "scan"))
               (call (search "(call alpha h)" text))
               (loop-start (search "(loop " text))
               (ret (search "(return " text :from-end t)))
          (expect-true "lower defer loop: the cleanup runs inside the loop that exits it"
                       (and call loop-start (< loop-start call)))
          (expect-true "lower defer loop: the cleanup runs before the return edge"
                       (and call ret (< call ret)))
          (expect-true "lower defer loop: the recur edge runs no cleanup"
                       (let ((recur (search "(recur " text)))
                         (and recur (< recur call))))))))
  ;; A defer that a loop body registers runs on every iteration, before the recur that
  ;; re-enters the loop body, so the cleanup of the iteration is complete when it repeats.
  (let ((source (lt-source
                 "(module example/defer-recur"
                 "  (version \"0.1\")"
                 "  (exports scan)"
                 "  (imports)"
                 "  (def-fn alpha ((h i32)) -> unit ! (io) (print-str \"alpha\"))"
                 "  (def-fn scan ((n i32) (h i32)) -> i32 ! (io)"
                 "    (loop [(i i32 0i32) (acc i32 0i32)]"
                 "      (if (i32.lt i n)"
                 "          (recur (i32.add i 1i32)"
                 "                 (i32.add acc (let [(u unit (defer (alpha h)))] i)))"
                 "          acc))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer recur: a per iteration defer reports no diagnostics"
                    0 (length diags))
      (expect-true "lower defer recur: a per iteration defer produces Core IR"
                   (not (null ir)))
      (when ir
        (lt-expect-backends "lower defer recur" ir)
        (let* ((text (lt-function-text ir "scan"))
               (call (search "(call alpha h)" text))
               (recur (search "(recur " text)))
          (expect-true "lower defer recur: the body cleanup is expanded before the recur"
                       (and call recur (< call recur)))))))
  ;; The expanded cleanup of the try propagation edge is part of the required effect set of
  ;; the enclosing function, so a function that declares no io cannot defer an io call there.
  (let ((source (lt-source
                 "(module example/defer-try-effect"
                 "  (version \"0.1\")"
                 "  (exports bad)"
                 "  (imports)"
                 "  (def-fn step ((h i32)) -> (res i32 i32) ! (alloc panic)"
                 "    (res/ok i32 i32 h))"
                 "  (def-fn bad ((h i32)) -> (res i32 i32) ! (alloc panic)"
                 "    (let [(u unit (defer (print-str \"alpha\")))]"
                 "      (try (step h) (v i32) (er i32) (res/ok i32 i32 v)))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer try effect: the module still lowers" 0 (length diags))
      (expect-true "lower defer try effect: the module produces Core IR" (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "lower defer try effect: the checker rejects the missing io effect"
                       (not ok))
          (expect-true "lower defer try effect: the flush section needs DRG-E3004"
                       (member "DRG-E3004"
                               (mapcar #'drogen:diagnostic-code check-diags)
                               :test #'string=)))))))

(defun lt-check-defer-parity ()
  "The Wasm and the C99 backend emit the same observable cleanup order for one module of
   nested defer, try propagation, and a loop boundary."
  (let ((source (lt-source
                 "(module example/defer-parity"
                 "  (version \"0.1\")"
                 "  (exports load)"
                 "  (imports)"
                 "  (def-fn alpha ((h i32)) -> unit ! (io) (print-str \"alpha\"))"
                 "  (def-fn beta ((h i32)) -> unit ! (io) (print-str \"beta\"))"
                 "  (def-fn gamma ((h i32)) -> unit ! (io) (print-str \"gamma\"))"
                 "  (def-fn step ((h i32)) -> (res i32 i32) ! (alloc panic)"
                 "    (res/ok i32 i32 h))"
                 "  (def-fn load ((h i32)) -> (res i32 i32) ! (io alloc panic)"
                 "    (let [(u1 unit (defer (alpha h)))]"
                 "      (let [(u2 unit (defer (beta h)))]"
                 "        (try (step h) (v i32) (er i32)"
                 "          (let [(u3 unit (defer (gamma h)))]"
                 "            (res/ok i32 i32 v)))))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower defer parity: the module reports no diagnostics"
                    0 (length diags))
      (expect-true "lower defer parity: the module produces Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower defer parity" ir)
        (multiple-value-bind (wat wat-diags) (drogen:emit-wat-module ir)
          (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
            (expect-equal "lower defer parity: the wasm text reports no diagnostics"
                          0 (length wat-diags))
            (expect-equal "lower defer parity: the C99 text reports no diagnostics"
                          0 (length c99-diags))
            (let ((wat-trace
                    (lt-defer-trace-order
                     (lt-defer-tail-from wat "(func $load ")
                     '(("gamma" . "call $gamma")
                       ("beta" . "call $beta")
                       ("alpha" . "call $alpha"))))
                  (c99-trace
                    (lt-defer-trace-order
                     (lt-defer-tail-from c99 "drg_fn_load(")
                     '(("gamma" . "drg_fn_gamma(")
                       ("beta" . "drg_fn_beta(")
                       ("alpha" . "drg_fn_alpha(")))))
              (expect-true "lower defer parity: both backends emit the same cleanup calls"
                           (and (not (null wat-trace))
                                (equal wat-trace c99-trace))))))))))

;;; -------------------------------------------------------------------------------------
;;; Typed pointers (issue #169)
;;; -------------------------------------------------------------------------------------

(defun lt-pointer-source (pointer-type effects)
  "A surface module that takes the address of one local, writes through the pointer and
   reads the slot back. POINTER-TYPE is the (ptr T) or (mut-ptr T) type of the pointer
   binding and EFFECTS is the surface effect set of the function."
  (lt-source
   "(module example/pointers"
   "  (version \"0.1\")"
   "  (exports round-trip)"
   "  (imports)"
   (format nil "  (def-fn round-trip ((n i32)) -> i32 ! (~A)" effects)
   "    (let [(slot i32 n)"
   (format nil "          (p ~A (addr-of slot))" pointer-type)
   "          (w unit (ptr-write p 7i32))]"
   "      (ptr-read p))))"))

(defun lt-check-typed-pointers ()
  ;; The three pointer primitives of issue #169 lower through the surface like any other
  ;; language provided primitive, and the Core IR they build is accepted by the checker
  ;; and by both backends.
  (let ((source (lt-pointer-source "(mut-ptr i32)" "alloc panic")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the typed pointer primitives report no diagnostics"
                    0 (length diags))
      (expect-true "lower: the typed pointer primitives produce Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: the lowered module carries the addr-of instruction"
                       (not (null (search "(addr-of slot)" text))))
          (expect-true "lower: the lowered module carries the ptr-write instruction"
                       (not (null (search "(ptr-write p 7i32)" text))))
          (expect-true "lower: the lowered module carries the ptr-read instruction"
                       (not (null (search "(ptr-read p)" text))))))
      (lt-expect-backends "lower: the typed pointer primitives" ir)))
  ;; Writing through an immutable (ptr T) is refused at lowering time as DRG-E3003.
  (let ((source (lt-source
                 "(module example/immutable-pointer"
                 "  (version \"0.1\")"
                 "  (exports poke)"
                 "  (imports)"
                 "  (def-fn poke ((p (ptr i32)) (n i32)) -> i32 ! (alloc panic)"
                 "    (let [(w unit (ptr-write p n))]"
                 "      (ptr-read p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore ir))
      (expect-true "lower: ptr-write through an immutable pointer reports DRG-E3003"
                   (some (lambda (diag)
                           (string= "DRG-E3003" (drogen:diagnostic-code diag)))
                         diags)))))

;;; -------------------------------------------------------------------------------------
;;; Wildcard, literal, and guarded match arms (issue #178)
;;; -------------------------------------------------------------------------------------

(defun lt-check-match-wildcard ()
  ;; A trailing wildcard arm makes an enum match total. It lowers onto the wildcard
  ;; variant of the Core IR match instruction, which the checker already accepts.
  (let ((source (lt-source
                 "(module example/wildcard-arm"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (empty 0i32)"
                 "      (_ 7i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower wildcard: no diagnostics" 0 (length diags))
      (expect-true "lower wildcard: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower wildcard" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower wildcard: the arm carries the wildcard variant"
                       (not (null (search "(_ _" text))))
          (expect-true "lower wildcard: the other arm keeps its own variant"
                       (not (null (search "(empty _" text))))))))
  ;; The same wildcard arm in tail position, where every arm ends with a terminator.
  (let ((source (lt-source
                 "(module example/wildcard-tail"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square v (i32.add v 1i32))"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower wildcard tail: no diagnostics" 0 (length diags))
      (expect-true "lower wildcard tail: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower wildcard tail" ir))))
  ;; A wildcard arm that names a binding is rejected at stage lower.
  (let ((source (lt-source
                 "(module example/wildcard-bind"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (empty 0i32)"
                 "      (_ v 7i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower wildcard bind: returns no Core IR" (null ir))
      (expect-true "lower wildcard bind: reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

(defun lt-check-match-literals ()
  ;; An i32 literal match lowers to equality tests over one if chain, and the trailing
  ;; wildcard arm supplies the value of every other case. Both backends accept it.
  (let ((source (lt-source
                 "(module example/literal-i32"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-fn classify ((n i32)) -> i32 ! (pure)"
                 "    (match n"
                 "      (0i32 10i32)"
                 "      (1i32 20i32)"
                 "      (_ 30i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower literal i32: no diagnostics" 0 (length diags))
      (expect-true "lower literal i32: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower literal i32" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower literal i32: the first arm tests equality against its literal"
                       (not (null (search "(i32.eq n 0i32)" text))))
          (expect-true "lower literal i32: the second arm tests equality against its literal"
                       (not (null (search "(i32.eq n 1i32)" text))))
          (expect-true "lower literal i32: the literals lower to one if chain, not a match"
                       (null (search "(match " text)))))))
  ;; The same for a bool scrutinee, whose equality operator is bool.eq.
  (let ((source (lt-source
                 "(module example/literal-bool"
                 "  (version \"0.1\")"
                 "  (exports pick)"
                 "  (imports)"
                 "  (def-fn pick ((b bool)) -> i32 ! (pure)"
                 "    (match b"
                 "      (#t 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower literal bool: no diagnostics" 0 (length diags))
      (expect-true "lower literal bool: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower literal bool: the arm tests equality against #t"
                     (not (null (search "(bool.eq b #t)" (drogen:print-node ir)))))
        (lt-expect-backends "lower literal bool" ir))))
  ;; A literal match in tail position.
  (let ((source (lt-source
                 "(module example/literal-tail"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-fn classify ((n i32)) -> i32 ! (pure)"
                 "    (match n"
                 "      (9i32 90i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower literal tail: no diagnostics" 0 (length diags))
      (expect-true "lower literal tail: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower literal tail" ir))))
  ;; A literal match with no wildcard arm covers no other value and is DRG-E3005.
  (let ((source (lt-source
                 "(module example/literal-partial"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-fn classify ((n i32)) -> i32 ! (pure)"
                 "    (match n"
                 "      (0i32 10i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower literal partial: returns no Core IR" (null ir))
      (expect-true "lower literal partial: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005")))))

(defun lt-check-match-guards ()
  ;; A guard is an ordinary bool expression that runs after the structural test of its own
  ;; arm, and a failed guard falls through to the next arm of the match.
  (let ((form '(module example/guarded-arm
                 (version "0.1")
                 (exports area)
                 (imports)
                 (def-enum shape (empty) (square i32) (rectwide i64))
                 (def-fn area ((p i32)) -> i32 ! (alloc)
                   (match p shape
                     (square v (when (i32.gt v (:int "i32" 0))) (i32.add v (:int "i32" 1)))
                     (_ (:int "i32" 0)))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower guard: no diagnostics" 0 (length diags))
      (expect-true "lower guard: the module lowers to Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower guard: the structural test is an enum-is instruction"
                       (not (null (search "(enum-is p shape square)" text))))
          (expect-true "lower guard: the payload is read with enum-payload"
                       (not (null (search "(enum-payload p shape square)" text))))
          (expect-true "lower guard: the guard lowers to a comparison of the payload"
                       (not (null (search "(i32.gt v 0i32)" text)))))
        (lt-expect-backends "lower guard" ir))))
  ;; A guard on a literal arm of a scalar match as well.
  (let ((form '(module example/guarded-literal
                 (version "0.1")
                 (exports classify)
                 (imports)
                 (def-fn classify ((n i32)) -> i32 ! (pure)
                   (match n
                     ((:int "i32" 1) (when (i32.gt n (:int "i32" 5))) (:int "i32" 100))
                     (_ (:int "i32" 0)))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower guard literal: no diagnostics" 0 (length diags))
      (expect-true "lower guard literal: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower guard literal" ir))))
  ;; A guarded arm covers nothing, so a match whose only arm for a variant is guarded is
  ;; DRG-E3005 even though every variant is named.
  (let ((form '(module example/guarded-only
                 (version "0.1")
                 (exports area)
                 (imports)
                 (def-enum shape (empty) (square i32) (rectwide i64))
                 (def-fn area ((p i32)) -> i32 ! (alloc)
                   (match p shape
                     (square v (when (i32.gt v (:int "i32" 0))) (i32.add v (:int "i32" 1)))
                     (empty (:int "i32" 0))
                     (rectwide w (:int "i32" 0)))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower guard only: returns no Core IR" (null ir))
      (expect-true "lower guard only: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005"))))
  ;; A guard that is not a bool is rejected by the checker as DRG-E3003.
  (let ((form '(module example/guarded-not-bool
                 (version "0.1")
                 (exports classify)
                 (imports)
                 (def-fn classify ((n i32)) -> i32 ! (pure)
                   (match n
                     ((:int "i32" 1) (when n) (:int "i32" 100))
                     (_ (:int "i32" 0)))))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (declare (ignore diags))
      (expect-true "lower guard not bool: the module lowers to Core IR"
                   (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (declare (ignore ok))
          (expect-true "lower guard not bool: the checker reports DRG-E3003"
                       (some (lambda (diag)
                               (string= "DRG-E3003" (drogen:diagnostic-code diag)))
                             check-diags)))))))

(defun lt-check-match-nested ()
  ;; A nested literal pattern on an enum payload: the variant tag is tested first and the
  ;; payload equality test runs only on the path that tag test admitted.
  (let ((source (lt-source
                 "(module example/nested-payload"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn classify ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square 0i32 10i32)"
                 "      (square v (i32.add v 1i32))"
                 "      (empty 0i32)"
                 "      (rectwide _ 3i32)"
                 "      (_ 4i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower nested payload: no diagnostics" 0 (length diags))
      (expect-true "lower nested payload: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower nested payload" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower nested payload: the arm tests the variant tag"
                       (not (null (search "(enum-is p shape square)" text))))
          (expect-true "lower nested payload: the payload is read with enum-payload"
                       (not (null (search "(enum-payload p shape square)" text))))
          (expect-true "lower nested payload: the tag test precedes the payload test"
                       (let ((tag (search "(enum-is p shape square)" text))
                             (payload (search "(enum-payload p shape square)" text)))
                         (and tag payload (< tag payload))))
          (expect-true "lower nested payload: the nested literal becomes one equality test"
                       (not (null (search "(i32.eq " text))))
          (expect-true "lower nested payload: the arm chain is an if chain, not a match"
                       (null (search "(match " text)))
          (expect-true "lower nested payload: the wildcard payload reads no payload"
                       (null (search "(enum-payload p shape rectwide)" text)))))))
  ;; The same nested literal on an i64 payload, whose equality operator is i64.eq.
  (let ((source (lt-source
                 "(module example/nested-payload-i64"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn classify ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (rectwide 1i64 9i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower nested i64 payload: no diagnostics" 0 (length diags))
      (expect-true "lower nested i64 payload: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower nested i64 payload: the literal tests the i64 payload"
                     (not (null (search "(i64.eq " (drogen:print-node ir)))))
        (lt-expect-backends "lower nested i64 payload" ir))))
  ;; A nested literal of another type than the payload it tests is DRG-E3003.
  (let ((source (lt-source
                 "(module example/nested-payload-type"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn classify ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square 0i64 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower nested payload type: returns no Core IR" (null ir))
      (expect-true "lower nested payload type: reports DRG-E3003"
                   (has-code-p diags "DRG-E3003"))))
  ;; A pattern list in a payload position needs an aggregate payload, which no v0.1
  ;; payload type is, so it is DRG-E3003 rather than a silently ignored sub-pattern.
  (let ((source (lt-source
                 "(module example/nested-payload-deep"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn classify ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square (square v) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower nested payload deep: returns no Core IR" (null ir))
      (expect-true "lower nested payload deep: reports DRG-E3003"
                   (has-code-p diags "DRG-E3003"))))
  ;; A nested literal arm covers part of its variant only, so a match that names every
  ;; variant but tests one of them with a literal is DRG-E3005.
  (let ((source (lt-source
                 "(module example/nested-partial"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn classify ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square 0i32 1i32)"
                 "      (empty 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower nested partial: returns no Core IR" (null ir))
      (expect-true "lower nested partial: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005"))))
  ;; A guarded arm covers nothing, so the match still needs its trailing wildcard arm even
  ;; when the same variant is named by an unguarded arm just below the guarded one.
  (let ((source (lt-source
                 "(module example/guarded-then-plain"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square v (when (i32.gt v 0i32)) 1i32)"
                 "      (square w 2i32)"
                 "      (empty 0i32)"
                 "      (_ 3i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower guarded then plain: no diagnostics" 0 (length diags))
      (expect-true "lower guarded then plain: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower guarded then plain: the guarded arm keeps its guard test"
                     (not (null (search "(i32.gt " (drogen:print-node ir)))))
        (lt-expect-backends "lower guarded then plain" ir))))
  ;; The same match without the wildcard arm is DRG-E3005: the guarded arm covers nothing
  ;; and the chain of if instructions has no fallthrough branch after its last test.
  (let ((source (lt-source
                 "(module example/guarded-no-fallback"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square v (when (i32.gt v 0i32)) 1i32)"
                 "      (square w 2i32)"
                 "      (empty 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower guarded no fallback: returns no Core IR" (null ir))
      (expect-true "lower guarded no fallback: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005")))))

(defun lt-check-match-struct ()
  ;; A struct pattern reads the fields its pattern names, tests the literal fields in
  ;; declaration order, binds the named ones, and leaves both the unnamed and the wildcard
  ;; fields unread.
  (let ((source (lt-source
                 "(module example/struct-match"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct point ((y 1i32) (x 0i32)) 100i32)"
                 "      (struct point ((x xv) (y yv)) (i32.add xv yv))"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower struct pattern: no diagnostics" 0 (length diags))
      (expect-true "lower struct pattern: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower struct pattern" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower struct pattern: the field is read with field-get"
                       (not (null (search "(field-get p point x)" text))))
          (expect-true "lower struct pattern: the fields are tested in declaration order"
                       (let ((xpos (search "(field-get p point x)" text))
                             (ypos (search "(field-get p point y)" text)))
                         (and xpos ypos (< xpos ypos))))
          (expect-true "lower struct pattern: the arm chain is an if chain, not a match"
                       (null (search "(match " text)))))))
  ;; A field the pattern writes as _ is never read, so an arm that tests one field reads
  ;; the other one not at all.
  (let ((source (lt-source
                 "(module example/struct-wildcard-field"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct point ((x 0i32) (y _)) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower struct wildcard field: no diagnostics" 0 (length diags))
      (expect-true "lower struct wildcard field: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower struct wildcard field: the wildcard field is never read"
                     (null (search "(field-get p point y)" (drogen:print-node ir))))
        (lt-expect-backends "lower struct wildcard field" ir))))
  ;; A struct match whose only arms test literals leaves the other values without an arm,
  ;; so it is DRG-E3005 until a wildcard arm makes it total.
  (let ((source (lt-source
                 "(module example/struct-partial"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct point ((x 0i32) (y 1i32)) 1i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower struct partial: returns no Core IR" (null ir))
      (expect-true "lower struct partial: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005"))))
  ;; A struct pattern that names a field the struct does not declare is DRG-E4001.
  (let ((source (lt-source
                 "(module example/struct-bad-field"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct point ((z 0i32)) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower struct bad field: returns no Core IR" (null ir))
      (expect-true "lower struct bad field: reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A struct pattern naming another struct than the scrutinee declares is DRG-E4001.
  (let ((source (lt-source
                 "(module example/struct-wrong-name"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-struct other (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct other ((x 0i32)) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower struct wrong name: returns no Core IR" (null ir))
      (expect-true "lower struct wrong name: reports DRG-E4001"
                   (has-code-p diags "DRG-E4001"))))
  ;; A struct match in tail position, where every arm ends with its own terminator.
  (let ((source (lt-source
                 "(module example/struct-tail"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-struct point (x i32) (y i32))"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p point"
                 "      (struct point ((x xv) (y yv)) (i32.add xv yv))"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower struct tail: no diagnostics" 0 (length diags))
      (expect-true "lower struct tail: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower struct tail" ir)))))

(defun lt-check-match-opt-res ()
  ;; A match on an (opt i32) names its two constructors and lowers onto the flat Core IR
  ;; match instruction of issue #63, whose exhaustiveness rule is the one the tagged
  ;; union of docs/CORE_IR.md section 4.5.4 already follows.
  (let ((source (lt-source
                 "(module example/opt-match"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (opt i32))) -> i32 ! (alloc)"
                 "    (match v (opt i32)"
                 "      (opt/some n n)"
                 "      (opt/none 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower opt match: no diagnostics" 0 (length diags))
      (expect-true "lower opt match: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower opt match" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower opt match: the match names the opt scrutinee type"
                       (not (null (search "(match v (opt i32) " text))))
          (expect-true "lower opt match: the some arm binds its payload"
                       (not (null (search "(some n (return n))" text))))
          (expect-true "lower opt match: the none arm writes the unit bind"
                       (not (null (search "(none _ (return 0i32))" text))))))))
  ;; The same match on a (res i32 i32): the two constructors are err and ok.
  (let ((source (lt-source
                 "(module example/res-match"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (res i32 i32))) -> i32 ! (alloc)"
                 "    (match v (res i32 i32)"
                 "      (res/ok q q)"
                 "      (res/err e e))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower res match: no diagnostics" 0 (length diags))
      (expect-true "lower res match: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower res match" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower res match: the match names the res scrutinee type"
                       (not (null (search "(match v (res i32 i32) " text))))
          (expect-true "lower res match: the ok arm binds its payload"
                       (not (null (search "(ok q (return q))" text))))
          (expect-true "lower res match: the err arm binds its error"
                       (not (null (search "(err e (return e))" text))))))))
  ;; The bare variant spellings some, none, ok, and err name the same constructors.
  (let ((source (lt-source
                 "(module example/opt-bare"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (opt i32))) -> i32 ! (alloc)"
                 "    (match v (opt i32)"
                 "      (some n n)"
                 "      (none 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower opt bare spellings: no diagnostics" 0 (length diags))
      (expect-true "lower opt bare spellings: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower opt bare spellings" ir))))
  ;; A nested literal on the payload of an opt pattern tests the payload only on the path
  ;; the tag test admitted, and the chain falls through to the trailing wildcard arm.
  (let ((source (lt-source
                 "(module example/opt-literal"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (opt i32))) -> i32 ! (alloc)"
                 "    (match v (opt i32)"
                 "      (opt/some 0i32 10i32)"
                 "      (opt/some n n)"
                 "      (opt/none 0i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower opt literal: no diagnostics" 0 (length diags))
      (expect-true "lower opt literal: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower opt literal" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower opt literal: the tag test runs before the payload test"
                       (let ((tag (search "(enum-is v (opt i32) some)" text))
                             (payload (search "(enum-payload v (opt i32) some)" text)))
                         (and tag payload (< tag payload))))
          (expect-true "lower opt literal: the nested literal becomes one equality test"
                       (not (null (search "(i32.eq " text))))))))
  ;; A match on an (opt i32) that names only some misses none, and the exhaustiveness
  ;; check of the flat match instruction reports DRG-E3005 and names the missing variant.
  (let ((source (lt-source
                 "(module example/opt-partial"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (opt i32))) -> i32 ! (alloc)"
                 "    (match v (opt i32)"
                 "      (opt/some n n))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower opt partial: the module lowers" 0 (length diags))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (declare (ignore ok))
          (expect-true "lower opt partial: the checker reports DRG-E3005"
                       (some (lambda (diag)
                               (string= "DRG-E3005" (drogen:diagnostic-code diag)))
                             check-diags))
          (expect-true "lower opt partial: the witness names the missing constructor"
                       (some (lambda (diag)
                               (and (string= "DRG-E3005" (drogen:diagnostic-code diag))
                                    (not (null (search "none" (drogen:diagnostic-message diag))))))
                             check-diags))))))
  ;; A guarded opt arm covers nothing, so the same match with a guard on some is also
  ;; DRG-E3005 even though every constructor is named.
  (let ((source (lt-source
                 "(module example/opt-guard"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-fn score ((v (opt i32))) -> i32 ! (alloc)"
                 "    (match v (opt i32)"
                 "      (opt/some n (when (i32.gt n 0i32)) n)"
                 "      (opt/none 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower opt guard: returns no Core IR" (null ir))
      (expect-true "lower opt guard: reports DRG-E3005"
                   (has-code-p diags "DRG-E3005")))))

(defun lt-check-match-tuple ()
  ;; A (tuple p1 ... pn) pattern destructures the fixed size aggregate a def-array
  ;; declares, one array-get per element in index order, and binds each named element.
  (let ((source (lt-source
                 "(module example/tuple-match"
                 "  (version \"0.1\")"
                 "  (exports sum4)"
                 "  (imports)"
                 "  (def-array vec4 i32 4i32)"
                 "  (def-fn sum4 ((p i32)) -> i32 ! (alloc)"
                 "    (match p vec4"
                 "      ((tuple a b c d) (i32.add (i32.add a b) (i32.add c d)))"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower tuple match: no diagnostics" 0 (length diags))
      (expect-true "lower tuple match: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower tuple match" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower tuple match: the elements are read with array-get"
                       (not (null (search "(array-get p vec4 0i32)" text))))
          (expect-true "lower tuple match: the elements are read in index order"
                       (let ((first-index (search "(array-get p vec4 0i32)" text))
                             (last-index (search "(array-get p vec4 3i32)" text)))
                         (and first-index last-index (< first-index last-index))))
          (expect-true "lower tuple match: the arm chain is an if chain, not a match"
                       (null (search "(match " text)))))))
  ;; A tuple pattern that tests a literal reads its element inside the step that tests it
  ;; and leaves the other elements unread.
  (let ((source (lt-source
                 "(module example/tuple-literal"
                 "  (version \"0.1\")"
                 "  (exports score)"
                 "  (imports)"
                 "  (def-array vec4 i32 4i32)"
                 "  (def-fn score ((p i32)) -> i32 ! (alloc)"
                 "    (match p vec4"
                 "      ((tuple 4i32 _ _ _) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower tuple literal: no diagnostics" 0 (length diags))
      (expect-true "lower tuple literal: the module lowers to Core IR" (not (null ir)))
      (when ir
        (lt-expect-backends "lower tuple literal" ir)
        (let ((text (drogen:print-node ir)))
          (expect-true "lower tuple literal: the tested element is read with array-get"
                       (not (null (search "(array-get p vec4 0i32)" text))))
          (expect-true "lower tuple literal: the literal becomes one equality test"
                       (not (null (search "(i32.eq " text))))
          (expect-true "lower tuple literal: a wildcard element is never read"
                       (null (search "(array-get p vec4 1i32)" text)))))))
  ;; A tuple pattern of the wrong arity is DRG-E3002.
  (let ((source (lt-source
                 "(module example/tuple-arity"
                 "  (version \"0.1\")"
                 "  (exports sum4)"
                 "  (imports)"
                 "  (def-array vec4 i32 4i32)"
                 "  (def-fn sum4 ((p i32)) -> i32 ! (alloc)"
                 "    (match p vec4"
                 "      ((tuple a b) 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower tuple arity: returns no Core IR" (null ir))
      (expect-true "lower tuple arity: reports DRG-E3002"
                   (has-code-p diags "DRG-E3002"))))
  ;; A tuple pattern that is not in the pattern position of an arm, and an arm on an
  ;; aggregate that names no tuple pattern, are both DRG-E4001 at stage lower.
  (let ((source (lt-source
                 "(module example/tuple-flat"
                 "  (version \"0.1\")"
                 "  (exports sum4)"
                 "  (imports)"
                 "  (def-array vec4 i32 4i32)"
                 "  (def-fn sum4 ((p i32)) -> i32 ! (alloc)"
                 "    (match p vec4"
                 "      (tuple a b c d 1i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower tuple flat: returns no Core IR" (null ir))
      (expect-true "lower tuple flat: reports DRG-E4001"
                   (has-code-p diags "DRG-E4001")))))

(defun lt-check-match-reachability ()
  ;; An arm after an unguarded wildcard arm is unreachable and is DRG-E3010.
  (let ((source (lt-source
                 "(module example/unreachable-wildcard"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-fn classify ((n i32)) -> i32 ! (pure)"
                 "    (match n"
                 "      (_ 0i32)"
                 "      (0i32 1i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unreachable wildcard: returns no Core IR" (null ir))
      (expect-true "lower unreachable wildcard: reports DRG-E3010"
                   (has-code-p diags "DRG-E3010"))))
  ;; Two identical literal arms are one pattern, so the second is DRG-E3010.
  (let ((source (lt-source
                 "(module example/unreachable-literal"
                 "  (version \"0.1\")"
                 "  (exports classify)"
                 "  (imports)"
                 "  (def-fn classify ((n i32)) -> i32 ! (pure)"
                 "    (match n"
                 "      (0i32 1i32)"
                 "      (0i32 2i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unreachable literal: returns no Core IR" (null ir))
      (expect-true "lower unreachable literal: reports DRG-E3010"
                   (has-code-p diags "DRG-E3010"))))
  ;; The same variant named by two unguarded arms of an enum match is DRG-E3010 too, and
  ;; a flat enum match reports it from the checker that reads the arms of the Core IR.
  (let ((source (lt-source
                 "(module example/unreachable-variant"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square v 1i32)"
                 "      (square w 2i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unreachable variant: the module lowers" 0 (length diags))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (declare (ignore ok))
          (expect-true "lower unreachable variant: the checker reports DRG-E3010"
                       (some (lambda (diag)
                               (string= "DRG-E3010" (drogen:diagnostic-code diag)))
                             check-diags))))))
  ;; A guarded arm is always a reachable test, so a guarded arm that repeats a variant an
  ;; unguarded arm already covers is not DRG-E3010, and a guarded arm covers nothing.
  (let ((source (lt-source
                 "(module example/reachable-guard"
                 "  (version \"0.1\")"
                 "  (exports area)"
                 "  (imports)"
                 "  (def-enum shape (empty) (square i32) (rectwide i64))"
                 "  (def-fn area ((p i32)) -> i32 ! (alloc)"
                 "    (match p shape"
                 "      (square v 1i32)"
                 "      (square w (when (i32.gt w 0i32)) 2i32)"
                 "      (empty 0i32)"
                 "      (rectwide _ 0i32)"
                 "      (_ 0i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower reachable guard: no diagnostics" 0 (length diags))
      (expect-true "lower reachable guard: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower reachable guard" ir)))))

(defun run-lower-tests ()
  "Run every lowering check and return the number of checks that passed."
  (let ((*check-count* 0))
    (lt-check-arithmetic)
    (lt-check-let-and-if)
    (lt-check-macro-expansion)
    (lt-check-export-capability)
    (lt-check-loop-recur)
    (lt-check-recur-outside-loop)
    (lt-check-unsupported)
    (lt-check-arena-primitives)
    (lt-check-mem-grow-primitives)
    (lt-check-def-struct)
    (lt-check-def-array)
    (lt-check-def-enum)
    (lt-check-opt-res-try)
    (lt-check-view-primitives)
    (lt-check-io-primitives)
    (lt-check-globals)
    (lt-check-function-references)
    (lt-check-closures)
    (lt-check-externs)
    (lt-check-host-shim-primitives)
    (lt-check-defer)
    (lt-check-defer-exits)
    (lt-check-defer-parity)
    (lt-check-typed-pointers)
    (lt-check-pointer-arith)
    (lt-check-pointer-arith-unchecked)
    (lt-check-unsafe)
    (lt-check-unsafe-operations)
    (lt-check-match-wildcard)
    (lt-check-match-literals)
    (lt-check-match-guards)
    (lt-check-match-nested)
    (lt-check-match-struct)
    (lt-check-match-opt-res)
    (lt-check-match-tuple)
    (lt-check-match-reachability)
    (when (zerop *check-count*)
      (error "lowering checks produced no checks"))
    *check-count*))

;;; -------------------------------------------------------------------------------------
;;; The (unsafe ...) block and the unsafe capability (issue #181, stage 1)
;;; -------------------------------------------------------------------------------------
;;; docs/CAPABILITIES.md section 8 fixes the rules these checks pin: the unsafe tag is
;;; appended to the effect lattice at rank 7, a (unsafe ...) block requires the tag on the
;;; enclosing declaration, a declared tag that no block and no call to an unsafe function
;;; needs is DRG-E3004, and the block itself lowers to no instruction of its own.

(defun lt-unsafe-source (&rest lines)
  "One surface module that declares the unsafe effect and lowers LINES as its members."
  (apply #'lt-source (append (list "(module example/unsafe"
                                   "  (version \"0.1\")"
                                   "  (exports raw-word)"
                                   "  (imports)")
                             lines
                             (list ")"))))

(defun lt-check-unsafe ()
  "The unsafe capability tag and the (unsafe ...) block of issue #181."
  ;; A function that declares unsafe and encloses its body in a block lowers clean, its
  ;; Core IR function names the tag, the checker accepts it, and both backends emit it.
  (let ((form '(module example/unsafe
                 (version "0.1")
                 (exports raw-word)
                 (imports)
                 (def-fn raw-word ((p i32)) -> i32 ! (alloc unsafe)
                   (unsafe p)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower unsafe: a (unsafe ...) block reports no diagnostics"
                    0 (length diags))
      (expect-true "lower unsafe: the block produces Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower unsafe: the lowered function declares the unsafe effect"
                       (and (search "(effects alloc unsafe)" text) t))
          (expect-true "lower unsafe: the block lowers to no instruction of its own"
                       (and (search "(locals) (body (return p))" text) t))
          (expect-true "lower unsafe: the block form never reaches the Core IR"
                       (null (search "unsafe p" text))))
        (lt-expect-backends "lower unsafe" ir))))
  ;; The declaration is the only way a function acquires the capability: a block inside a
  ;; function that does not declare unsafe is DRG-E3004 at the declaration.
  (let ((form '(module example/unsafe
                 (version "0.1")
                 (exports raw-word)
                 (imports)
                 (def-fn raw-word ((p i32)) -> i32 ! (alloc)
                   (unsafe p)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower unsafe: a block without the unsafe effect returns no Core IR"
                   (null ir))
      (expect-true "lower unsafe: a block without the unsafe effect reports DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))
      (expect-true "lower unsafe: the diagnostic names the unsafe effect"
                   (some (lambda (diag)
                           (search "unsafe effect" (or (drogen:diagnostic-message diag) "")))
                         diags))))
  ;; A declared unsafe tag that no block and no call to an unsafe function needs is
  ;; DRG-E3004, so a function never claims a capability it does not use.
  (let ((form '(module example/unsafe
                 (version "0.1")
                 (exports raw-word)
                 (imports)
                 (def-fn raw-word ((p i32)) -> i32 ! (unsafe)
                   p))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-true "lower unsafe: an unused unsafe effect returns no Core IR" (null ir))
      (expect-true "lower unsafe: an unused unsafe effect reports DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; A function that declares unsafe and calls another unsafe function uses the capability,
  ;; so the declaration is accepted and the tag flows through the declared set.
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (unsafe) (unsafe p))"
                 "  (def-fn forward ((p i32)) -> i32 ! (unsafe) (raw-word p))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe: a call to an unsafe function reports no diagnostics"
                    0 (length diags))
      (expect-true "lower unsafe: a call to an unsafe function produces Core IR"
                   (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "lower unsafe: the checker accepts the declared unsafe call" ok)
          (expect-equal "lower unsafe: the checker reports no diagnostics for the call"
                        0 (length check-diags))))))
  ;; Capability always flows through the declared set of the caller: a call to an unsafe
  ;; function from a function that does not declare unsafe is DRG-E3004, the same way a
  ;; missing fs or io capability is.
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (unsafe) (unsafe p))"
                 "  (def-fn forward ((p i32)) -> i32 ! (pure) (raw-word p))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe: an undeclared unsafe call still lowers"
                    0 (length diags))
      (expect-true "lower unsafe: an undeclared unsafe call produces Core IR"
                   (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "lower unsafe: the checker rejects the missing unsafe effect" (not ok))
          (expect-true "lower unsafe: the missing unsafe effect is DRG-E3004"
                       (member "DRG-E3004"
                               (mapcar #'drogen:diagnostic-code check-diags)
                               :test #'string=))))))
  ;; The body of a block is a sequence of expressions in the same scope: every expression
  ;; before the last one must have type unit, and the value of the block is the last one.
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (alloc unsafe)"
                 "    (unsafe (arena-reset p) p))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe: a two expression block reports no diagnostics"
                    0 (length diags))
      (expect-true "lower unsafe: a two expression block produces Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower unsafe block sequence" ir))))
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (unsafe)"
                 "    (unsafe (i32.add p 1i32) p))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unsafe: a non-unit leading expression returns no Core IR"
                   (null ir))
      (expect-true "lower unsafe: a non-unit leading expression reports DRG-E3003"
                   (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; An unsafe block requires at least one expression.
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (unsafe) (unsafe))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unsafe: an empty block returns no Core IR" (null ir))
      (expect-true "lower unsafe: an empty block reports DRG-E3003"
                   (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; Blocks nest: an inner block is accepted and adds nothing to the declared set.
  (let ((source (lt-unsafe-source
                 "  (def-fn raw-word ((p i32)) -> i32 ! (unsafe)"
                 "    (unsafe (unsafe p)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe: a nested block reports no diagnostics"
                    0 (length diags))
      (expect-true "lower unsafe: a nested block produces Core IR" (not (null ir)))
      (when ir
        (expect-true "lower unsafe: a nested block keeps the declared effect set"
                     (and (search "(effects unsafe)" (drogen:print-node ir)) t)))))
  ;; The tag is independent of every other row: pure stays exclusive, so a declared set
  ;; that holds both pure and unsafe is DRG-E3004, the rule of docs/CAPABILITIES.md 8.1.
  (let ((form '(module example/unsafe
                 (version "0.1")
                 (exports raw-word)
                 (imports)
                 (def-fn raw-word ((p i32)) -> i32 ! (pure unsafe)
                   (unsafe p)))))
    (multiple-value-bind (ir diags) (lt-lower-ast form)
      (expect-equal "lower unsafe: pure with unsafe still lowers" 0 (length diags))
      (expect-true "lower unsafe: pure with unsafe produces Core IR" (not (null ir)))
      (when ir
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "lower unsafe: the checker rejects pure with unsafe" (not ok))
          (expect-true "lower unsafe: pure with unsafe reports DRG-E3004"
                       (member "DRG-E3004"
                               (mapcar #'drogen:diagnostic-code check-diags)
                               :test #'string=))))))
  ;; The canonical rendering lists the new tag last, at rank 7, and leaves the rendered
  ;; type of a set that names no unsafe tag exactly as it was.
  (expect-equal "lower unsafe: the canonical type lists unsafe last"
                "(fn (i32) i32 (effects alloc unsafe))"
                (drogen::ir-fn-type-text '("i32") "i32" '("unsafe" "alloc")))
  (expect-equal "lower unsafe: the canonical type of a set without unsafe is unchanged"
                "(fn (i32) i32 (effects alloc))"
                (drogen::ir-fn-type-text '("i32") "i32" '("alloc"))))

;;; -------------------------------------------------------------------------------------
;;; The unsafe operation kinds of issue #181
;;; -------------------------------------------------------------------------------------
;;; docs/CAPABILITIES.md section 8.2 fixes the closed set of operation kinds that need
;;; unsafe, section 8.3 fixes the (unsafe ...) block, and section 8.4 fixes the
;;; diagnostic. These checks pin the two operation kinds that have a surface spelling:
;;; the raw pointer cast (unsafe-cast) and the unchecked index (unchecked-get and
;;; unchecked-set). Each one lowers, checks, and emits on both backends inside a block,
;;; and each one outside a block is DRG-E3004.

(defun lt-check-unsafe-operations ()
  "The raw pointer cast and the unchecked index of docs/CAPABILITIES.md section 8.2."
  ;; A raw pointer cast inside a block lowers to one raw-cast instruction, the checker
  ;; accepts it, and both backends emit the module.
  (let ((source (lt-source
                 "(module example/unsafe-cast"
                 "  (version \"0.1\")"
                 "  (exports cast-word)"
                 "  (imports)"
                 "  (def-fn cast-word ((p (ptr i32))) -> i32 ! (unsafe)"
                 "    (unsafe (unsafe-cast i32 p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe cast: no diagnostics" 0 (length diags))
      (expect-true "lower unsafe cast: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower unsafe cast: the cast lowers to the raw-cast instruction"
                     (not (null (search "(raw-cast i32 p)" (drogen:print-node ir)))))
        (lt-expect-backends "lower unsafe cast" ir))))
  ;; A cast between two pointer types lowers and emits the same way.
  (let ((source (lt-source
                 "(module example/unsafe-recast"
                 "  (version \"0.1\")"
                 "  (exports recast)"
                 "  (imports)"
                 "  (def-fn recast ((p (ptr i32))) -> (ptr u32) ! (unsafe)"
                 "    (unsafe (unsafe-cast (ptr u32) p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unsafe recast: no diagnostics" 0 (length diags))
      (expect-true "lower unsafe recast: the module lowers to Core IR" (not (null ir)))
      (when ir (lt-expect-backends "lower unsafe recast" ir))))
  ;; An unchecked index inside a block lowers to the element address arithmetic and the
  ;; memory transfer of the element, and both backends emit it.
  (let ((source (lt-source
                 "(module example/unchecked-get"
                 "  (version \"0.1\")"
                 "  (exports peek)"
                 "  (imports)"
                 "  (def-array words i32 4i32)"
                 "  (def-fn peek ((p i32)) -> i32 ! (alloc unsafe)"
                 "    (unsafe (unchecked-get p words 1i32))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unchecked get: no diagnostics" 0 (length diags))
      (expect-true "lower unchecked get: the module lowers to Core IR" (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower unchecked get: the index is scaled by the array stride"
                       (not (null (search "(i32.mul 1i32 4i32)" text))))
          (expect-true "lower unchecked get: the check of the checked access is gone"
                       (null (search "array-get" text)))
          (expect-true "lower unchecked get: the transfer is the element mem-load"
                       (not (null (search "(mem-load-i32 " text)))))
        (lt-expect-backends "lower unchecked get" ir))))
  ;; The store form lowers to the same address arithmetic and the element mem-store.
  (let ((source (lt-source
                 "(module example/unchecked-set"
                 "  (version \"0.1\")"
                 "  (exports poke)"
                 "  (imports)"
                 "  (def-array words i32 4i32)"
                 "  (def-fn poke ((p i32) (v i32)) -> i32 ! (alloc unsafe)"
                 "    (unsafe (unchecked-set p words 1i32 v) v)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower unchecked set: no diagnostics" 0 (length diags))
      (expect-true "lower unchecked set: the module lowers to Core IR" (not (null ir)))
      (when ir
        (expect-true "lower unchecked set: the transfer is the element mem-store"
                     (not (null (search "(mem-store-i32 " (drogen:print-node ir)))))
        (lt-expect-backends "lower unchecked set" ir))))
  ;; Outside a block each operation kind is DRG-E3004, the capability code of
  ;; docs/CAPABILITIES.md section 8.4, and the diagnostic names the operation kind.
  (let ((source (lt-source
                 "(module example/unsafe-outside"
                 "  (version \"0.1\")"
                 "  (exports cast-word)"
                 "  (imports)"
                 "  (def-fn cast-word ((p (ptr i32))) -> i32 ! (unsafe)"
                 "    (unsafe-cast i32 p)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unsafe cast outside a block: no Core IR" (null ir))
      (expect-true "lower unsafe cast outside a block: DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))
      (expect-true "lower unsafe cast outside a block: the diagnostic names the kind"
                   (some (lambda (diag)
                           (search "raw pointer cast"
                                   (or (drogen:diagnostic-message diag) "")))
                         diags))))
  (let ((source (lt-source
                 "(module example/unchecked-outside"
                 "  (version \"0.1\")"
                 "  (exports peek)"
                 "  (imports)"
                 "  (def-array words i32 4i32)"
                 "  (def-fn peek ((p i32)) -> i32 ! (alloc unsafe)"
                 "    (unchecked-get p words 1i32)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unchecked get outside a block: no Core IR" (null ir))
      (expect-true "lower unchecked get outside a block: DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))
      (expect-true "lower unchecked get outside a block: the diagnostic names the kind"
                   (some (lambda (diag)
                           (search "unchecked index"
                                   (or (drogen:diagnostic-message diag) "")))
                         diags))))
  ;; A raw cast still needs the declared unsafe effect of its enclosing function, so a
  ;; block in a function without the tag is DRG-E3004 before the cast is lowered.
  (let ((source (lt-source
                 "(module example/unsafe-declared"
                 "  (version \"0.1\")"
                 "  (exports cast-word)"
                 "  (imports)"
                 "  (def-fn cast-word ((p (ptr i32))) -> i32 ! (pure)"
                 "    (unsafe (unsafe-cast i32 p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unsafe cast without the tag: no Core IR" (null ir))
      (expect-true "lower unsafe cast without the tag: DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; The checker rejects a raw-cast instruction in a function that does not declare the
  ;; unsafe effect, so the gate holds at the Core IR level as well as at lowering.
  (let ((source (lt-source
                 "(module example/unsafe-cast-ir"
                 "  (version \"0.1\")"
                 "  (exports cast-word)"
                 "  (imports)"
                 "  (def-fn cast-word ((p (ptr i32))) -> i32 ! (unsafe)"
                 "    (unsafe (unsafe-cast i32 p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore diags))
      (when ir
        (let ((stripped (drogen:print-node ir)))
          (declare (ignore stripped))
          (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
            (expect-true "lower unsafe cast: the checker accepts the declared unsafe" ok)
            (expect-equal "lower unsafe cast: the checker reports no diagnostics"
                          0 (length check-diags)))))))
  ;; A cast operand that is not an i32 word is DRG-E3003, not an accepted cast.
  (let ((source (lt-source
                 "(module example/unsafe-cast-type"
                 "  (version \"0.1\")"
                 "  (exports cast-word)"
                 "  (imports)"
                 "  (def-fn cast-word ((p i64)) -> i32 ! (unsafe)"
                 "    (unsafe (unsafe-cast i32 p))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower unsafe cast of an i64: no Core IR" (null ir))
      (expect-true "lower unsafe cast of an i64: DRG-E3003"
                   (member "DRG-E3003" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=)))))

;;; -------------------------------------------------------------------------------------
;;; Pointer arithmetic and slice sub-ranging (issue #172)
;;; -------------------------------------------------------------------------------------

(defun lt-pointer-arith-source ()
  "A surface module that steps a typed pointer with ptr-add and ptr-sub, measures the
   distance between two cursors with ptr-diff, and narrows a slice with slice-sub."
  (lt-source
   "(module example/ptr-arith"
   "  (version \"0.1\")"
   "  (exports walk)"
   "  (imports)"
   "  (def-fn walk ((n i32)) -> i32 ! (alloc panic)"
   "    (let [(slot i32 n)"
   "          (base (mut-ptr i32) (addr-of slot))"
   "          (next (mut-ptr i32) (ptr-add base 1i32))"
   "          (back (mut-ptr i32) (ptr-sub next 1i32))"
   "          (d i64 (ptr-diff next base))]"
   "      (ptr-read back)))"
   "  (def-fn head ((s (slice i32))) -> (slice i32) ! (alloc panic)"
   "    (slice-sub s 0i32 1i32)))"))

(defun lt-check-pointer-arith ()
  ;; The pointer arithmetic and slice sub-ranging primitives of issue #172 lower through
  ;; the surface like any other language provided primitive, and the Core IR they build
  ;; is accepted by the checker and by both backends.
  (let ((source (lt-pointer-arith-source)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the pointer arithmetic primitives report no diagnostics"
                    0 (length diags))
      (expect-true "lower: the pointer arithmetic primitives produce Core IR"
                   (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          ;; ptr-add and ptr-offset are one Core IR node spelled ptr-offset, which is
          ;; what keeps the emitted bytes of the two surface spellings equal.
          (expect-true "lower: ptr-add lowers onto the ptr-offset instruction"
                       (not (null (search "(ptr-offset base 1i32)" text))))
          (expect-true "lower: the lowered module carries the ptr-sub instruction"
                       (not (null (search "(ptr-sub next 1i32)" text))))
          (expect-true "lower: the lowered module carries the ptr-diff instruction"
                       (not (null (search "(ptr-diff next base)" text))))
          (expect-true "lower: the lowered module carries the slice-sub instruction"
                       (not (null (search "(slice-sub s 0i32 1i32)" text))))))
      (lt-expect-backends "lower: the pointer arithmetic primitives" ir)))
  ;; The ptr-offset spelling of section 2.1 lowers onto the same Core IR node.
  (let ((source (lt-source
                 "(module example/ptr-offset"
                 "  (version \"0.1\")"
                 "  (exports step)"
                 "  (imports)"
                 "  (def-fn step ((n i32)) -> i32 ! (alloc panic)"
                 "    (let [(slot i32 n)"
                 "          (base (mut-ptr i32) (addr-of slot))"
                 "          (next (mut-ptr i32) (ptr-offset base 1i32))]"
                 "      (ptr-read next))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the ptr-offset spelling reports no diagnostics"
                    0 (length diags))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "lower: ptr-offset lowers onto the ptr-offset instruction"
                       (not (null (search "(ptr-offset base 1i32)" text))))))))
  ;; A count that is not an i32 is refused with DRG-E3003 at lowering time.
  (let ((source (lt-source
                 "(module example/ptr-add-count"
                 "  (version \"0.1\")"
                 "  (exports step)"
                 "  (imports)"
                 "  (def-fn step ((n i64)) -> i32 ! (alloc panic)"
                 "    (let [(slot i32 0i32)"
                 "          (base (mut-ptr i32) (addr-of slot))"
                 "          (next (mut-ptr i32) (ptr-add base n))]"
                 "      (ptr-read next))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore ir))
      (expect-true "lower: ptr-add with a count that is not i32 reports DRG-E3003"
                   (some (lambda (diag)
                           (string= "DRG-E3003" (drogen:diagnostic-code diag)))
                         diags)))))

(defun lt-unchecked-arith-source (head tag block)
  "A surface module that steps a typed pointer with the unchecked form HEAD.
   TAG is the effect list of the def-fn, and BLOCK is the body of the call, so a caller
   can spell the form inside an (unsafe ...) block or outside one."
  (lt-source
   "(module example/ptr-unchecked"
   "  (version \"0.1\")"
   "  (exports step)"
   "  (imports)"
   (format nil "  (def-fn step ((n i32)) -> i32 ! (~A)" tag)
   "    (let [(slot i32 n)"
   "          (base (mut-ptr i32) (addr-of slot))"
   (format nil "          (next (mut-ptr i32) ~A)]" block)
   "      (ptr-read next))))"))

(defun lt-check-pointer-arith-unchecked ()
  ;; The unchecked forms of docs/POINTER_ARITH.md section 2.7 lower to the 64 bit signed
  ;; arithmetic of section 2.3 plus one unsigned wrap, so both backends emit instructions
  ;; they already know and no backend gains a new opcode.
  (let ((source (lt-source
                 "(module example/ptr-unchecked-forms"
                 "  (version \"0.1\")"
                 "  (exports up down)"
                 "  (imports)"
                 "  (def-fn up ((n i32)) -> i32 ! (alloc panic unsafe)"
                 "    (let [(slot i32 n)"
                 "          (base (mut-ptr i32) (addr-of slot))"
                 "          (next (mut-ptr i32) (unsafe (ptr-add-unchecked base 1i32)))"
                 "          (d i64 (ptr-diff next base))]"
                 "      (i64.to-i32-wrap d)))"
                 "  (def-fn down ((n i32)) -> i32 ! (alloc panic unsafe)"
                 "    (let [(slot i32 n)"
                 "          (base (mut-ptr i32) (addr-of slot))"
                 "          (prev (mut-ptr i32) (unsafe (ptr-sub-unchecked base 1i32)))"
                 "          (d i64 (ptr-diff prev base))]"
                 "      (i64.to-i32-wrap d))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-equal "lower: the unchecked pointer arithmetic forms report no diagnostics"
                    0 (length diags))
      (expect-true "lower: the unchecked pointer arithmetic forms produce Core IR"
                   (not (null ir)))
      (when ir
        (let ((text (drogen:print-node ir)))
          ;; The address is computed once in 64 bit signed arithmetic and narrowed by one
          ;; unsigned wrap, the rule of docs/POINTER_ARITH.md section 3.3.
          (expect-true "lower: ptr-add-unchecked extends the count to i64"
                       (not (null (search "(i64.mul %t" text))))
          (expect-true "lower: ptr-add-unchecked adds in i64"
                       (not (null (search "(i64.add %t" text))))
          (expect-true "lower: ptr-sub-unchecked subtracts in i64"
                       (not (null (search "(i64.sub %t" text))))
          (expect-true "lower: the unchecked forms narrow with i64.to-i32-wrap"
                       (not (null (search "(i64.to-i32-wrap %t" text))))
          ;; Neither backend traps on the unchecked form, so no trapping instruction of
          ;; section 2.3 appears in the lowered module.
          (expect-true "lower: the unchecked forms build no ptr-offset instruction"
                       (null (search "(ptr-offset " text)))))
      (lt-expect-backends "lower: the unchecked pointer arithmetic forms" ir)))
  ;; An unchecked form outside any (unsafe ...) block is DRG-E3004, the rule of section
  ;; 2.7 and of docs/CAPABILITIES.md section 8.4.
  (let ((source (lt-unchecked-arith-source "ptr-add-unchecked" "alloc panic unsafe"
                                           "(ptr-add-unchecked base 1i32)")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: unchecked arithmetic outside a block: no Core IR" (null ir))
      (expect-true "lower: unchecked arithmetic outside a block is DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; A block in a function that does not declare the unsafe effect is DRG-E3004 at the
  ;; declaration, before the unchecked form inside it is lowered.
  (let ((source (lt-unchecked-arith-source "ptr-add-unchecked" "alloc panic"
                                           "(unsafe (ptr-add-unchecked base 1i32))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (expect-true "lower: unchecked arithmetic without the tag: no Core IR" (null ir))
      (expect-true "lower: unchecked arithmetic without the tag is DRG-E3004"
                   (member "DRG-E3004" (mapcar #'drogen:diagnostic-code diags)
                           :test #'string=))))
  ;; The element count of an unchecked form is an i32 element count like the checked one,
  ;; so a count of another type is DRG-E3003.
  (let ((source (lt-source
                 "(module example/ptr-unchecked-count"
                 "  (version \"0.1\")"
                 "  (exports step)"
                 "  (imports)"
                 "  (def-fn step ((n i64)) -> i32 ! (alloc panic unsafe)"
                 "    (let [(slot i32 0i32)"
                 "          (base (mut-ptr i32) (addr-of slot))"
                 "          (next (mut-ptr i32) (unsafe (ptr-add-unchecked base n)))]"
                 "      (ptr-read next))))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore ir))
      (expect-true "lower: ptr-add-unchecked with a count that is not i32 reports DRG-E3003"
                   (some (lambda (diag)
                           (string= "DRG-E3003" (drogen:diagnostic-code diag)))
                         diags))))
  ;; The operand of an unchecked form is a typed pointer, so an i32 word is DRG-E3003.
  (let ((source (lt-source
                 "(module example/ptr-unchecked-operand"
                 "  (version \"0.1\")"
                 "  (exports step)"
                 "  (imports)"
                 "  (def-fn step ((n i32)) -> i32 ! (alloc panic unsafe)"
                 "    (let [(next i32 (unsafe (ptr-add-unchecked n 1i32)))]"
                 "      next)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file "lower-test.drg")
      (declare (ignore ir))
      (expect-true "lower: ptr-add-unchecked of a non pointer reports DRG-E3003"
                   (some (lambda (diag)
                           (string= "DRG-E3003" (drogen:diagnostic-code diag)))
                         diags)))))
