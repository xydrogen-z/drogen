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
    (ot-check-end-to-end)
    (ot-check-example "math_utils")
    (ot-check-example "loops")
    (when (zerop *check-count*)
      (error "optimizer checks produced no checks"))
    *check-count*))
