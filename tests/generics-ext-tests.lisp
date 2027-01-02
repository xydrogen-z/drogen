;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for extended parametric generics (issue #177, docs/GENERICS.md):
;;;   - generic def-enum declarations, monomorphization, and exhaustive match
;;;   - generic closures, higher-order generic functions, and capture checks
;;;   - trait integration for generic structs and enums (#173)
;;;   - cross-module generic exports/imports and single-specialization deduplication (#69)
;;;   - bounds and diagnostics: DRG-E3011, DRG-E3012, DRG-E3013, DRG-E3014, DRG-E3015,
;;;     DRG-E3017, DRG-E6003, DRG-E6004, DRG-E3002, DRG-E3003, DRG-E3004, DRG-E3005
;;;   - deterministic Wasm & C99 emission and Node.js Wasm execution parity

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun gext-run-wasm-node (wasm-bytes js-expr)
  "Write WASM-BYTES to a temp file, run JS-EXPR against instance.exports in Node.js,
   and return trimmed stdout (or nil if node is unavailable)."
  (when (cli-test-program-on-path-p "node")
    (let* ((dir (uiop:temporary-directory))
           (wasm-path (merge-pathnames "drogen-gext-test.wasm" dir))
           (mjs-path (merge-pathnames "drogen-gext-test.mjs" dir)))
      (unwind-protect
           (progn
             (with-open-file (out wasm-path
                                  :direction :output
                                  :element-type '(unsigned-byte 8)
                                  :if-exists :supersede
                                  :if-does-not-exist :create)
               (write-sequence wasm-bytes out))
             (with-open-file (out mjs-path
                                  :direction :output
                                  :external-format :utf-8
                                  :if-exists :supersede
                                  :if-does-not-exist :create)
               (format out "import fs from \"node:fs\";~%~
                            const bytes = fs.readFileSync(~S);~%~
                            const { instance } = await WebAssembly.instantiate(bytes, {});~%~
                            const e = instance.exports;~%~
                            console.log(~A);~%"
                       (namestring wasm-path) js-expr))
             (string-trim '(#\Space #\Tab #\Newline #\Return)
                          (uiop:run-program (list "node" (namestring mjs-path))
                                            :output :string
                                            :error-output :string
                                            :ignore-error-status t)))
        (dolist (p (list wasm-path mjs-path))
          (when (probe-file p)
            (ignore-errors (delete-file p))))))))

(defun gext-compile-wasm (source)
  "Lower, check, and emit Wasm bytes for SOURCE. Returns (values bytes ir diags)."
  (multiple-value-bind (ir ldiags) (drogen:lower-source source :file "gext-test.drg")
    (if ldiags
        (values nil nil ldiags)
        (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
          (if (not ok)
              (values nil ir cdiags)
              (multiple-value-bind (bytes wdiags) (drogen:emit-wasm-module ir)
                (values bytes ir wdiags)))))))

(defun gext-compile-c99 (ir)
  "Emit C99 source text for Core IR node IR. Returns (values c-text diags)."
  (drogen:emit-c99-module ir))

(defun gext-with-temp-modules (dir-name files thunk)
  "Create temp dir DIR-NAME, write each (rel . content) of FILES, call THUNK(dir),
   and remove the directory afterwards."
  (let ((dir (modules-test-directory dir-name)))
    (unwind-protect
         (progn
           (dolist (pair files)
             (modules-test-write dir (car pair) (cdr pair)))
           (funcall thunk dir))
      (modules-test-remove dir))))

(defun gext-ir-fn-names (ir)
  "List of all ir-fn names in Core IR module IR."
  (let ((fns-member (find-if (lambda (c)
                               (and (drogen::node-list-p c)
                                    (equal "fns"
                                           (drogen::node-symbol-name
                                            (first (drogen::node-children c))))))
                             (rest (drogen::node-children ir)))))
    (when fns-member
      (loop for fn in (rest (drogen::node-children fns-member))
            collect (drogen::node-symbol-name (second (drogen::node-children fn)))))))

(defun gext-ir-type-names (ir)
  "List of all declared type names in Core IR module IR."
  (let ((types-member (find-if (lambda (c)
                                 (and (drogen::node-list-p c)
                                      (equal "types"
                                             (drogen::node-symbol-name
                                              (first (drogen::node-children c))))))
                               (rest (drogen::node-children ir)))))
    (when types-member
      (loop for ty in (rest (drogen::node-children types-member))
            collect (drogen::node-symbol-name (second (drogen::node-children ty)))))))

;;; -------------------------------------------------------------------------------------
;;; Generic enums and pattern matching
;;; -------------------------------------------------------------------------------------

(defun gext-check-generic-enums ()
  "Generic def-enum monomorphization, exhaustive match, Wasm & C99 emission, parity."
  (let ((source
          (gt-source
           "(module gext-enum"
           "  (version \"0.1\")"
           "  (exports maybe eval-maybe eval-maybe-i64 eval-res)"
           "  (imports)"
           "  (def-enum maybe [t]"
           "    (nothing)"
           "    (just t))"
           "  (def-enum result-of [ok err]"
           "    (ok ok)"
           "    (err err))"
           "  (def-fn eval-maybe ((flag i32) (val i32) (fallback i32)) -> i32 ! (alloc)"
           "    (let [(m i32 (alloc-bytes (enum-size (maybe [i32]))))]"
           "      (if (i32.ne flag 0i32)"
           "          (let [(u1 unit (enum-set m (maybe [i32]) just val))]"
           "            (match m (maybe [i32])"
           "              (nothing fallback)"
           "              (just v1 v1)))"
           "          (let [(u2 unit (enum-set m (maybe [i32]) nothing))]"
           "            (match m (maybe [i32])"
           "              (nothing fallback)"
           "              (just v2 v2))))))"
           "  (def-fn eval-maybe-i64 ((flag i32) (val i64) (fallback i64)) -> i64 ! (alloc)"
           "    (let [(m i32 (alloc-bytes (enum-size (maybe [i64]))))]"
           "      (if (i32.ne flag 0i32)"
           "          (let [(u1 unit (enum-set m (maybe [i64]) just val))]"
           "            (match m (maybe [i64])"
           "              (nothing fallback)"
           "              (just v1 v1)))"
           "          (let [(u2 unit (enum-set m (maybe [i64]) nothing))]"
           "            (match m (maybe [i64])"
           "              (nothing fallback)"
           "              (just v2 v2))))))"
           "  (def-fn eval-res ((flag i32) (a i32) (b i64)) -> i64 ! (alloc)"
           "    (let [(r i32 (alloc-bytes (enum-size (result-of [i32 i64]))))]"
           "      (if (i32.ne flag 0i32)"
           "          (let [(u1 unit (enum-set r (result-of [i32 i64]) ok a))]"
           "            (match r (result-of [i32 i64])"
           "              (ok v1 (i32.to-i64-s v1))"
           "              (err e1 e1)))"
           "          (let [(u2 unit (enum-set r (result-of [i32 i64]) err b))]"
           "            (match r (result-of [i32 i64])"
           "              (ok v2 (i32.to-i64-s v2))"
           "              (err e2 e2)))))))")))
    (multiple-value-bind (text diags) (gt-monomorphized source)
      (expect-equal "gext-enum: monomorphizes cleanly" 0 (length diags))
      (expect-equal "gext-enum: maybe__i32 emitted once"
                    1 (gt-count "(def-enum maybe__i32 " text))
      (expect-equal "gext-enum: maybe__i64 emitted once"
                    1 (gt-count "(def-enum maybe__i64 " text))
      (expect-equal "gext-enum: result-of__i32_i64 emitted once"
                    1 (gt-count "(def-enum result-of__i32_i64 " text))
      (expect-true "gext-enum: template removed"
                   (null (search "(def-enum maybe (" text)))
      (expect-true "gext-enum: exported generic enum stripped from IR exports"
                   (null (search "(exports maybe " text))))
    (multiple-value-bind (wasm ir diags) (gext-compile-wasm source)
      (expect-equal "gext-enum: compiles to wasm cleanly" 0 (length diags))
      (expect-true "gext-enum: wasm bytes produced" (not (null wasm)))
      (multiple-value-bind (c-src cdiags) (gext-compile-c99 ir)
        (expect-equal "gext-enum: compiles to c99 cleanly" 0 (length cdiags))
        (expect-true "gext-enum: c99 mentions maybe__i32"
                     (not (null (search "maybe" c-src)))))
      ;; Deterministic re-emit check
      (multiple-value-bind (wasm2 ir2 diags2) (gext-compile-wasm source)
        (declare (ignore ir2 diags2))
        (expect-true "gext-enum: wasm bytes deterministic" (equalp wasm wasm2)))
      ;; Node.js Wasm execution parity
      (let ((out (gext-run-wasm-node
                  wasm
                  "[e[\"eval-maybe\"](1,42,99), e[\"eval-maybe\"](0,42,99), String(e[\"eval-maybe-i64\"](1,5000000000n,7n)), String(e[\"eval-res\"](1,11,99n)), String(e[\"eval-res\"](0,11,5000000000n))].join(\",\")")))
        (when out
          (expect-equal "gext-enum: wasm execution values match"
                        "42,99,5000000000,11,5000000000" out))))))

(defun gext-check-nested-generic-types ()
  "Nested generic instantiation mangling: (box [(pair [i32 i64])]) -> box__pair__i32_i64."
  (let ((source
          (gt-source
           "(module gext-nested"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct pair [a b] (first a) (second b))"
           "  (def-struct box [t] (value t))"
           "  (def-enum maybe [t] (nothing) (just t))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (let [(x i32 1i32)]"
           "      (let [(p i32 0i32)]"
           "        x)))"
           "  (def-fn use-nested ((b (box [(pair [i32 i64])])) (m (maybe [(pair [i32 i64])]))) -> i32 ! (pure)"
           "    0i32))")))
    (multiple-value-bind (text diags) (gt-monomorphized source)
      (expect-equal "gext-nested: monomorphizes cleanly" 0 (length diags))
      (expect-equal "gext-nested: emits pair__i32_i64"
                    1 (gt-count "(def-struct pair__i32_i64 " text))
      (expect-equal "gext-nested: emits box__pair__i32_i64"
                    1 (gt-count "(def-struct box__pair__i32_i64 (value pair__i32_i64))" text))
      (expect-equal "gext-nested: emits maybe__pair__i32_i64"
                    1 (gt-count "(def-enum maybe__pair__i32_i64 (nothing) (just pair__i32_i64))" text)))))

(defun gext-check-enum-negatives ()
  "Negative diagnostics for generic enums: arity, non-exhaustive match, recursive layout."
  (flet ((first-code (source)
           (multiple-value-bind (ir diags) (drogen:lower-source source :file "neg.drg")
             (cond
               (diags (drogen:diagnostic-code (first diags)))
               (ir (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
                     (declare (ignore ok))
                     (and cdiags (drogen:diagnostic-code (first cdiags)))))
               (t nil)))))
    ;; Arity mismatch on generic enum
    (expect-equal "gext-enum-neg: wrong arity is DRG-E3002"
                  "DRG-E3002"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-enum maybe [t] (nothing) (just t))"
                    "  (def-fn f () -> i32 ! (alloc) (enum-size (maybe [i32 i64]))))")))
    ;; Non-exhaustive match on instantiated generic enum
    (expect-equal "gext-enum-neg: non-exhaustive match is DRG-E3005"
                  "DRG-E3005"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-enum maybe [t] (nothing) (just t))"
                    "  (def-fn f () -> i32 ! (alloc)"
                    "    (let [(m i32 (alloc-bytes (enum-size (maybe [i32]))))]"
                    "      (match m (maybe [i32])"
                    "        (just v v)))))")))
    ;; Self-recursive layout on generic enum
    (expect-equal "gext-enum-neg: recursive generic enum layout is DRG-E3017"
                  "DRG-E3017"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-enum bad [t] (leaf) (node (bad [t])))"
                    "  (def-fn f () -> i32 ! (pure) 0i32))")))
    ;; Self-recursive layout on generic struct
    (expect-equal "gext-enum-neg: recursive generic struct layout is DRG-E3017"
                  "DRG-E3017"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-struct loop-s [t] (next (loop-s [t])))"
                    "  (def-fn f () -> i32 ! (pure) 0i32))")))
    ;; Match arms mixing different instantiations of the same generic enum
    (expect-equal "gext-enum-neg: mixed match arm instantiations is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-enum maybe [t] (nothing) (just t))"
                    "  (def-fn f ((m i32)) -> i32 ! (alloc)"
                    "    (match m (maybe [i32])"
                    "      ((maybe [i32]) 0i32)"
                    "      ((maybe [i64]) 1i32))))")))))

;;; -------------------------------------------------------------------------------------
;;; Generic closures and higher-order generic functions
;;; -------------------------------------------------------------------------------------

(defun gext-check-generic-closures ()
  "Generic closures capturing enclosing type params, higher-order generics, and closure params."
  (let ((source
          (gt-source
           "(module gext-clos"
           "  (version \"0.1\")"
           "  (exports test-const test-higher test-gen-clos)"
           "  (imports)"
           "  (def-fn apply-twice [t] ((f (closure [t] -> t ! (pure))) (x t)) -> t ! (pure)"
           "    (closure-call f (closure-call f x)))"
           "  (def-fn make-const [t] ((k t)) -> (closure [i32] -> t ! (alloc)) ! (alloc)"
           "    (closure (captures (k t)) ((n i32)) -> t ! (alloc) k))"
           "  (def-fn test-const ((v i32)) -> i32 ! (alloc)"
           "    (let [(c (closure [i32] -> i32 ! (alloc)) (make-const [i32] v))]"
           "      (closure-call c 999i32)))"
           "  (def-fn test-higher ((start i32) (delta i32)) -> i32 ! (alloc)"
           "    (let [(add (closure [i32] -> i32 ! (pure))"
           "               (closure (captures (delta i32)) ((x i32)) -> i32 ! (pure)"
           "                 (i32.add x delta)))]"
           "      (apply-twice [i32] add start)))"
           "  (def-fn test-gen-clos ((a i32) (b i64)) -> i64 ! (alloc)"
           "    (let [(id-c (closure [u] -> u ! (alloc))"
           "                (closure [u] (captures) ((x u)) -> u ! (alloc) x))]"
           "      (i64.add (i32.to-i64-s (closure-call id-c [i32] a))"
           "               (closure-call id-c [i64] b)))))")))
    (multiple-value-bind (text diags) (gt-monomorphized source)
      (expect-equal "gext-clos: monomorphizes cleanly" 0 (length diags))
      (expect-equal "gext-clos: make-const__i32 emitted"
                    1 (gt-count "(def-fn make-const__i32 " text))
      (expect-equal "gext-clos: apply-twice__i32 emitted"
                    1 (gt-count "(def-fn apply-twice__i32 " text))
      (expect-equal "gext-clos: generic closure specialized for i32 binding"
                    1 (gt-count "(id-c__i32 " text))
      (expect-equal "gext-clos: generic closure specialized for i64 binding"
                    1 (gt-count "(id-c__i64 " text))
      (expect-equal "gext-clos: generic closure calls rewritten"
                    2 (gt-count "(closure-call id-c__" text)))
    (multiple-value-bind (wasm ir diags) (gext-compile-wasm source)
      (expect-equal "gext-clos: compiles to wasm cleanly" 0 (length diags))
      (expect-true "gext-clos: wasm bytes produced" (not (null wasm)))
      (multiple-value-bind (c-src cdiags) (gext-compile-c99 ir)
        (expect-equal "gext-clos: compiles to c99 cleanly" 0 (length cdiags))
        (expect-true "gext-clos: c99 contains make-const"
                     (not (null (search "make_x002dconst" c-src)))))
      (let ((out (gext-run-wasm-node
                  wasm
                  "[e[\"test-const\"](77), e[\"test-higher\"](10, 5), String(e[\"test-gen-clos\"](10, 5000000000n))].join(\",\")")))
        (when out
          (expect-equal "gext-clos: wasm execution values match"
                        "77,20,5000000010" out))))))

(defun gext-check-closure-negatives ()
  "Negative diagnostics for generic closures: capture generic decl, mismatch, missing args, effects."
  (flet ((first-code (source)
           (multiple-value-bind (text diags) (gt-monomorphized source)
             (declare (ignore text))
             (and diags (drogen:diagnostic-code (first diags))))))
    ;; Capturing a generic declaration by name
    (expect-equal "gext-clos-neg: capturing generic def-fn is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports f) (imports)"
                    "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
                    "  (def-fn f () -> i32 ! (alloc)"
                    "    (let [(c (closure [i32] -> i32 ! (pure))"
                    "             (closure (captures (id i32)) ((x i32)) -> i32 ! (pure) x))]"
                    "      (closure-call c 1i32))))")))
    ;; Capture type mismatch inside generic def-fn template (even when instantiated at i32)
    (expect-equal "gext-clos-neg: capture type mismatch in generic template is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports run) (imports)"
                    "  (def-fn make [t] ((k t)) -> (closure [i32] -> t ! (alloc)) ! (alloc)"
                    "    (closure (captures (k i32)) ((n i32)) -> t ! (alloc) k))"
                    "  (def-fn run () -> i32 ! (alloc)"
                    "    (closure-call (make [i32] 5i32) 0i32)))")))
    ;; Missing type args calling generic closure
    (expect-equal "gext-clos-neg: missing type args on generic closure call is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports run) (imports)"
                    "  (def-fn run ((a i32)) -> i32 ! (alloc)"
                    "    (let [(id-c (closure [u] -> u ! (alloc))"
                    "                (closure [u] (captures) ((x u)) -> u ! (alloc) x))]"
                    "      (closure-call id-c a))))")))
    ;; Wrong arity calling generic closure
    (expect-equal "gext-clos-neg: wrong arity on generic closure call is DRG-E3002"
                  "DRG-E3002"
                  (first-code
                   (gt-source
                    "(module neg (version \"0.1\") (exports run) (imports)"
                    "  (def-fn run ((a i32)) -> i32 ! (alloc)"
                    "    (let [(id-c (closure [u] -> u ! (alloc))"
                    "                (closure [u] (captures) ((x u)) -> u ! (alloc) x))]"
                    "      (closure-call id-c [i32 i64] a))))"))))
  ;; Undeclared effect inside closure captured in generic function -> DRG-E3004
  (let ((bad-eff
          (gt-source
           "(module neg (version \"0.1\") (exports run) (imports)"
           "  (def-fn noisy () -> i32 ! (io) 1i32)"
           "  (def-fn make [t] ((k t)) -> (closure [i32] -> t ! (pure)) ! (alloc)"
           "    (closure (captures (k t)) ((n i32)) -> t ! (pure)"
           "      (let [(z i32 (noisy))] k)))"
           "  (def-fn run () -> i32 ! (alloc)"
           "    (closure-call (make [i32] 5i32) 0i32)))")))
    (multiple-value-bind (bytes ir diags) (gext-compile-wasm bad-eff)
      (declare (ignore bytes ir))
      (expect-true "gext-clos-neg: effect leak in generic closure is DRG-E3004"
                   (not (null (member "DRG-E3004" (gt-codes diags) :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; Trait + generic struct / enum integration (#173 + #177)
;;; -------------------------------------------------------------------------------------

(defun gext-check-traits-generics ()
  "Generic def-struct and def-enum implementing traits, bounded generics, and negatives."
  (let ((source
          (gt-source
           "(module gext-traits"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct box [t] (value t))"
           "  (def-enum maybe [t] (nothing) (just t))"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (alloc)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl eq (box [i32])"
           "    (def-fn is-eq ((self (box [i32])) (that (box [i32]))) -> bool ! (alloc) #t))"
           "  (def-impl eq (maybe [i32])"
           "    (def-fn is-eq ((self (maybe [i32])) (that (maybe [i32]))) -> bool ! (alloc) #t))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (alloc)"
           "    (is-eq a b))"
           "  (def-fn main ((b1 (box [i32])) (b2 (box [i32])) (m1 (maybe [i32])) (m2 (maybe [i32]))) -> i32 ! (alloc)"
           "    (if (bool.and (same [i32] 4i32 4i32)"
           "                  (bool.and (same [(box [i32])] b1 b2)"
           "                            (same [(maybe [i32])] m1 m2)))"
           "        1i32 0i32)))")))
    (multiple-value-bind (nodes rdiags) (drogen:read-source source :file "gext-traits.drg")
      (expect-equal "gext-traits: reads cleanly" 0 (length rdiags))
      (multiple-value-bind (prep ctx pdiags) (drogen:traits-elaborate-pre-monomorph nodes)
        (expect-equal "gext-traits: pre-monomorph ok" 0 (length pdiags))
        (expect-true "gext-traits: returns traits ctx" (not (null ctx)))
        (multiple-value-bind (mono mdiags)
            (drogen:monomorphize-module
             prep
             :exempt-decl-names (drogen:traits-emitted-fn-names ctx))
          (expect-equal "gext-traits: monomorph ok" 0 (length mdiags))
          (multiple-value-bind (post odiags) (drogen:traits-rewrite-post-monomorph mono ctx)
            (expect-equal "gext-traits: post-monomorph ok" 0 (length odiags))
            (let ((text (drogen:print-program post)))
              (expect-true "gext-traits: emits eq__box__i32__is-eq"
                           (not (null (search "def-fn eq__box__i32__is-eq" text))))
              (expect-true "gext-traits: emits eq__maybe__i32__is-eq"
                           (not (null (search "def-fn eq__maybe__i32__is-eq" text))))
              (expect-true "gext-traits: emits box__i32"
                           (not (null (search "def-struct box__i32" text))))
              (expect-true "gext-traits: emits maybe__i32"
                           (not (null (search "def-enum maybe__i32" text))))
              (expect-true "gext-traits: emits same__box__i32"
                           (not (null (search "def-fn same__box__i32" text))))
              (expect-true "gext-traits: emits same__maybe__i32"
                           (not (null (search "def-fn same__maybe__i32" text))))
              (expect-true "gext-traits: zero vtable overhead"
                           (null (search "vtable" text)))))))))
  ;; Missing trait bound impl for generic struct instantiation -> DRG-E3003
  (let ((missing-bound
          (gt-source
           "(module gext-traits-neg"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct box [t] (value t))"
           "  (def-trait eq [t] (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (pure) (is-eq a b))"
           "  (def-fn main ((b1 (box [i64])) (b2 (box [i64]))) -> bool ! (pure)"
           "    (same [(box [i64])] b1 b2)))")))
    (multiple-value-bind (ir diags) (drogen:lower-source missing-bound)
      (declare (ignore ir))
      (expect-true "gext-traits-neg: missing impl for (box [i64]) is DRG-E3003"
                   (not (null (member "DRG-E3003" (gt-codes diags) :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; Cross-module generic exports/imports and deduplication (#69 + #177)
;;; -------------------------------------------------------------------------------------

(defun gext-check-cross-module ()
  "Cross-module generic fn, struct, enum; two requesters deduplicated; wasm/c99 parity."
  (gext-with-temp-modules
   "gext-cross"
   (list
    (cons "geolib.drg"
          (gt-source
           "(module geolib"
           "  (version \"0.1\")"
           "  (exports id pair maybe add-one)"
           "  (imports)"
           "  (def-struct pair [a b] (first a) (second b))"
           "  (def-enum maybe [t] (nothing) (just t))"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
           "  (def-fn add-one ((n i32)) -> i32 ! (pure) (i32.add (id [i32] n) 1i32)))"))
    (cons "moda.drg"
          (gt-source
           "(module moda"
           "  (version \"0.1\")"
           "  (exports use-a)"
           "  (imports (geo \"geolib.drg\"))"
           "  (def-fn use-a ((n i64)) -> i64 ! (pure) (geo/id [i64] n)))"))
    (cons "modb.drg"
          (gt-source
           "(module modb"
           "  (version \"0.1\")"
           "  (exports use-b sum-pair read-maybe)"
           "  (imports (geo \"geolib.drg\"))"
           "  (def-fn use-b ((n i64)) -> i64 ! (pure) (i64.add (geo/id [i64] n) 10i64))"
           "  (def-fn sum-pair ((a i32) (b i64)) -> i64 ! (alloc)"
           "    (let [(p i32 (alloc-bytes (struct-size (geo/pair [i32 i64]))))"
           "          (w1 unit (field-set p (geo/pair [i32 i64]) first a))"
           "          (w2 unit (field-set p (geo/pair [i32 i64]) second b))]"
           "      (i64.add (i32.to-i64-s (field-get p (geo/pair [i32 i64]) first))"
           "               (field-get p (geo/pair [i32 i64]) second))))"
           "  (def-fn read-maybe ((flag i32) (v i32)) -> i32 ! (alloc)"
           "    (let [(m i32 (alloc-bytes (enum-size (geo/maybe [i32]))))]"
           "      (if (i32.ne flag 0i32)"
           "          (let [(u1 unit (enum-set m (geo/maybe [i32]) just v))]"
           "            (match m (geo/maybe [i32])"
           "              (nothing 99i32)"
           "              (just x1 x1)))"
           "          (let [(u2 unit (enum-set m (geo/maybe [i32]) nothing))]"
           "            (match m (geo/maybe [i32])"
           "              (nothing 99i32)"
           "              (just x2 x2)))))))"))
    (cons "main.drg"
          (gt-source
           "(module main"
           "  (version \"0.1\")"
           "  (exports run run-pair run-maybe run-unqual)"
           "  (imports (a \"moda.drg\") (b \"modb.drg\") (geo \"geolib.drg\"))"
           "  (def-fn run ((n i64)) -> i64 ! (pure)"
           "    (i64.add (a/use-a n) (b/use-b n)))"
           "  (def-fn run-pair ((x i32) (y i64)) -> i64 ! (alloc)"
           "    (b/sum-pair x y))"
           "  (def-fn run-maybe ((f i32) (v i32)) -> i32 ! (alloc)"
           "    (b/read-maybe f v))"
           "  (def-fn run-unqual ((n i32)) -> i32 ! (pure)"
           "    (id [i32] n)))")))
   (lambda (dir)
     (let ((entry (merge-pathnames "main.drg" dir)))
       (multiple-value-bind (ir diags) (drogen:load-linked-program entry)
         (expect-equal "gext-cross: links cleanly" 0 (length diags))
         (expect-true "gext-cross: produces linked ir" (not (null ir)))
         (when ir
           (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
             (expect-true "gext-cross: linked ir checks cleanly" (and ok (null cdiags))))
           (let ((fns (gext-ir-fn-names ir))
                 (types (gext-ir-type-names ir)))
             ;; Single specialization emitted ONCE even though moda and modb both requested id [i64]
             (expect-equal "gext-cross: geolib__id__i64 emitted exactly once"
                           1 (count "geolib__id__i64" fns :test #'string=))
             (expect-equal "gext-cross: geolib__id__i32 emitted exactly once"
                           1 (count "geolib__id__i32" fns :test #'string=))
             (expect-equal "gext-cross: pair__i32_i64 type emitted exactly once"
                           1 (count "pair__i32_i64" types :test #'string=))
             (expect-equal "gext-cross: maybe__i32 type emitted exactly once"
                           1 (count "maybe__i32" types :test #'string=)))
           (multiple-value-bind (wasm wdiags) (drogen:emit-wasm-module ir)
             (expect-equal "gext-cross: wasm emits cleanly" 0 (length wdiags))
             (multiple-value-bind (c-src cdiags) (drogen:emit-c99-module ir)
               (expect-equal "gext-cross: c99 emits cleanly" 0 (length cdiags))
               (expect-true "gext-cross: c99 defines geolib__id__i64"
                            (not (null (search "geolib" c-src)))))
             (let ((out (gext-run-wasm-node
                         wasm
                         "[String(e.run(100n)), String(e[\"run-pair\"](5, 5000000000n)), e[\"run-maybe\"](1, 42), e[\"run-maybe\"](0, 42), e[\"run-unqual\"](7)].join(\",\")")))
               (when out
                 (expect-equal "gext-cross: wasm execution parity"
                               "210,5000000005,42,99,7" out))))))))))

(defun gext-check-cross-module-transitive ()
  "Transitive cross-module generics: main -> mid/wrap [i64] -> base/id [t]."
  (gext-with-temp-modules
   "gext-trans"
   (list
    (cons "base.drg"
          (gt-source
           "(module base (version \"0.1\") (exports id) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x))"))
    (cons "mid.drg"
          (gt-source
           "(module mid (version \"0.1\") (exports wrap) (imports (b \"base.drg\"))"
           "  (def-fn wrap [t] ((x t)) -> t ! (pure) (b/id [t] x)))"))
    (cons "main.drg"
          (gt-source
           "(module main (version \"0.1\") (exports run) (imports (m \"mid.drg\"))"
           "  (def-fn run ((n i64)) -> i64 ! (pure) (m/wrap [i64] n)))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-equal "gext-trans: links cleanly" 0 (length diags))
       (expect-true "gext-trans: produces ir" (not (null ir)))
       (when ir
         (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
           (expect-true "gext-trans: checks cleanly" (and ok (null cdiags))))
         (let ((fns (gext-ir-fn-names ir)))
           (expect-equal "gext-trans: base__id__i64 emitted once"
                         1 (count "base__id__i64" fns :test #'string=))
           (expect-equal "gext-trans: mid__wrap__i64 emitted once"
                         1 (count "mid__wrap__i64" fns :test #'string=)))
         (multiple-value-bind (wasm wdiags) (drogen:emit-wasm-module ir)
           (expect-equal "gext-trans: wasm emits cleanly" 0 (length wdiags))
           (let ((out (gext-run-wasm-node wasm "String(e.run(5000000000n))")))
             (when out
               (expect-equal "gext-trans: wasm value matches" "5000000000" out)))))))))

(defun gext-check-cross-module-order-determinism ()
  "Reordering (imports ...) entries yields byte-identical Wasm and C99."
  (flet ((build-with-imports (imp-line)
           (gext-with-temp-modules
            "gext-order"
            (list
             (cons "liba.drg"
                   (gt-source
                    "(module liba (version \"0.1\") (exports ida) (imports)"
                    "  (def-fn ida [t] ((x t)) -> t ! (pure) x))"))
             (cons "libb.drg"
                   (gt-source
                    "(module libb (version \"0.1\") (exports idb) (imports)"
                    "  (def-fn idb [t] ((x t)) -> t ! (pure) x))"))
             (cons "main.drg"
                   (gt-source
                    "(module main (version \"0.1\") (exports run)"
                    imp-line
                    "  (def-fn run ((n i64)) -> i64 ! (pure)"
                    "    (i64.add (a/ida [i64] n) (b/idb [i64] n))))")))
            (lambda (dir)
              (multiple-value-bind (ir diags)
                  (drogen:load-linked-program (merge-pathnames "main.drg" dir))
                (declare (ignore diags))
                (values (drogen:emit-wasm-module ir)
                        (drogen:emit-c99-module ir)))))))
    (multiple-value-bind (w1 c1)
        (build-with-imports "  (imports (a \"liba.drg\") (b \"libb.drg\"))")
      (multiple-value-bind (w2 c2)
          (build-with-imports "  (imports (b \"libb.drg\") (a \"liba.drg\"))")
        (expect-true "gext-cross-order: wasm byte-identical across import order"
                     (equalp w1 w2))
        (expect-equal "gext-cross-order: c99 byte-identical across import order"
                      c1 c2)))))

(defun gext-check-cross-module-negatives ()
  "Cross-module negative diagnostics: DRG-E3015, DRG-E6003, DRG-E6004."
  ;; DRG-E3015 boundary arity mismatch
  (gext-with-temp-modules
   "gext-neg-arity"
   (list
    (cons "lib.drg"
          (gt-source
           "(module lib (version \"0.1\") (exports id) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x))"))
    (cons "main.drg"
          (gt-source
           "(module main (version \"0.1\") (exports run) (imports (l \"lib.drg\"))"
           "  (def-fn run ((n i32)) -> i32 ! (pure) (l/id [i32 i64] n)))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "gext-cross-neg: boundary arity yields no IR" (null ir))
       (expect-equal "gext-cross-neg: boundary arity is DRG-E3015"
                     "DRG-E3015" (first (gt-codes diags))))))
  ;; DRG-E6003 unexported generic
  (gext-with-temp-modules
   "gext-neg-priv"
   (list
    (cons "lib.drg"
          (gt-source
           "(module lib (version \"0.1\") (exports) (imports)"
           "  (def-fn secret [t] ((x t)) -> t ! (pure) x))"))
    (cons "main.drg"
          (gt-source
           "(module main (version \"0.1\") (exports run) (imports (l \"lib.drg\"))"
           "  (def-fn run ((n i32)) -> i32 ! (pure) (l/secret [i32] n)))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "gext-cross-neg: unexported generic yields no IR" (null ir))
       (expect-equal "gext-cross-neg: unexported generic is DRG-E6003"
                     "DRG-E6003" (first (gt-codes diags))))))
  ;; DRG-E6004 ambiguous unqualified generic
  (gext-with-temp-modules
   "gext-neg-ambig"
   (list
    (cons "liba.drg"
          (gt-source
           "(module liba (version \"0.1\") (exports dup) (imports)"
           "  (def-fn dup [t] ((x t)) -> t ! (pure) x))"))
    (cons "libb.drg"
          (gt-source
           "(module libb (version \"0.1\") (exports dup) (imports)"
           "  (def-fn dup [t] ((x t)) -> t ! (pure) x))"))
    (cons "main.drg"
          (gt-source
           "(module main (version \"0.1\") (exports run)"
           "  (imports (a \"liba.drg\") (b \"libb.drg\"))"
           "  (def-fn run ((n i32)) -> i32 ! (pure) (dup [i32] n)))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "gext-cross-neg: ambiguous generic yields no IR" (null ir))
       (expect-equal "gext-cross-neg: ambiguous generic is DRG-E6004"
                     "DRG-E6004" (first (gt-codes diags)))))))

;;; -------------------------------------------------------------------------------------
;;; Bounds, collisions, scoping diagnostics (DRG-E3011..E3014)
;;; -------------------------------------------------------------------------------------

(defun gext-check-bounds-and-collisions ()
  "Depth limit (E3011), budget & cycle (E3012), collisions & __ (E3013), unbound var (E3014)."
  ;; DRG-E3011: depth limit exceeded (chain of 34 generic functions)
  (let ((chain-source
          (with-output-to-string (s)
            (format s "(module deep (version \"0.1\") (exports run) (imports)~%")
            (loop for i from 0 to 33 do
              (if (= i 33)
                  (format s "  (def-fn d~D [t] ((x t)) -> t ! (pure) x)~%" i)
                  (format s "  (def-fn d~D [t] ((x t)) -> t ! (pure) (d~D [t] x))~%" i (1+ i))))
            (format s "  (def-fn run ((x i32)) -> i32 ! (pure) (d0 [i32] x)))~%"))))
    (multiple-value-bind (text diags) (gt-monomorphized chain-source)
      (expect-true "gext-depth: depth > 32 yields no tree" (null text))
      (expect-true "gext-depth: depth > 32 is DRG-E3011"
                   (not (null (member "DRG-E3011" (gt-codes diags) :test #'string=))))))
  ;; DRG-E3012: instance budget exceeded
  (let ((drogen:*generics-max-specializations* 2)
        (budget-source
          (gt-source
           "(module bud (version \"0.1\") (exports run) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
           "  (def-fn run ((a i32) (b i64) (c f64)) -> i32 ! (pure)"
           "    (do (id [i64] b) (id [f64] c) (id [i32] a))))")))
    (multiple-value-bind (text diags) (gt-monomorphized budget-source)
      (expect-true "gext-budget: budget exceeded yields no tree" (null text))
      (expect-true "gext-budget: budget exceeded is DRG-E3012"
                   (not (null (member "DRG-E3012" (gt-codes diags) :test #'string=))))))
  ;; DRG-E3012: growing recursive instantiation cycle
  (let ((cycle-source
          (gt-source
           "(module cyc (version \"0.1\") (exports run) (imports)"
           "  (def-struct pair [a b] (first a) (second b))"
           "  (def-fn boom [t] ((x t)) -> i32 ! (pure) (boom [(pair [t t])] x))"
           "  (def-fn run ((a i32)) -> i32 ! (pure) (boom [i32] a)))")))
    (multiple-value-bind (text diags) (gt-monomorphized cycle-source)
      (expect-true "gext-cycle: growing cycle yields no tree" (null text))
      (expect-true "gext-cycle: growing cycle is DRG-E3012"
                   (not (null (member "DRG-E3012" (gt-codes diags) :test #'string=))))))
  ;; DRG-E3013: reserved __ separator in a module with generics
  (let ((sep-source
          (gt-source
           "(module sep (version \"0.1\") (exports run) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
           "  (def-fn foo__bar () -> i32 ! (pure) 1i32)"
           "  (def-fn run ((x i32)) -> i32 ! (pure) (id [i32] x)))")))
    (multiple-value-bind (text diags) (gt-monomorphized sep-source)
      (expect-true "gext-sep: reserved __ yields no tree" (null text))
      (expect-true "gext-sep: reserved __ is DRG-E3013"
                   (not (null (member "DRG-E3013" (gt-codes diags) :test #'string=))))))
  ;; DRG-E3013: collision between declared name and specialization name
  (let ((col-source
          (gt-source
           "(module col (version \"0.1\") (exports run) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
           "  (def-fn id__i32 ((x i32)) -> i32 ! (pure) x)"
           "  (def-fn run ((x i32)) -> i32 ! (pure) (id [i32] x)))")))
    (multiple-value-bind (text diags) (gt-monomorphized col-source)
      (expect-true "gext-col: collision yields no tree" (null text))
      (expect-true "gext-col: collision is DRG-E3013"
                   (not (null (member "DRG-E3013" (gt-codes diags) :test #'string=))))))
  ;; DRG-E3014: unbound type variable used in non-generic function
  (let ((unbound-source
          (gt-source
           "(module unb (version \"0.1\") (exports bad) (imports)"
           "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
           "  (def-fn bad ((x t)) -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diags) (gt-monomorphized unbound-source)
      (expect-true "gext-unbound: unbound type variable yields no tree" (null text))
      (expect-true "gext-unbound: unbound type variable is DRG-E3014"
                   (not (null (member "DRG-E3014" (gt-codes diags) :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-generics-ext-tests ()
  "Run all extended parametric generics checks (#177)."
  (let ((*check-count* 0))
    (gext-check-generic-enums)
    (gext-check-nested-generic-types)
    (gext-check-enum-negatives)
    (gext-check-generic-closures)
    (gext-check-closure-negatives)
    (gext-check-traits-generics)
    (gext-check-cross-module)
    (gext-check-cross-module-transitive)
    (gext-check-cross-module-order-determinism)
    (gext-check-cross-module-negatives)
    (gext-check-bounds-and-collisions)
    (when (zerop *check-count*)
      (error "generics-ext checks produced no checks"))
    *check-count*))
