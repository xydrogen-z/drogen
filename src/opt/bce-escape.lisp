;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Bounds-check elimination and intraprocedural escape analysis (issue #190).
;;;
;;; Implements the specification of docs/BCE_ESCAPE.md as pure, deterministic functions
;;; over Core IR modules:
;;;
;;;   1. 64-bit signed interval range analysis and bounds-check elimination (BCE):
;;;      - Lattice: :bottom, (lo . hi) with -2^63 <= lo <= hi <= 2^63 - 1, :top.
;;;      - Constant, non-wrapping arithmetic, comparison, bitwise-and, shift, widening,
;;;        and aggregate size/len transfer rules.
;;;      - Dominating branch refinements that never leak across sibling arms.
;;;      - Loop header widening capped at 8 iterations (-> :top) and the 4-condition
;;;        bounded induction variable rule.
;;;      - Memory-write and non-pure call invalidation to :top (including refinements
;;;        derived from memory reads).
;;;      - Rewrites provably safe array-get/array-set (and stack-array-get/stack-array-set
;;;        inside alloc-effect functions) to unchecked address arithmetic + mem-load/store,
;;;        using only existing Core IR opcodes while preserving declared effects and every
;;;        real trap.
;;;
;;;   2. Flow-insensitive intraprocedural escape analysis and arena-to-stack promotion:
;;;      - 4-point lattice: :no-escape < :arg-escape < :return-escape < :heap-escape.
;;;      - Worklist fixpoint in textual alloc site order.
;;;      - Only (alloc Type (align A)) (and (alloc Type)) sites are eligible.
;;;      - Per-function caps: 1024 bytes, 64 objects, 8-byte alignment, arena-quiet check.
;;;      - Fixed fallback reasons: arg-escape, return-escape, heap-escape, frame-cap,
;;;        arena-busy, backend-unsupported.
;;;      - Promotes eligible sites to the existing #170 stack-alloc / stack-field-* /
;;;        stack-array-* instructions while keeping the declared effects unchanged.
;;;
;;;   3. Deterministic JSON optimization report formatter (--opt-report):
;;;      - schema_version: 1, tool: "drogen-opt-report", fixed key order, two-space
;;;        indentation, trailing newline, no timestamps, no host paths, no host versions.
;;;
;;; Neither analysis reads a clock, environment variable, file, or hash-table iteration
;;; order. Every table is an ordered alist. Level :O0 returns the input module unchanged.

;;; -------------------------------------------------------------------------------------
;;; Constants
;;; -------------------------------------------------------------------------------------

(defparameter *bce-i64-min* -9223372036854775808)
(defparameter *bce-i64-max*  9223372036854775807)
(defparameter *bce-i32-min* -2147483648)
(defparameter *bce-i32-max*  2147483647)
(defparameter *bce-u32-max*  4294967295)
(defparameter *bce-loop-max-iters* 8
  "Fixed loop header widening iteration cap from docs/BCE_ESCAPE.md section 3.3.")

(defparameter *escape-frame-cap-bytes* 1024
  "Per-function promoted frame byte cap from docs/BCE_ESCAPE.md section 4.5.")
(defparameter *escape-frame-cap-objects* 64
  "Per-function promoted object count cap from docs/BCE_ESCAPE.md section 4.5.")
(defparameter *escape-align-cap* 8
  "Fixed promotion alignment cap from docs/BCE_ESCAPE.md section 4.5.")

(defparameter *escape-fallback-order*
  '("arg-escape" "return-escape" "heap-escape" "frame-cap" "arena-busy"
    "backend-unsupported")
  "Fixed JSON key order for fallback reasons from docs/BCE_ESCAPE.md section 4.7.")

(defparameter *bce-arena-busy-ops*
  '("region-push" "region-pop" "alloc-bytes" "arena-mark" "arena-reset")
  "Arena family instructions that mark a function as not arena-quiet.")

(defparameter *bce-memory-write-ops*
  '("store" "field-set" "array-set" "enum-set" "slice-set"
    "stack-field-set" "stack-array-set" "stack-copy"
    "closure-make" "global-set" "ptr-write")
  "Instructions that mutate linear memory or globals and invalidate memory facts.")

(defparameter *bce-memory-read-ops*
  '("load" "field-get" "array-get" "slice-get" "slice-len" "str-len" "bytes-len"
    "bytes-get" "tag-get" "enum-is" "global-get" "ptr-read"
    "stack-field-get" "stack-array-get")
  "Instructions whose result depends on memory or global state.")

(defparameter *bce-checked-ops*
  '("array-get" "array-set" "stack-array-get" "stack-array-set"
    "slice-get" "slice-set" "ptr-add")
  "Checked instructions evaluated by BCE.")

(defparameter *bce-scalar-mem-types*
  '("i32" "u32" "i64" "u64" "f32" "f64")
  "Scalar element types whose mem-load/mem-store op matches the element type directly.")

;;; -------------------------------------------------------------------------------------
;;; Module table extraction (pure, ordered alists, no side effects)
;;; -------------------------------------------------------------------------------------

(defun bce-extract-module-tables (module)
  "Extract (values fields-table arrays-table enums-table fn-table) from an ir-module
   node as ordered alists in declaration order, without invoking checker diagnostics."
  (let ((fields '())
        (arrays '())
        (enums '())
        (fns '()))
    (when (and module (ir-node-list-p module) (equal "ir-module" (ir-head module)))
      (dolist (member (rest (ir-children module)))
        (when (ir-node-list-p member)
          (let ((head (ir-head member)))
            (cond
              ((string= head "types")
               (dolist (entry (rest (ir-children member)))
                 (when (and (ir-node-list-p entry) (equal "ir-type" (ir-head entry)))
                   (let* ((kids (ir-children entry))
                          (name (ir-symbol-name (second kids)))
                          (type-node (third kids))
                          (thead (and type-node (ir-node-list-p type-node)
                                      (ir-head type-node))))
                     (when (and name type-node)
                       (when (and thead (string= thead "struct"))
                         (push (cons name (ir-type-fields type-node)) fields))
                       (let ((spec (ir-array-spec-of type-node)))
                         (when spec
                           (push (cons name spec) arrays)))
                       (let ((variants (ir-enum-variants type-node)))
                         (when variants
                           (push (cons name variants) enums))))))))
              ((string= head "fns")
               (dolist (entry (rest (ir-children member)))
                 (when (and (ir-node-list-p entry) (equal "ir-fn" (ir-head entry)))
                   (let ((name (ssa-fn-name-of entry)))
                     (when name
                       (let* ((effects (or (ssa-effect-tags entry) '()))
                              (params-kids (rest (ssa-fn-member-kids entry "params")))
                              (param-types
                               (mapcar (lambda (p)
                                         (and (ir-node-list-p p)
                                              (second (ir-children p))))
                                       params-kids)))
                         (push (list name effects param-types entry) fns))))))))))))
    (values (nreverse fields) (nreverse arrays) (nreverse enums) (nreverse fns))))

(defun bce-fn-pure-p (fn-name fn-table)
  "True when FN-NAME is declared in FN-TABLE with strictly (pure) effects."
  (let ((entry (and fn-name (assoc fn-name fn-table :test #'string=))))
    (and entry
         (let ((effects (second entry)))
           (and (= (length effects) 1)
                (string= "pure" (first effects)))))))

(defun bce-fn-has-alloc-effect-p (fn-name fn-table)
  "True when FN-NAME is unknown or declares the alloc effect."
  (let ((entry (and fn-name (assoc fn-name fn-table :test #'string=))))
    (if (null entry)
        t
        (not (null (member "alloc" (second entry) :test #'string=))))))

(defun bce-fn-param-borrow-p (fn-name index fn-table)
  "True when parameter INDEX of FN-NAME is declared (borrow T) or (borrow-mut T)."
  (let ((entry (and fn-name (assoc fn-name fn-table :test #'string=))))
    (when entry
      (let ((ptype (nth index (third entry))))
        (and ptype
             (ir-node-list-p ptype)
             (let ((head (ir-head ptype)))
               (and head (member head '("borrow" "borrow-mut") :test #'string=))))))))

(defun bce-fn-own-effects (fn-node)
  "The list of declared effect tag strings of FN-NODE."
  (or (ssa-effect-tags fn-node) '()))

(defun bce-fn-has-own-alloc-p (fn-node)
  "True when FN-NODE declares the alloc effect."
  (not (null (member "alloc" (bce-fn-own-effects fn-node) :test #'string=))))

(defun bce-mem-read-op-p (head)
  "True when HEAD is a memory or global read operation."
  (and (stringp head)
       (or (member head *bce-memory-read-ops* :test #'string=)
           (and (>= (length head) 9) (string= "mem-load-" head :end1 9 :end2 9)))))

(defun bce-mem-write-op-p (head)
  "True when HEAD is a memory or global write operation."
  (and (stringp head)
       (or (member head *bce-memory-write-ops* :test #'string=)
           (and (>= (length head) 10) (string= "mem-store-" head :end1 10 :end2 10)))))

;;; -------------------------------------------------------------------------------------
;;; 64-bit signed interval range domain (section 3.1)
;;; -------------------------------------------------------------------------------------

(defun bce-range-bottom-p (r) (eq r :bottom))
(defun bce-range-top-p (r) (or (null r) (eq r :top)))
(defun bce-range-interval-p (r) (consp r))

(defun bce-range-const-p (r)
  "True when R is a degenerate singleton interval [k, k]."
  (and (consp r) (= (car r) (cdr r))))

(defun bce-range-make (lo hi)
  "Construct a normalized interval [lo, hi] in 64-bit signed arithmetic."
  (cond
    ((or (null lo) (null hi)) :top)
    ((> lo hi) :bottom)
    ((or (< lo *bce-i64-min*) (> hi *bce-i64-max*)) :top)
    (t (cons lo hi))))

(defun bce-range-const (k)
  "Construct singleton interval [k, k] when K fits in 64-bit signed integers."
  (if (and (integerp k) (<= *bce-i64-min* k *bce-i64-max*))
      (cons k k)
      :top))

(defun bce-range-join (a b)
  "Least upper bound (hull) of two range facts."
  (cond
    ((bce-range-bottom-p a) b)
    ((bce-range-bottom-p b) a)
    ((or (bce-range-top-p a) (bce-range-top-p b)) :top)
    (t (bce-range-make (min (car a) (car b)) (max (cdr a) (cdr b))))))

(defun bce-range-meet (a b)
  "Greatest lower bound (intersection) of two range facts."
  (cond
    ((or (bce-range-bottom-p a) (bce-range-bottom-p b)) :bottom)
    ((bce-range-top-p a) b)
    ((bce-range-top-p b) a)
    (t (let ((lo (max (car a) (car b)))
             (hi (min (cdr a) (cdr b))))
         (if (> lo hi) :bottom (cons lo hi))))))

(defun bce-range-equal-p (a b)
  "Exact equality of two range lattice elements."
  (cond
    ((and (bce-range-bottom-p a) (bce-range-bottom-p b)) t)
    ((and (bce-range-top-p a) (bce-range-top-p b)) t)
    ((and (consp a) (consp b)) (and (= (car a) (car b)) (= (cdr a) (cdr b))))
    (t nil)))

(defun bce-type-bounds (prefix)
  "Return (values lo hi) for integer type prefix PREFIX within 64-bit signed bounds."
  (cond
    ((string= prefix "i32") (values *bce-i32-min* *bce-i32-max*))
    ((string= prefix "u32") (values 0 *bce-u32-max*))
    ((string= prefix "i64") (values *bce-i64-min* *bce-i64-max*))
    ((string= prefix "u64") (values 0 *bce-i64-max*))
    (t (values nil nil))))

(defun bce-range-in-type-p (lo hi prefix)
  "True when [lo, hi] fits strictly inside the representable range of PREFIX
   (and within the 64-bit signed domain)."
  (multiple-value-bind (tlo thi) (bce-type-bounds prefix)
    (and tlo thi
         (<= tlo lo)
         (<= lo hi)
         (<= hi thi))))

;;; -------------------------------------------------------------------------------------
;;; Range environment (immutable ordered alist)
;;; -------------------------------------------------------------------------------------
;;; Each entry is (name range origin), where origin is one of:
;;;   :const        - literal or aggregate size/len constant
;;;   :arith        - derived from constants/params/pure arithmetic
;;;   :param        - function parameter
;;;   :mem          - loaded from linear memory or global (invalidated by writes/calls)
;;;   :mem-refined  - refined by a condition involving a :mem value (invalidated too)
;;;
;;; A separate alist conds maps bool temp name -> (op lhs-node rhs-node) or
;;; (:not inner-op inner-lhs inner-rhs).
;;; A separate alist slice-bounds maps (index-name . slice-name) -> origin.

(defstruct bce-state
  (env '())
  (conds '())
  (slice-lens '())
  (slice-bounds '())
  (bottom-p nil))

(defun bce-state-copy (st)
  "Shallow immutable copy of a bce-state (alists are never mutated destructively)."
  (make-bce-state :env (bce-state-env st)
                  :conds (bce-state-conds st)
                  :slice-lens (bce-state-slice-lens st)
                  :slice-bounds (bce-state-slice-bounds st)
                  :bottom-p (bce-state-bottom-p st)))

(defun bce-env-lookup (name env)
  "Return (values range origin) for NAME in ENV."
  (let ((entry (and name (assoc name env :test #'string=))))
    (if entry
        (values (second entry) (third entry))
        (values :top :param))))

(defun bce-env-put (env name range origin)
  "Return a new alist binding NAME to (range origin), replacing any prior entry."
  (if (null name)
      env
      (cons (list name range origin)
            (remove name env :key #'first :test #'string=))))

(defun bce-conds-put (conds name spec)
  (if (null name)
      conds
      (cons (cons name spec)
            (remove name conds :key #'first :test #'string=))))

(defun bce-atom-range (node st)
  "Return (values range origin) of one atom NODE in state ST."
  (cond
    ((bce-state-bottom-p st) (values :bottom :const))
    ((opt-int-literal-p node) (values (bce-range-const (opt-int-value node)) :const))
    ((opt-bool-literal-p node) (values (bce-range-const (if (opt-bool-value node) 1 0)) :const))
    ((and node (ast-node-p node) (eq :symbol (ast-node-kind node)))
     (bce-env-lookup (ast-node-value node) (bce-state-env st)))
    (t (values :top :param))))

(defun bce-origin-join (o1 o2)
  "Conservative join of two provenance origins."
  (cond
    ((or (eq o1 :mem) (eq o2 :mem)) :mem)
    ((or (eq o1 :mem-refined) (eq o2 :mem-refined)) :mem-refined)
    ((or (eq o1 :param) (eq o2 :param)) :param)
    ((or (eq o1 :arith) (eq o2 :arith)) :arith)
    (t :const)))

(defun bce-origin-mem-p (origin)
  (or (eq origin :mem) (eq origin :mem-refined)))

(defun bce-state-invalidate-mem (st)
  "Invalidate all memory-derived facts and slice bounds (section 3.5)."
  (let ((new-env (mapcar (lambda (entry)
                           (if (bce-origin-mem-p (third entry))
                               (list (first entry) :top :param)
                               entry))
                         (bce-state-env st))))
    (make-bce-state :env new-env
                    :conds (remove-if (lambda (c)
                                        (let ((spec (cdr c)))
                                          (and (consp spec)
                                               (not (eq (first spec) :not))
                                               (or (let ((a (second spec)))
                                                     (and a (eq :symbol (ast-node-kind a))
                                                          (bce-origin-mem-p
                                                           (nth-value 1 (bce-env-lookup
                                                                         (ast-node-value a)
                                                                         (bce-state-env st))))))
                                                   (let ((b (third spec)))
                                                     (and b (eq :symbol (ast-node-kind b))
                                                          (bce-origin-mem-p
                                                           (nth-value 1 (bce-env-lookup
                                                                         (ast-node-value b)
                                                                         (bce-state-env st))))))))))
                                      (bce-state-conds st))
                    :slice-lens '()
                    :slice-bounds '()
                    :bottom-p (bce-state-bottom-p st))))

(defun bce-state-join (s1 s2)
  "Pointwise join of two bce-states after sibling arms or at a join point."
  (cond
    ((bce-state-bottom-p s1) (bce-state-copy s2))
    ((bce-state-bottom-p s2) (bce-state-copy s1))
    (t
     (let ((names '())
           (env '()))
       (dolist (e (bce-state-env s1))
         (pushnew (first e) names :test #'string=))
       (dolist (e (bce-state-env s2))
         (pushnew (first e) names :test #'string=))
       (setf names (nreverse names))
       (dolist (n names)
         (multiple-value-bind (r1 o1) (bce-env-lookup n (bce-state-env s1))
           (multiple-value-bind (r2 o2) (bce-env-lookup n (bce-state-env s2))
             (let ((joined (bce-range-join r1 r2)))
               (unless (bce-range-top-p joined)
                 (push (list n joined (bce-origin-join o1 o2)) env))))))
       ;; Slice bounds survive only if present in BOTH arms.
       (let ((sb (remove-if-not (lambda (b)
                                  (member b (bce-state-slice-bounds s2) :test #'equal))
                                (bce-state-slice-bounds s1)))
             (sl (remove-if-not (lambda (e)
                                  (equal (cdr e)
                                         (cdr (assoc (car e) (bce-state-slice-lens s2)
                                                     :test #'string=))))
                                (bce-state-slice-lens s1))))
         (make-bce-state :env (nreverse env)
                         :conds '()
                         :slice-lens sl
                         :slice-bounds sb
                         :bottom-p nil))))))

(defun bce-state-widen-to-top (prev next)
  "Widening at loop iteration cap: any entry that differs between PREV and NEXT -> :top."
  (let ((names '())
        (env '()))
    (dolist (e (bce-state-env prev))
      (pushnew (first e) names :test #'string=))
    (dolist (e (bce-state-env next))
      (pushnew (first e) names :test #'string=))
    (dolist (n (nreverse names))
      (multiple-value-bind (r1 o1) (bce-env-lookup n (bce-state-env prev))
        (multiple-value-bind (r2 o2) (bce-env-lookup n (bce-state-env next))
          (if (bce-range-equal-p r1 r2)
              (unless (bce-range-top-p r1)
                (push (list n r1 (bce-origin-join o1 o2)) env))
              ;; Widened to :top (omitted from env)
              nil))))
    (make-bce-state :env (nreverse env)
                    :conds '()
                    :slice-lens '()
                    :slice-bounds '()
                    :bottom-p nil)))

(defun bce-env-equal-p (e1 e2)
  "True when two range env alists represent the same mapping."
  (let ((names '()))
    (dolist (e e1) (pushnew (first e) names :test #'string=))
    (dolist (e e2) (pushnew (first e) names :test #'string=))
    (every (lambda (n)
             (bce-range-equal-p (nth-value 0 (bce-env-lookup n e1))
                                (nth-value 0 (bce-env-lookup n e2))))
           names)))

;;; -------------------------------------------------------------------------------------
;;; Opcode unpacking and transfer rules (section 3.2)
;;; -------------------------------------------------------------------------------------

(defun bce-unpack-op (rhs)
  "Unpack an RHS node into (values head args), supporting (binop op a b) and (unop op a)."
  (when (and rhs (ir-node-list-p rhs))
    (let ((head (ir-head rhs))
          (kids (ir-children rhs)))
      (cond
        ((and head (member head '("binop" "unop") :test #'string=))
         (values (ir-symbol-name (second kids)) (cddr kids)))
        (head
         (values head (rest kids)))
        (t (values nil nil))))))

(defun bce-comparison-op-p (op)
  (and (stringp op)
       (member op '("eq" "ne" "lt" "le" "gt" "ge"
                    "lt-s" "le-s" "gt-s" "ge-s"
                    "lt-u" "le-u" "gt-u" "ge-u"
                    "eqz")
               :test #'string=)))

(defun bce-eval-arith-range (prefix op args st)
  "Evaluate the interval transfer rule for integer opcode PREFIX.OP on ARGS."
  (let ((origin :arith))
    (cond
      ((= (length args) 1)
       (multiple-value-bind (r1 o1) (bce-atom-range (first args) st)
         (setf origin (bce-origin-join :arith o1))
         (cond
           ((bce-range-bottom-p r1) (values :bottom origin))
           ((string= op "eqz") (values (bce-range-make 0 1) origin))
           ((member op '("to-i64" "to-u64") :test #'string=)
            (if (string= op "to-u64")
                (if (and (consp r1) (>= (car r1) 0))
                    (values (bce-range-make (car r1) (cdr r1)) origin)
                    (values :top origin))
                (values r1 origin)))
           ((string= op "to-u32")
            (if (and (consp r1) (>= (car r1) 0) (<= (cdr r1) *bce-u32-max*))
                (values r1 origin)
                (values :top origin)))
           (t (values :top origin)))))
      ((= (length args) 2)
       (multiple-value-bind (r1 o1) (bce-atom-range (first args) st)
         (multiple-value-bind (r2 o2) (bce-atom-range (second args) st)
           (setf origin (bce-origin-join o1 o2))
           (when (and (eq o1 :const) (eq o2 :const))
             (setf origin :const))
           (cond
             ((or (bce-range-bottom-p r1) (bce-range-bottom-p r2))
              (values :bottom origin))
             ((bce-comparison-op-p op)
              (values (bce-range-make 0 1) origin))
             ((member op '("div-s" "div-u" "rem-s" "rem-u") :test #'string=)
              ;; Trapping arithmetic is never a source of facts (section 3.5).
              (values :top origin))
             ((string= op "and")
              ;; Masking with a non-negative bound yields [0, mask-hi].
              (let ((hi1 (and (consp r1) (>= (car r1) 0) (cdr r1)))
                    (hi2 (and (consp r2) (>= (car r2) 0) (cdr r2))))
                (cond
                  ((and hi1 hi2) (values (bce-range-make 0 (min hi1 hi2)) origin))
                  (hi1 (values (bce-range-make 0 hi1) origin))
                  (hi2 (values (bce-range-make 0 hi2) origin))
                  (t (values :top origin)))))
             ((or (bce-range-top-p r1) (bce-range-top-p r2))
              (values :top origin))
             ((string= op "add")
              (let ((lo (+ (car r1) (car r2)))
                    (hi (+ (cdr r1) (cdr r2))))
                (if (bce-range-in-type-p lo hi prefix)
                    (values (bce-range-make lo hi) origin)
                    (values :top origin))))
             ((string= op "sub")
              (let ((lo (- (car r1) (cdr r2)))
                    (hi (- (cdr r1) (car r2))))
                (if (bce-range-in-type-p lo hi prefix)
                    (values (bce-range-make lo hi) origin)
                    (values :top origin))))
             ((string= op "mul")
              (if (and (>= (car r1) 0) (>= (car r2) 0))
                  (let ((lo (* (car r1) (car r2)))
                        (hi (* (cdr r1) (cdr r2))))
                    (if (bce-range-in-type-p lo hi prefix)
                        (values (bce-range-make lo hi) origin)
                        (values :top origin)))
                  (values :top origin)))
             ((string= op "shl")
              (let ((width (opt-width prefix)))
                (if (and (>= (car r1) 0) (bce-range-const-p r2)
                         (>= (car r2) 0) (< (car r2) width))
                    (let ((k (car r2)))
                      (let ((lo (ash (car r1) k))
                            (hi (ash (cdr r1) k)))
                        (if (bce-range-in-type-p lo hi prefix)
                            (values (bce-range-make lo hi) origin)
                            (values :top origin))))
                    (values :top origin))))
             ((string= op "shr-u")
              (let ((width (opt-width prefix)))
                (if (and (>= (car r1) 0) (bce-range-const-p r2)
                         (>= (car r2) 0) (< (car r2) width))
                    (let ((k (car r2)))
                      (values (bce-range-make (ash (car r1) (- k))
                                              (ash (cdr r1) (- k)))
                              origin))
                    (values :top origin))))
             (t (values :top origin))))))
      (t (values :top :param)))))

(defun bce-eval-rhs-range (rhs st fields arrays enums)
  "Return (values range origin cond-spec slice-len-target) for RHS in state ST."
  (cond
    ((or (opt-int-literal-p rhs) (opt-bool-literal-p rhs))
     (multiple-value-bind (r o) (bce-atom-range rhs st)
       (values r o nil nil)))
    ((and rhs (ast-node-p rhs) (eq :symbol (ast-node-kind rhs)))
     (let ((name (ast-node-value rhs)))
       (multiple-value-bind (r o) (bce-env-lookup name (bce-state-env st))
         (values r o
                 (cdr (assoc name (bce-state-conds st) :test #'string=))
                 (cdr (assoc name (bce-state-slice-lens st) :test #'string=))))))
    ((not (ir-node-list-p rhs))
     (values :top :param nil nil))
    (t
     (multiple-value-bind (head args) (bce-unpack-op rhs)
       (cond
         ((null head) (values :top :param nil nil))
         ((string= head "struct-size")
          (let ((fields-list (and (first args)
                                  (ir-struct-fields-for (first args) fields))))
            (if fields-list
                (multiple-value-bind (entries total align) (ir-struct-layout fields-list)
                  (declare (ignore entries align))
                  (values (if total (bce-range-const total) :top) :const nil nil))
                (values :top :param nil nil))))
         ((member head '("array-size" "array-len") :test #'string=)
          (multiple-value-bind (elem len stride align total)
              (and (first args) (ir-array-info (first args) arrays))
            (declare (ignore elem stride align))
            (let ((val (if (string= head "array-len") len total)))
              (values (if val (bce-range-const val) :top) :const nil nil))))
         ((string= head "enum-size")
          (let ((variants (and (first args)
                               (ir-enum-variants-for (first args) enums))))
            (if variants
                (multiple-value-bind (tag-size payload-off align total entries)
                    (ir-enum-layout variants)
                  (declare (ignore tag-size payload-off align entries))
                  (values (if total (bce-range-const total) :top) :const nil nil))
                (values :top :param nil nil))))
         ((string= head "enum-tag")
          (let* ((tname (first args))
                 (vname (ir-symbol-name (second args)))
                 (variants (and tname (ir-enum-variants-for tname enums))))
            (if (and variants vname)
                (multiple-value-bind (tag-size payload-off align total entries)
                    (ir-enum-layout variants)
                  (declare (ignore tag-size payload-off align total))
                  (let ((hit (assoc vname entries :test #'string=)))
                    (values (if hit (bce-range-const (second hit)) :top) :const nil nil)))
                (values :top :param nil nil))))
         ((string= head "slice-len")
          (let ((target (ir-symbol-name (first args))))
            (values :top :mem nil target)))
         ((or (bce-mem-read-op-p head)
              (member head '("call" "call-indirect" "alloc" "alloc-bytes" "stack-alloc")
                      :test #'string=))
          (values :top (if (bce-mem-read-op-p head) :mem :param) nil nil))
         ((find #\. head)
          (multiple-value-bind (prefix op) (ir-opcode-parts head)
            (cond
              ((and (string= prefix "bool") (string= op "not") (= (length args) 1))
               (let* ((arg (first args))
                      (aname (ir-symbol-name arg))
                      (inner (and aname (cdr (assoc aname (bce-state-conds st)
                                                    :test #'string=)))))
                 (values (bce-range-make 0 1) :arith
                         (when inner
                           (if (eq (first inner) :not)
                               (rest inner)
                               (cons :not inner)))
                         nil)))
              ((and (string= prefix "bool")
                    (member op '("and" "or" "xor" "eq" "ne") :test #'string=))
               (values (bce-range-make 0 1) :arith nil nil))
              ((and prefix op (member prefix *ir-integer-prefixes* :test #'string=))
               (multiple-value-bind (r o) (bce-eval-arith-range prefix op args st)
                 (let ((cspec (and (bce-comparison-op-p op)
                                   (cond
                                     ((= (length args) 2)
                                      (list (cons prefix op) (first args) (second args)))
                                     ((and (= (length args) 1) (string= op "eqz"))
                                      (list (cons prefix "eqz") (first args) nil))
                                     (t nil)))))
                   (values r o cspec nil))))
              (t (values :top :param nil nil)))))
         (t (values :top :param nil nil)))))))

;;; -------------------------------------------------------------------------------------
;;; Branch refinement (section 3.2)
;;; -------------------------------------------------------------------------------------

(defun bce-negate-cmp-op (op)
  "Return the exact negation of comparison op string OP, or nil."
  (cond
    ((string= op "lt-s") "ge-s")
    ((string= op "lt")   "ge")
    ((string= op "le-s") "gt-s")
    ((string= op "le")   "gt")
    ((string= op "gt-s") "le-s")
    ((string= op "gt")   "le")
    ((string= op "ge-s") "lt-s")
    ((string= op "ge")   "lt")
    ((string= op "lt-u") "ge-u")
    ((string= op "le-u") "gt-u")
    ((string= op "gt-u") "le-u")
    ((string= op "ge-u") "lt-u")
    ((string= op "eq")   "ne")
    ((string= op "ne")   "eq")
    (t nil)))

(defun bce-resolve-cond-spec (cond-node st)
  "Extract the comparison spec (values op-pair lhs rhs) for a branch condition node."
  (cond
    ((and cond-node (ast-node-p cond-node) (eq :symbol (ast-node-kind cond-node)))
     (cdr (assoc (ast-node-value cond-node) (bce-state-conds st) :test #'string=)))
    ((and cond-node (ir-node-list-p cond-node))
     (multiple-value-bind (head args) (bce-unpack-op cond-node)
       (when (and head (find #\. head))
         (multiple-value-bind (prefix op) (ir-opcode-parts head)
           (cond
             ((and (string= prefix "bool") (string= op "not") (= (length args) 1))
              (let ((inner (bce-resolve-cond-spec (first args) st)))
                (when inner
                  (if (eq (first inner) :not)
                      (rest inner)
                      (cons :not inner)))))
             ((and prefix op (member prefix *ir-integer-prefixes* :test #'string=)
                   (bce-comparison-op-p op))
              (if (= (length args) 2)
                  (list (cons prefix op) (first args) (second args))
                  (and (string= op "eqz") (= (length args) 1)
                       (list (cons prefix "eqz") (first args) nil))))
             (t nil))))))
    (t nil)))

(defun bce-apply-bound-update (st name new-range ref-origin)
  "Intersect NAME's range in ST with NEW-RANGE; mark :bottom if empty."
  (if (or (null name) (bce-range-top-p new-range))
      st
      (multiple-value-bind (cur cur-o) (bce-env-lookup name (bce-state-env st))
        (let ((met (bce-range-meet cur new-range)))
          (cond
            ((bce-range-bottom-p met)
             (let ((cp (bce-state-copy st)))
               (setf (bce-state-bottom-p cp) t)
               cp))
            (t
             (let ((cp (bce-state-copy st))
                   (origin (if (bce-origin-mem-p ref-origin) :mem-refined cur-o)))
               (setf (bce-state-env cp)
                     (bce-env-put (bce-state-env cp) name met origin))
               cp)))))))

(defun bce-refine-comparison (st prefix op lhs rhs)
  "Refine ST under the fact that (PREFIX.OP LHS RHS) holds (section 3.2)."
  (if (or (bce-state-bottom-p st) (null lhs))
      st
      (multiple-value-bind (rl ol) (bce-atom-range lhs st)
        (multiple-value-bind (rr or-o) (if rhs (bce-atom-range rhs st) (values :top :const))
          (let ((lname (ir-symbol-name lhs))
                (rname (and rhs (ir-symbol-name rhs)))
                (unsigned-p (opt-comparison-unsigned-p prefix op))
                (base (opt-base-comparison op))
                (out (bce-state-copy st)))
            ;; Handle eqz: a == 0
            (when (string= op "eqz")
              (return-from bce-refine-comparison
                (if lname (bce-apply-bound-update out lname (bce-range-const 0) ol) out)))
            ;; Handle slice-len symbolic bound: i < len or i <= len - 1
            (when (and lname rname (member base '("lt") :test #'string=))
              (let ((sl (cdr (assoc rname (bce-state-slice-lens st) :test #'string=))))
                (when sl
                  ;; For unsigned lt, 0 <= i < len is proved directly.
                  ;; For signed lt, 0 <= i must also hold in the state.
                  (when (or unsigned-p (and (consp rl) (>= (car rl) 0)))
                    (setf (bce-state-slice-bounds out)
                          (cons (cons lname sl)
                                (remove (cons lname sl) (bce-state-slice-bounds out)
                                        :test #'equal)))
                    (when (and unsigned-p (or (bce-range-top-p rl) (< (car rl) 0)))
                      (setf out (bce-apply-bound-update out lname
                                                        (bce-range-make 0 *bce-i32-max*)
                                                        :mem-refined)))))))
            ;; Unsigned comparisons give non-negative lower bound when comparing against >= 0
            (when (and unsigned-p (member base '("lt" "le") :test #'string=)
                       lname (consp rr) (>= (car rr) 0))
              (let ((hi (if (string= base "lt") (1- (cdr rr)) (cdr rr))))
                (setf out (bce-apply-bound-update
                           out lname
                           (if (>= hi 0) (bce-range-make 0 hi) :bottom)
                           or-o))))
            (when (and unsigned-p (member base '("gt" "ge") :test #'string=)
                       rname (consp rl) (>= (car rl) 0))
              (let ((hi (if (string= base "gt") (1- (cdr rl)) (cdr rl))))
                (setf out (bce-apply-bound-update
                           out rname
                           (if (>= hi 0) (bce-range-make 0 hi) :bottom)
                           ol))))
            ;; General signed (and non-negative unsigned) refinement rules.
            (let ((both-ok (or (not unsigned-p)
                               (and (consp rl) (>= (car rl) 0)
                                    (consp rr) (>= (car rr) 0)))))
              (when both-ok
                (cond
                  ((string= base "lt")
                   (when (and lname (consp rr) (> (cdr rr) *bce-i64-min*))
                     (setf out (bce-apply-bound-update
                                out lname (bce-range-make *bce-i64-min* (1- (cdr rr))) or-o)))
                   (when (and rname (consp rl) (< (car rl) *bce-i64-max*))
                     (setf out (bce-apply-bound-update
                                out rname (bce-range-make (1+ (car rl)) *bce-i64-max*) ol))))
                  ((string= base "le")
                   (when (and lname (consp rr))
                     (setf out (bce-apply-bound-update
                                out lname (bce-range-make *bce-i64-min* (cdr rr)) or-o)))
                   (when (and rname (consp rl))
                     (setf out (bce-apply-bound-update
                                out rname (bce-range-make (car rl) *bce-i64-max*) ol))))
                  ((string= base "gt")
                   (when (and rname (consp rl) (> (cdr rl) *bce-i64-min*))
                     (setf out (bce-apply-bound-update
                                out rname (bce-range-make *bce-i64-min* (1- (cdr rl))) ol)))
                   (when (and lname (consp rr) (< (car rr) *bce-i64-max*))
                     (setf out (bce-apply-bound-update
                                out lname (bce-range-make (1+ (car rr)) *bce-i64-max*) or-o))))
                  ((string= base "ge")
                   (when (and rname (consp rl))
                     (setf out (bce-apply-bound-update
                                out rname (bce-range-make *bce-i64-min* (cdr rl)) ol)))
                   (when (and lname (consp rr))
                     (setf out (bce-apply-bound-update
                                out lname (bce-range-make (car rr) *bce-i64-max*) or-o))))
                  ((string= base "eq")
                   (let ((met (bce-range-meet rl rr)))
                     (when lname
                       (setf out (bce-apply-bound-update out lname met or-o)))
                     (when rname
                       (setf out (bce-apply-bound-update out rname met ol)))))
                  ;; ne: no refinement per section 3.2
                  (t nil))))
            out)))))

(defun bce-refine-state (st cond-node truth-p)
  "Refine state ST assuming COND-NODE evaluates to TRUTH-P."
  (let ((spec (bce-resolve-cond-spec cond-node st)))
    (if (null spec)
        (bce-state-copy st)
        (let ((effective-truth truth-p)
              (inner spec))
          (loop while (and (consp inner) (eq (first inner) :not)) do
            (setf effective-truth (not effective-truth)
                  inner (rest inner)))
          (let* ((op-pair (first inner))
                 (prefix (car op-pair))
                 (op (cdr op-pair))
                 (lhs (second inner))
                 (rhs (third inner)))
            (if (string= op "eqz")
                (if effective-truth
                    (bce-refine-comparison st prefix "eqz" lhs nil)
                    (bce-state-copy st))
                (let ((eff-op (if effective-truth op (bce-negate-cmp-op op))))
                  (if eff-op
                      (bce-refine-comparison st prefix eff-op lhs rhs)
                      (bce-state-copy st)))))))))

;;; -------------------------------------------------------------------------------------
;;; BCE check predicate & counters (section 3.6 and 3.8)
;;; -------------------------------------------------------------------------------------

(defstruct bce-fn-result
  (name "")
  (decisions '())        ; alist of (check-node . :elide-const|:elide-range|:keep)
  (checks-seen 0)
  (elided-constant 0)
  (elided-range 0)
  (kept 0))

(defun bce-record-check (res node outcome)
  "Record a checked instruction decision once in RES."
  (let ((existing (assoc node (bce-fn-result-decisions res) :test #'eq)))
    (when (null existing)
      (push (cons node outcome) (bce-fn-result-decisions res))
      (incf (bce-fn-result-checks-seen res))
      (case outcome
        (:elide-const (incf (bce-fn-result-elided-constant res)))
        (:elide-range (incf (bce-fn-result-elided-range res)))
        (t (incf (bce-fn-result-kept res)))))))

(defun bce-check-array-outcome (idx-node length st)
  "Decide :elide-const, :elide-range, or :keep for an array index against LENGTH."
  (if (or (null length) (<= length 0))
      :keep
      (multiple-value-bind (range origin) (bce-atom-range idx-node st)
        (declare (ignore origin))
        (cond
          ((bce-range-bottom-p range) :keep)
          ((bce-range-const-p range)
           (if (and (>= (car range) 0) (< (car range) length))
               :elide-const
               :keep))
          ((and (consp range) (>= (car range) 0) (< (cdr range) length))
           :elide-range)
          (t :keep)))))

(defun bce-check-slice-outcome (slice-node idx-node st)
  "Decide :elide-const, :elide-range, or :keep for a slice index against dominating len."
  (let ((sname (ir-symbol-name slice-node))
        (iname (ir-symbol-name idx-node)))
    (if (and sname iname
             (member (cons iname sname) (bce-state-slice-bounds st) :test #'equal))
        :elide-range
        :keep)))

(defun bce-check-expr (expr st arrays res)
  "Check whether EXPR is a checked instruction and record its BCE decision."
  (when (and expr (ir-node-list-p expr))
    (let ((head (ir-head expr))
          (kids (ir-children expr)))
      (cond
        ((member head '("array-get" "array-set" "stack-array-get" "stack-array-set")
                 :test #'string=)
         (let* ((type-node (third kids))
                (idx-node (fourth kids)))
           (multiple-value-bind (elem len stride align total)
               (and type-node (ir-array-info type-node arrays))
             (declare (ignore elem stride align total))
             (bce-record-check res expr (bce-check-array-outcome idx-node len st)))))
        ((member head '("slice-get" "slice-set") :test #'string=)
         (bce-record-check res expr (bce-check-slice-outcome (second kids) (third kids) st)))
        ((string= head "ptr-add")
         ;; Without a proven memory extent fact, keep ptr-add checked.
         (bce-record-check res expr :keep))))))

;;; -------------------------------------------------------------------------------------
;;; Induction variable rule (section 3.7) and loop analysis (section 3.3)
;;; -------------------------------------------------------------------------------------

(defun bce-find-body-writes (nodes target)
  "Collect RHS nodes of (let TARGET ... rhs) inside NODES in textual order."
  (let ((acc '()))
    (labels ((walk (node)
               (when (and node (ir-node-list-p node))
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (cond
                     ((and head (string= head "let") (>= (length kids) 3)
                           (not (ir-node-list-p (second kids)))
                           (equal target (ir-symbol-name (second kids))))
                      (push (car (last kids)) acc))
                     (t (dolist (k kids) (walk k))))))))
      (dolist (n nodes) (walk n)))
    (nreverse acc)))

(defun bce-parse-indvar-step (rhs var-name st)
  "If RHS is a monotone add/sub step of VAR-NAME by a bounded positive step, return
   (values direction step-lo step-hi), where direction is :inc or :dec, else nil."
  (multiple-value-bind (head args) (bce-unpack-op rhs)
    (when (and head (find #\. head) (= (length args) 2))
      (multiple-value-bind (prefix op) (ir-opcode-parts head)
        (when (and prefix op (member prefix *ir-integer-prefixes* :test #'string=)
                   (member op '("add" "sub") :test #'string=))
          (let ((a (first args))
                (b (second args)))
            (when (equal var-name (ir-symbol-name a))
              (multiple-value-bind (rb) (bce-atom-range b st)
                (when (and (consp rb) (> (car rb) 0))
                  (values (if (string= op "add") :inc :dec)
                          (car rb) (cdr rb)))))))))))

(defun bce-find-loop-guard-for (nodes label var-name st)
  "Find a dominating loop guard comparing VAR-NAME against a bound for labelled loop
   LABEL, returning (values op-pair other-atom) or nil."
  (let ((local-conds (bce-state-conds st)))
    (dolist (instr nodes nil)
      (when (and (ir-node-list-p instr))
        (let ((head (ir-head instr))
              (kids (ir-children instr)))
          (cond
            ((and (string= head "let") (>= (length kids) 3)
                  (not (ir-node-list-p (second kids))))
             (let* ((cname (ir-symbol-name (second kids)))
                    (rhs (car (last kids)))
                    (spec (let ((tmp (bce-state-copy st)))
                            (setf (bce-state-conds tmp) local-conds)
                            (bce-resolve-cond-spec rhs tmp))))
               (when (and cname spec)
                 (setf local-conds (bce-conds-put local-conds cname spec)))))
            ((and (string= head "br-if") (equal label (ir-symbol-name (second kids))))
             (let* ((tmp (bce-state-copy st))
                    (_ (setf (bce-state-conds tmp) local-conds))
                    (spec (bce-resolve-cond-spec (third kids) tmp)))
               (declare (ignore _))
               (when (and spec (not (eq (first spec) :not))
                          (equal var-name (ir-symbol-name (second spec))))
                 (return (values (first spec) (third spec))))))
            ((and (string= head "if") (= (length kids) 4))
             (let* ((tmp (bce-state-copy st))
                    (_ (setf (bce-state-conds tmp) local-conds))
                    (spec (bce-resolve-cond-spec (second kids) tmp)))
               (declare (ignore _))
               (when (and spec (not (eq (first spec) :not))
                          (equal var-name (ir-symbol-name (second spec))))
                 (return (values (first spec) (third spec))))))))))))

(defun bce-collect-back-edge-updates (nodes label)
  "Collect whether any memory write or non-pure call occurs in NODES."
  (let ((dirty nil))
    (labels ((walk (node)
               (when (and (not dirty) node (ir-node-list-p node))
                 (let ((head (ir-head node)))
                   (cond
                     ((bce-mem-write-op-p head) (setf dirty t))
                     ((member head '("call" "call-indirect") :test #'string=)
                      (setf dirty t))
                     (t (dolist (k (rest (ir-children node))) (walk k))))))))
      (declare (ignore label))
      (dolist (n nodes) (walk n)))
    dirty))

(defun bce-node-has-mem-mutation-p (nodes fn-table)
  "True when NODES contains a memory write or a non-pure call."
  (let ((dirty nil))
    (labels ((walk (node)
               (when (and (not dirty) node (ir-node-list-p node))
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (cond
                     ((bce-mem-write-op-p head) (setf dirty t))
                     ((string= head "call-indirect") (setf dirty t))
                     ((string= head "call")
                      (unless (bce-fn-pure-p (ir-symbol-name (second kids)) fn-table)
                        (setf dirty t)))
                     (t (dolist (k (rest kids)) (walk k))))))))
      (dolist (n nodes) (walk n)))
    dirty))

(defun bce-collect-recur-args (nodes acc)
  "Collect argument lists of every (recur expr ...) inside NODES."
  (dolist (node nodes acc)
    (when (and node (ir-node-list-p node))
      (let ((head (ir-head node))
            (kids (ir-children node)))
        (if (string= head "recur")
            (push (rest kids) acc)
            (setf acc (bce-collect-recur-args (rest kids) acc)))))))

(defun bce-apply-indvar-bounds (var-name pre-range dir step-hi op-pair bound-atom st)
  "Check condition 4 (no wrap) of section 3.7 and return refined body range or nil."
  (let* ((prefix (car op-pair))
         (op (cdr op-pair))
         (base (opt-base-comparison op))
         (unsigned-p (opt-comparison-unsigned-p prefix op)))
    (declare (ignore var-name))
    (multiple-value-bind (rb) (bce-atom-range bound-atom st)
      (multiple-value-bind (tlo thi) (bce-type-bounds prefix)
        (when (and tlo thi (consp pre-range) (consp rb))
          (cond
            ((and (eq dir :inc) (string= base "lt")
                  (or unsigned-p (>= (car pre-range) 0))
                  (<= (+ (1- (cdr rb)) step-hi) thi))
             (let ((lo (if unsigned-p (max 0 (car pre-range)) (car pre-range)))
                   (hi (1- (cdr rb))))
               (when (<= lo hi)
                 (bce-range-make lo hi))))
            ((and (eq dir :dec) (string= base "gt")
                  (>= (- (1+ (car rb)) step-hi) tlo))
             (let ((lo (1+ (car rb)))
                   (hi (cdr pre-range)))
               (when (<= lo hi)
                 (bce-range-make lo hi))))
            (t nil)))))))

;;; -------------------------------------------------------------------------------------
;;; Structured sequence walk for BCE (sections 3.3 and 3.4)
;;; -------------------------------------------------------------------------------------

(defun bce-walk-let (node st fields arrays enums fn-table res)
  "Step ST across a single (let ...) instruction and record any BCE checks inside."
  (let* ((kids (ir-children node))
         (rest (rest kids)))
    (cond
      ((null rest) st)
      ;; Binding-list form: (let ((x T e) ...) body...)
      ((ir-node-list-p (first rest))
       (let ((cur (bce-state-copy st)))
         (dolist (entry (ir-children (first rest)))
           (let ((ekids (and (ir-node-list-p entry) (ir-children entry))))
             (when (and ekids (>= (length ekids) 2))
               (let ((name (ir-symbol-name (first ekids)))
                     (rhs (car (last ekids))))
                 (bce-check-expr rhs cur arrays res)
                 (multiple-value-bind (r o cspec sl-target)
                     (bce-eval-rhs-range rhs cur fields arrays enums)
                   (when (and rhs (ir-node-list-p rhs))
                     (let ((rhead (ir-head rhs)))
                       (when (or (bce-mem-write-op-p rhead)
                                 (string= rhead "call-indirect")
                                 (and (string= rhead "call")
                                      (not (bce-fn-pure-p
                                            (ir-symbol-name (second (ir-children rhs)))
                                            fn-table))))
                         (setf cur (bce-state-invalidate-mem cur)))))
                   (when name
                     (setf (bce-state-env cur) (bce-env-put (bce-state-env cur) name r o))
                     (when cspec
                       (setf (bce-state-conds cur)
                             (bce-conds-put (bce-state-conds cur) name cspec)))
                     (when sl-target
                       (setf (bce-state-slice-lens cur)
                             (cons (cons name sl-target)
                                   (remove name (bce-state-slice-lens cur)
                                           :key #'car :test #'string=))))))))))
         (bce-walk-seq (rest rest) cur fields arrays enums fn-table res)))
      ;; Simple binding: (let name T rhs) or (let name rhs)
      ((>= (length rest) 2)
       (let ((name (ir-symbol-name (first rest)))
             (rhs (car (last rest)))
             (cur (bce-state-copy st)))
         (bce-check-expr rhs cur arrays res)
         (multiple-value-bind (r o cspec sl-target)
             (bce-eval-rhs-range rhs cur fields arrays enums)
           (when (and rhs (ir-node-list-p rhs))
             (let ((rhead (ir-head rhs)))
               (when (or (bce-mem-write-op-p rhead)
                         (string= rhead "call-indirect")
                         (and (string= rhead "call")
                              (not (bce-fn-pure-p
                                    (ir-symbol-name (second (ir-children rhs)))
                                    fn-table))))
                 (setf cur (bce-state-invalidate-mem cur)))))
           (when name
             (setf (bce-state-env cur) (bce-env-put (bce-state-env cur) name r o))
             (if cspec
                 (setf (bce-state-conds cur)
                       (bce-conds-put (bce-state-conds cur) name cspec))
                 (setf (bce-state-conds cur)
                       (remove name (bce-state-conds cur) :key #'car :test #'string=)))
             (if sl-target
                 (setf (bce-state-slice-lens cur)
                       (cons (cons name sl-target)
                             (remove name (bce-state-slice-lens cur)
                                     :key #'car :test #'string=)))
                 (setf (bce-state-slice-lens cur)
                       (remove name (bce-state-slice-lens cur)
                               :key #'car :test #'string=))))
           cur)))
      (t st))))

(defun bce-walk-labelled-loop (node st fields arrays enums fn-table res)
  "Analyze a labelled (loop $l instr...) with the 8-iteration widening cap and
   bounded induction variable rule (sections 3.3 and 3.7)."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (body (cddr kids))
         (header (bce-state-copy st)))
    (when (bce-node-has-mem-mutation-p body fn-table)
      (setf header (bce-state-invalidate-mem header)))
    ;; Try 8-iteration widening fixpoint over header state.
    (let ((converged nil)
          (prev-header header))
      (dotimes (iter *bce-loop-max-iters*)
        (declare (ignore iter))
        (let ((dummy-res (make-bce-fn-result :name (bce-fn-result-name res))))
          (let ((end-st (bce-walk-seq body prev-header fields arrays enums fn-table
                                      dummy-res)))
            (let ((next-header (bce-state-join header end-st)))
              (if (bce-env-equal-p (bce-state-env prev-header)
                                   (bce-state-env next-header))
                  (progn
                    (setf converged t)
                    (return))
                  (setf prev-header next-header))))))
      (unless converged
        (setf prev-header (bce-state-widen-to-top header prev-header)))
      ;; Apply bounded induction variable rule (section 3.7) on preheader-bound vars.
      (let ((body-st (bce-state-copy prev-header)))
        (dolist (entry (bce-state-env st))
          (let* ((vname (first entry))
                 (pre-range (second entry))
                 (writes (bce-find-body-writes body vname)))
            (when (and (= (length writes) 1) (consp pre-range))
              (multiple-value-bind (dir step-lo step-hi)
                  (bce-parse-indvar-step (first writes) vname st)
                (declare (ignore step-lo))
                (when dir
                  (multiple-value-bind (op-pair bound-atom)
                      (bce-find-loop-guard-for body label vname st)
                    (when (and op-pair bound-atom)
                      (let ((iv-range (bce-apply-indvar-bounds
                                       vname pre-range dir step-hi op-pair bound-atom st)))
                        (when iv-range
                          (setf (bce-state-env body-st)
                                (bce-env-put (bce-state-env body-st)
                                             vname iv-range :arith)))))))))))
        ;; Final analysis pass over body records BCE decisions once.
        (bce-walk-seq body body-st fields arrays enums fn-table res)))))

(defun bce-walk-binding-loop (node st fields arrays enums fn-table res)
  "Analyze a binding-list (loop ((v T init) ...) body...) with widening and IV rule."
  (let* ((kids (ir-children node))
         (bindings (ir-children (second kids)))
         (body (cddr kids))
         (header (bce-state-copy st))
         (var-names '())
         (init-ranges '()))
    (dolist (entry bindings)
      (let ((ekids (and (ir-node-list-p entry) (ir-children entry))))
        (when (and ekids (>= (length ekids) 2))
          (let ((name (ir-symbol-name (first ekids)))
                (init (car (last ekids))))
            (multiple-value-bind (r o) (bce-eval-rhs-range init st fields arrays enums)
              (when name
                (push name var-names)
                (push (cons name r) init-ranges)
                (setf (bce-state-env header)
                      (bce-env-put (bce-state-env header) name r o))))))))
    (setf var-names (nreverse var-names)
          init-ranges (nreverse init-ranges))
    (when (bce-node-has-mem-mutation-p body fn-table)
      (setf header (bce-state-invalidate-mem header)))
    ;; Iterate up to *bce-loop-max-iters* times joining recur updates.
    (let ((recurs (bce-collect-recur-args body '()))
          (prev-header header)
          (converged nil))
      (dotimes (iter *bce-loop-max-iters*)
        (declare (ignore iter))
        (let ((next-env (bce-state-env header)))
          (dolist (rargs recurs)
            (loop for vname in var-names
                  for expr in rargs
                  do (multiple-value-bind (er eo)
                         (bce-eval-rhs-range expr prev-header fields arrays enums)
                       (multiple-value-bind (hr ho) (bce-env-lookup vname next-env)
                         (let ((joined (bce-range-join hr er)))
                           (setf next-env
                                 (bce-env-put next-env vname joined
                                              (bce-origin-join ho eo))))))))
          (if (bce-env-equal-p (bce-state-env prev-header) next-env)
              (progn (setf converged t) (return))
              (setf prev-header (make-bce-state :env next-env
                                                :conds (bce-state-conds prev-header)
                                                :slice-lens (bce-state-slice-lens prev-header)
                                                :slice-bounds (bce-state-slice-bounds prev-header)
                                                :bottom-p nil)))))
      (unless converged
        (setf prev-header (bce-state-widen-to-top header prev-header)))
      ;; Walk body with widened header (if guards inside body refine IV automatically).
      (bce-walk-seq body prev-header fields arrays enums fn-table res))))

(defun bce-walk-instr (node st fields arrays enums fn-table res)
  "Step ST across one instruction NODE and return the outgoing state."
  (cond
    ((null node) st)
    ((not (ir-node-list-p node)) st)
    (t
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((null head) st)
         ((string= head "let")
          (bce-walk-let node st fields arrays enums fn-table res))
         ((string= head "const")
          (let ((name (ir-symbol-name (second kids)))
                (val (fourth kids))
                (cur (bce-state-copy st)))
            (multiple-value-bind (r o) (bce-atom-range val cur)
              (when name
                (setf (bce-state-env cur) (bce-env-put (bce-state-env cur) name r o))))
            cur))
         ((string= head "if")
          (if (>= (length kids) 4)
              (let* ((cond-node (second kids))
                     (then-arm (third kids))
                     (else-arm (fourth kids))
                     (then-in (bce-refine-state st cond-node t))
                     (else-in (bce-refine-state st cond-node nil))
                     (then-out (bce-walk-seq (opt-arm-nodes then-arm) then-in
                                             fields arrays enums fn-table res))
                     (else-out (bce-walk-seq (opt-arm-nodes else-arm) else-in
                                             fields arrays enums fn-table res)))
                ;; Sibling arms never leak facts into each other; exit is their join.
                (bce-state-join then-out else-out))
              st))
         ((string= head "block")
          (bce-walk-seq (cddr kids) (bce-state-copy st) fields arrays enums fn-table res))
         ((string= head "loop")
          (cond
            ((< (length kids) 2) st)
            ((ir-node-list-p (second kids))
             (bce-walk-binding-loop node st fields arrays enums fn-table res))
            (t
             (bce-walk-labelled-loop node st fields arrays enums fn-table res))))
         ((bce-mem-write-op-p head)
          (bce-check-expr node st arrays res)
          (bce-state-invalidate-mem st))
         ((string= head "call-indirect")
          (bce-state-invalidate-mem st))
         ((string= head "call")
          (if (bce-fn-pure-p (ir-symbol-name (second kids)) fn-table)
              st
              (bce-state-invalidate-mem st)))
         (t
          (bce-check-expr node st arrays res)
          st))))))

(defun bce-walk-seq (nodes st fields arrays enums fn-table res)
  "Step ST across an instruction sequence NODES."
  (let ((cur st))
    (dolist (n nodes cur)
      (setf cur (bce-walk-instr n cur fields arrays enums fn-table res)))))

(defun bce-analyze-fn (fn-node fields arrays enums fn-table)
  "Run range analysis and BCE decision classification over one (ir-fn ...) node."
  (let* ((name (or (ssa-fn-name-of fn-node) ""))
         (res (make-bce-fn-result :name name))
         (body (ssa-fn-body-instrs fn-node))
         (init-state (make-bce-state)))
    (bce-walk-seq body init-state fields arrays enums fn-table res)
    (setf (bce-fn-result-decisions res) (nreverse (bce-fn-result-decisions res)))
    res))

(defun analyze-ir-bce (module)
  "Run range analysis and bounds-check elimination analysis over MODULE.
   Returns (values fn-results stats-plist), where fn-results is a list of bce-fn-result
   records in declaration order and stats-plist is
   (:checks-seen N :elided-constant N :elided-range N :kept N)."
  (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
    (let ((results '())
          (seen 0) (ec 0) (er 0) (kept 0))
      (dolist (fentry fn-table)
        (let ((r (bce-analyze-fn (fourth fentry) fields arrays enums fn-table)))
          (push r results)
          (incf seen (bce-fn-result-checks-seen r))
          (incf ec (bce-fn-result-elided-constant r))
          (incf er (bce-fn-result-elided-range r))
          (incf kept (bce-fn-result-kept r))))
      (values (nreverse results)
              (list :checks-seen seen :elided-constant ec :elided-range er :kept kept)))))

;;; -------------------------------------------------------------------------------------
;;; BCE rewrite (section 3.6): zero new Core IR opcodes, preserves declared effects
;;; -------------------------------------------------------------------------------------

(defun bce-elide-p (node decisions)
  "True when NODE is marked :elide-const or :elide-range in DECISIONS."
  (let ((hit (assoc node decisions :test #'eq)))
    (and hit (member (cdr hit) '(:elide-const :elide-range) :test #'eq))))

(defun bce-make-sym (name span)
  (make-ast-node :symbol name span))

(defun bce-make-list (kids span)
  (make-ast-node :list kids span))

(defun bce-rewrite-array-get (let-node rhs arrays state)
  "Rewrite (let %t T (array-get %p ArrayType idx)) to unchecked address arithmetic +
   mem-load-<elem> when the element type matches *bce-scalar-mem-types*.
   Returns (values instr-list changed-p)."
  (let* ((lkids (ir-children let-node))
         (target (second lkids))
         (type-node (third lkids))
         (rkids (ir-children rhs))
         (ptr (second rkids))
         (arr-type (third rkids))
         (idx (fourth rkids))
         (span (ir-span let-node)))
    (multiple-value-bind (elem len stride align total)
        (and arr-type (ir-array-info arr-type arrays))
      (declare (ignore len align total))
      (if (not (and elem stride (= (length lkids) 4)
                    (member elem *bce-scalar-mem-types* :test #'string=)))
          (values (list let-node) nil)
          (let ((load-op (format nil "mem-load-~A" elem)))
            (cond
              ((opt-int-literal-p idx)
               (let ((byte-off (* (opt-int-value idx) stride)))
                 (if (zerop byte-off)
                     (values (list (bce-make-list
                                    (list (bce-make-sym "let" span)
                                          target type-node
                                          (bce-make-list (list (bce-make-sym load-op span) ptr)
                                                         span))
                                    span))
                             t)
                     (let ((addr-name (format nil "__drg_bce_a~D" (incf (car state)))))
                       (push (cons addr-name "i32") (cdr state))
                       (values (list (bce-make-list
                                      (list (bce-make-sym "let" span)
                                            (bce-make-sym addr-name span)
                                            (bce-make-sym "i32" span)
                                            (bce-make-list
                                             (list (bce-make-sym "i32.add" span)
                                                   ptr
                                                   (opt-make-int-literal "i32" byte-off span))
                                             span))
                                      span)
                                     (bce-make-list
                                      (list (bce-make-sym "let" span)
                                            target type-node
                                            (bce-make-list
                                             (list (bce-make-sym load-op span)
                                                   (bce-make-sym addr-name span))
                                             span))
                                      span))
                               t)))))
              (t
               (let* ((off-name (format nil "__drg_bce_o~D" (incf (car state))))
                      (addr-name (format nil "__drg_bce_a~D" (incf (car state)))))
                 (push (cons off-name "i32") (cdr state))
                 (push (cons addr-name "i32") (cdr state))
                 (values (list (bce-make-list
                                (list (bce-make-sym "let" span)
                                      (bce-make-sym off-name span)
                                      (bce-make-sym "i32" span)
                                      (bce-make-list
                                       (list (bce-make-sym "i32.mul" span)
                                             idx
                                             (opt-make-int-literal "i32" stride span))
                                       span))
                                span)
                               (bce-make-list
                                (list (bce-make-sym "let" span)
                                      (bce-make-sym addr-name span)
                                      (bce-make-sym "i32" span)
                                      (bce-make-list
                                       (list (bce-make-sym "i32.add" span)
                                             ptr
                                             (bce-make-sym off-name span))
                                       span))
                                span)
                               (bce-make-list
                                (list (bce-make-sym "let" span)
                                      target type-node
                                      (bce-make-list
                                       (list (bce-make-sym load-op span)
                                             (bce-make-sym addr-name span))
                                       span))
                                span))
                         t)))))))))

(defun bce-rewrite-array-set (node arrays state)
  "Rewrite (array-set %p ArrayType idx %v) to unchecked address arithmetic +
   mem-store-<elem>. Returns (values instr-list changed-p)."
  (let* ((kids (ir-children node))
         (ptr (second kids))
         (arr-type (third kids))
         (idx (fourth kids))
         (val (fifth kids))
         (span (ir-span node)))
    (multiple-value-bind (elem len stride align total)
        (and arr-type (ir-array-info arr-type arrays))
      (declare (ignore len align total))
      (if (not (and elem stride (= (length kids) 5)
                    (member elem *bce-scalar-mem-types* :test #'string=)))
          (values (list node) nil)
          (let ((store-op (format nil "mem-store-~A" elem)))
            (cond
              ((opt-int-literal-p idx)
               (let ((byte-off (* (opt-int-value idx) stride)))
                 (if (zerop byte-off)
                     (values (list (bce-make-list
                                    (list (bce-make-sym store-op span) ptr val) span))
                             t)
                     (let ((addr-name (format nil "__drg_bce_a~D" (incf (car state)))))
                       (push (cons addr-name "i32") (cdr state))
                       (values (list (bce-make-list
                                      (list (bce-make-sym "let" span)
                                            (bce-make-sym addr-name span)
                                            (bce-make-sym "i32" span)
                                            (bce-make-list
                                             (list (bce-make-sym "i32.add" span)
                                                   ptr
                                                   (opt-make-int-literal "i32" byte-off span))
                                             span))
                                      span)
                                     (bce-make-list
                                      (list (bce-make-sym store-op span)
                                            (bce-make-sym addr-name span)
                                            val)
                                      span))
                               t)))))
              (t
               (let* ((off-name (format nil "__drg_bce_o~D" (incf (car state))))
                      (addr-name (format nil "__drg_bce_a~D" (incf (car state)))))
                 (push (cons off-name "i32") (cdr state))
                 (push (cons addr-name "i32") (cdr state))
                 (values (list (bce-make-list
                                (list (bce-make-sym "let" span)
                                      (bce-make-sym off-name span)
                                      (bce-make-sym "i32" span)
                                      (bce-make-list
                                       (list (bce-make-sym "i32.mul" span)
                                             idx
                                             (opt-make-int-literal "i32" stride span))
                                       span))
                                span)
                               (bce-make-list
                                (list (bce-make-sym "let" span)
                                      (bce-make-sym addr-name span)
                                      (bce-make-sym "i32" span)
                                      (bce-make-list
                                       (list (bce-make-sym "i32.add" span)
                                             ptr
                                             (bce-make-sym off-name span))
                                       span))
                                span)
                               (bce-make-list
                                (list (bce-make-sym store-op span)
                                      (bce-make-sym addr-name span)
                                      val)
                                span))
                         t)))))))))

(defun bce-rewrite-seq (nodes decisions arrays has-alloc state)
  "Rewrite elided array-get/array-set (and stack-array-* when HAS-ALLOC is true) in NODES."
  (let ((acc '())
        (changed nil))
    (dolist (node nodes)
      (if (not (ir-node-list-p node))
          (push node acc)
          (let ((head (ir-head node))
                (kids (ir-children node)))
            (cond
              ((and (string= head "let") (= (length kids) 4)
                    (ir-node-list-p (fourth kids))
                    (let ((rhead (ir-head (fourth kids))))
                      (and rhead
                           (or (string= rhead "array-get")
                               (and has-alloc (string= rhead "stack-array-get")))))
                    (bce-elide-p (fourth kids) decisions))
               (multiple-value-bind (repl ok)
                   (bce-rewrite-array-get node (fourth kids) arrays state)
                 (when ok (setf changed t))
                 (dolist (r repl) (push r acc))))
              ((and (or (string= head "array-set")
                        (and has-alloc (string= head "stack-array-set")))
                    (bce-elide-p node decisions))
               (multiple-value-bind (repl ok)
                   (bce-rewrite-array-set node arrays state)
                 (when ok (setf changed t))
                 (dolist (r repl) (push r acc))))
              ((string= head "if")
               (if (= (length kids) 4)
                   (let* ((then-arm (third kids))
                          (else-arm (fourth kids)))
                     (multiple-value-bind (new-then tc)
                         (if (opt-arm-wrapper-p then-arm)
                             (multiple-value-bind (s c)
                                 (bce-rewrite-seq (rest (ir-children then-arm))
                                                  decisions arrays has-alloc state)
                               (values (if c
                                           (opt-rebuild then-arm
                                                        (cons (first (ir-children then-arm)) s))
                                           then-arm)
                                       c))
                             (values then-arm nil))
                       (multiple-value-bind (new-else ec)
                           (if (opt-arm-wrapper-p else-arm)
                               (multiple-value-bind (s c)
                                   (bce-rewrite-seq (rest (ir-children else-arm))
                                                    decisions arrays has-alloc state)
                                 (values (if c
                                             (opt-rebuild else-arm
                                                          (cons (first (ir-children else-arm)) s))
                                             else-arm)
                                         c))
                               (values else-arm nil))
                         (when (or tc ec) (setf changed t))
                         (push (if (or tc ec)
                                   (opt-rebuild node (list (first kids) (second kids)
                                                           new-then new-else))
                                   node)
                               acc))))
                   (push node acc)))
              ((member head '("block" "loop") :test #'string=)
               (if (>= (length kids) 3)
                   (multiple-value-bind (new-body bc)
                       (bce-rewrite-seq (cddr kids) decisions arrays has-alloc state)
                     (when bc (setf changed t))
                     (push (if bc
                               (opt-rebuild node (append (subseq kids 0 2) new-body))
                               node)
                           acc))
                   (push node acc)))
              (t (push node acc))))))
    (values (nreverse acc) changed)))

(defun bce-append-new-locals (fn-node new-locals)
  "Return FN-NODE with NEW-LOCALS ((name . type) ...) appended to its (locals ...) member."
  (if (null new-locals)
      fn-node
      (let* ((locals-member (ssa-fn-member fn-node "locals"))
             (entries (mapcar (lambda (pair)
                                (bce-make-list (list (bce-make-sym (car pair) nil)
                                                     (bce-make-sym (cdr pair) nil))
                                               nil))
                              (nreverse new-locals))))
        (if (null locals-member)
            fn-node
            (let ((new-member (opt-rebuild locals-member
                                           (append (ir-children locals-member) entries))))
              (opt-rebuild fn-node
                           (mapcar (lambda (kid)
                                     (if (eq kid locals-member) new-member kid))
                                   (ir-children fn-node))))))))

(defun bce-rewrite-fn (fn-node bce-res arrays)
  "Rewrite provably safe array checks inside FN-NODE using BCE-RES."
  (let* ((body-member (ssa-fn-member fn-node "body"))
         (decisions (bce-fn-result-decisions bce-res)))
    (if (or (null body-member) (null decisions))
        fn-node
        (let ((state (cons 0 '()))
              (has-alloc (bce-fn-has-own-alloc-p fn-node)))
          (multiple-value-bind (new-body changed)
              (bce-rewrite-seq (rest (ir-children body-member))
                               decisions arrays has-alloc state)
            (if (not changed)
                fn-node
                (let* ((new-bm (opt-rebuild body-member
                                            (cons (first (ir-children body-member))
                                                  new-body)))
                       (updated (opt-rebuild fn-node
                                             (mapcar (lambda (kid)
                                                       (if (eq kid body-member) new-bm kid))
                                                     (ir-children fn-node)))))
                  (bce-append-new-locals updated (cdr state)))))))))

(defun bce-rewrite-module (module)
  "Run BCE analysis and rewrite on MODULE. Returns (values new-module fn-results stats)."
  (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
    (let ((fns-member (ssa-module-member module "fns")))
      (if (null fns-member)
          (values module '() (list :checks-seen 0 :elided-constant 0 :elided-range 0 :kept 0))
          (let ((results '())
                (seen 0) (ec 0) (er 0) (kept 0)
                (changed nil)
                (new-entries '()))
            (dolist (entry (rest (ir-children fns-member)))
              (if (and (ir-node-list-p entry) (equal "ir-fn" (ir-head entry)))
                  (let* ((res (bce-analyze-fn entry fields arrays enums fn-table))
                         (rewritten (bce-rewrite-fn entry res arrays)))
                    (push res results)
                    (incf seen (bce-fn-result-checks-seen res))
                    (incf ec (bce-fn-result-elided-constant res))
                    (incf er (bce-fn-result-elided-range res))
                    (incf kept (bce-fn-result-kept res))
                    (unless (eq rewritten entry) (setf changed t))
                    (push rewritten new-entries))
                  (push entry new-entries)))
            (let ((out-module
                   (if (not changed)
                       module
                       (let ((new-fm (opt-rebuild fns-member
                                                  (cons (first (ir-children fns-member))
                                                        (nreverse new-entries)))))
                         (opt-rebuild module
                                      (mapcar (lambda (kid)
                                                (if (eq kid fns-member) new-fm kid))
                                              (ir-children module)))))))
              (values out-module
                      (nreverse results)
                      (list :checks-seen seen :elided-constant ec
                            :elided-range er :kept kept))))))))

;;; -------------------------------------------------------------------------------------
;;; Escape analysis and arena-to-stack promotion (section 4)
;;; -------------------------------------------------------------------------------------

(defun escape-rank (class)
  "Numeric rank of the 4-point escape chain of section 4.1."
  (case class
    (:no-escape 0)
    (:arg-escape 1)
    (:return-escape 2)
    (:heap-escape 3)
    (t 3)))

(defun escape-join (a b)
  (if (>= (escape-rank a) (escape-rank b)) a b))

(defun escape-class-text (class)
  (case class
    (:no-escape "no-escape")
    (:arg-escape "arg-escape")
    (:return-escape "return-escape")
    (:heap-escape "heap-escape")
    (t "heap-escape")))

(defstruct escape-site
  (name nil)
  (node nil)
  (type-node nil)
  (explicit-align nil)
  (class :no-escape)
  (promoted-p nil)
  (frame-offset nil)
  (aligned-bytes 0)
  (fallback-reason nil))

(defstruct escape-fn-result
  (name "")
  (sites '())
  (site-count 0)
  (promoted 0)
  (promoted-bytes 0)
  (fallback 0)
  (sites-no-escape 0)
  (reasons '()))

(defun escape-parse-explicit-align (alloc-node)
  "Extract explicit alignment A from (alloc Type (align A)), or nil."
  (let ((align-node (third (ir-children alloc-node))))
    (when (and align-node (ir-node-list-p align-node) (equal "align" (ir-head align-node)))
      (ir-layout-int (second (ir-children align-node))))))

(defun escape-collect-alloc-sites (body)
  "Collect eligible (let %p ... (alloc Type ...)) sites in textual order."
  (let ((sites '()))
    (labels ((walk (node)
               (when (and node (ir-node-list-p node))
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (cond
                     ((and (string= head "let") (>= (length kids) 3)
                           (not (ir-node-list-p (second kids)))
                           (ir-node-list-p (car (last kids)))
                           (equal "alloc" (ir-head (car (last kids)))))
                      (let* ((name (ir-symbol-name (second kids)))
                             (alloc-node (car (last kids)))
                             (type-node (second (ir-children alloc-node))))
                        (when (and name type-node)
                          (push (make-escape-site
                                 :name name
                                 :node alloc-node
                                 :type-node type-node
                                 :explicit-align (escape-parse-explicit-align alloc-node)
                                 :class :no-escape)
                                sites))))
                     (t (dolist (k (rest kids)) (walk k))))))))
      (dolist (n body) (walk n)))
    (nreverse sites)))

(defun escape-fn-arena-quiet-p (body fn-table)
  "True when BODY satisfies the arena-quiet condition of section 4.6 rule 2."
  (let ((quiet t))
    (labels ((walk (node)
               (when (and quiet node (ir-node-list-p node))
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (cond
                     ((member head *bce-arena-busy-ops* :test #'string=)
                      (setf quiet nil))
                     ((string= head "call-indirect")
                      (setf quiet nil))
                     ((string= head "call")
                      (when (bce-fn-has-alloc-effect-p (ir-symbol-name (second kids))
                                                       fn-table)
                        (setf quiet nil)))
                     (t (dolist (k (rest kids)) (walk k))))))))
      (dolist (n body) (walk n)))
    quiet))

(defun escape-raise-site (site new-class)
  "Raise SITE's escape class to (escape-join cur new-class). Returns t when raised."
  (let ((joined (escape-join (escape-site-class site) new-class)))
    (if (not (eq joined (escape-site-class site)))
        (progn (setf (escape-site-class site) joined) t)
        nil)))

(defun escape-find-site (name sites)
  (and name (find name sites :key #'escape-site-name :test #'string=)))

(defun escape-check-use-node (node sites fn-table)
  "Apply the flow-insensitive transfer rules of section 4.3 for one instruction/expr.
   Returns t when any site's class was raised."
  (if (not (and node (ir-node-list-p node)))
      nil
      (let ((head (ir-head node))
            (kids (ir-children node))
            (changed nil))
        (flet ((raise-atom (atom cls)
                 (let ((site (escape-find-site (ir-symbol-name atom) sites)))
                   (when (and site (escape-raise-site site cls))
                     (setf changed t)))))
          (cond
            ((string= head "return")
             (dolist (arg (rest kids))
               (raise-atom arg :return-escape)))
            ((string= head "global-set")
             (when (>= (length kids) 3)
               (raise-atom (third kids) :heap-escape)))
            ((string= head "closure-make")
             (dolist (arg (rest kids))
               (raise-atom arg :heap-escape)))
            ;; Pointer dereference reads/writes do NOT escape the base pointer.
            ((member head '("field-get" "tag-get" "stack-field-get"
                            "slice-len" "str-len" "bytes-len")
                     :test #'string=)
             nil)
            ((member head '("slice-get" "bytes-get") :test #'string=)
             (dolist (arg (cddr kids))
               (raise-atom arg :arg-escape)))
            ((member head '("array-get" "stack-array-get") :test #'string=)
             ;; (array-get ptr Type idx): ptr doesn't escape; idx shouldn't be a ptr.
             (when (>= (length kids) 4)
               (raise-atom (fourth kids) :arg-escape)))
            ((member head '("field-set" "stack-field-set") :test #'string=)
             ;; (field-set dst Type field val): val stored into dst takes escape(dst).
             (when (>= (length kids) 5)
               (let* ((dst-site (escape-find-site (ir-symbol-name (second kids)) sites))
                      (val-site (escape-find-site (ir-symbol-name (fifth kids)) sites)))
                 (when val-site
                   (let ((target-class (if dst-site
                                           (escape-site-class dst-site)
                                           :heap-escape)))
                     (when (escape-raise-site val-site target-class)
                       (setf changed t)))))))
            ((member head '("array-set" "stack-array-set") :test #'string=)
             ;; (array-set dst Type idx val)
             (when (>= (length kids) 5)
               (raise-atom (fourth kids) :arg-escape)
               (let* ((dst-site (escape-find-site (ir-symbol-name (second kids)) sites))
                      (val-site (escape-find-site (ir-symbol-name (fifth kids)) sites)))
                 (when val-site
                   (let ((target-class (if dst-site
                                           (escape-site-class dst-site)
                                           :heap-escape)))
                     (when (escape-raise-site val-site target-class)
                       (setf changed t)))))))
            ((string= head "enum-set")
             ;; (enum-set dst Type variant val)
             (when (>= (length kids) 5)
               (let* ((dst-site (escape-find-site (ir-symbol-name (second kids)) sites))
                      (val-site (escape-find-site (ir-symbol-name (fifth kids)) sites)))
                 (when val-site
                   (let ((target-class (if dst-site
                                           (escape-site-class dst-site)
                                           :heap-escape)))
                     (when (escape-raise-site val-site target-class)
                       (setf changed t)))))))
            ((or (string= head "store")
                 (and head (>= (length head) 10)
                      (string= "mem-store-" head :end1 10 :end2 10)))
             ;; (mem-store-* addr val)
             (when (>= (length kids) 3)
               (let* ((dst-site (escape-find-site (ir-symbol-name (second kids)) sites))
                      (val-site (escape-find-site (ir-symbol-name (third kids)) sites)))
                 (when val-site
                   (let ((target-class (if dst-site
                                           (escape-site-class dst-site)
                                           :heap-escape)))
                     (when (escape-raise-site val-site target-class)
                       (setf changed t)))))))
            ((or (string= head "load")
                 (and head (>= (length head) 9)
                      (string= "mem-load-" head :end1 9 :end2 9)))
             ;; Reading from ptr does not escape ptr.
             nil)
            ((string= head "call")
             (let ((callee (ir-symbol-name (second kids))))
               (loop for arg in (cddr kids)
                     for idx from 0
                     do (unless (bce-fn-param-borrow-p callee idx fn-table)
                          (raise-atom arg :arg-escape)))))
            ((string= head "call-indirect")
             (dolist (arg (rest kids))
               (raise-atom arg :arg-escape)))
            ((string= head "let")
             ;; Recurse only into RHS (and body for binding-list lets).
             (let ((rest (rest kids)))
               (cond
                 ((null rest) nil)
                 ((ir-node-list-p (first rest))
                  (dolist (entry (ir-children (first rest)))
                    (when (and (ir-node-list-p entry) (ir-node-list-p (car (last (ir-children entry)))))
                      (when (escape-check-use-node (car (last (ir-children entry))) sites fn-table)
                        (setf changed t))))
                  (dolist (form (rest rest))
                    (when (escape-check-use-node form sites fn-table)
                      (setf changed t))))
                 ((>= (length rest) 2)
                  (let ((rhs (car (last rest))))
                    (cond
                      ((ir-node-list-p rhs)
                       (when (escape-check-use-node rhs sites fn-table)
                         (setf changed t)))
                      ;; Aliasing (let q T p): conservatively treat as arg-escape of p.
                      (t (raise-atom rhs :arg-escape))))))))
            ((member head '("if" "then" "else" "block" "loop") :test #'string=)
             (when (and (string= head "if") (>= (length kids) 2))
               (raise-atom (second kids) :arg-escape))
             (dolist (child (rest kids))
               (when (escape-check-use-node child sites fn-table)
                 (setf changed t))))
            ((and head (string= head "alloc")) nil)
            (t
             ;; Any arithmetic, comparison, conversion, print, or io op observing the
             ;; address raises arg-escape.
             (dolist (arg (rest kids))
               (if (ir-node-list-p arg)
                   (when (escape-check-use-node arg sites fn-table)
                     (setf changed t))
                   (raise-atom arg :arg-escape))))))
        changed)))

(defun escape-analyze-fn (fn-node fields arrays fn-table &key (promote-p nil))
  "Run flow-insensitive escape analysis on one (ir-fn ...) node and assign promotion
   decisions when PROMOTE-P is true."
  (let* ((name (or (ssa-fn-name-of fn-node) ""))
         (body (ssa-fn-body-instrs fn-node))
         (sites (escape-collect-alloc-sites body))
         (res (make-escape-fn-result :name name :sites sites :site-count (length sites))))
    (when sites
      ;; Worklist fixpoint in textual site order until a full pass raises no site.
      (let ((changed t))
        (loop while changed do
          (setf changed nil)
          (dolist (instr body)
            (when (escape-check-use-node instr sites fn-table)
              (setf changed t)))))
      ;; Assign promotion / fallback decisions in textual alloc order.
      (let ((quiet-p (escape-fn-arena-quiet-p body fn-table))
            (used-bytes 0)
            (promoted-count 0)
            (cap-hit nil)
            (reasons '()))
        (flet ((record-reason (text)
                 (let ((hit (assoc text reasons :test #'string=)))
                   (if hit
                       (incf (cdr hit))
                       (push (cons text 1) reasons)))))
          (dolist (site sites)
            (let ((cls (escape-site-class site)))
              (when (eq cls :no-escape)
                (incf (escape-fn-result-sites-no-escape res)))
              (cond
                ((not (eq cls :no-escape))
                 (let ((r (escape-class-text cls)))
                   (setf (escape-site-fallback-reason site) r)
                   (record-reason r)
                   (incf (escape-fn-result-fallback res))))
                ((not promote-p)
                 (setf (escape-site-fallback-reason site) "backend-unsupported")
                 (record-reason "backend-unsupported")
                 (incf (escape-fn-result-fallback res)))
                ((not quiet-p)
                 (setf (escape-site-fallback-reason site) "arena-busy")
                 (record-reason "arena-busy")
                 (incf (escape-fn-result-fallback res)))
                (t
                 (multiple-value-bind (kind size align)
                     (ir-stack-aggregate-layout (escape-site-type-node site) fields arrays)
                   (let ((exp-align (escape-site-explicit-align site)))
                     (cond
                       ((or (null kind) (null size) (<= size 0)
                            (> align *escape-align-cap*)
                            (and exp-align (> exp-align *escape-align-cap*)))
                        (setf (escape-site-fallback-reason site) "backend-unsupported")
                        (record-reason "backend-unsupported")
                        (incf (escape-fn-result-fallback res)))
                       (t
                        (let* ((slot-align (max 4 (min *escape-align-cap*
                                                       (or exp-align align))))
                               (aligned-size (ir-align-up size slot-align))
                               (offset (ir-align-up used-bytes (min align *ir-max-align*))))
                          (if (or cap-hit
                                  (> (+ used-bytes aligned-size) *escape-frame-cap-bytes*)
                                  (>= promoted-count *escape-frame-cap-objects*))
                              (progn
                                (setf cap-hit t)
                                (setf (escape-site-fallback-reason site) "frame-cap")
                                (record-reason "frame-cap")
                                (incf (escape-fn-result-fallback res)))
                              (progn
                                (setf (escape-site-promoted-p site) t
                                      (escape-site-frame-offset site) offset
                                      (escape-site-aligned-bytes site) aligned-size)
                                (incf used-bytes aligned-size)
                                (incf promoted-count)
                                (incf (escape-fn-result-promoted res))
                                (incf (escape-fn-result-promoted-bytes res) aligned-size)))))))))))))
        (setf (escape-fn-result-reasons res) reasons)))
    res))

(defun escape-merge-reasons (acc new-reasons)
  "Merge per-function reason alist into ACC, preserving counts."
  (let ((out acc))
    (dolist (pair new-reasons out)
      (let ((hit (assoc (car pair) out :test #'string=)))
        (if hit
            (incf (cdr hit) (cdr pair))
            (setf out (cons (cons (car pair) (cdr pair)) out)))))))

(defun escape-ordered-reasons (reasons)
  "Return REASONS ordered strictly by *escape-fallback-order*, omitting zero entries."
  (let ((out '()))
    (dolist (key *escape-fallback-order* (nreverse out))
      (let ((hit (assoc key reasons :test #'string=)))
        (when (and hit (> (cdr hit) 0))
          (push (cons key (cdr hit)) out))))))

(defun analyze-ir-escape (module &key (promote-p nil))
  "Run intraprocedural escape analysis over MODULE.
   Returns (values fn-results stats-plist)."
  (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
    (declare (ignore enums))
    (let ((results '())
          (sites 0) (promoted 0) (promoted-bytes 0)
          (fallback 0) (no-escape 0) (reasons '()))
      (dolist (fentry fn-table)
        (let ((r (escape-analyze-fn (fourth fentry) fields arrays fn-table
                                    :promote-p promote-p)))
          (push r results)
          (incf sites (escape-fn-result-site-count r))
          (incf promoted (escape-fn-result-promoted r))
          (incf promoted-bytes (escape-fn-result-promoted-bytes r))
          (incf fallback (escape-fn-result-fallback r))
          (incf no-escape (escape-fn-result-sites-no-escape r))
          (setf reasons (escape-merge-reasons reasons (escape-fn-result-reasons r)))))
      (values (nreverse results)
              (list :sites sites
                    :promoted promoted
                    :promoted-bytes promoted-bytes
                    :frame-cap-bytes *escape-frame-cap-bytes*
                    :fallback fallback
                    :sites-no-escape no-escape
                    :fallback-reasons (escape-ordered-reasons reasons))))))

;;; -------------------------------------------------------------------------------------
;;; Escape promotion rewrite (section 4.6): reuse #170 stack-alloc / stack-* ops
;;; -------------------------------------------------------------------------------------

(defun escape-rewrite-node (node promoted-names)
  "Rewrite promoted (alloc Type ...) sites to (stack-alloc Type) and matching field-*/
   array-* accesses to stack-field-*/stack-array-*. Returns node itself if unchanged."
  (if (not (and node (ir-node-list-p node)))
      node
      (let* ((head (ir-head node))
             (kids (ir-children node))
             (span (ir-span node)))
        (cond
          ((and (string= head "let") (>= (length kids) 3)
                (not (ir-node-list-p (second kids)))
                (member (ir-symbol-name (second kids)) promoted-names :test #'string=)
                (ir-node-list-p (car (last kids)))
                (equal "alloc" (ir-head (car (last kids)))))
           (let* ((alloc-node (car (last kids)))
                  (type-node (second (ir-children alloc-node)))
                  (new-rhs (bce-make-list (list (bce-make-sym "stack-alloc" span)
                                                (ssa-copy-node type-node))
                                          (ir-span alloc-node))))
             (opt-rebuild node (append (butlast kids) (list new-rhs)))))
          ((and (member head '("field-get" "field-set" "array-get" "array-set")
                        :test #'string=)
                (>= (length kids) 2)
                (member (ir-symbol-name (second kids)) promoted-names :test #'string=))
           (let ((new-head (concatenate 'string "stack-" head)))
             (bce-make-list (cons (bce-make-sym new-head span) (rest kids)) span)))
          (t
           (let ((changed nil)
                 (new-kids '()))
             (dolist (k kids)
               (let ((nk (escape-rewrite-node k promoted-names)))
                 (unless (eq nk k) (setf changed t))
                 (push nk new-kids)))
             (if changed
                 (opt-rebuild node (nreverse new-kids))
                 node)))))))

(defun escape-rewrite-fn (fn-node esc-res)
  "Promote eligible alloc sites in FN-NODE using ESC-RES."
  (let ((promoted-names
         (loop for s in (escape-fn-result-sites esc-res)
               when (escape-site-promoted-p s)
                 collect (escape-site-name s))))
    (if (null promoted-names)
        fn-node
        (let ((body-member (ssa-fn-member fn-node "body")))
          (if (null body-member)
              fn-node
              (let ((new-body (escape-rewrite-node body-member promoted-names)))
                (if (eq new-body body-member)
                    fn-node
                    (opt-rebuild fn-node
                                 (mapcar (lambda (kid)
                                           (if (eq kid body-member) new-body kid))
                                         (ir-children fn-node))))))))))

(defun escape-rewrite-module (module &key (promote-p t))
  "Run escape analysis and (when PROMOTE-P is true) promote eligible alloc sites.
   Returns (values new-module fn-results stats-plist)."
  (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
    (declare (ignore enums))
    (let ((fns-member (ssa-module-member module "fns")))
      (if (null fns-member)
          (values module '() (list :sites 0 :promoted 0 :promoted-bytes 0
                                   :frame-cap-bytes *escape-frame-cap-bytes*
                                   :fallback 0 :sites-no-escape 0
                                   :fallback-reasons '()))
          (let ((results '())
                (sites 0) (promoted 0) (promoted-bytes 0)
                (fallback 0) (no-escape 0) (reasons '())
                (changed nil)
                (new-entries '()))
            (dolist (entry (rest (ir-children fns-member)))
              (if (and (ir-node-list-p entry) (equal "ir-fn" (ir-head entry)))
                  (let* ((res (escape-analyze-fn entry fields arrays fn-table
                                                 :promote-p promote-p))
                         (rewritten (if promote-p
                                        (escape-rewrite-fn entry res)
                                        entry)))
                    (push res results)
                    (incf sites (escape-fn-result-site-count res))
                    (incf promoted (escape-fn-result-promoted res))
                    (incf promoted-bytes (escape-fn-result-promoted-bytes res))
                    (incf fallback (escape-fn-result-fallback res))
                    (incf no-escape (escape-fn-result-sites-no-escape res))
                    (setf reasons (escape-merge-reasons reasons (escape-fn-result-reasons res)))
                    (unless (eq rewritten entry) (setf changed t))
                    (push rewritten new-entries))
                  (push entry new-entries)))
            (let ((out-module
                   (if (not changed)
                       module
                       (let ((new-fm (opt-rebuild fns-member
                                                  (cons (first (ir-children fns-member))
                                                        (nreverse new-entries)))))
                         (opt-rebuild module
                                      (mapcar (lambda (kid)
                                                (if (eq kid fns-member) new-fm kid))
                                              (ir-children module)))))))
              (values out-module
                      (nreverse results)
                      (list :sites sites
                            :promoted promoted
                            :promoted-bytes promoted-bytes
                            :frame-cap-bytes *escape-frame-cap-bytes*
                            :fallback fallback
                            :sites-no-escape no-escape
                            :fallback-reasons (escape-ordered-reasons reasons)))))))))

;;; -------------------------------------------------------------------------------------
;;; Combined pass and deterministic JSON --opt-report formatter (section 5.3)
;;; -------------------------------------------------------------------------------------

(defun opt-level-number (level)
  "Numeric opt_level field for --opt-report JSON."
  (case level
    (:O0 0)
    (:O1 1)
    (:O2 2)
    (:Os 2)
    (t 0)))

(defun opt-empty-report-plist (level &optional module)
  "All-zero report plist for level :O0 (no analysis run)."
  (let ((funcs '()))
    (when module
      (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
        (declare (ignore fields arrays enums))
        (dolist (fentry fn-table)
          (push (list :name (first fentry)
                      :checks-seen 0 :elided-constant 0 :elided-range 0 :kept 0
                      :sites 0 :promoted 0 :fallback 0)
                funcs))
        (setf funcs (nreverse funcs))))
    (list :opt-level (opt-level-number level)
          :bce (list :checks-seen 0 :elided-constant 0 :elided-range 0 :kept 0)
          :escape (list :sites 0 :promoted 0 :promoted-bytes 0
                        :frame-cap-bytes *escape-frame-cap-bytes*
                        :fallback 0 :sites-no-escape 0
                        :fallback-reasons '())
          :functions funcs)))

(defun opt-build-report-plist (level module bce-results bce-stats esc-results esc-stats)
  "Build the deterministic report plist matching docs/BCE_ESCAPE.md section 5.3."
  (multiple-value-bind (fields arrays enums fn-table) (bce-extract-module-tables module)
    (declare (ignore fields arrays enums))
    (let ((funcs '()))
      (dolist (fentry fn-table)
        (let* ((name (first fentry))
               (br (find name bce-results :key #'bce-fn-result-name :test #'string=))
               (er (find name esc-results :key #'escape-fn-result-name :test #'string=)))
          (push (list :name name
                      :checks-seen (if br (bce-fn-result-checks-seen br) 0)
                      :elided-constant (if br (bce-fn-result-elided-constant br) 0)
                      :elided-range (if br (bce-fn-result-elided-range br) 0)
                      :kept (if br (bce-fn-result-kept br) 0)
                      :sites (if er (escape-fn-result-site-count er) 0)
                      :promoted (if er (escape-fn-result-promoted er) 0)
                      :fallback (if er (escape-fn-result-fallback er) 0))
                funcs)))
      (list :opt-level (opt-level-number level)
            :bce bce-stats
            :escape esc-stats
            :functions (nreverse funcs)))))

(defun optimize-ir-bce-escape (module &key (level :O1))
  "Run escape promotion (at :O2/:Os) and BCE analysis/rewrite (at :O1/:O2/:Os) on MODULE.
   Guarded by check-ir-module: if a rewrite would fail validation, falls back cleanly.
   At :O0 returns MODULE unchanged with zero counters.
   Returns (values new-module report-plist)."
  (let ((effective (or level :O0)))
    (if (or (null module) (eq effective :O0))
        (values module (opt-empty-report-plist :O0 module))
        (let ((promote-p (and (member effective '(:O2 :Os)) t)))
          (multiple-value-bind (after-esc esc-results esc-stats)
              (escape-rewrite-module module :promote-p promote-p)
            (let ((esc-module (if (and (not (eq after-esc module))
                                       (not (check-ir-module after-esc)))
                                  module
                                  after-esc)))
              (multiple-value-bind (after-bce bce-results bce-stats)
                  (bce-rewrite-module esc-module)
                (let ((final-module (if (and (not (eq after-bce esc-module))
                                             (not (check-ir-module after-bce)))
                                        esc-module
                                        after-bce)))
                  (values final-module
                          (opt-build-report-plist effective module
                                                  bce-results bce-stats
                                                  esc-results esc-stats))))))))))

(defun format-opt-report-json (report)
  "Format REPORT plist as the deterministic JSON object of docs/BCE_ESCAPE.md section 5.3.
   Two-space indentation, fixed key order, single trailing newline, no timestamps/paths."
  (let* ((opt-level (or (getf report :opt-level) 0))
         (bce (getf report :bce))
         (esc (getf report :escape))
         (reasons (getf esc :fallback-reasons))
         (functions (getf report :functions)))
    (with-output-to-string (s)
      (format s "{~%")
      (format s "  \"schema_version\": 1,~%")
      (format s "  \"tool\": \"drogen-opt-report\",~%")
      (format s "  \"opt_level\": ~D,~%" opt-level)
      (format s "  \"bce\": {~%")
      (format s "    \"checks_seen\": ~D,~%" (or (getf bce :checks-seen) 0))
      (format s "    \"elided_constant\": ~D,~%" (or (getf bce :elided-constant) 0))
      (format s "    \"elided_range\": ~D,~%" (or (getf bce :elided-range) 0))
      (format s "    \"kept\": ~D~%" (or (getf bce :kept) 0))
      (format s "  },~%")
      (format s "  \"escape\": {~%")
      (format s "    \"sites\": ~D,~%" (or (getf esc :sites) 0))
      (format s "    \"promoted\": ~D,~%" (or (getf esc :promoted) 0))
      (format s "    \"promoted_bytes\": ~D,~%" (or (getf esc :promoted-bytes) 0))
      (format s "    \"frame_cap_bytes\": ~D,~%"
              (or (getf esc :frame-cap-bytes) *escape-frame-cap-bytes*))
      (format s "    \"fallback\": ~D,~%" (or (getf esc :fallback) 0))
      (format s "    \"sites_no_escape\": ~D~%" (or (getf esc :sites-no-escape) 0))
      (format s "  },~%")
      (when (and reasons (> (or (getf esc :fallback) 0) 0))
        (format s "  \"fallback_reasons\": {~%")
        (loop for (pair . rest) on reasons
              do (format s "    \"~A\": ~D~A~%"
                         (json-escape-string (car pair))
                         (cdr pair)
                         (if rest "," "")))
        (format s "  },~%"))
      (if (null functions)
          (format s "  \"functions\": []~%")
          (progn
            (format s "  \"functions\": [~%")
            (loop for (fn . rest) on functions
                  do (format s "    {~%")
                     (format s "      \"name\": \"~A\",~%"
                             (json-escape-string (or (getf fn :name) "")))
                     (format s "      \"checks_seen\": ~D,~%"
                             (or (getf fn :checks-seen) 0))
                     (format s "      \"elided_constant\": ~D,~%"
                             (or (getf fn :elided-constant) 0))
                     (format s "      \"elided_range\": ~D,~%"
                             (or (getf fn :elided-range) 0))
                     (format s "      \"kept\": ~D,~%"
                             (or (getf fn :kept) 0))
                     (format s "      \"sites\": ~D,~%"
                             (or (getf fn :sites) 0))
                     (format s "      \"promoted\": ~D,~%"
                             (or (getf fn :promoted) 0))
                     (format s "      \"fallback\": ~D~%"
                             (or (getf fn :fallback) 0))
                     (format s "    }~A~%" (if rest "," "")))
            (format s "  ]~%")))
      (format s "}~%"))))
