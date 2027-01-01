;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the deterministic Core IR optimization passes (#72).
;;;
;;; Every fixture is one Core IR module, built with the ast helper of
;;; tests/checker-tests.lisp, lowered from a surface module with lower-source, or read from
;;; an example file. Each optimized module is checked with check-ir-module and, for the
;;; end to end fixtures, emitted to WebAssembly and to C99 before and after the pass so the
;;; two emissions can be compared directly.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun ot-ast (form)
  "Convert one test form into a canonical AST node, extending the ast helper of
   tests/checker-tests.lisp with the (:i32 n), (:i64 n), (:u32 n), and (:u64 n) typed
   integer literal tags."
  (cond
    ((null form) (node-of :list '()))
    ((and (consp form)
          (member (first form) '(:i32 :i64 :u32 :u64) :test #'eq))
     (node-of :int (list :type (string-downcase (symbol-name (first form)))
                         :value (second form))))
    ((consp form)
     (if (keywordp (first form))
         (literal-node form)
         (node-of :list (mapcar #'ot-ast form))))
    (t (ast form))))

(defun ot-optimize (form)
  "Optimize one Core IR module written as a test form. Returns (values ir stats)."
  (let ((*test-offset* 0))
    (drogen:optimize-ir-module (ot-ast form) :level 1)))

(defun ot-fn-alist (module)
  "An alist of function name to the list of printed body instructions of module."
  (let ((result '()))
    (dolist (member (drogen::ir-children module))
      (when (and (drogen::ir-node-list-p member)
                 (equal "fns" (drogen::ir-head member)))
        (dolist (fn (rest (drogen::ir-children member)))
          (let ((name (drogen::ir-symbol-name (second (drogen::ir-children fn)))))
            (dolist (part (drogen::ir-children fn))
              (when (and (drogen::ir-node-list-p part)
                         (equal "body" (drogen::ir-head part)))
                (push (cons name (mapcar #'drogen:print-node
                                         (rest (drogen::ir-children part))))
                      result)))))))
    (nreverse result)))

(defun ot-body (name module)
  "The printed body instructions of the function named name, or nil."
  (cdr (assoc name (ot-fn-alist module) :test #'string=)))

(defun ot-expect-body (label name module expected)
  (expect-equal (format nil "opt: ~A: body of ~A" label name)
                expected
                (ot-body name module)))

(defun ot-check-clean (label module)
  "Every optimized fixture must still pass the Core IR checker."
  (multiple-value-bind (ok diagnostics) (drogen:check-ir-module module)
    (expect-equal (format nil "opt: ~A: the checker reports no diagnostics" label)
                  0 (length diagnostics))
    (expect-true (format nil "opt: ~A: the checker accepts the optimized module" label)
                 ok)))

(defun ot-expect-stats-keys (label stats)
  (expect-true (format nil "opt: ~A: the stats report a folded count" label)
               (integerp (getf stats :folded)))
  (expect-true (format nil "opt: ~A: the stats report a branch count" label)
               (integerp (getf stats :branches)))
  (expect-true (format nil "opt: ~A: the stats report a dce count" label)
               (integerp (getf stats :dce)))
  (expect-true (format nil "opt: ~A: the stats report a pass count" label)
               (and (integerp (getf stats :passes))
                    (>= (getf stats :passes) 1)
                    (<= (getf stats :passes) 4))))

;;; -------------------------------------------------------------------------------------
;;; Constant folding
;;; -------------------------------------------------------------------------------------

(defparameter *ot-fold-fixture*
  '(ir-module example/fold
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn fold-add (params) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.add (:i32 2) (:i32 3)))
        (return %t0)))
     (ir-fn fold-wrap (params) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.add (:i32 2147483647) (:i32 1)))
        (return %t0)))
     (ir-fn fold-shift (params) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.shl (:i32 1) (:i32 33)))
        (return %t0)))
     (ir-fn fold-not (params) (ret bool) (effects pure) (locals (%t0 bool))
       (body
        (let %t0 bool (bool.not (:bool t)))
        (return %t0)))
     (ir-fn fold-eqz (params) (ret bool) (effects pure) (locals (%t0 bool))
       (body
        (let %t0 bool (i32.eqz (:i32 0)))
        (return %t0)))
     (ir-fn fold-cmp (params) (ret bool) (effects pure) (locals (%t0 bool))
       (body
        (let %t0 bool (i32.lt-s (:i32 3) (:i32 5)))
        (return %t0)))
     (ir-fn fold-macros (params) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (let %t0 i32 (binop i32.sub (:i32 10) (:i32 4)))
        (return %t0))))
    (exports)))

(defun ot-check-constant-folding ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-fold-fixture*)
    (ot-check-clean "constant folding" optimized)
    (ot-expect-body "constant folding" "fold-add" optimized
                    '("(let %t0 i32 5i32)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-wrap" optimized
                    '("(let %t0 i32 -2147483648i32)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-shift" optimized
                    '("(let %t0 i32 2i32)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-not" optimized
                    '("(let %t0 bool #f)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-eqz" optimized
                    '("(let %t0 bool #t)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-cmp" optimized
                    '("(let %t0 bool #t)" "(return %t0)"))
    (ot-expect-body "constant folding" "fold-macros" optimized
                    '("(let %t0 i32 6i32)" "(return %t0)"))
    (ot-expect-stats-keys "constant folding" stats)
    (expect-equal "opt: constant folding: every folded binding is counted"
                  7 (getf stats :folded))
    (expect-equal "opt: constant folding: no branch is simplified"
                  0 (getf stats :branches))
    (expect-equal "opt: constant folding: no temporary is dropped"
                  0 (getf stats :dce))))

;;; -------------------------------------------------------------------------------------
;;; Operators that must never fold
;;; -------------------------------------------------------------------------------------

(defparameter *ot-no-fold-fixture*
  '(ir-module example/no-fold
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn no-div (params) (ret i32) (effects panic) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.div-s (:i32 1) (:i32 0)))
        (return %t0)))
     (ir-fn no-rem (params) (ret i32) (effects panic) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.rem-s (:i32 1) (:i32 0)))
        (return %t0)))
     (ir-fn no-float (params) (ret f64) (effects pure) (locals (%t0 f64))
       (body
        (let %t0 f64 (f64.add (:float "f64" "0.5") (:float "f64" "0.25")))
        (return %t0)))
     (ir-fn no-trunc (params) (ret i32) (effects panic) (locals (%t0 i32))
       (body
        (let %t0 i32 (f64.to-i32-trunc-s (:float "f64" "1.5")))
        (return %t0))))
    (exports)))

(defun ot-check-no-fold ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-no-fold-fixture*)
    (ot-check-clean "non folding operators" optimized)
    (ot-expect-body "non folding operators" "no-div" optimized
                    '("(let %t0 i32 (i32.div-s 1i32 0i32))" "(return %t0)"))
    (ot-expect-body "non folding operators" "no-rem" optimized
                    '("(let %t0 i32 (i32.rem-s 1i32 0i32))" "(return %t0)"))
    (ot-expect-body "non folding operators" "no-float" optimized
                    '("(let %t0 f64 (f64.add 0.5f64 0.25f64))" "(return %t0)"))
    (ot-expect-body "non folding operators" "no-trunc" optimized
                    '("(let %t0 i32 (f64.to-i32-trunc-s 1.5f64))" "(return %t0)"))
    (expect-equal "opt: non folding operators: nothing is folded"
                  0 (getf stats :folded))
    (expect-equal "opt: non folding operators: nothing is dropped"
                  0 (getf stats :dce))))

;;; -------------------------------------------------------------------------------------
;;; Trivial branch selection
;;; -------------------------------------------------------------------------------------

(defparameter *ot-branch-fixture*
  '(ir-module example/branch
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn pick-then (params (a i32) (b i32)) (ret i32) (effects pure) (locals)
       (body
        (if (:bool t) (then (return a)) (else (return b)))))
     (ir-fn pick-else (params (a i32) (b i32)) (ret i32) (effects pure) (locals)
       (body
        (if (:bool nil) (then (return a)) (else (return b)))))
     (ir-fn pick-runtime (params (c bool) (a i32) (b i32)) (ret i32) (effects pure)
       (locals)
       (body
        (if c (then (return a)) (else (return b))))))
    (exports)))

(defun ot-check-branch-selection ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-branch-fixture*)
    (ot-check-clean "branch selection" optimized)
    (ot-expect-body "branch selection" "pick-then" optimized '("(return a)"))
    (ot-expect-body "branch selection" "pick-else" optimized '("(return b)"))
    (ot-expect-body "branch selection" "pick-runtime" optimized
                    '("(if c (then (return a)) (else (return b)))"))
    (expect-equal "opt: branch selection: two literal branches are simplified"
                  2 (getf stats :branches))
    (expect-equal "opt: branch selection: no binding is folded"
                  0 (getf stats :folded))
    (expect-equal "opt: branch selection: no temporary is dropped"
                  0 (getf stats :dce))))

;;; -------------------------------------------------------------------------------------
;;; Dead pure temporary elimination
;;; -------------------------------------------------------------------------------------

(defparameter *ot-dce-fixture*
  '(ir-module example/dce
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn dead-op (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.mul x x))
        (return x)))
     (ir-fn dead-literal (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32))
       (body
        (let %t0 i32 (i32.add (:i32 1) (:i32 2)))
        (let %t1 i32 (i32.add x (:i32 1)))
        (return %t1)))
     (ir-fn kept (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.add x (:i32 1)))
        (return %t0)))
     (ir-fn branch-dead (params (c bool) (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32))
       (body
        (if c
            (then (let %t0 i32 (i32.mul x x)) (return x))
            (else (return x))))))
    (exports)))

(defun ot-check-dce ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-dce-fixture*)
    (ot-check-clean "dead temporary elimination" optimized)
    (ot-expect-body "dead temporary elimination" "dead-op" optimized
                    '("(return x)"))
    (ot-expect-body "dead temporary elimination" "dead-literal" optimized
                    '("(let %t1 i32 (i32.add x 1i32))" "(return %t1)"))
    (ot-expect-body "dead temporary elimination" "kept" optimized
                    '("(let %t0 i32 (i32.add x 1i32))" "(return %t0)"))
    (ot-expect-body "dead temporary elimination" "branch-dead" optimized
                    '("(if c (then (return x)) (else (return x)))"))
    (expect-equal "opt: dead temporary elimination: three dead bindings are removed"
                  3 (getf stats :dce))
    (expect-equal "opt: dead temporary elimination: one binding is folded"
                  1 (getf stats :folded))))

;;; -------------------------------------------------------------------------------------
;;; Dead temporaries nested in branches and loops
;;; -------------------------------------------------------------------------------------

(defparameter *ot-dce-nested-fixture*
  '(ir-module example/dce-nested
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn nested-use (params (c bool) (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.add x x))
        (if c (then (return %t0)) (else (return x)))))
     (ir-fn chain (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %t0 i32 (i32.mul x x))
        (let %t1 i32 (i32.add %t0 x))
        (let %t2 i32 (i32.sub %t1 x))
        (return x)))
     (ir-fn loop-dead (params (n i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 bool))
       (body
        (loop ((i i32 (:i32 0)))
          (let %t0 i32 (i32.mul i i))
          (let %t1 i32 (i32.add i (:i32 1)))
          (let %t2 bool (i32.lt-s i n))
          (if %t2 (then (recur %t1)) (else (return i)))))))
    (exports)))

(defun ot-check-dce-nested ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-dce-nested-fixture*)
    (ot-check-clean "nested dead temporaries" optimized)
    (ot-expect-body "nested dead temporaries" "nested-use" optimized
                    '("(let %t0 i32 (i32.add x x))"
                      "(if c (then (return %t0)) (else (return x)))"))
    (ot-expect-body "nested dead temporaries" "chain" optimized
                    '("(return x)"))
    (ot-expect-body "nested dead temporaries" "loop-dead" optimized
                    '("(loop ((i i32 0i32)) (let %t1 i32 (i32.add i 1i32)) (let %t2 bool (i32.lt-s i n)) (if %t2 (then (recur %t1)) (else (return i))))"))
    (expect-equal "opt: nested dead temporaries: four dead bindings are removed"
                  4 (getf stats :dce))
    (expect-true "opt: nested dead temporaries: the chain needs a fixed point"
                 (and (>= (getf stats :passes) 3)
                      (<= (getf stats :passes) 4)))))

;;; -------------------------------------------------------------------------------------
;;; Effectful bindings are preserved
;;; -------------------------------------------------------------------------------------

(defparameter *ot-effect-fixture*
  '(ir-module example/effects
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn effects (params (p i32) (v i32)) (ret i32) (effects alloc io panic)
       (locals (%t0 unit) (%t1 unit) (%t2 i32) (%t3 i32))
       (body
        (let %t0 unit (mem-store-i32 p v))
        (let %t1 unit (print-i32 v))
        (let %t3 i32 (i32.div-s v (:i32 1)))
        (let %t2 i32 (i32.add v v))
        (return %t2))))
    (exports)))

(defun ot-check-effectful-preserved ()
  (multiple-value-bind (optimized stats) (ot-optimize *ot-effect-fixture*)
    (ot-check-clean "effectful bindings" optimized)
    (ot-expect-body "effectful bindings" "effects" optimized
                    '("(let %t0 unit (mem-store-i32 p v))"
                      "(let %t1 unit (print-i32 v))"
                      "(let %t3 i32 (i32.div-s v 1i32))"
                      "(let %t2 i32 (i32.add v v))"
                      "(return %t2)"))
    (expect-equal "opt: effectful bindings: none of them is dropped"
                  0 (getf stats :dce))
    (expect-equal "opt: effectful bindings: none of them is folded"
                  0 (getf stats :folded))))

;;; -------------------------------------------------------------------------------------
;;; Level 0 and determinism
;;; -------------------------------------------------------------------------------------

(defun ot-check-level-zero ()
  (let ((original (ot-ast *ot-fold-fixture*)))
    (multiple-value-bind (returned stats)
        (drogen:optimize-ir-module original :level 0)
      (expect-true "opt: level 0 returns the same node object" (eq returned original))
      (expect-equal "opt: level 0 returns the exact unoptimized structure"
                    (drogen:print-node original)
                    (drogen:print-node returned))
      (expect-equal "opt: level 0 reports a zero folded count" 0 (getf stats :folded))
      (expect-equal "opt: level 0 reports a zero branch count" 0 (getf stats :branches))
      (expect-equal "opt: level 0 reports a zero dce count" 0 (getf stats :dce))
      (expect-equal "opt: level 0 reports zero passes" 0 (getf stats :passes)))))

(defun ot-check-deterministic ()
  (multiple-value-bind (first-ir first-stats) (ot-optimize *ot-fold-fixture*)
    (multiple-value-bind (second-ir second-stats) (ot-optimize *ot-fold-fixture*)
      (expect-equal "opt: optimizing twice prints identical Core IR"
                    (drogen:print-node first-ir)
                    (drogen:print-node second-ir))
      (expect-equal "opt: optimizing twice reports identical stats" first-stats second-stats)))
  (multiple-value-bind (optimized default-stats) (ot-optimize *ot-branch-fixture*)
    (declare (ignore optimized))
    (expect-true "opt: the default level optimizes"
                 (> (getf default-stats :branches) 0)))
  (let ((original (ot-ast *ot-branch-fixture*)))
    (multiple-value-bind (by-default default-stats) (drogen:optimize-ir-module original)
      (multiple-value-bind (explicit explicit-stats)
          (drogen:optimize-ir-module original :level 1)
        (expect-equal "opt: the default level is level 1"
                      (drogen:print-node by-default)
                      (drogen:print-node explicit))
        (expect-equal "opt: the default level reports the same stats"
                      default-stats explicit-stats)))))

;;; -------------------------------------------------------------------------------------
;;; End to end equivalence across both backends
;;; -------------------------------------------------------------------------------------

(defun ot-fold-source ()
  "A surface module whose only foldable subexpression is the constant product 6 times 7."
  (lt-source
   "(module example/opt"
   "  (version \"0.1\")"
   "  (exports calc)"
   "  (imports)"
   "  (def-fn calc ((x i32)) -> i32 ! (pure)"
   "    (i32.add (i32.mul 6i32 7i32) x)))"))

(defun ot-check-end-to-end ()
  (multiple-value-bind (ir diags)
      (drogen:lower-source (ot-fold-source) :file "opt-test.drg")
    (expect-equal "opt: end to end: lowering reports no diagnostics" 0 (length diags))
    (expect-true "opt: end to end: lowering produces Core IR" (not (null ir)))
    ;; before optimization
    (multiple-value-bind (ok before-diags) (drogen:check-ir-module ir)
      (expect-equal "opt: end to end: the original module checks clean"
                    0 (length before-diags))
      (expect-true "opt: end to end: the original module is accepted" ok))
    (multiple-value-bind (wasm-before wasm-before-diags) (drogen:emit-wasm-module ir)
      (expect-equal "opt: end to end: wasm emission before the pass reports no diagnostics"
                    0 (length wasm-before-diags))
      (multiple-value-bind (c99-before c99-before-diags) (drogen:emit-c99-module ir)
        (expect-equal "opt: end to end: c99 emission before the pass reports no diagnostics"
                      0 (length c99-before-diags))
        (expect-true "opt: end to end: the original c99 unit is non-empty"
                     (and (stringp c99-before) (> (length c99-before) 0)))
        ;; after optimization
        (multiple-value-bind (optimized stats)
            (drogen:optimize-ir-module ir :level 1)
          (expect-equal "opt: end to end: the foldable binding is folded"
                        '("(let %t0 i32 42i32)"
                          "(let %t1 i32 (i32.add %t0 x))"
                          "(return %t1)")
                        (ot-body "calc" optimized))
          (expect-equal "opt: end to end: one binding is folded"
                        1 (getf stats :folded))
          (multiple-value-bind (ok after-diags) (drogen:check-ir-module optimized)
            (expect-equal "opt: end to end: the optimized module checks clean"
                          0 (length after-diags))
            (expect-true "opt: end to end: the optimized module is accepted" ok))
          (multiple-value-bind (wasm-after wasm-after-diags)
              (drogen:emit-wasm-module optimized)
            (expect-equal
             "opt: end to end: wasm emission after the pass reports no diagnostics"
             0 (length wasm-after-diags))
            (expect-true "opt: end to end: the optimized wasm module is a binary"
                         (and (vectorp wasm-after) (> (length wasm-after) 8)))
            (expect-true "opt: end to end: the optimized wasm module shrinks"
                         (< (length wasm-after) (length wasm-before)))
            (multiple-value-bind (wasm-again again-diags)
                (drogen:emit-wasm-module optimized)
              (expect-equal "opt: end to end: the second wasm emission is clean"
                            0 (length again-diags))
              (expect-true "opt: end to end: wasm emission is byte identical"
                           (equalp wasm-after wasm-again))))
          (multiple-value-bind (c99-after c99-after-diags)
              (drogen:emit-c99-module optimized)
            (expect-equal
             "opt: end to end: c99 emission after the pass reports no diagnostics"
             0 (length c99-after-diags))
            (expect-true "opt: end to end: the optimized c99 unit is non-empty"
                         (and (stringp c99-after) (> (length c99-after) 0)))
            (expect-true "opt: end to end: the optimized c99 unit shrinks"
                         (<= (length c99-after) (length c99-before)))
            (multiple-value-bind (c99-again again-diags)
                (drogen:emit-c99-module optimized)
              (expect-equal "opt: end to end: the second c99 emission is clean"
                            0 (length again-diags))
              (expect-equal "opt: end to end: c99 emission is text identical"
                            c99-after c99-again))))))))

;;; -------------------------------------------------------------------------------------
;;; The shipped examples stay valid and never grow
;;; -------------------------------------------------------------------------------------

(defun ot-example-path (name)
  "The path of one shipped example, resolved through ASDF so it is cwd independent."
  (merge-pathnames (make-pathname :directory '(:relative "examples") :name name :type "drg")
                   (asdf:system-source-directory "drogen")))

(defun ot-check-example (name)
  (let* ((label (format nil "opt: example ~A" name))
         (source (uiop:read-file-string (ot-example-path name) :external-format :utf-8)))
    (multiple-value-bind (ir diags) (drogen:lower-source source :file (concatenate 'string name ".drg"))
      (expect-equal (format nil "~A: lowering reports no diagnostics" label)
                    0 (length diags))
      (multiple-value-bind (wasm-before before-diags) (drogen:emit-wasm-module ir)
        (expect-equal (format nil "~A: wasm emission before the pass is clean" label)
                      0 (length before-diags))
        (multiple-value-bind (optimized stats) (drogen:optimize-ir-module ir :level 1)
          (declare (ignore stats))
          (multiple-value-bind (ok after-diags) (drogen:check-ir-module optimized)
            (expect-equal (format nil "~A: the optimized module checks clean" label)
                          0 (length after-diags))
            (expect-true (format nil "~A: the optimized module is accepted" label) ok))
          (multiple-value-bind (optimized-again again-stats)
              (drogen:optimize-ir-module ir :level 1)
            (declare (ignore again-stats))
            (expect-equal (format nil "~A: optimization is deterministic" label)
                          (drogen:print-node optimized)
                          (drogen:print-node optimized-again)))
          (multiple-value-bind (wasm-after after-wasm-diags)
              (drogen:emit-wasm-module optimized)
            (expect-equal (format nil "~A: wasm emission after the pass is clean" label)
                          0 (length after-wasm-diags))
            (expect-true (format nil "~A: the optimized wasm module never grows" label)
                         (<= (length wasm-after) (length wasm-before))))
          (multiple-value-bind (c99 c99-diags) (drogen:emit-c99-module optimized)
            (expect-equal (format nil "~A: c99 emission after the pass is clean" label)
                          0 (length c99-diags))
            (expect-true (format nil "~A: the optimized c99 unit is non-empty" label)
                         (and (stringp c99) (> (length c99) 0)))))))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic SSA scaffolding: CFG, dominance, effect metadata, and spans
;;; -------------------------------------------------------------------------------------
;;;
;;; These tests pin the internal scaffolding of docs/SSA_OPTIMIZER.md sections 3.2 to 3.6:
;;; the block numbering, the reachability, reverse post-order, immediate dominator,
;;; dominator tree, and dominance frontier analyses, the block parameter arity check, the
;;; effect metadata, and the span of every recorded instruction. They leave every
;;; optimize-ir-module test above exactly as it is, because the scaffolding changes neither
;;; the module that function returns nor its statistics plist.

(defun ot-module-fn (module name)
  "The (ir-fn ...) node of module named name, or nil."
  (dolist (member (drogen::ir-children module))
    (when (and (drogen::ir-node-list-p member)
               (equal "fns" (drogen::ir-head member)))
      (dolist (fn (rest (drogen::ir-children member)))
        (let ((fn-name (drogen::ir-symbol-name (second (drogen::ir-children fn)))))
          (when (and (stringp fn-name) (string= fn-name name))
            (return-from ot-module-fn fn))))))
  nil)

(defun ot-ssa (form name)
  "The ssa-fn of the function named name of one test module form, with the dominance
   analyses of section 3.3 computed."
  (drogen::ssa-compute-dominance
   (drogen::ssa-build-fn-cfg (ot-module-fn (ot-ast form) name))))

(defun ot-ssa-block (sfn index)
  "The block of sfn at the dense index index."
  (aref (drogen::ssa-fn-blocks sfn) index))

(defun ot-ssa-vector-list (vector)
  "The elements of vector as a list, so two vectors compare with equal."
  (let ((result '()))
    (dotimes (i (length vector) (nreverse result))
      (push (aref vector i) result))))

(defun ot-ssa-instrs (sfn)
  "Every ssa-instr of sfn in block index and instruction order."
  (let ((result '()))
    (dotimes (i (length (drogen::ssa-fn-blocks sfn)) (nreverse result))
      (dolist (instr (drogen::ssa-block-instrs (ot-ssa-block sfn i)))
        (push instr result)))))

(defparameter *ot-ssa-linear*
  '(ir-module example/ssa-linear
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn linear (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (let %t0 i32 (i32.add x (:i32 1)))
        (return %t0))))
    (exports)))

(defparameter *ot-ssa-diamond*
  '(ir-module example/ssa-diamond
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn diamond (params (c bool) (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32))
       (body
        (if c
            (then (let %t0 i32 (i32.add x (:i32 1))))
            (else (let %t0 i32 (i32.sub x (:i32 1)))))
        (return %t0))))
    (exports)))

(defparameter *ot-ssa-loop*
  '(ir-module example/ssa-loop
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn sum (params (n i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 bool))
       (body
        (loop ((i i32 (:i32 0)) (acc i32 (:i32 0)))
          (let %t0 i32 (i32.add acc i))
          (let %t1 bool (i32.lt-s i n))
          (if %t1
              (then (recur (i32.add i (:i32 1)) %t0))
              (else (return %t0)))))))
    (exports)))

(defparameter *ot-ssa-both-return*
  '(ir-module example/ssa-both-return
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn both-return (params (c bool) (x i32)) (ret i32) (effects pure) (locals)
       (body
        (if c (then (return x)) (else (return x))))))
    (exports)))

(defun ot-check-ssa-linear ()
  (let* ((sfn (ot-ssa *ot-ssa-linear* "linear"))
         (blocks (drogen::ssa-fn-blocks sfn)))
    (expect-equal "opt: ssa linear: one block" 1 (length blocks))
    (expect-equal "opt: ssa linear: the entry block is reachable"
                  t (aref (drogen::ssa-fn-reachable sfn) 0))
    (expect-equal "opt: ssa linear: the reverse post-order is the entry block"
                  '(0) (drogen::ssa-fn-rpo sfn))
    (expect-equal "opt: ssa linear: the entry dominates itself"
                  0 (aref (drogen::ssa-fn-idom sfn) 0))
    (expect-equal "opt: ssa linear: the block ends with one return terminator"
                  :return (drogen::ssa-term-kind (drogen::ssa-block-term (ot-ssa-block sfn 0))))
    (expect-equal "opt: ssa linear: the block records its one instruction"
                  1 (length (drogen::ssa-block-instrs (ot-ssa-block sfn 0))))
    (expect-equal "opt: ssa linear: the block has no dominance frontier"
                  '() (aref (drogen::ssa-fn-dom-frontiers sfn) 0))
    (expect-true "opt: ssa linear: the entry dominates the entry"
                 (drogen::ssa-dominates-p sfn 0 0))
    (multiple-value-bind (ok reason) (drogen::ssa-roundtrip-check sfn)
      (expect-true "opt: ssa linear: the block parameter form holds" ok)
      (expect-equal "opt: ssa linear: the block parameter check reports no reason"
                    nil reason))))

(defun ot-check-ssa-diamond ()
  (let* ((sfn (ot-ssa *ot-ssa-diamond* "diamond"))
         (frontiers (drogen::ssa-fn-dom-frontiers sfn))
         (idom (drogen::ssa-fn-idom sfn)))
    (expect-equal "opt: ssa diamond: four blocks" 4 (length (drogen::ssa-fn-blocks sfn)))
    (expect-equal "opt: ssa diamond: the entry branches to the then block first"
                  '(1 2) (drogen::ssa-block-succs (ot-ssa-block sfn 0)))
    (expect-equal "opt: ssa diamond: the join block has two predecessors"
                  '(1 2) (drogen::ssa-block-preds (ot-ssa-block sfn 3)))
    (expect-equal "opt: ssa diamond: the entry block ends with a branch terminator"
                  :branch (drogen::ssa-term-kind (drogen::ssa-block-term (ot-ssa-block sfn 0))))
    (expect-equal "opt: ssa diamond: the entry is the immediate dominator of the join"
                  0 (aref idom 3))
    (expect-equal "opt: ssa diamond: the then block is in the frontier of the then arm"
                  '(3) (aref frontiers 1))
    (expect-equal "opt: ssa diamond: the else block is in the frontier of the else arm"
                  '(3) (aref frontiers 2))
    (expect-equal "opt: ssa diamond: the join has no dominance frontier"
                  '() (aref frontiers 3))
    (expect-equal "opt: ssa diamond: the reverse post-order is deterministic"
                  '(0 2 1 3) (drogen::ssa-fn-rpo sfn))
    (expect-true "opt: ssa diamond: the entry dominates the join"
                 (drogen::ssa-dominates-p sfn 0 3))
    (expect-true "opt: ssa diamond: the entry dominates the then arm"
                 (drogen::ssa-dominates-p sfn 0 1))
    (expect-true "opt: ssa diamond: the then arm does not dominate the join"
                 (not (drogen::ssa-dominates-p sfn 1 3)))
    (expect-true "opt: ssa diamond: the else arm does not dominate the then arm"
                 (not (drogen::ssa-dominates-p sfn 2 1)))
    (multiple-value-bind (ok reason) (drogen::ssa-roundtrip-check sfn)
      (expect-true "opt: ssa diamond: the block parameter form holds" ok)
      (expect-equal "opt: ssa diamond: the block parameter check reports no reason"
                    nil reason))))

(defun ot-check-ssa-loop ()
  (let* ((sfn (ot-ssa *ot-ssa-loop* "sum"))
         (frontiers (drogen::ssa-fn-dom-frontiers sfn))
         (idom (drogen::ssa-fn-idom sfn))
         (reachable (drogen::ssa-fn-reachable sfn)))
    (expect-equal "opt: ssa loop: six blocks" 6 (length (drogen::ssa-fn-blocks sfn)))
    (expect-equal "opt: ssa loop: the header carries one parameter per loop variable"
                  2 (length (drogen::ssa-block-params (ot-ssa-block sfn 1))))
    (expect-equal "opt: ssa loop: the preheader enters the header" '(1)
                  (drogen::ssa-block-succs (ot-ssa-block sfn 0)))
    (expect-equal "opt: ssa loop: the header has the preheader and the back edge as predecessors"
                  '(0 2) (drogen::ssa-block-preds (ot-ssa-block sfn 1)))
    (expect-equal "opt: ssa loop: the preheader dominates the header" 0 (aref idom 1))
    (expect-equal "opt: ssa loop: the header dominates the loop body" 1 (aref idom 2))
    (expect-true "opt: ssa loop: the header dominates the body"
                 (drogen::ssa-dominates-p sfn 1 2))
    (expect-true "opt: ssa loop: the body does not dominate the header"
                 (not (drogen::ssa-dominates-p sfn 2 1)))
    (expect-true "opt: ssa loop: the immediate dominator fixed point iterates at least once"
                 (>= (drogen::ssa-fn-idom-iters sfn) 1))
    (expect-equal "opt: ssa loop: the reverse post-order is deterministic"
                  '(0 1 3 2) (drogen::ssa-fn-rpo sfn))
    (expect-equal "opt: ssa loop: the back edge block is in the frontier of the header"
                  '(1) (aref frontiers 2))
    (expect-equal "opt: ssa loop: the join of the branch is unreachable" nil (aref reachable 4))
    (expect-equal "opt: ssa loop: the exit of the loop is unreachable" nil (aref reachable 5))
    (multiple-value-bind (ok reason) (drogen::ssa-roundtrip-check sfn)
      (expect-true "opt: ssa loop: the block parameter arity holds" ok)
      (expect-equal "opt: ssa loop: the block parameter check reports no reason" nil reason))))

(defun ot-check-ssa-unreachable ()
  (let* ((sfn (ot-ssa *ot-ssa-both-return* "both-return"))
         (reachable (drogen::ssa-fn-reachable sfn))
         (rpo (drogen::ssa-fn-rpo sfn)))
    (expect-equal "opt: ssa unreachable: four blocks" 4
                  (length (drogen::ssa-fn-blocks sfn)))
    (expect-equal "opt: ssa unreachable: the first three blocks are reachable"
                  '(t t t nil) (ot-ssa-vector-list reachable))
    (expect-equal "opt: ssa unreachable: the join block is not in the reverse post-order"
                  nil (member 3 rpo))
    (expect-equal "opt: ssa unreachable: the reverse post-order lists the reachable blocks only"
                  '(0 2 1) rpo)
    (expect-equal "opt: ssa unreachable: the join block has no immediate dominator"
                  -1 (aref (drogen::ssa-fn-idom sfn) 3))
    (expect-true "opt: ssa unreachable: an unreachable block dominates nothing"
                 (not (drogen::ssa-dominates-p sfn 0 3)))
    (multiple-value-bind (ok reason) (drogen::ssa-roundtrip-check sfn)
      (expect-true "opt: ssa unreachable: the block parameter form holds" ok)
      (expect-equal "opt: ssa unreachable: the block parameter check reports no reason"
                    nil reason))))

(defun ot-ssa-effect (form)
  "The effect metadata plist of one Core IR instruction written as a test form."
  (drogen::ssa-classify-instr (ot-ast form)))

(defun ot-check-ssa-effects ()
  (let ((pure (ot-ssa-effect '(i32.add x y)))
        (div (ot-ssa-effect '(i32.div-s x y)))
        (trunc (ot-ssa-effect '(f64.to-i32-trunc-s x)))
        (load (ot-ssa-effect '(load p)))
        (store (ot-ssa-effect '(store p v)))
        (mem-store (ot-ssa-effect '(mem-store-i32 p v)))
        (call (ot-ssa-effect '(call f x)))
        (unsafe (ot-ssa-effect '(unsafe)))
        (print (ot-ssa-effect '(print-i32 x)))
        (alloc (ot-ssa-effect '(alloc i32)))
        (unreachable (ot-ssa-effect '(unreachable)))
        (unknown (ot-ssa-effect '(frobnicate x))))
    (expect-equal "opt: ssa effects: an integer add is pure" t (getf pure :pure-p))
    (expect-equal "opt: ssa effects: an integer add is no barrier" nil (getf pure :barrier-p))
    (expect-equal "opt: ssa effects: a division traps" t (getf div :trapping-p))
    (expect-equal "opt: ssa effects: a division is not pure" nil (getf div :pure-p))
    (expect-equal "opt: ssa effects: a division is no barrier" nil (getf div :barrier-p))
    (expect-equal "opt: ssa effects: a trapping truncation traps" t (getf trunc :trapping-p))
    (expect-equal "opt: ssa effects: a load reads memory" t (getf load :reads-memory-p))
    (expect-equal "opt: ssa effects: a load does not write memory"
                  nil (getf load :writes-memory-p))
    (expect-equal "opt: ssa effects: a store writes memory" t (getf store :writes-memory-p))
    (expect-equal "opt: ssa effects: a memory store writes memory"
                  t (getf mem-store :writes-memory-p))
    (expect-equal "opt: ssa effects: a memory store is not pure" nil (getf mem-store :pure-p))
    (expect-equal "opt: ssa effects: a call is a barrier" t (getf call :barrier-p))
    (expect-equal "opt: ssa effects: a call is not pure" nil (getf call :pure-p))
    (expect-equal "opt: ssa effects: an unsafe operation is a barrier" t (getf unsafe :barrier-p))
    (expect-equal "opt: ssa effects: an io print is a barrier" t (getf print :barrier-p))
    (expect-equal "opt: ssa effects: an allocation allocates" t (getf alloc :allocating-p))
    (expect-equal "opt: ssa effects: an unreachable traps" t (getf unreachable :trapping-p))
    (expect-equal "opt: ssa effects: an unknown head is a barrier, a write, and a trap"
                  '(t t t)
                  (list (getf unknown :barrier-p)
                        (getf unknown :writes-memory-p)
                        (getf unknown :trapping-p)))
    (expect-equal "opt: ssa effects: a bare opcode head classifies"
                  t (getf (drogen::ssa-classify-instr "i32.div-s") :trapping-p))
    (expect-equal "opt: ssa effects: a bare pure opcode head is pure"
                  t (getf (drogen::ssa-classify-instr "i32.add") :pure-p))))

(defun ot-ssa-span-source ()
  "A surface module with one branch, so that its Core IR body lowers into more than one
   block and every recorded instruction carries the span of the node it came from."
  (lt-source
   "(module example/ssa-span"
   "  (version \"0.1\")"
   "  (exports pick)"
   "  (imports)"
   "  (def-fn pick ((c bool) (a i32) (b i32)) -> i32 ! (pure)"
   "    (if c (i32.add a 1i32) b)))"))

(defun ot-check-ssa-spans ()
  (multiple-value-bind (ir diags)
      (drogen:lower-source (ot-ssa-span-source) :file "ssa-span-test.drg")
    (expect-equal "opt: ssa spans: lowering reports no diagnostics" 0 (length diags))
    (let ((fn (ot-module-fn ir "pick")))
      (expect-true "opt: ssa spans: the lowered module holds the function" (not (null fn)))
      (let* ((sfn (drogen::ssa-compute-dominance (drogen::ssa-build-fn-cfg fn)))
             (instrs (ot-ssa-instrs sfn))
             (with-span 0))
        (expect-true "opt: ssa spans: the graph holds at least one block"
                     (> (length (drogen::ssa-fn-blocks sfn)) 0))
        (expect-true "opt: ssa spans: the graph holds at least one instruction"
                     (> (length instrs) 0))
        (dolist (instr instrs)
          (expect-true "opt: ssa spans: a recorded instruction keeps its node span"
                       (eq (drogen::ssa-instr-span instr)
                           (drogen::ir-span (drogen::ssa-instr-node instr))))
          (when (drogen::ssa-instr-span instr)
            (incf with-span)))
        (expect-true "opt: ssa spans: the lowered instructions carry source spans"
                     (> with-span 0))))))

(defun ot-check-ssa-deterministic ()
  (dolist (case (list (list *ot-ssa-linear* "linear")
                      (list *ot-ssa-diamond* "diamond")
                      (list *ot-ssa-loop* "sum")))
    (let ((first-run (ot-ssa (first case) (second case)))
          (second-run (ot-ssa (first case) (second case))))
      (expect-equal "opt: ssa determinism: identical reverse post-order"
                    (drogen::ssa-fn-rpo first-run) (drogen::ssa-fn-rpo second-run))
      (expect-equal "opt: ssa determinism: identical immediate dominators"
                    (ot-ssa-vector-list (drogen::ssa-fn-idom first-run))
                    (ot-ssa-vector-list (drogen::ssa-fn-idom second-run)))
      (expect-equal "opt: ssa determinism: identical dominance frontiers"
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-frontiers first-run))
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-frontiers second-run)))
      (expect-equal "opt: ssa determinism: identical dominator tree entry stamps"
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-tin first-run))
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-tin second-run)))
      (expect-equal "opt: ssa determinism: identical dominator tree exit stamps"
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-tout first-run))
                    (ot-ssa-vector-list (drogen::ssa-fn-dom-tout second-run)))
      (expect-equal "opt: ssa determinism: identical reachability flags"
                    (ot-ssa-vector-list (drogen::ssa-fn-reachable first-run))
                    (ot-ssa-vector-list (drogen::ssa-fn-reachable second-run)))
      (expect-equal "opt: ssa determinism: identical immediate dominator iteration counts"
                    (drogen::ssa-fn-idom-iters first-run)
                    (drogen::ssa-fn-idom-iters second-run)))))

(defun ot-check-ssa-cfg-dominance ()
  "The CFG, dominance, effect metadata, and span checks of the SSA scaffolding."
  (ot-check-ssa-linear)
  (ot-check-ssa-diamond)
  (ot-check-ssa-loop)
  (ot-check-ssa-unreachable)
  (ot-check-ssa-effects)
  (ot-check-ssa-spans)
  (ot-check-ssa-deterministic))

;;; -------------------------------------------------------------------------------------
;;; SSA constant propagation, copy propagation, and dead pure elimination (#189, M3)
;;; -------------------------------------------------------------------------------------
;;;
;;; The pipeline of docs/SSA_OPTIMIZER.md section 4 is the entry point of the optimizing
;;; levels. These checks pin the three passes of phase M3: the constant propagation of
;;; section 4.3, the identity and copy propagation of section 4.4, and the dead pure
;;; instruction elimination of section 4.8, together with the invariants they must keep.

(defun ot-pipeline (form &optional (level :O1))
  "Optimize one Core IR module written as a test form with the SSA pipeline at level.
   Returns (values ir stats)."
  (let ((*test-offset* 0))
    (drogen:optimize-ir-pipeline (ot-ast form) :level level)))

(defparameter *ot-ssa-const-fixture*
  '(ir-module example/ssa-const
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     (ir-fn propagate (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %t0 i32 (:i32 5))
        (let %t1 i32 %t0)
        (let %t2 i32 (i32.add %t1 x))
        (return %t2)))
     (ir-fn fold-chain (params) (ret i32) (effects pure) (locals (%t0 i32) (%t1 i32))
       (body
        (let %t0 i32 (:i32 6))
        (let %t1 i32 (i32.mul %t0 (:i32 7)))
        (return %t1)))
     (ir-fn identity-copy (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %t0 i32 (:i32 4))
        (let %t1 i32 (i32.add %t0 (:i32 0)))
        (let %t2 i32 (i32.add %t1 x))
        (return %t2))))
    (exports)))

(defun ot-check-ssa-const-prop ()
  (multiple-value-bind (optimized stats) (ot-pipeline *ot-ssa-const-fixture* :O1)
    (ot-check-clean "ssa const propagation" optimized)
    (ot-expect-stats-keys "ssa const propagation" stats)
    (ot-expect-body "ssa const propagation" "propagate" optimized
                    '("(let %t2 i32 (i32.add 5i32 x))" "(return %t2)"))
    (ot-expect-body "ssa const propagation" "fold-chain" optimized
                    '("(let %t1 i32 42i32)" "(return %t1)"))
    (ot-expect-body "ssa const propagation" "identity-copy" optimized
                    '("(let %t2 i32 (i32.add 4i32 x))" "(return %t2)"))
    (expect-true "ssa const propagation: the pipeline reports the dead bindings it removed"
                 (and (integerp (getf stats :ssa-dce)) (> (getf stats :ssa-dce) 0)))
    (expect-true "ssa const propagation: the pipeline reports its rounds"
                 (and (integerp (getf stats :ssa-rounds))
                      (>= (getf stats :ssa-rounds) 1)
                      (<= (getf stats :ssa-rounds) 4)))))

(defparameter *ot-ssa-dead-fixture*
  '(ir-module example/ssa-dead
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; the two dead bindings carry names that are not temporaries, which the #72 local
     ;; rule of the earlier pass never removes, so the SSA pass is the one that proves
     ;; them dead
     (ir-fn dead-pure (params (x i32)) (ret i32) (effects pure)
       (locals (scratch i32) (other i32) (%t2 i32))
       (body
        (let scratch i32 (i32.mul x x))
        (let other i32 (i32.add scratch x))
        (let %t2 i32 (i32.add x x))
        (return %t2))))
    (exports)))

(defparameter *ot-ssa-effect-fixture*
  '(ir-module example/ssa-effects
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; the three effectful bindings have no use at all and must still survive; the dead
     ;; pure binding is named scratch so that the SSA pass is the one that removes it
     (ir-fn keep-effects (params (p i32) (v i32)) (ret i32) (effects alloc io panic)
       (locals (%t0 unit) (%t1 unit) (%t2 i32) (scratch i32))
       (body
        (let %t0 unit (mem-store-i32 p v))
        (let %t1 unit (print-i32 v))
        (let %t2 i32 (i32.div-s v (:i32 1)))
        (let scratch i32 (:i32 7))
        (return %t2))))
    (exports)))

(defun ot-check-ssa-dead-pure ()
  (multiple-value-bind (optimized stats) (ot-pipeline *ot-ssa-dead-fixture* :O1)
    (ot-check-clean "ssa dead pure elimination" optimized)
    (ot-expect-body "ssa dead pure elimination" "dead-pure" optimized
                    '("(let %t2 i32 (i32.add x x))" "(return %t2)"))
    (expect-true "ssa dead pure elimination: the two dead bindings are counted"
                 (and (>= (getf stats :ssa-dce) 2) (> (getf stats :ssa-dce) 0)))))

(defun ot-check-ssa-effect-preserved ()
  (multiple-value-bind (optimized stats) (ot-pipeline *ot-ssa-effect-fixture* :O1)
    (ot-check-clean "ssa effect preservation" optimized)
    (let ((body (ot-body "keep-effects" optimized)))
      (expect-true "ssa effect preservation: the store is kept"
                   (not (null (member "(let %t0 unit (mem-store-i32 p v))" body
                                      :test #'string=))))
      (expect-true "ssa effect preservation: the io call is kept"
                   (not (null (member "(let %t1 unit (print-i32 v))" body
                                      :test #'string=))))
      (expect-true "ssa effect preservation: the trapping division is kept"
                   (not (null (member "(let %t2 i32 (i32.div-s v 1i32))" body
                                      :test #'string=))))
      (expect-true "ssa effect preservation: the dead pure binding is removed"
                   (null (member "(let scratch i32 7i32)" body :test #'string=))))
    (expect-equal "ssa effect preservation: only the dead pure binding is counted"
                  1 (getf stats :ssa-dce))))

(defun ot-ssa-const-source ()
  "A surface module whose constant binding folds through one SSA value."
  (lt-source
   "(module example/ssa-const-levels"
   "  (version \"0.1\")"
   "  (exports calc)"
   "  (imports)"
   "  (def-fn calc ((x i32)) -> i32 ! (pure)"
   "    (let [(base i32 5i32)] (i32.add base x))))"))

(defun ot-wasm-bytes (ir)
  "The WebAssembly bytes of one Core IR module, or nil when the emitter rejects it."
  (multiple-value-bind (bytes diagnostics) (drogen:emit-wasm-module ir)
    (when (null diagnostics) bytes)))

(defun ot-check-ssa-pipeline-determinism ()
  (let ((first (ot-pipeline *ot-ssa-const-fixture* :O1))
        (second (ot-pipeline *ot-ssa-const-fixture* :O1)))
    (expect-equal "ssa pipeline: two runs emit identical Core IR"
                  (drogen:print-node first)
                  (drogen:print-node second)))
  (multiple-value-bind (first first-stats) (ot-pipeline *ot-ssa-const-fixture* :O1)
    (declare (ignore first))
    (multiple-value-bind (second second-stats) (ot-pipeline *ot-ssa-const-fixture* :O1)
      (declare (ignore second))
      (expect-equal "ssa pipeline: two runs report identical stats"
                    first-stats second-stats)))
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (ot-ssa-const-source) :file "ssa-const-levels.drg")
    (expect-equal "ssa pipeline: the determinism fixture lowers cleanly"
                  0 (length diagnostics))
    (let* ((first-ir (multiple-value-bind (out) (drogen:optimize-ir-pipeline
                                                ir :level :O1)
                       out))
           (second-ir (multiple-value-bind (out) (drogen:optimize-ir-pipeline
                                                 ir :level :O1)
                        out))
           (plain (ot-wasm-bytes ir))
           (optimized (ot-wasm-bytes first-ir)))
      (expect-true "ssa pipeline: the optimized module emits WebAssembly"
                   (not (null optimized)))
      (expect-equal "ssa pipeline: two optimized runs emit identical bytes"
                    (coerce optimized 'list)
                    (coerce (ot-wasm-bytes second-ir) 'list))
      (expect-true "ssa pipeline: the optimized bytes differ from the unoptimized bytes"
                   (not (equal (coerce plain 'list) (coerce optimized 'list)))))))

(defun ot-check-ssa-opt-levels ()
  (let ((original (let ((*test-offset* 0)) (ot-ast *ot-ssa-const-fixture*))))
    (multiple-value-bind (returned stats) (ot-pipeline *ot-ssa-const-fixture* :O0)
      (expect-equal "ssa levels: level O0 returns the exact unoptimized structure"
                    (drogen:print-node original)
                    (drogen:print-node returned))
      (expect-equal "ssa levels: level O0 reports zero folded count" 0 (getf stats :folded))
      (expect-equal "ssa levels: level O0 reports zero dce count" 0 (getf stats :ssa-dce))
      (expect-equal "ssa levels: level O0 reports zero rounds" 0 (getf stats :ssa-rounds)))
    (let ((o1 (drogen:print-node (ot-pipeline *ot-ssa-const-fixture* :O1)))
          (o2 (drogen:print-node (ot-pipeline *ot-ssa-const-fixture* :O2)))
          (os (drogen:print-node (ot-pipeline *ot-ssa-const-fixture* :Os)))
          (o0 (drogen:print-node (ot-pipeline *ot-ssa-const-fixture* :O0))))
      (expect-true "ssa levels: O1 keeps every function of a module with no exports"
                   (and (not (null (ot-body "propagate" (ot-pipeline *ot-ssa-const-fixture* :O1))))
                        (not (null (ot-body "fold-chain" (ot-pipeline *ot-ssa-const-fixture* :O1))))))
      (expect-equal "ssa levels: Os emits the same module as O2" o2 os)
      (expect-true "ssa levels: an optimizing level differs from O0"
                   (not (equal o0 o1)))
      (expect-true "ssa levels: O2 removes the functions no export reaches"
                   (null (ot-body "propagate" (ot-pipeline *ot-ssa-const-fixture* :O2)))))))
;;; -------------------------------------------------------------------------------------
;;; Value numbering, inlining, loop motion, and unreachable functions (#189, M4 and M5)
;;; -------------------------------------------------------------------------------------
;;;
;;; These checks pin the four passes of docs/SSA_OPTIMIZER.md sections 4.5, 4.6, 4.7, and
;;; 4.8 that run at -O2 and -Os: the dominance ordered global value numbering and common
;;; subexpression elimination of section 4.6, the deterministic function inlining of
;;; section 4.5 with its size and recursion caps, the loop invariant code motion of
;;; section 4.7, and the unreachable function elimination of section 4.8. Every fixture
;;; is also checked against the Core IR validator, so a pass that produced an invalid
;;; module would fail here rather than in a backend.

(defparameter *ot-cse-fixture*
  '(ir-module example/cse
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; (i32.add x y) is computed twice from the same operands, so the two bindings are
     ;; one value at section 4.6 and the later one is redirected to the earlier one
     (ir-fn cse (params (x i32) (y i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32))
       (body
        (let %t0 i32 (i32.add x y))
        (let %t1 i32 (i32.mul %t0 %t0))
        (let %t2 i32 (i32.add x y))
        (let %t3 i32 (i32.add %t1 %t2))
        (return %t3))))
    (exports (cse))))

(defparameter *ot-cse-branch-fixture*
  '(ir-module example/cse-branch
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; the same expression is computed in both arms of one if: neither arm block
     ;; dominates the other, so no congruence is available and both stay
     (ir-fn arms (params (c bool) (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body
        (if c
            (then (let %t0 i32 (i32.mul x x)))
            (else (let %t0 i32 (i32.mul x x))))
        (return %t0))))
    (exports (arms))))

(defparameter *ot-inline-fixture*
  '(ir-module example/inline
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; helper is two instructions long, pure, single exit, and not recursive, so it is
     ;; eligible for section 4.5, and nothing but main reaches it once it is inlined
     (ir-fn helper (params (a i32) (b i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (i32.add a b)) (return %t0)))
     (ir-fn main (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call helper x (:i32 1))) (return %t0))))
    (exports (main))))

(defparameter *ot-inline-chunky-fixture*
  '(ir-module example/inline-chunky
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; chunky is seven instructions long: inside the -O2 budget of section 4.5 and past
     ;; the -Os size guard of section 2.2
     (ir-fn chunky (params (a i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32) (%t4 i32) (%t5 i32))
       (body
        (let %t0 i32 (i32.add a (:i32 1)))
        (let %t1 i32 (i32.add %t0 (:i32 2)))
        (let %t2 i32 (i32.add %t1 (:i32 3)))
        (let %t3 i32 (i32.add %t2 (:i32 4)))
        (let %t4 i32 (i32.add %t3 (:i32 5)))
        (let %t5 i32 (i32.add %t4 (:i32 6)))
        (return %t5)))
     (ir-fn main (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call chunky x)) (return %t0))))
    (exports (main))))

(defparameter *ot-recursive-fixture*
  '(ir-module example/recursive
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; spin calls itself and ping and pong call each other, so all three lie on a cycle
     ;; of the call graph and section 4.5 forbids inlining any of them
     (ir-fn spin (params (n i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call spin n)) (return %t0)))
     (ir-fn ping (params (n i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call pong n)) (return %t0)))
     (ir-fn pong (params (n i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call ping n)) (return %t0))))
    (exports (spin ping))))

(defparameter *ot-licm-fixture*
  '(ir-module example/licm
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; (i32.mul x 3) reads only x, which the loop never binds, so section 4.7 moves it
     ;; into the preheader, while (i32.add %t0 i) reads the loop variable i and stays
     (ir-fn loopy (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 bool))
       (body
        (loop ((i i32 (:i32 0)))
          (let %t0 i32 (i32.mul x (:i32 3)))
          (let %t1 i32 (i32.add %t0 i))
          (let %t2 bool (i32.lt-u i (:i32 10)))
          (if %t2
              (then (recur (i32.add i (:i32 1))))
              (else (return %t1)))))))
    (exports (loopy))))

(defparameter *ot-ufe-fixture*
  '(ir-module example/ufe
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; entry is exported and calls used, so both survive, while orphan is reached from
     ;; nothing and section 4.8 removes it
     (ir-fn entry (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (call used x)) (return %t0)))
     ;; used is longer than the inline budget of section 4.5, so it is called rather
     ;; than opened up and stays reachable from the exported entry
     (ir-fn used (params (x i32)) (ret i32) (effects pure)
       (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32) (%t4 i32) (%t5 i32) (%t6 i32) (%t7 i32) (%t8 i32) (%t9 i32) (%t10 i32) (%t11 i32) (%t12 i32))
       (body
        (let %t0 i32 (i32.add x (:i32 1)))
        (let %t1 i32 (i32.add %t0 (:i32 1)))
        (let %t2 i32 (i32.add %t1 (:i32 1)))
        (let %t3 i32 (i32.add %t2 (:i32 1)))
        (let %t4 i32 (i32.add %t3 (:i32 1)))
        (let %t5 i32 (i32.add %t4 (:i32 1)))
        (let %t6 i32 (i32.add %t5 (:i32 1)))
        (let %t7 i32 (i32.add %t6 (:i32 1)))
        (let %t8 i32 (i32.add %t7 (:i32 1)))
        (let %t9 i32 (i32.add %t8 (:i32 1)))
        (let %t10 i32 (i32.add %t9 (:i32 1)))
        (let %t11 i32 (i32.add %t10 (:i32 1)))
        (let %t12 i32 (i32.add %t11 (:i32 1)))
        (return %t12)))
     (ir-fn orphan (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (i32.add x (:i32 2))) (return %t0))))
    (exports (entry))))

(defparameter *ot-ufe-indirect-fixture*
  '(ir-module example/ufe-indirect
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; the target of a call-indirect is not statically known, so section 4.8 keeps every
     ;; function of the module, including the one nothing else reaches
     (ir-fn addressed (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (i32.add x (:i32 1))) (return %t0)))
     (ir-fn entry (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32) (%t1 i32))
       (body
        (let %t0 i32 (call-indirect (fn-ref addressed) x))
        (let %t1 i32 (i32.add %t0 (:i32 1)))
        (return %t1)))
     (ir-fn spare (params (x i32)) (ret i32) (effects pure) (locals (%t0 i32))
       (body (let %t0 i32 (i32.add x (:i32 2))) (return %t0))))
    (exports (entry))))

(defparameter *ot-wide-effects-fixture*
  '(ir-module example/wide-effects
    (version "0.1")
    (imports)
    (globals)
    (types)
    (fns
     ;; a dead pure binding and a redundant pure expression sit next to a store, an io
     ;; call, and a trapping division: the two pure ones may be removed or merged at any
     ;; level, and the three effectful ones never may
     (ir-fn keep-effects (params (p i32) (v i32)) (ret i32) (effects alloc io panic)
       (locals (%t0 unit) (%t1 unit) (%t2 i32) (scratch i32) (%t3 i32) (%t4 i32) (%t5 i32))
       (body
        (let %t0 unit (mem-store-i32 p v))
        (let %t1 unit (print-i32 v))
        (let %t2 i32 (i32.div-s v (:i32 1)))
        (let scratch i32 (:i32 7))
        (let %t3 i32 (i32.add v v))
        (let %t4 i32 (i32.add v v))
        (let %t5 i32 (i32.add %t3 %t4))
        (return %t5))))
    (exports (keep-effects (capability io)))))

(defun ot-bodies-contain-p (label body needles)
  "True when every printed instruction of needles appears in the printed body list."
  (every (lambda (needle) (not (null (member needle body :test #'string=)))) needles))

(defun ot-check-gvn-cse ()
  (multiple-value-bind (o1 stats) (ot-pipeline *ot-cse-fixture* :O1)
    (ot-check-clean "cse at O1" o1)
    (ot-expect-body "cse at O1" "cse" o1
                    '("(let %t0 i32 (i32.add x y))"
                      "(let %t1 i32 (i32.mul %t0 %t0))"
                      "(let %t2 i32 (i32.add x y))"
                      "(let %t3 i32 (i32.add %t1 %t2))"
                      "(return %t3)"))
    (expect-equal "cse: the value numbering does not run at O1" 0 (getf stats :gvn)))
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-cse-fixture* :O2)
    (ot-check-clean "cse at O2" o2)
    (ot-expect-body "cse at O2" "cse" o2
                    '("(let %t0 i32 (i32.add x y))"
                      "(let %t1 i32 (i32.mul %t0 %t0))"
                      "(let %t3 i32 (i32.add %t1 %t0))"
                      "(return %t3)"))
    (expect-equal "cse: the congruent binding is counted" 1 (getf stats :gvn))))

(defun ot-check-gvn-dominance ()
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-cse-branch-fixture* :O2)
    (ot-check-clean "cse dominance" o2)
    (ot-expect-body "cse dominance" "arms" o2
                    '("(if c (then (let %t0 i32 (i32.mul x x))) (else (let %t0 i32 (i32.mul x x))))"
                      "(return %t0)"))
    (expect-equal "cse dominance: nothing is merged across two arms of one if"
                  0 (getf stats :gvn))))

(defun ot-check-inlining ()
  (multiple-value-bind (o1 stats) (ot-pipeline *ot-inline-fixture* :O1)
    (ot-check-clean "inline at O1" o1)
    (ot-expect-body "inline at O1" "main" o1
                    '("(let %t0 i32 (call helper x 1i32))" "(return %t0)"))
    (expect-true "inline: the call survives at O1"
                 (not (null (ot-body "helper" o1))))
    (expect-equal "inline: the inliner does not run at O1" 0 (getf stats :inlined)))
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-inline-fixture* :O2)
    (ot-check-clean "inline at O2" o2)
    (let ((body (ot-body "main" o2)))
      (expect-true "inline: the call site is opened up at O2"
                   (ot-bodies-contain-p "inline at O2" body
                                        '("(let __drg_inl0_%t0 i32 (i32.add x 1i32))"
                                          "(return %t0)")))
      (expect-true "inline: no call to the callee survives in the caller"
                   (null (remove-if-not (lambda (line) (search "(call helper" line))
                                        body))))
    (expect-equal "inline: one call site is counted" 1 (getf stats :inlined))
    (expect-equal "inline: the inlined callee is unreachable and removed"
                  1 (getf stats :ufe))
    (expect-true "inline: the inlined callee leaves the fns member"
                 (null (ot-body "helper" o2)))))

(defun ot-check-inline-caps ()
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-inline-chunky-fixture* :O2)
    (ot-check-clean "inline cap at O2" o2)
    (expect-equal "inline cap: a seven instruction callee is opened up at O2"
                  1 (getf stats :inlined))
    (expect-true "inline cap: the caller holds no call to the callee after the inline"
                 (null (remove-if-not (lambda (line) (search "(call chunky" line))
                                      (ot-body "main" o2)))))
  (multiple-value-bind (os stats) (ot-pipeline *ot-inline-chunky-fixture* :Os)
    (ot-check-clean "inline cap at Os" os)
    (expect-equal "inline cap: the Os size guard refuses the same callee"
                  0 (getf stats :inlined))
    (ot-expect-body "inline cap at Os" "main" os
                    '("(let %t0 i32 (call chunky x))" "(return %t0)"))))

(defun ot-check-inline-recursion ()
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-recursive-fixture* :O2)
    (ot-check-clean "inline recursion" o2)
    (expect-equal "inline recursion: no recursive function is opened up"
                  0 (getf stats :inlined))
    (ot-expect-body "inline recursion" "spin" o2
                    '("(let %t0 i32 (call spin n))" "(return %t0)"))
    (ot-expect-body "inline recursion" "ping" o2
                    '("(let %t0 i32 (call pong n))" "(return %t0)"))))

(defun ot-check-licm ()
  (multiple-value-bind (o1 stats) (ot-pipeline *ot-licm-fixture* :O1)
    (ot-check-clean "licm at O1" o1)
    (expect-equal "licm: no motion happens at O1" 0 (getf stats :licm))
    (expect-true "licm: the invariant binding stays inside the loop at O1"
                 (null (find-if-not (lambda (line) (search "(loop" line))
                                    (ot-body "loopy" o1)))))
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-licm-fixture* :O2)
    (ot-check-clean "licm at O2" o2)
    (let ((body (ot-body "loopy" o2)))
      (expect-equal "licm: the invariant binding is the first instruction of the preheader"
                    "(let %t0 i32 (i32.mul x 3i32))" (first body))
      (expect-true "licm: the loop keeps the loop variant binding"
                   (not (null (find-if (lambda (line) (search "(i32.add %t0 i)" line))
                                       body))))
      (expect-true "licm: the loop form is still the second instruction"
                   (and (not (null (second body)))
                        (not (null (search "(loop" (second body)))))))
    (expect-equal "licm: one binding is moved" 1 (getf stats :licm))))

(defun ot-check-ufe ()
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-ufe-fixture* :O2)
    (ot-check-clean "ufe" o2)
    (expect-true "ufe: the exported function survives" (not (null (ot-body "entry" o2))))
    (expect-true "ufe: the callee of a surviving function survives"
                 (not (null (ot-body "used" o2))))
    (expect-true "ufe: the function nothing reaches is removed" (null (ot-body "orphan" o2)))
    (expect-equal "ufe: one function is removed" 1 (getf stats :ufe)))
  (multiple-value-bind (o1 stats) (ot-pipeline *ot-ufe-fixture* :O1)
    (ot-check-clean "ufe at O1" o1)
    (expect-true "ufe: the function elimination does not run at O1"
                 (not (null (ot-body "orphan" o1))))
    (expect-equal "ufe: no function is counted at O1" 0 (getf stats :ufe)))
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-ufe-indirect-fixture* :O2)
    (ot-check-clean "ufe indirect" o2)
    (expect-true "ufe: an address taken function survives"
                 (not (null (ot-body "addressed" o2))))
    (expect-true "ufe: a call-indirect keeps every function of the module"
                 (not (null (ot-body "spare" o2))))
    (expect-equal "ufe: nothing is removed next to a call-indirect" 0 (getf stats :ufe))))

(defun ot-check-wide-effects-preserved ()
  (multiple-value-bind (o2 stats) (ot-pipeline *ot-wide-effects-fixture* :O2)
    (declare (ignore stats))
    (ot-check-clean "wide effects at O2" o2)
    (let ((body (ot-body "keep-effects" o2)))
      (expect-true "wide effects: the store is kept at O2"
                   (not (null (member "(let %t0 unit (mem-store-i32 p v))" body
                                      :test #'string=))))
      (expect-true "wide effects: the io call is kept at O2"
                   (not (null (member "(let %t1 unit (print-i32 v))" body
                                      :test #'string=))))
      (expect-true "wide effects: the trapping division is kept at O2"
                   (not (null (find-if (lambda (line) (search "(i32.div-s v" line)) body))))
      (expect-equal "wide effects: the two congruent pure expressions are merged"
                    1 (length (remove-if-not (lambda (line) (search "(i32.add v v)" line))
                                             body)))
      (expect-true "wide effects: the surviving binding reads the merged value twice"
                   (not (null (member "(let %t5 i32 (i32.add %t3 %t3))" body
                                      :test #'string=))))
      (expect-true "wide effects: the dead pure binding is still removed"
                   (null (member "(let scratch i32 7i32)" body :test #'string=))))))

(defun ot-check-wide-determinism ()
  (let ((first (drogen:print-node (ot-pipeline *ot-inline-fixture* :O2)))
        (second (drogen:print-node (ot-pipeline *ot-inline-fixture* :O2))))
    (expect-equal "wide determinism: two O2 runs emit identical Core IR" first second))
  (multiple-value-bind (first first-stats) (ot-pipeline *ot-licm-fixture* :O2)
    (declare (ignore first))
    (multiple-value-bind (second second-stats) (ot-pipeline *ot-licm-fixture* :O2)
      (declare (ignore second))
      (expect-equal "wide determinism: two O2 runs report identical stats"
                    first-stats second-stats)))
  (multiple-value-bind (first first-stats) (ot-pipeline *ot-cse-fixture* :O2)
    (declare (ignore first))
    (multiple-value-bind (second second-stats) (ot-pipeline *ot-cse-fixture* :O2)
      (declare (ignore second))
      (expect-equal "wide determinism: the value numbering report is stable"
                    first-stats second-stats))))

(defun ot-bench-path (name)
  "The path of one benchmark program of tests/bench, resolved through ASDF so the check
   is independent of the working directory."
  (merge-pathnames (make-pathname :directory '(:relative "tests" "bench")
                                  :name name :type "drg")
                   (asdf:system-source-directory "drogen")))

(defun ot-bench-emit (ir level)
  "The (values wasm-length c99-length) pair of one module at one level."
  (multiple-value-bind (optimized stats) (drogen:optimize-ir-pipeline ir :level level)
    (declare (ignore stats))
    (multiple-value-bind (wasm wdiags) (drogen:emit-wasm-module optimized)
      (multiple-value-bind (c cdiags) (drogen:emit-c99-module optimized)
        (expect-equal (format nil "bench ~A: wasm emission is clean" level)
                      0 (length wdiags))
        (expect-equal (format nil "bench ~A: c99 emission is clean" level)
                      0 (length cdiags))
        (values (and wasm (length wasm)) (and c (length c)))))))

(defun ot-check-wide-benchmark-sizes ()
  "The -O0 against -O2 size check of docs/SSA_OPTIMIZER.md section 8 over the programs of
   tests/bench: every program emits on both backends at both levels, the aggregate
   WebAssembly size at -O2 is never larger than the aggregate at -O0, and at least one
   program is strictly smaller."
  (let ((total-0 0) (total-2 0) (shrunk 0))
    (dolist (name '("int-loop" "sum-calls" "cse-chain" "trap-div"))
      (let ((source (uiop:read-file-string (ot-bench-path name) :external-format :utf-8)))
        (multiple-value-bind (ir diags)
            (drogen:lower-source source :file (concatenate 'string name ".drg"))
          (expect-equal (format nil "benchmark ~A: lowering is clean" name)
                        0 (length diags))
          (multiple-value-bind (wasm0 c00) (ot-bench-emit ir :O0)
            (multiple-value-bind (wasm2 c02) (ot-bench-emit ir :O2)
              (expect-true (format nil "benchmark ~A: both levels emit wasm" name)
                           (and wasm0 wasm2))
              (expect-true (format nil "benchmark ~A: both levels emit c99" name)
                           (and c00 c02))
              (expect-true (format nil "benchmark ~A: O2 is never larger than O0" name)
                           (<= (or wasm2 0) (or wasm0 0)))
              (incf total-0 (or wasm0 0))
              (incf total-2 (or wasm2 0))
              (when (< (or wasm2 0) (or wasm0 0))
                (incf shrunk)))))))
    (expect-true "benchmark: the aggregate wasm size shrinks at O2"
                 (and (<= total-2 total-0) (> shrunk 0)))))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-opt-tests ()
  "Run the deterministic Core IR optimizer tests and return the check count."
  (let ((*check-count* 0))
    (ot-check-constant-folding)
    (ot-check-no-fold)
    (ot-check-branch-selection)
    (ot-check-dce)
    (ot-check-dce-nested)
    (ot-check-effectful-preserved)
    (ot-check-level-zero)
    (ot-check-deterministic)
    (ot-check-ssa-cfg-dominance)
    (ot-check-ssa-const-prop)
    (ot-check-ssa-dead-pure)
    (ot-check-ssa-effect-preserved)
    (ot-check-ssa-pipeline-determinism)
    (ot-check-ssa-opt-levels)
    (ot-check-gvn-cse)
    (ot-check-gvn-dominance)
    (ot-check-inlining)
    (ot-check-inline-caps)
    (ot-check-inline-recursion)
    (ot-check-licm)
    (ot-check-ufe)
    (ot-check-wide-effects-preserved)
    (ot-check-wide-determinism)
    (ot-check-wide-benchmark-sizes)
    (ot-check-end-to-end)
    (ot-check-example "math_utils")
    (ot-check-example "loops")
    (when (zerop *check-count*)
      (error "optimizer checks produced no checks"))
    *check-count*))
