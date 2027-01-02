;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for explicit traits and bounded generics (issue #173, docs/TRAITS.md).
;;;
;;; Verifies:
;;;   - Stage 1: def-trait and def-impl elaborate into mangled top-level def-fn records
;;;     named <trait>__<type>__<method>, lowering cleanly through both backends;
;;;   - Stage 2: bounded generic parameters [t: eq], multiple bounds [t: eq hash],
;;;     independent bounds [a: eq b: ord], mixed [a b: eq], multi-parameter traits,
;;;     unqualified trait method calls inside bounded generics, transitive bound
;;;     propagation, and generic find/sort/hash over multiple types with zero runtime
;;;     overhead (direct static calls only, no call-indirect / vtable);
;;;   - effect propagation (DRG-E3004) in both impls and bounded generic callers;
;;;   - cross-module trait visibility, orphan rule enforcement, and overlapping-impl
;;;     coherence rejection across linked modules;
;;;   - deterministic byte-identical Core IR, Wasm bytes, and C99 source;
;;;   - modules with no traits, impls, or bounds return the exact eq list untouched;
;;;   - Wasm execution parity via node when available.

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

(defun tr-with-temp-modules (files thunk)
  "Write FILES (alist of (relative-name . content)) into a fresh temp directory,
   call THUNK with that directory pathname, and remove the temp tree afterward."
  (let* ((base (uiop:temporary-directory))
         (dir (merge-pathnames
               (make-pathname :directory
                              (list :relative
                                    (format nil "drogen-traits-~D-~D"
                                            (get-universal-time) (random 1000000))))
               base)))
    (ensure-directories-exist dir)
    (unwind-protect
         (progn
           (dolist (entry files)
             (let ((path (merge-pathnames (car entry) dir)))
               (ensure-directories-exist path)
               (with-open-file (stream path
                                       :direction :output
                                       :if-exists :supersede
                                       :external-format :utf-8)
                 (write-string (cdr entry) stream))))
           (funcall thunk dir))
      (ignore-errors
        (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))))

(defun tr-node-available-p ()
  "True when node is runnable on PATH."
  (ignore-errors
    (multiple-value-bind (out err status)
        (uiop:run-program '("node" "--version")
                          :output :string
                          :error-output :string
                          :ignore-error-STATUS t)
      (declare (ignore out err))
      (zerop status))))

(defun tr-run-wasm-node (wasm-bytes js-expr)
  "Write WASM-BYTES to a temp file, evaluate JS-EXPR with `inst` bound to the
   instantiated WebAssembly module, and return trimmed stdout."
  (let* ((dir (uiop:temporary-directory))
         (tag (format nil "drogen-tr-~D-~D" (get-universal-time) (random 1000000)))
         (wasm-path (merge-pathnames (format nil "~A.wasm" tag) dir))
         (mjs-path (merge-pathnames (format nil "~A.mjs" tag) dir)))
    (unwind-protect
         (progn
           (with-open-file (s wasm-path :direction :output
                              :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
             (write-sequence wasm-bytes s))
           (with-open-file (s mjs-path :direction :output
                              :if-exists :supersede
                              :external-format :utf-8)
             (format s "import fs from 'node:fs';~%")
             (format s "const bytes = fs.readFileSync(~S);~%"
                     (namestring wasm-path))
             (format s "const mod = await WebAssembly.instantiate(bytes, {});~%")
             (format s "const inst = mod.instance.exports;~%")
             (format s "console.log(String(~A));~%" js-expr))
           (multiple-value-bind (out err status)
               (uiop:run-program (list "node" (namestring mjs-path))
                                 :output :string
                                 :error-output :string
                                 :ignore-error-status t)
             (unless (zerop status)
               (error "node wasm execution failed (~D): ~A" status err))
             (string-trim '(#\Space #\Tab #\Newline #\Return) out)))
      (ignore-errors (when (probe-file wasm-path) (delete-file wasm-path)))
      (ignore-errors (when (probe-file mjs-path) (delete-file mjs-path))))))

(defun tr-assert-zero-overhead (label ir)
  "Verify IR contains no trait/impl/vtable/call-indirect runtime artifacts."
  (let ((text (drogen:print-node ir)))
    (expect-true (format nil "~A: no def-trait in IR" label) (not (search "def-trait" text)))
    (expect-true (format nil "~A: no def-impl in IR" label) (not (search "def-impl" text)))
    (expect-true (format nil "~A: no vtable in IR" label) (not (search "vtable" text)))
    (expect-true (format nil "~A: no call-indirect in IR" label)
                 (not (search "call-indirect" text)))))

;;; -------------------------------------------------------------------------------------
;;; Stage-1 Positive cases
;;; -------------------------------------------------------------------------------------

(defun tr-check-basic-trait-impl ()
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
           "    (def-fn is-neq ((self i64) (that i64)) -> bool ! (pure)"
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
        (expect-true "tr-untouched: exact eq list returned" (eq same nodes)))
      (multiple-value-bind (same2 ctx diags2) (drogen:traits-elaborate-pre-monomorph nodes)
        (expect-equal "tr-untouched: pre-monomorph no diagnostics" 0 (length diags2))
        (expect-true "tr-untouched: pre-monomorph returns nil ctx" (null ctx))
        (expect-true "tr-untouched: pre-monomorph returns exact eq list" (eq same2 nodes)))
      (multiple-value-bind (same3 diags3) (drogen:traits-rewrite-post-monomorph nodes nil)
        (expect-equal "tr-untouched: post-monomorph no diagnostics" 0 (length diags3))
        (expect-true "tr-untouched: post-monomorph returns exact eq list" (eq same3 nodes))))))

;;; -------------------------------------------------------------------------------------
;;; Stage-1 Negative cases (diagnostics)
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
;;; Stage-2 Positive cases: bounded generics, sort/find/hash, multi-bounds, multi-param
;;; -------------------------------------------------------------------------------------

(defun tr-check-generic-find-sort-hash ()
  ;; Full end-to-end generic find, sort (ordered selection/median), and hash over i32 and
  ;; i64 with multiple bounds [t: eq hash], zero runtime overhead, Wasm & C99 emission,
  ;; and node Wasm execution parity.
  (let ((source
          (tr-source
           "(module tr-fsh"
           "  (version \"0.1\")"
           "  (exports find_i32 find_i64 sort_min_i32 sort_min_i64 hash_pair_i32 hash_pair_i64)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-trait ord [t]"
           "    (is-lt ((self t) (that t)) -> bool ! (pure)))"
           "  (def-trait hash [t]"
           "    (hash-code ((self t)) -> i64 ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-impl ord i32"
           "    (def-fn is-lt ((self i32) (that i32)) -> bool ! (pure) (i32.lt-s self that)))"
           "  (def-impl ord i64"
           "    (def-fn is-lt ((self i64) (that i64)) -> bool ! (pure) (i64.lt-s self that)))"
           "  (def-impl hash i32"
           "    (def-fn hash-code ((self i32)) -> i64 ! (pure) (i32.to-i64-s self)))"
           "  (def-impl hash i64"
           "    (def-fn hash-code ((self i64)) -> i64 ! (pure) self))"
           "  (def-fn find-in3 [t: eq] ((needle t) (a t) (b t) (c t)) -> i32 ! (pure)"
           "    (if (is-eq needle a) 0i32"
           "        (if (is-eq needle b) 1i32"
           "            (if (is-eq needle c) 2i32 -1i32))))"
           "  (def-fn sort-min3 [t: ord] ((a t) (b t) (c t)) -> t ! (pure)"
           "    (let [(m t (if (is-lt a b) a b))]"
           "      (if (is-lt m c) m c)))"
           "  (def-fn hash-if-eq [t: eq hash] ((a t) (b t)) -> i64 ! (pure)"
           "    (if (is-eq a b)"
           "        (i64.add (i64.mul (hash-code a) 31i64) (hash-code b))"
           "        0i64))"
           "  (def-fn find_i32 ((n i32)) -> i32 ! (pure)"
           "    (find-in3 [i32] n 10i32 20i32 30i32))"
           "  (def-fn find_i64 ((n i64)) -> i32 ! (pure)"
           "    (find-in3 [i64] n 100i64 200i64 300i64))"
           "  (def-fn sort_min_i32 ((a i32) (b i32) (c i32)) -> i32 ! (pure)"
           "    (sort-min3 [i32] a b c))"
           "  (def-fn sort_min_i64 ((a i64) (b i64) (c i64)) -> i64 ! (pure)"
           "    (sort-min3 [i64] a b c))"
           "  (def-fn hash_pair_i32 ((a i32) (b i32)) -> i64 ! (pure)"
           "    (hash-if-eq [i32] a b))"
           "  (def-fn hash_pair_i64 ((a i64) (b i64)) -> i64 ! (pure)"
           "    (hash-if-eq [i64] a b)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-equal "tr-fsh: lowers cleanly" 0 (length diags))
      (expect-true "tr-fsh: produces Core IR" (not (null ir)))
      (when ir
        (let ((names (tr-fn-names ir)))
          (dolist (expected '("find-in3__i32" "find-in3__i64"
                              "sort-min3__i32" "sort-min3__i64"
                              "hash-if-eq__i32" "hash-if-eq__i64"
                              "eq__i32__is-eq" "eq__i64__is-eq"
                              "ord__i32__is-lt" "ord__i64__is-lt"
                              "hash__i32__hash-code" "hash__i64__hash-code"))
            (expect-true (format nil "tr-fsh: emits ~A" expected)
                         (member expected names :test #'string=))))
        (tr-assert-zero-overhead "tr-fsh" ir)
        (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
          (expect-equal "tr-fsh: wasm backend succeeds" 0 (length wasm-diags))
          (expect-true "tr-fsh: wasm bytes non-empty" (plusp (length wasm)))
          (when (and (zerop (length wasm-diags)) (tr-node-available-p))
            (expect-equal "tr-fsh node: find_i32(20) == 1"
                          "1" (tr-run-wasm-node wasm "inst.find_i32(20)"))
            (expect-equal "tr-fsh node: find_i32(99) == -1"
                          "-1" (tr-run-wasm-node wasm "inst.find_i32(99)"))
            (expect-equal "tr-fsh node: find_i64(300n) == 2"
                          "2" (tr-run-wasm-node wasm "inst.find_i64(300n)"))
            (expect-equal "tr-fsh node: sort_min_i32(9, 2, 5) == 2"
                          "2" (tr-run-wasm-node wasm "inst.sort_min_i32(9, 2, 5)"))
            (expect-equal "tr-fsh node: sort_min_i64(50n, 10n, 30n) == 10"
                          "10" (tr-run-wasm-node wasm "inst.sort_min_i64(50n, 10n, 30n)"))
            (expect-equal "tr-fsh node: hash_pair_i32(7, 7) == 224"
                          "224" (tr-run-wasm-node wasm "inst.hash_pair_i32(7, 7)"))
            (expect-equal "tr-fsh node: hash_pair_i32(7, 8) == 0"
                          "0" (tr-run-wasm-node wasm "inst.hash_pair_i32(7, 8)"))
            (expect-equal "tr-fsh node: hash_pair_i64(5n, 5n) == 160"
                          "160" (tr-run-wasm-node wasm "inst.hash_pair_i64(5n, 5n)"))))
        (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
          (expect-equal "tr-fsh: c99 backend succeeds" 0 (length c99-diags))
          (expect-true "tr-fsh: c99 output non-empty" (plusp (length c99))))))))

(defun tr-check-custom-struct-trait ()
  ;; Generic bounded trait over a custom def-struct type alongside a scalar type
  ;; verifies pre-monomorph -> monomorph -> post-monomorph emits eq__key__is-eq and
  ;; same__key/same__i32 with zero runtime overhead.
  (let ((source
          (tr-source
           "(module tr-struct"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct key (hi i32) (lo i32))"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (alloc)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl eq key"
           "    (def-fn is-eq ((self key) (that key)) -> bool ! (alloc) #t))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (alloc)"
           "    (is-eq a b))"
           "  (def-fn main ((k1 key) (k2 key)) -> i32 ! (alloc)"
           "    (if (bool.and (same [i32] 4i32 4i32) (same [key] k1 k2)) 1i32 0i32)))")))
    (multiple-value-bind (nodes rdiags) (drogen:read-source source :file "tr-struct.drg")
      (expect-equal "tr-struct: reads cleanly" 0 (length rdiags))
      (multiple-value-bind (prep ctx pdiags) (drogen:traits-elaborate-pre-monomorph nodes)
        (expect-equal "tr-struct: pre-monomorph ok" 0 (length pdiags))
        (expect-true "tr-struct: returns traits context" (not (null ctx)))
        (multiple-value-bind (mono mdiags)
            (drogen:monomorphize-module
             prep
             :exempt-decl-names (drogen:traits-emitted-fn-names ctx))
          (expect-equal "tr-struct: monomorph ok" 0 (length mdiags))
          (multiple-value-bind (post odiags) (drogen:traits-rewrite-post-monomorph mono ctx)
            (expect-equal "tr-struct: post-monomorph ok" 0 (length odiags))
            (let ((text (drogen:print-program post)))
              (expect-true "tr-struct: emits eq__key__is-eq"
                           (and (search "def-fn eq__key__is-eq" text) t))
              (expect-true "tr-struct: emits same__key"
                           (and (search "def-fn same__key" text) t))
              (expect-true "tr-struct: emits same__i32"
                           (and (search "def-fn same__i32" text) t))
              (expect-true "tr-struct: rewrites call to eq__key__is-eq"
                           (and (search "(eq__key__is-eq a b)" text) t))
              (expect-true "tr-struct: no def-trait left" (null (search "def-trait" text)))
              (expect-true "tr-struct: no def-impl left" (null (search "def-impl" text)))
              (expect-true "tr-struct: no vtable" (null (search "vtable" text))))))))))

(defun tr-check-multi-param-bounds-and-mixed ()
  ;; Independent bounds [a: eq b: ord] and mixed [a b: eq].
  (let ((source
          (tr-source
           "(module tr-multibound"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-trait ord [t]"
           "    (is-lt ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl ord i64"
           "    (def-fn is-lt ((self i64) (that i64)) -> bool ! (pure) (i64.lt-s self that)))"
           "  (def-fn check-both [a: eq b: ord] ((x a) (y a) (p b) (q b)) -> bool ! (pure)"
           "    (bool.and (is-eq x y) (is-lt p q)))"
           "  (def-fn keep-second [a b: eq] ((unused a) (x b) (y b)) -> bool ! (pure)"
           "    (is-eq x y))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (bool.and (check-both [i32 i64] 3i32 3i32 1i64 9i64)"
           "                  (keep-second [i64 i32] 0i64 5i32 5i32))"
           "        1i32 0i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-equal "tr-multibound: lowers cleanly" 0 (length diags))
      (when ir
        (let ((names (tr-fn-names ir)))
          (expect-true "tr-multibound: emits check-both__i32_i64"
                       (member "check-both__i32_i64" names :test #'string=))
          (expect-true "tr-multibound: emits keep-second__i64_i32"
                       (member "keep-second__i64_i32" names :test #'string=)))
        (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
          (expect-equal "tr-multibound: wasm succeeds" 0 (length wasm-diags))
          (when (and (zerop (length wasm-diags)) (tr-node-available-p))
            (expect-equal "tr-multibound node: main() == 1"
                          "1" (tr-run-wasm-node wasm "inst.main()"))))
        (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
          (expect-equal "tr-multibound: c99 succeeds" 0 (length c99-diags))
          (expect-true "tr-multibound: c99 non-empty" (plusp (length c99))))))))

(defun tr-check-multi-param-trait ()
  ;; Multi-parameter trait (def-trait conv [a b] ...) with bracketed def-impl target.
  (let ((source
          (tr-source
           "(module tr-multiparam"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait conv [a b]"
           "    (into ((self a)) -> b ! (pure)))"
           "  (def-impl conv [i32 i64]"
           "    (def-fn into ((self i32)) -> i64 ! (pure) (i32.to-i64-s self)))"
           "  (def-fn main () -> i64 ! (pure)"
           "    (conv/into [i32 i64] 42i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-equal "tr-multiparam: lowers cleanly" 0 (length diags))
      (when ir
        (expect-true "tr-multiparam: emits conv__i32_i64__into"
                     (member "conv__i32_i64__into" (tr-fn-names ir) :test #'string=))
        (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
          (expect-equal "tr-multiparam: wasm succeeds" 0 (length wasm-diags))
          (when (and (zerop (length wasm-diags)) (tr-node-available-p))
            (expect-equal "tr-multiparam node: main() == 42"
                          "42" (tr-run-wasm-node wasm "inst.main()"))))
        (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
          (expect-equal "tr-multiparam: c99 succeeds" 0 (length c99-diags))
          (expect-true "tr-multiparam: c99 non-empty" (plusp (length c99))))))))

(defun tr-check-transitive-bounded-generic ()
  ;; A bounded generic calling another bounded generic at its own type parameter.
  (let ((source
          (tr-source
           "(module tr-trans"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-fn inner [u: eq] ((a u) (b u)) -> bool ! (pure)"
           "    (is-eq a b))"
           "  (def-fn outer [t: eq] ((a t) (b t)) -> bool ! (pure)"
           "    (inner [t] a b))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (outer [i32] 9i32 9i32) 1i32 0i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-equal "tr-trans: lowers cleanly" 0 (length diags))
      (when ir
        (let ((names (tr-fn-names ir)))
          (expect-true "tr-trans: emits inner__i32" (member "inner__i32" names :test #'string=))
          (expect-true "tr-trans: emits outer__i32" (member "outer__i32" names :test #'string=)))
        (tr-assert-zero-overhead "tr-trans" ir)
        (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
          (expect-equal "tr-trans: wasm succeeds" 0 (length wasm-diags))
          (when (and (zerop (length wasm-diags)) (tr-node-available-p))
            (expect-equal "tr-trans node: main() == 1"
                          "1" (tr-run-wasm-node wasm "inst.main()"))))))))

(defun tr-check-bounded-determinism-wasm-c99 ()
  ;; Reordering call sites and def-impls produces byte-identical Core IR, Wasm, and C99.
  (let ((src-a
          (tr-source
           "(module tr-bdet"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (pure) (is-eq a b))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (bool.and (same [i32] 1i32 1i32) (same [i64] 2i64 2i64)) 1i32 0i32)))"))
        (src-b
          (tr-source
           "(module tr-bdet"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (pure) (is-eq a b))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (bool.and (same [i32] 1i32 1i32) (same [i64] 2i64 2i64)) 1i32 0i32)))")))
    (multiple-value-bind (ir-a da) (tr-lower src-a)
      (multiple-value-bind (ir-b db) (tr-lower src-b)
        (expect-equal "tr-bdet: src-a lowers cleanly" 0 (length da))
        (expect-equal "tr-bdet: src-b lowers cleanly" 0 (length db))
        (expect-equal "tr-bdet: Core IR byte-identical"
                      (and ir-a (drogen:print-node ir-a))
                      (and ir-b (drogen:print-node ir-b)))
        (when (and ir-a ir-b)
          (multiple-value-bind (wa dwa) (drogen:emit-wasm-module ir-a)
            (multiple-value-bind (wb dwb) (drogen:emit-wasm-module ir-b)
              (expect-equal "tr-bdet: wasm-a ok" 0 (length dwa))
              (expect-equal "tr-bdet: wasm-b ok" 0 (length dwb))
              (expect-true "tr-bdet: Wasm bytes byte-identical" (equalp wa wb))))
          (multiple-value-bind (ca dca) (drogen:emit-c99-module ir-a)
            (multiple-value-bind (cb dcb) (drogen:emit-c99-module ir-b)
              (expect-equal "tr-bdet: c99-a ok" 0 (length dca))
              (expect-equal "tr-bdet: c99-b ok" 0 (length dcb))
              (expect-equal "tr-bdet: C99 text byte-identical" ca cb))))))))

;;; -------------------------------------------------------------------------------------
;;; Stage-2 Negative cases: bounds, unbound methods, effects, malformed syntax
;;; -------------------------------------------------------------------------------------

(defun tr-check-unknown-trait-bound ()
  (let ((source
          (tr-source
           "(module tr-unk-bound"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-fn f [t: missing] ((x t)) -> t ! (pure) x)"
           "  (def-fn main () -> i32 ! (pure) (f [i32] 1i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-unk-bound: rejected" (null ir))
      (expect-equal "tr-unk-bound: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (expect-equal "tr-unk-bound: stage traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3003"))))))

(defun tr-check-malformed-bounds ()
  (dolist (case (list (list "empty-bound" "[t:]")
                      (list "chained-empty" "[t: u: eq]")
                      (list "non-symbol" "[t: 123i32]")
                      (list "dup-param" "[t: eq t: ord]")))
    (let* ((label (first case))
           (bracket (second case))
           (source
             (tr-source
              "(module tr-bad-bound"
              "  (version \"0.1\")"
              "  (exports main)"
              "  (imports)"
              "  (def-trait eq [t] (is-eq ((self t) (that t)) -> bool ! (pure)))"
              "  (def-trait ord [t] (is-lt ((self t) (that t)) -> bool ! (pure)))"
              (format nil "  (def-fn f ~A ((x t)) -> t ! (pure) x)" bracket)
              "  (def-fn main () -> i32 ! (pure) 0i32))")))
      (multiple-value-bind (ir diags) (tr-lower source)
        (expect-true (format nil "tr-bad-bound ~A: rejected" label) (null ir))
        (expect-equal (format nil "tr-bad-bound ~A: DRG-E3003" label)
                      '("DRG-E3003") (tr-code-list diags))
        (expect-equal (format nil "tr-bad-bound ~A: stage traits" label)
                      "traits"
                      (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3003")))))))

(defun tr-check-unsatisfied-bound ()
  (let ((source
          (tr-source
           "(module tr-unsat"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i64"
           "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
           "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (pure) (is-eq a b))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (same [i32] 1i32 2i32) 1i32 0i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-unsat: rejected" (null ir))
      (expect-equal "tr-unsat: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (let ((d (tr-diag-with-code diags "DRG-E3003")))
        (expect-equal "tr-unsat: stage traits" "traits" (drogen:diagnostic-stage d))
        (expect-true "tr-unsat: mentions eq" (and (search "eq" (drogen:diagnostic-message d)) t))
        (expect-true "tr-unsat: mentions i32" (and (search "i32" (drogen:diagnostic-message d)) t))))))

(defun tr-check-missing-bound-propagation ()
  (let ((source
          (tr-source
           "(module tr-prop-fail"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-fn inner [u: eq] ((a u) (b u)) -> bool ! (pure) (is-eq a b))"
           "  (def-fn outer [t] ((a t) (b t)) -> bool ! (pure) (inner [t] a b))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (if (outer [i32] 1i32 1i32) 1i32 0i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-prop-fail: rejected" (null ir))
      (expect-equal "tr-prop-fail: DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

(defun tr-check-unbound-trait-method-call ()
  (let ((source
          (tr-source
           "(module tr-unbound-method"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait eq [t]"
           "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
           "  (def-trait hash [t]"
           "    (hash-code ((self t)) -> i64 ! (pure)))"
           "  (def-impl eq i32"
           "    (def-fn is-eq ((self i32) (that i32)) -> bool ! (pure) (i32.eq self that)))"
           "  (def-impl hash i32"
           "    (def-fn hash-code ((self i32)) -> i64 ! (pure) (i32.to-i64-s self)))"
           "  (def-fn bad [t: eq] ((a t)) -> i64 ! (pure)"
           "    (hash-code a))"
           "  (def-fn main () -> i64 ! (pure)"
           "    (bad [i32] 5i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-unbound-method: rejected" (null ir))
      (expect-equal "tr-unbound-method: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
      (let ((d (tr-diag-with-code diags "DRG-E3003")))
        (expect-equal "tr-unbound-method: stage traits" "traits" (drogen:diagnostic-stage d))
        (expect-true "tr-unbound-method: mentions hash"
                     (and (search "hash" (drogen:diagnostic-message d)) t))))))

(defun tr-check-bounded-effect-mismatch ()
  ;; Pure bounded generic calling an ! (alloc) trait method MUST be rejected with DRG-E3004.
  (let ((source
          (tr-source
           "(module tr-bound-eff"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait show [t]"
           "    (render ((self t)) -> i32 ! (alloc)))"
           "  (def-impl show i32"
           "    (def-fn render ((self i32)) -> i32 ! (alloc) self))"
           "  (def-fn bad [t: show] ((x t)) -> i32 ! (pure)"
           "    (render x))"
           "  (def-fn main () -> i32 ! (alloc)"
           "    (bad [i32] 1i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-bound-eff: rejected" (null ir))
      (expect-equal "tr-bound-eff: DRG-E3004" '("DRG-E3004") (tr-code-list diags))
      (expect-equal "tr-bound-eff: stage traits" "traits"
                    (drogen:diagnostic-stage (tr-diag-with-code diags "DRG-E3004")))))
  ;; Caller effect propagation: ! (alloc) bounded generic called from ! (pure) main fails DRG-E3004.
  (let ((source
          (tr-source
           "(module tr-bound-eff-caller"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait show [t]"
           "    (render ((self t)) -> i32 ! (alloc)))"
           "  (def-impl show i32"
           "    (def-fn render ((self i32)) -> i32 ! (alloc) self))"
           "  (def-fn ok [t: show] ((x t)) -> i32 ! (alloc)"
           "    (render x))"
           "  (def-fn main () -> i32 ! (pure)"
           "    (ok [i32] 1i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-bound-eff-caller: lowered IR exists" (not (null ir)))
      (expect-equal "tr-bound-eff-caller: lower ok" 0 (length diags))
      (when ir
        (let ((check-diags (nth-value 1 (drogen:check-ir-module ir))))
          (expect-true "tr-bound-eff-caller: checker reports DRG-E3004"
                       (not (null (tr-diag-with-code check-diags "DRG-E3004")))))))))

(defun tr-check-ambiguous-method-call ()
  (let ((source
          (tr-source
           "(module tr-ambig"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait a [t]"
           "    (score ((self t)) -> i32 ! (pure)))"
           "  (def-trait b [t]"
           "    (score ((self t)) -> i32 ! (pure)))"
           "  (def-impl a i32"
           "    (def-fn score ((self i32)) -> i32 ! (pure) self))"
           "  (def-impl b i32"
           "    (def-fn score ((self i32)) -> i32 ! (pure) self))"
           "  (def-fn f [t: a b] ((x t)) -> i32 ! (pure)"
           "    (score x))"
           "  (def-fn main () -> i32 ! (pure) (f [i32] 1i32)))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-ambig: rejected" (null ir))
      (expect-equal "tr-ambig: DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

(defun tr-check-multi-param-negatives ()
  ;; Multi-param trait method missing one type parameter.
  (let ((source
          (tr-source
           "(module tr-mp-bad"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait conv [a b]"
           "    (bad ((self a)) -> a ! (pure)))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-mp-bad: rejected" (null ir))
      (expect-equal "tr-mp-bad: DRG-E3003" '("DRG-E3003") (tr-code-list diags))))
  ;; Multi-param trait used as a single-parameter bound.
  (let ((source
          (tr-source
           "(module tr-mp-bound"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-trait conv [a b]"
           "    (into ((self a)) -> b ! (pure)))"
           "  (def-fn f [t: conv] ((x t)) -> t ! (pure) x)"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (ir diags) (tr-lower source)
      (expect-true "tr-mp-bound: rejected" (null ir))
      (expect-equal "tr-mp-bound: DRG-E3003" '("DRG-E3003") (tr-code-list diags)))))

;;; -------------------------------------------------------------------------------------
;;; Cross-module visibility, orphan rule, and coherence tests
;;; -------------------------------------------------------------------------------------

(defun tr-check-cross-module-trait-and-bound ()
  ;; Exported trait + impl in traits_mod, used via bounded generic in entry module.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports eq)"
                "  (imports)"
                "  (def-trait eq [t]"
                "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
                "  (def-impl eq i64"
                "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure)"
                "      (i64.eq self that))))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\"))"
                "  (def-fn same [t: eq] ((a t) (b t)) -> bool ! (pure)"
                "    (is-eq a b))"
                "  (def-fn main () -> i32 ! (pure)"
                "    (if (same [i64] 77i64 77i64) 1i32 0i32)))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-equal "tr-xmod: links cleanly" 0 (length diags))
       (expect-true "tr-xmod: produces linked Core IR" (not (null ir)))
       (when ir
         (tr-assert-zero-overhead "tr-xmod" ir)
         (multiple-value-bind (wasm wasm-diags) (drogen:emit-wasm-module ir)
           (expect-equal "tr-xmod: wasm succeeds" 0 (length wasm-diags))
           (when (and (zerop (length wasm-diags)) (tr-node-available-p))
             (expect-equal "tr-xmod node: main() == 1"
                           "1" (tr-run-wasm-node wasm "inst.main()"))))
         (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module ir)
           (expect-equal "tr-xmod: c99 succeeds" 0 (length c99-diags))
           (expect-true "tr-xmod: c99 non-empty" (plusp (length c99)))))))))

(defun tr-check-cross-module-owned-struct-impl ()
  ;; Valid non-orphan impl: foreign exported trait implemented on locally owned struct.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports eq)"
                "  (imports)"
                "  (def-trait eq [t]"
                "    (is-eq ((self t) (that t)) -> bool ! (alloc))))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\"))"
                "  (def-struct pair (a i32) (b i32))"
                "  (def-impl eq pair"
                "    (def-fn is-eq ((self pair) (that pair)) -> bool ! (alloc) #t))"
                "  (def-fn same [t: eq] ((x t) (y t)) -> bool ! (alloc) (is-eq x y))"
                "  (def-fn main () -> i32 ! (alloc) 1i32))")))
   (lambda (dir)
     (multiple-value-bind (program pdiags)
         (drogen:load-program-modules (merge-pathnames "main.drg" dir))
       (expect-equal "tr-xmod-owned: loads cleanly" 0 (length pdiags))
       (let* ((deps (drogen:loaded-program-order program))
              (tm (first deps))
              (app (second deps))
              (import-traits (mapcar (lambda (td) (cons (drogen::traits-trait-def-name td) td))
                                     (drogen::loaded-module-traits tm))))
         (multiple-value-bind (prep ctx diags)
             (drogen:traits-elaborate-pre-monomorph
              (drogen::loaded-module-nodes app)
              :import-traits import-traits
              :module-name (drogen:loaded-module-name app))
           (expect-equal "tr-xmod-owned: non-orphan impl accepted" 0 (length diags))
           (expect-true "tr-xmod-owned: produces context" (not (null ctx)))
           (expect-true "tr-xmod-owned: emits eq__pair__is-eq"
                        (and prep (search "eq__pair__is-eq" (drogen:print-program prep)) t))))))))

(defun tr-check-cross-module-unexported-trait ()
  ;; Referencing an unexported trait from another module is rejected with DRG-E3003.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports)"
                "  (imports)"
                "  (def-trait secret [t]"
                "    (ping ((self t)) -> i32 ! (pure))))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\"))"
                "  (def-fn f [t: secret] ((x t)) -> i32 ! (pure) (ping x))"
                "  (def-fn main () -> i32 ! (pure) 0i32))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "tr-xmod-priv: rejected" (null ir))
       (expect-equal "tr-xmod-priv: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
       (let ((d (tr-diag-with-code diags "DRG-E3003")))
         (expect-true "tr-xmod-priv: mentions not exported"
                      (and (search "not exported" (drogen:diagnostic-message d)) t)))))))

(defun tr-check-cross-module-orphan-rules ()
  ;; Case 1: foreign trait on primitive type -> orphan DRG-E3003.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports eq)"
                "  (imports)"
                "  (def-trait eq [t]"
                "    (is-eq ((self t) (that t)) -> bool ! (pure))))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\"))"
                "  (def-impl eq i64"
                "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
                "  (def-fn main () -> i32 ! (pure) 0i32))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "tr-orphan-prim: rejected" (null ir))
       (expect-equal "tr-orphan-prim: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
       (let ((d (tr-diag-with-code diags "DRG-E3003")))
         (expect-true "tr-orphan-prim: mentions Orphan"
                      (and (search "Orphan" (drogen:diagnostic-message d)) t))))))
  ;; Case 2: foreign trait on foreign struct from third module -> orphan DRG-E3003.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports eq)"
                "  (imports)"
                "  (def-trait eq [t]"
                "    (is-eq ((self t) (that t)) -> bool ! (pure))))"))
         (cons "types_mod.drg"
               (tr-source
                "(module types_mod"
                "  (version \"0.1\")"
                "  (exports)"
                "  (imports)"
                "  (def-struct token (id i32)))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\") (ty \"types_mod.drg\"))"
                "  (def-impl eq token"
                "    (def-fn is-eq ((self token) (that token)) -> bool ! (pure) #t))"
                "  (def-fn main () -> i32 ! (pure) 0i32))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "tr-orphan-foreign: rejected" (null ir))
       (expect-equal "tr-orphan-foreign: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
       (let ((d (tr-diag-with-code diags "DRG-E3003")))
         (expect-true "tr-orphan-foreign: mentions Orphan"
                      (and (search "Orphan" (drogen:diagnostic-message d)) t)))))))

(defun tr-check-cross-module-coherence ()
  ;; Overlapping impl of same trait for same type across two linked modules -> DRG-E3003.
  (tr-with-temp-modules
   (list (cons "traits_mod.drg"
               (tr-source
                "(module traits_mod"
                "  (version \"0.1\")"
                "  (exports eq)"
                "  (imports)"
                "  (def-trait eq [t]"
                "    (is-eq ((self t) (that t)) -> bool ! (pure)))"
                "  (def-impl eq i64"
                "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that))))"))
         (cons "main.drg"
               (tr-source
                "(module app"
                "  (version \"0.1\")"
                "  (exports main)"
                "  (imports (tm \"traits_mod.drg\"))"
                "  (def-impl eq i64"
                "    (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure) (i64.eq self that)))"
                "  (def-fn main () -> i32 ! (pure) 0i32))")))
   (lambda (dir)
     (multiple-value-bind (ir diags)
         (drogen:load-linked-program (merge-pathnames "main.drg" dir))
       (expect-true "tr-coherence: rejected" (null ir))
       (expect-equal "tr-coherence: DRG-E3003" '("DRG-E3003") (tr-code-list diags))
       (let ((d (tr-diag-with-code diags "DRG-E3003")))
         (expect-equal "tr-coherence: stage traits" "traits" (drogen:diagnostic-stage d))
         (expect-true "tr-coherence: reports Overlapping impl"
                      (and (search "Overlapping impl" (drogen:diagnostic-message d)) t))
         (expect-true "tr-coherence: mentions app" (and (search "app" (drogen:diagnostic-message d)) t))
         (expect-true "tr-coherence: mentions traits_mod"
                      (and (search "traits_mod" (drogen:diagnostic-message d)) t)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-traits-tests ()
  "Run every Stage-1 and Stage-2 traits check and return the number of checks that passed."
  (let ((*check-count* 0))
    ;; Stage 1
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
    ;; Stage 2 positive
    (tr-check-generic-find-sort-hash)
    (tr-check-custom-struct-trait)
    (tr-check-multi-param-bounds-and-mixed)
    (tr-check-multi-param-trait)
    (tr-check-transitive-bounded-generic)
    (tr-check-bounded-determinism-wasm-c99)
    ;; Stage 2 negative
    (tr-check-unknown-trait-bound)
    (tr-check-malformed-bounds)
    (tr-check-unsatisfied-bound)
    (tr-check-missing-bound-propagation)
    (tr-check-unbound-trait-method-call)
    (tr-check-bounded-effect-mismatch)
    (tr-check-ambiguous-method-call)
    (tr-check-multi-param-negatives)
    ;; Cross-module
    (tr-check-cross-module-trait-and-bound)
    (tr-check-cross-module-owned-struct-impl)
    (tr-check-cross-module-unexported-trait)
    (tr-check-cross-module-orphan-rules)
    (tr-check-cross-module-coherence)
    (when (zerop *check-count*)
      (error "traits checks produced no checks"))
    *check-count*))
