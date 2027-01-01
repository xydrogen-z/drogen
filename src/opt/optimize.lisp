;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic Core IR optimization passes (issue #72).
;;;
;;; optimize-ir-module is a pure function of its input AST. It never signals, never reads
;;; the host, never reorders an instruction, and every rewrite it performs is strictly
;;; semantics preserving:
;;;
;;;   constant folding    a typed integer or bool operator applied to literals becomes the
;;;                       literal it computes, using wrapping two's complement arithmetic
;;;                       and the WebAssembly shift mask. Float operators, the trapping
;;;                       div/rem operators, the trapping float to integer truncations, and
;;;                       every call, memory, field, array, arena, io, and panic
;;;                       instruction are never folded.
;;;   branch selection    (if #t (then A) (else B)) becomes the instructions of A, and
;;;                       (if #f (then A) (else B)) becomes the instructions of B.
;;;   dead temporary DCE  (let %tN T rhs) is removed when %tN is never referenced anywhere
;;;                       in the body and rhs is strictly pure.
;;;
;;; The level 1 driver iterates those three rewrites to a fixed point, at most
;;; *opt-max-passes* iterations, and stops as soon as an iteration rewrites nothing. The
;;; result therefore depends only on the input AST, and the stats plist
;;; (:folded N :branches N :dce N :passes K) counts each rewrite it performed.

;;; -------------------------------------------------------------------------------------
;;; Tunables and node helpers
;;; -------------------------------------------------------------------------------------

(defparameter *opt-max-passes* 4
  "The iteration cap of the level 1 fixed-point loop.")

(defun opt-make-list-node (kind children span)
  "A list node of kind with children, keeping the span of the node it replaces."
  (make-ast-node kind children span))

(defun opt-node-same-p (left right)
  "Structural equality of two canonical AST nodes."
  (cond
    ((eq left right) t)
    ((or (null left) (null right)) nil)
    ((not (and (ast-node-p left) (ast-node-p right))) nil)
    ((not (eq (ast-node-kind left) (ast-node-kind right))) nil)
    ((or (ir-node-list-p left) (ir-node-list-p right))
     (and (ir-node-list-p left)
          (ir-node-list-p right)
          (= (length (ir-children left)) (length (ir-children right)))
          (every #'opt-node-same-p (ir-children left) (ir-children right))))
    (t (equal (ast-node-value left) (ast-node-value right)))))

(defun opt-rebuild (node children)
  "The list node node with children, or node itself when nothing changed."
  (if (and (= (length children) (length (ir-children node)))
           (every #'opt-node-same-p children (ir-children node)))
      node
      (opt-make-list-node (ast-node-kind node) children (ast-node-span node))))

(defun opt-count (stats key)
  "Increment one counter of the mutable four element stats list."
  (incf (nth (case key
               (:folded 0)
               (:branches 1)
               (:dce 2)
               (t 3))
             stats))
  stats)

(defun opt-any-change-p (stats)
  "True when at least one rewrite was counted in stats."
  (or (> (first stats) 0) (> (second stats) 0) (> (third stats) 0)))

(defun opt-stats-plist (folded branches dce passes)
  (list :folded folded :branches branches :dce dce :passes passes))

;;; -------------------------------------------------------------------------------------
;;; Literal helpers
;;; -------------------------------------------------------------------------------------

(defun opt-int-literal-p (node)
  "True when node is an integer literal of one of the four integer Core IR types."
  (and node
       (ast-node-p node)
       (eq :int (ast-node-kind node))
       (let ((value (ast-node-value node)))
         (and (listp value)
              (integerp (getf value :value))
              (let ((type (getf value :type)))
                (and (stringp type)
                     (member type *ir-integer-prefixes* :test #'string=)))))))

(defun opt-int-type (node)
  "The Core IR type text of an integer literal node."
  (getf (ast-node-value node) :type))

(defun opt-int-value (node)
  "The integer value of an integer literal node."
  (getf (ast-node-value node) :value))

(defun opt-bool-literal-p (node)
  "True when node is a #t or #f literal."
  (and node (ast-node-p node) (eq :bool (ast-node-kind node))))

(defun opt-bool-value (node)
  "The Lisp boolean of a bool literal node."
  (and node (ast-node-value node) t))

(defun opt-make-int-literal (type value span)
  "An integer literal node of Core IR type type holding value."
  (make-ast-node :int (list :type type :value value) span))

(defun opt-make-bool-literal (value span)
  "A bool literal node holding the Lisp boolean value."
  (make-ast-node :bool (if value t nil) span))

;;; -------------------------------------------------------------------------------------
;;; Wrapping two's complement arithmetic
;;; -------------------------------------------------------------------------------------

(defun opt-width (prefix)
  "The bit width of one integer type prefix."
  (if (member prefix '("i32" "u32") :test #'string=) 32 64))

(defun opt-unsigned-prefix-p (prefix)
  "True when prefix names an unsigned integer type."
  (and (member prefix '("u32" "u64") :test #'string=) t))

(defun opt-unsigned-value (value width)
  "The low width bits of value as a non-negative integer."
  (mod value (ash 1 width)))

(defun opt-wrap-value (value width unsigned-p)
  "value wrapped into the range of a width bit integer of the requested signedness."
  (let* ((modulus (ash 1 width))
         (wrapped (mod value modulus)))
    (if unsigned-p
        wrapped
        (if (>= wrapped (ash 1 (1- width))) (- wrapped modulus) wrapped))))

;;; -------------------------------------------------------------------------------------
;;; Constant folding
;;; -------------------------------------------------------------------------------------

(defun opt-comparison-unsigned-p (prefix op)
  "True when the comparison opcode op on prefix compares its operands unsigned.
   An explicit -u suffix or -s suffix decides; a bare comparison of an unsigned prefix is
   unsigned, everything else is signed."
  (cond
    ((member op '("lt-u" "le-u" "gt-u" "ge-u") :test #'string=) t)
    ((member op '("lt-s" "le-s" "gt-s" "ge-s") :test #'string=) nil)
    (t (opt-unsigned-prefix-p prefix))))

(defun opt-base-comparison (op)
  "The operation name of a comparison opcode with any -s or -u suffix removed."
  (cond
    ((member op '("lt" "lt-s" "lt-u") :test #'string=) "lt")
    ((member op '("le" "le-s" "le-u") :test #'string=) "le")
    ((member op '("gt" "gt-s" "gt-u") :test #'string=) "gt")
    ((member op '("ge" "ge-s" "ge-u") :test #'string=) "ge")
    (t op)))

(defparameter *opt-foldable-comparisons*
  '("eq" "ne" "lt" "le" "gt" "ge"
    "lt-s" "le-s" "gt-s" "ge-s"
    "lt-u" "le-u" "gt-u" "ge-u")
  "The integer comparisons that fold when both operands are literals.")

(defparameter *opt-foldable-binary-ops*
  '("add" "sub" "mul" "and" "or" "xor" "shl")
  "The non trapping integer binary operators that fold when both operands are literals.")

(defun opt-fold-comparison-result (prefix op left right width)
  "The Lisp boolean of one folded integer comparison of left and right."
  (let* ((unsigned-p (opt-comparison-unsigned-p prefix op))
         (a (if unsigned-p (opt-unsigned-value left width)
                (opt-wrap-value left width nil)))
         (b (if unsigned-p (opt-unsigned-value right width)
                (opt-wrap-value right width nil)))
         (base (opt-base-comparison op)))
    (cond
      ((string= base "eq") (= a b))
      ((string= base "ne") (/= a b))
      ((string= base "lt") (< a b))
      ((string= base "le") (<= a b))
      ((string= base "gt") (> a b))
      (t (>= a b)))))

(defun opt-fold-integer-binary-node (prefix op a-node b-node span)
  "The literal node that (prefix.op a-node b-node) evaluates to, or nil."
  (when (and (opt-int-literal-p a-node)
             (opt-int-literal-p b-node)
             (string= prefix (opt-int-type a-node))
             (string= prefix (opt-int-type b-node)))
    (let* ((width (opt-width prefix))
           (unsigned-p (opt-unsigned-prefix-p prefix))
           (a (opt-int-value a-node))
           (b (opt-int-value b-node))
           (ua (opt-unsigned-value a width))
           (ub (opt-unsigned-value b width)))
      (cond
        ((member op *opt-foldable-comparisons* :test #'string=)
         (opt-make-bool-literal (opt-fold-comparison-result prefix op a b width) span))
        ((string= op "add")
         (opt-make-int-literal prefix (opt-wrap-value (+ ua ub) width unsigned-p) span))
        ((string= op "sub")
         (opt-make-int-literal prefix (opt-wrap-value (- ua ub) width unsigned-p) span))
        ((string= op "mul")
         (opt-make-int-literal prefix (opt-wrap-value (* ua ub) width unsigned-p) span))
        ((string= op "and")
         (opt-make-int-literal prefix (opt-wrap-value (logand ua ub) width unsigned-p) span))
        ((string= op "or")
         (opt-make-int-literal prefix (opt-wrap-value (logior ua ub) width unsigned-p) span))
        ((string= op "xor")
         (opt-make-int-literal prefix (opt-wrap-value (logxor ua ub) width unsigned-p) span))
        ((string= op "shl")
         ;; WebAssembly masks the shift count with width - 1, so the fold does too.
         (let ((shift (logand ub (1- width))))
           (opt-make-int-literal prefix (opt-wrap-value (ash ua shift) width unsigned-p) span)))
        (t nil)))))

(defun opt-fold-integer-unary-node (prefix op a-node span)
  "The literal node that (prefix.op a-node) evaluates to, or nil."
  (when (and (string= op "eqz")
             (opt-int-literal-p a-node)
             (string= prefix (opt-int-type a-node)))
    (opt-make-bool-literal
     (zerop (opt-unsigned-value (opt-int-value a-node) (opt-width prefix)))
     span)))

(defun opt-fold-bool-binary-node (op a-node b-node span)
  "The bool literal node that (bool.op a-node b-node) evaluates to, or nil."
  (when (and (opt-bool-literal-p a-node) (opt-bool-literal-p b-node))
    (let ((a (opt-bool-value a-node))
          (b (opt-bool-value b-node)))
      (cond
        ((string= op "and") (opt-make-bool-literal (and a b) span))
        ((string= op "or") (opt-make-bool-literal (or a b) span))
        (t nil)))))

(defun opt-fold-bool-unary-node (op a-node span)
  "The bool literal node that (bool.op a-node) evaluates to, or nil."
  (when (and (string= op "not") (opt-bool-literal-p a-node))
    (opt-make-bool-literal (not (opt-bool-value a-node)) span)))

(defun opt-fold-opcode-node (opcode args span)
  "The literal node that the typed opcode applied to args evaluates to, or nil.
   Only the typeless integer and bool operators fold. Float operators, div and rem, the
   trapping truncations, and every conversion fall through to nil."
  (when (stringp opcode)
    (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
      (when (and prefix op)
        (cond
          ((= (length args) 1)
           (cond
             ((string= prefix "bool") (opt-fold-bool-unary-node op (first args) span))
             ((member prefix *ir-integer-prefixes* :test #'string=)
              (opt-fold-integer-unary-node prefix op (first args) span))
             (t nil)))
          ((= (length args) 2)
           (cond
             ((string= prefix "bool")
              (opt-fold-bool-binary-node op (first args) (second args) span))
             ((member prefix *ir-integer-prefixes* :test #'string=)
              (opt-fold-integer-binary-node prefix op (first args) (second args) span))
             (t nil)))
          (t nil))))))

;;; -------------------------------------------------------------------------------------
;;; Purity of a right hand side
;;; -------------------------------------------------------------------------------------

(defun opt-pure-opcode-p (opcode args)
  "True when opcode applied to args is strictly pure: a non trapping integer operator or
   a bool operator over strictly pure operands."
  (when (and (stringp opcode) args)
    (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
      (cond
        ((or (null prefix) (null op)) nil)
        ((string= prefix "bool")
         (and (member op '("and" "or" "xor" "eq" "ne" "not") :test #'string=)
              (every #'opt-pure-rhs-p args)))
        ((member prefix *ir-integer-prefixes* :test #'string=)
         (and (not (ir-trapping-op-p op))
              (or (member op *ir-integer-binary-ops* :test #'string=)
                  (member op *ir-integer-unary-ops* :test #'string=))
              (every #'opt-pure-rhs-p args)))
        (t nil)))))

(defun opt-pure-rhs-p (node)
  "True when node is strictly pure: a literal, a symbol, or a pure integer or bool
   operator over strictly pure operands.
   Calls, memory, field, array, arena and io instructions, the trapping operators, the
   trapping truncations, and every float operator are not strictly pure here."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((eq :symbol (ast-node-kind node)) t)
    ((member (ast-node-kind node) '(:int :float :bool :unit) :test #'eq) t)
    ((ir-node-list-p node)
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((null head) nil)
         ((member head '("binop" "unop") :test #'string=)
          (opt-pure-opcode-p (ir-symbol-name (second kids)) (cddr kids)))
         ((find #\. head) (opt-pure-opcode-p head (rest kids)))
         (t nil))))
    (t nil)))

;;; -------------------------------------------------------------------------------------
;;; Folding and branch selection
;;; -------------------------------------------------------------------------------------

(defun opt-arm-wrapper-p (node)
  "True when node is a (then ...) or (else ...) arm wrapper."
  (let ((head (and (ast-node-p node) (ir-head node))))
    (and (stringp head)
         (or (string= head "then") (string= head "else")))))

(defun opt-arm-nodes (arm)
  "The instruction nodes of one then or else arm, wrapped or bare."
  (cond
    ((null arm) '())
    ((opt-arm-wrapper-p arm) (rest (ir-children arm)))
    ((ir-node-list-p arm) (list arm))
    (t (list arm))))

(defun opt-simplify-value-if (node stats)
  "For a value producing if whose condition is a bool literal, the value node of the
   taken arm, or nil when the if cannot be simplified in value position."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (when (and (opt-bool-literal-p cond-node) then-node else-node)
      (let ((values (opt-arm-nodes (if (opt-bool-value cond-node) then-node else-node))))
        (when (= (length values) 1)
          (opt-count stats :branches)
          (opt-optimize-expression (first values) stats))))))

(defun opt-optimize-expression (node stats)
  "Rewrite one atom or value producing expression node."
  (cond
    ((null node) node)
    ((not (ir-node-list-p node)) node)
    (t
     (let ((head (ir-head node)))
       (cond
         ((null head) node)
         ((string= head "if")
          (or (opt-simplify-value-if node stats) node))
         ((member head '("binop" "unop") :test #'string=)
          (let ((kids (ir-children node)))
            (let ((folded (opt-fold-opcode-node (ir-symbol-name (second kids))
                                                (cddr kids) (ir-span node))))
              (if folded
                  (progn (opt-count stats :folded) folded)
                  (opt-rebuild node (mapcar (lambda (child)
                                              (opt-optimize-expression child stats))
                                            kids))))))
         ((find #\. head)
          (let ((folded (opt-fold-opcode-node head (rest (ir-children node)) (ir-span node))))
            (if folded
                (progn (opt-count stats :folded) folded)
                (opt-rebuild node (mapcar (lambda (child)
                                            (opt-optimize-expression child stats))
                                          (ir-children node))))))
         (t
          (opt-rebuild node (mapcar (lambda (child)
                                      (opt-optimize-expression child stats))
                                    (ir-children node)))))))))

(defun opt-optimize-binding-entry (entry stats)
  "Rewrite one (name type expr) or (name expr) binding entry of a binding list."
  (let ((kids (and (ir-node-list-p entry) (ir-children entry))))
    (cond
      ((null kids) entry)
      ((= (length kids) 3)
       (opt-rebuild entry (list (first kids) (second kids)
                                (opt-optimize-expression (third kids) stats))))
      ((= (length kids) 2)
       (opt-rebuild entry (list (first kids)
                                (opt-optimize-expression (second kids) stats))))
      (t entry))))

(defun opt-optimize-let (node stats)
  "Rewrite one let form: fold the value of a simple binding, or rewrite the bindings and
   the body of a binding list form."
  (let* ((kids (ir-children node))
         (rest (rest kids)))
    (cond
      ((null rest) node)
      ((ir-node-list-p (first rest))
       (let ((bindings (first rest))
             (body (rest rest)))
         (opt-rebuild node
                      (list* (first kids)
                             (opt-rebuild bindings
                                          (mapcar (lambda (entry)
                                                    (opt-optimize-binding-entry entry stats))
                                                  (ir-children bindings)))
                             (opt-optimize-sequence body stats)))))
      ((= (length rest) 3)
       (opt-rebuild node (list (first kids) (second kids) (third kids)
                               (opt-optimize-expression (fourth kids) stats))))
      ((= (length rest) 2)
       (opt-rebuild node (list (first kids) (second kids)
                               (opt-optimize-expression (third kids) stats))))
      (t node))))

(defun opt-optimize-arm (arm stats)
  "Rewrite one then or else arm of a statement if form."
  (cond
    ((null arm) arm)
    ((opt-arm-wrapper-p arm)
     (opt-rebuild arm (list* (first (ir-children arm))
                             (opt-optimize-sequence (rest (ir-children arm)) stats))))
    ((ir-node-list-p arm) (opt-optimize-expression arm stats))
    (t arm)))

(defun opt-optimize-statement-if (node stats)
  "Rewrite one statement if form into a list of replacement instructions."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (cond
      ((and (opt-bool-literal-p cond-node) then-node else-node)
       (let ((arm (if (opt-bool-value cond-node) then-node else-node)))
         (opt-count stats :branches)
         (opt-optimize-sequence (opt-arm-nodes arm) stats)))
      ((null cond-node) (list node))
      ((null else-node) (list node))
      ((> (length kids) 4) (list node))
      (t
       (list (opt-rebuild node
                          (list (first kids) cond-node
                                (opt-optimize-arm then-node stats)
                                (opt-optimize-arm else-node stats))))))))

(defun opt-optimize-labelled (node stats)
  "Rewrite the body of one (block $label instr ...) or (loop $label instr ...) form."
  (let ((kids (ir-children node)))
    (if (< (length kids) 3)
        node
        (opt-rebuild node (list* (first kids) (second kids)
                                 (opt-optimize-sequence (cddr kids) stats))))))

(defun opt-optimize-loop (node stats)
  "Rewrite the header expressions and the body of one loop form."
  (let ((kids (ir-children node)))
    (cond
      ((< (length kids) 2) node)
      ((ir-node-list-p (second kids))
       (let ((header (second kids)))
         (opt-rebuild node
                      (list* (first kids)
                             (opt-rebuild header
                                          (mapcar (lambda (entry)
                                                    (opt-optimize-binding-entry entry stats))
                                                  (ir-children header)))
                             (opt-optimize-sequence (cddr kids) stats)))))
      (t (opt-optimize-labelled node stats)))))

(defun opt-optimize-instruction (node stats)
  "Rewrite one instruction in sequence position. Returns a list of replacement nodes,
   which is empty when the instruction was statically discarded."
  (cond
    ((null node) nil)
    ((not (ir-node-list-p node)) (list node))
    (t
     (let ((head (ir-head node)))
       (cond
         ((null head) (list node))
         ((string= head "let") (list (opt-optimize-let node stats)))
         ((string= head "if") (opt-optimize-statement-if node stats))
         ((string= head "block") (list (opt-optimize-labelled node stats)))
         ((string= head "loop") (list (opt-optimize-loop node stats)))
         ;; Every other instruction (return, br, br-if, call, print-i32, mem-*, field-*,
         ;; alloc, arena-*, recur, div, rem, trap, unreachable) has atoms as operands and
         ;; no nested sequence, so it is kept exactly as it is.
         (t (list node)))))))

(defun opt-optimize-sequence (nodes stats)
  "Rewrite one instruction sequence."
  (let ((result '()))
    (dolist (node nodes)
      (dolist (item (opt-optimize-instruction node stats))
        (push item result)))
    (nreverse result)))

;;; -------------------------------------------------------------------------------------
;;; Dead pure temporary elimination
;;; -------------------------------------------------------------------------------------

(defun opt-collect-names (node acc)
  "The list of symbol names node mentions, skipping the binding name slots of let and
   const so a binding never counts as a use of its own temporary."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((eq :symbol (ast-node-kind node))
     (let ((name (ast-node-value node)))
       (if (member name acc :test #'string=) acc (cons name acc))))
    ((ir-node-list-p node)
     (let ((head (ir-head node)))
       (cond
         ((and head (or (string= head "let") (string= head "const")))
          (opt-collect-binding-refs node acc))
         (t
          (let ((inner acc))
            (dolist (child (ir-children node) inner)
              (setf inner (opt-collect-names child inner))))))))
    (t acc)))

(defun opt-collect-binding-refs (node acc)
  "The names referenced by the value and body positions of one let or const form."
  (let ((rest (rest (ir-children node))))
    (cond
      ((null rest) acc)
      ((ir-node-list-p (first rest))
       (let ((inner acc))
         (dolist (binding (ir-children (first rest)))
           (when (ir-node-list-p binding)
             (dolist (part (rest (ir-children binding)))
               (setf inner (opt-collect-names part inner)))))
         (dolist (form (rest rest) inner)
           (setf inner (opt-collect-names form inner)))))
      ((= (length rest) 3) (opt-collect-names (third rest) acc))
      ((= (length rest) 2) (opt-collect-names (second rest) acc))
      (t
       (let ((inner acc))
         (dolist (part (rest rest) inner)
           (setf inner (opt-collect-names part inner))))))))

(defun opt-referenced-names (nodes)
  "The list of symbol names referenced anywhere in the instruction sequence nodes."
  (let ((acc '()))
    (dolist (node nodes acc)
      (setf acc (opt-collect-names node acc)))))

(defun opt-dead-pure-let-p (node used)
  "True when node is a simple (let %tN T rhs) whose temporary %tN is never referenced in
   used and whose right hand side is strictly pure."
  (let ((kids (ir-children node)))
    (when (and (= (length kids) 4) (not (ir-node-list-p (second kids))))
      (let ((name (ir-symbol-name (second kids)))
            (rhs (fourth kids)))
        (and name
             (>= (length name) 2)
             (string= "%t" name :end1 2 :end2 2)
             (not (member name used :test #'string=))
             (opt-pure-rhs-p rhs))))))

(defun opt-dce-arm (arm used stats)
  "Remove dead pure temporary bindings inside one then or else arm."
  (cond
    ((null arm) arm)
    ((opt-arm-wrapper-p arm)
     (opt-rebuild arm (list* (first (ir-children arm))
                             (opt-dce-body (rest (ir-children arm)) used stats))))
    (t arm)))

(defun opt-dce-labelled (node used stats)
  "Remove dead pure temporary bindings inside the body of a block or labelled loop."
  (let ((kids (ir-children node)))
    (if (< (length kids) 3)
        node
        (opt-rebuild node (list* (first kids) (second kids)
                                 (opt-dce-body (cddr kids) used stats))))))

(defun opt-dce-loop (node used stats)
  "Remove dead pure temporary bindings inside the body of one loop form."
  (let ((kids (ir-children node)))
    (cond
      ((< (length kids) 2) node)
      ((ir-node-list-p (second kids))
       (opt-rebuild node (list* (first kids) (second kids)
                                (opt-dce-body (cddr kids) used stats))))
      (t (opt-dce-labelled node used stats)))))

(defun opt-dce-instruction (node used stats)
  "Remove dead pure temporary bindings in one instruction. Returns a list of nodes."
  (cond
    ((null node) nil)
    ((not (ir-node-list-p node)) (list node))
    (t
     (let ((head (ir-head node)))
       (cond
         ((null head) (list node))
         ((string= head "let")
          (if (opt-dead-pure-let-p node used)
              (progn (opt-count stats :dce) '())
              (list node)))
         ((string= head "if")
          (let ((kids (ir-children node)))
            (if (/= (length kids) 4)
                (list node)
                (list (opt-rebuild node
                                   (list (first kids) (second kids)
                                         (opt-dce-arm (third kids) used stats)
                                         (opt-dce-arm (fourth kids) used stats)))))))
         ((string= head "block") (list (opt-dce-labelled node used stats)))
         ((string= head "loop") (list (opt-dce-loop node used stats)))
         (t (list node)))))))

(defun opt-dce-body (nodes used stats)
  "Remove dead pure temporary bindings from one instruction sequence."
  (let ((result '()))
    (dolist (node nodes)
      (dolist (item (opt-dce-instruction node used stats))
        (push item result)))
    (nreverse result)))

(defun opt-rewrite-body (nodes stats)
  "Fold and select branches, then drop the dead pure temporaries the rewrite left."
  (let* ((rewritten (opt-optimize-sequence nodes stats))
         (used (opt-referenced-names rewritten)))
    (opt-dce-body rewritten used stats)))

;;; -------------------------------------------------------------------------------------
;;; Module walk
;;; -------------------------------------------------------------------------------------

(defun opt-body-member-p (node)
  (and (ir-node-list-p node) (equal "body" (ir-head node))))

(defun opt-rewrite-fn (fn stats)
  "Rewrite the body of one (ir-fn ...) node, keeping every other member as it is."
  (if (and (ir-node-list-p fn) (equal "ir-fn" (ir-head fn)))
      (let* ((kids (ir-children fn))
             (body-member (find-if #'opt-body-member-p kids)))
        (if (null body-member)
            fn
            (let* ((body-kids (ir-children body-member))
                   (new-body (opt-rebuild body-member
                                          (cons (first body-kids)
                                                (opt-rewrite-body (rest body-kids) stats)))))
              (opt-rebuild fn (mapcar (lambda (kid)
                                        (if (eq kid body-member) new-body kid))
                                      kids)))))
      fn))

(defun opt-rewrite-fns-member (member stats)
  "Rewrite every ir-fn declaration of one (fns ...) member."
  (let ((kids (ir-children member)))
    (if (null kids)
        member
        (opt-rebuild member (cons (first kids)
                                  (mapcar (lambda (entry) (opt-rewrite-fn entry stats))
                                          (rest kids)))))))

(defun opt-rewrite-member (member stats)
  "Rewrite one ir-module member."
  (let ((head (and (ir-node-list-p member) (ir-head member))))
    (cond
      ((null head) member)
      ((string= head "fns") (opt-rewrite-fns-member member stats))
      (t member))))

(defun opt-rewrite-module (node stats)
  "Rewrite every function body of one ir-module node."
  (if (and (ir-node-list-p node) (equal "ir-module" (ir-head node)))
      (opt-rebuild node (mapcar (lambda (member) (opt-rewrite-member member stats))
                                (ir-children node)))
      node))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun optimize-ir-module (node &key (level 1))
  "Optimize one Core IR module node.

   Returns (values optimized-node stats-plist), where stats-plist is
   (:folded N :branches N :dce N :passes K).

   level 0 returns node unchanged and reports every counter as zero.
   level 1 runs the deterministic fixed point of constant folding, trivial branch
   selection, and dead pure temporary elimination inside each (ir-fn ...) body, at most
   *opt-max-passes* iterations, stopping as soon as an iteration rewrites nothing."
  (let ((effective (or level 0)))
    (cond
      ((null node) (values node (opt-stats-plist 0 0 0 0)))
      ((<= effective 0) (values node (opt-stats-plist 0 0 0 0)))
      (t
       (let ((current node)
             (folded 0)
             (branches 0)
             (dce 0)
             (passes 0)
             (done nil))
         (loop while (and (not done) (< passes *opt-max-passes*))
               do (let ((stats (list 0 0 0 0)))
                    (let ((next (opt-rewrite-module current stats)))
                      (incf passes)
                      (if (not (opt-any-change-p stats))
                          (setf done t)
                          (progn
                            (incf folded (first stats))
                            (incf branches (second stats))
                            (incf dce (third stats))
                            (setf current next))))))
         (values current (opt-stats-plist folded branches dce passes)))))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic SSA scaffolding (issue #189, phase M2)
;;; -------------------------------------------------------------------------------------
;;;
;;; The records, the control flow graph builder, and the dominance analysis of
;;; docs/SSA_OPTIMIZER.md sections 3.2 to 3.6. Nothing in this section runs during
;;; optimize-ir-module: it changes neither the module that function returns nor its
;;; statistics plist, and no compiler stage calls it yet. Every name is prefixed ssa- and
;;; stays internal to the drogen package, so no export is added.
;;;
;;; The block numbering is total and independent of every hash table. The entry block is
;;; 0, and the block a form branches into (an if arm, the fall-through of a br-if, the exit
;;; of a block region, the header of a loop) is created when that form is entered, so its
;;; index precedes the indices of the blocks inside the form. Blocks are created by a
;;; pre-order walk that visits a then arm before its else arm and a loop body before its
;;; back edge, and a block that nothing branches to stays in the graph with no
;;; predecessor.
;;;
;;; A function body that falls off its end has no terminator in the Core IR, so the tail
;;; block is closed with an :unreachable terminator: every block then ends with exactly
;;; one ssa-term, and check-ir-module rejects such a body anyway.
;;;
;;; The structured dispatch forms match and try are recorded as linear instructions whose
;;; nested bodies keep their own shape; elaborating them into the graph belongs to a later
;;; phase. Every other structured form (if, block, loop, br, br-if, recur, return,
;;; unreachable, trap) is lowered into blocks and edges.

;;; -------------------------------------------------------------------------------------
;;; Records of section 3.2
;;; -------------------------------------------------------------------------------------

(defstruct ssa-value
  "One value of the SSA form: a dense index, its type, its definition, and its uses."
  (index 0)
  (type nil)
  (def-kind :literal)
  (def nil)
  (uses '()))

(defstruct ssa-instr
  "One Core IR instruction: its node, its operands, its result, its effect metadata of
   section 3.5, and its source span of section 3.6. operand-refs is the value graph of
   section 6.1: one (symbol-node . ssa-value) pair per operand symbol occurrence, in
   source order."
  (node nil)
  (op nil)
  (operands '())
  (operand-refs '())
  (result nil)
  (pure-p nil)
  (trapping-p nil)
  (reads-memory-p nil)
  (writes-memory-p nil)
  (barrier-p nil)
  (span nil))

(defstruct ssa-term
  "One block terminator. kind is one of :jump, :branch, :return, :unreachable, or :trap.
   targets is an ordered list of (block-index arg-list) entries, one per successor, and
   arg-list supplies one value per parameter of the target block."
  (kind :unreachable)
  (cond nil)
  (targets '())
  (value nil)
  (span nil))

(defstruct ssa-block
  "One block of the control flow graph: a dense index, its optional region tag, its
   ordered parameter list, its instructions, its terminator, and its sorted predecessor
   and successor block index lists."
  (index 0)
  (region-tag nil)
  (params '())
  (instrs '())
  (term nil)
  (preds '())
  (succs '()))

(defstruct ssa-fn
  "One function in SSA form with the cached analyses of section 3.3."
  (fn-node nil)
  (blocks #())
  (entry 0)
  (region-tree '())
  (reachable #())
  (rpo '())
  (idom #())
  (dom-tin #())
  (dom-tout #())
  (dom-frontiers #())
  (idom-iters 0)
  (values #()))

(defun ssa-sorted-unique (items)
  "The ascending list of the distinct block indices of items."
  (sort (remove-duplicates (copy-list items)) #'<))

;;; -------------------------------------------------------------------------------------
;;; Effect metadata of section 3.5
;;; -------------------------------------------------------------------------------------

(defparameter *ssa-typed-prefixes*
  '("i32" "i64" "u32" "u64" "f32" "f64" "bool")
  "The type prefixes of the typed opcode forms such as i32.add or f64.to-i32-trunc-s.")

(defparameter *ssa-trapping-heads* '("unreachable" "trap" "fuel-tick")
  "The untyped Core IR instructions that abort through a checked failure.")

(defparameter *ssa-read-heads*
  '("load" "field-get" "array-get" "tag-get" "global-get"
    "ptr-read" "bytes-get" "slice-get" "enum-tag" "enum-payload")
  "The Core IR instructions that read memory, per docs/SSA_OPTIMIZER.md section 3.5.")

(defparameter *ssa-write-heads*
  '("store" "field-set" "array-set" "global-set" "ptr-write" "enum-set")
  "The Core IR instructions that write memory, per docs/SSA_OPTIMIZER.md section 3.5.")

(defparameter *ssa-alloc-heads* '("alloc" "region-push" "region-pop" "closure-make")
  "The Core IR instructions that allocate.")

(defparameter *ssa-barrier-heads*
  '("call" "call-indirect" "io" "fs" "env" "ffi" "unsafe"
    "fuel-tick" "atomic-load" "atomic-store" "atomic-rmw" "atomic-fence" "cmpxchg"
    "proc-exit")
  "The instruction heads that no rewrite may cross, per sections 3.5, 5 and 6.4.")

(defparameter *ssa-callee-first-heads*
  '("call" "call-indirect" "binop" "unop" "global-get" "global-set"
    "struct-size" "array-size" "array-len" "enum-size" "alloc" "fn-ref"
    "addr-of")
  "The instruction heads whose first operand slot names a callee or a type instead of a
   value, so that the operator and element extraction skips it.")

(defparameter *ssa-pure-heads*
  '("fn-ref" "struct-size" "array-size" "array-len" "enum-size" "str-len" "bytes-len"
    "slice-len" "addr-of" "enum-is" "opt/none" "opt/some" "res/ok" "res/err")
  "The untyped Core IR instructions that neither trap nor touch memory nor call anything.")

(defun ssa-instruction-head (node)
  "The instruction head name of one Core IR instruction node, or of a bare head string."
  (cond
    ((stringp node) node)
    ((and node (ast-node-p node) (ir-node-list-p node)) (ir-head node))
    (t nil)))

(defun ssa-instruction-opcode (node)
  "The typed opcode a Core IR instruction applies, or nil when it applies none.
   A head such as i32.add is its own opcode, and binop or unop carries its opcode in the
   first operand slot."
  (cond
    ((stringp node) (if (find #\. node) node nil))
    ((and node (ast-node-p node) (ir-node-list-p node))
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((null head) nil)
         ((find #\. head) head)
         ((member head '("binop" "unop") :test #'string=)
          (ir-symbol-name (second kids)))
         (t nil))))
    (t nil)))

(defun ssa-conversion-op-p (op)
  "True when op names a conversion, spelled to-TARGET-mode."
  (and (stringp op) (>= (length op) 3) (string= "to-" (subseq op 0 3))))

(defun ssa-truncating-conversion-op-p (op)
  "True when op names a trapping float to integer truncation."
  (and (stringp op)
       (>= (length op) 3)
       (string= "to-" (subseq op 0 3))
       (not (null (search "trunc" op)))))

(defun ssa-opcode-trapping-p (opcode)
  "True when the typed opcode opcode may abort through a checked failure."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (and prefix
         op
         (member prefix *ssa-typed-prefixes* :test #'string=)
         (or (ir-trapping-op-p op)
             (ssa-truncating-conversion-op-p op)))))

(defun ssa-opcode-pure-p (opcode)
  "True when the typed opcode opcode neither traps nor touches memory nor calls anything."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (and prefix
         op
         (member prefix *ssa-typed-prefixes* :test #'string=)
         (not (ssa-opcode-trapping-p opcode))
         (or (member op *ir-integer-binary-ops* :test #'string=)
             (member op *ir-integer-unary-ops* :test #'string=)
             (member op *ir-float-binary-ops* :test #'string=)
             (member op *ir-float-unary-ops* :test #'string=)
             (member op *ir-bool-binary-ops* :test #'string=)
             (member op *ir-bool-unary-ops* :test #'string=)
             (ssa-conversion-op-p op)))))

(defun ssa-classify-instr (node)
  "The effect metadata plist of one Core IR instruction node, or of a bare instruction
   head string: (:pure-p B :trapping-p B :reads-memory-p B :writes-memory-p B
   :barrier-p B :allocating-p B), per docs/SSA_OPTIMIZER.md section 3.5.

   The metadata is a function of the instruction head and the shared Core IR tables only,
   and therefore never depends on the level, on a pass, or on the statistics. An
   instruction whose head is not recognized is treated as a barrier, a write, and a trap
   at once, which is the unknown-effect rule of section 3.5."
  (let* ((head (ssa-instruction-head node))
         (opcode (ssa-instruction-opcode node))
         (memory (and head (ir-memory-op-spec head)))
         (memory-store (and memory (ir-memory-op-store-p memory) t))
         (reads (and head
                     (or (not (null (member head *ssa-read-heads* :test #'string=)))
                         (and memory (not memory-store)))))
         (writes (and head
                      (or (not (null (member head *ssa-write-heads* :test #'string=)))
                          memory-store)))
         (allocating (and head
                          (or (not (null (member head *ssa-alloc-heads* :test #'string=)))
                              (ir-arena-builtin-p head))))
         (trapping (and head
                        (or (not (null (member head *ssa-trapping-heads* :test #'string=)))
                            (and opcode (ssa-opcode-trapping-p opcode)))))
         (barrier (and head
                       (or (not (null (member head *ssa-barrier-heads* :test #'string=)))
                           (ir-io-builtin-p head)
                           (ir-host-builtin-p head))))
         (known (and head
                     (or reads writes allocating barrier trapping memory
                         (not (null (member head *ssa-pure-heads* :test #'string=)))
                         (and opcode (ssa-opcode-pure-p opcode)))))
         (pure (and known (not trapping) (not reads) (not writes)
                    (not allocating) (not barrier))))
    (unless known
      (setf barrier t
            writes t
            trapping t))
    (list :pure-p (and pure t)
          :trapping-p (and trapping t)
          :reads-memory-p (and reads t)
          :writes-memory-p (and writes t)
          :barrier-p (and barrier t)
          :allocating-p (and allocating t))))

;;; -------------------------------------------------------------------------------------
;;; Control flow graph builder of section 3.2
;;; -------------------------------------------------------------------------------------

(defstruct ssa-builder
  "The mutable state of one control flow graph construction. blocks is a vector with a
   fill pointer, values holds the ssa-values in reverse dense index order, locals maps a
   source name to the ssa-value it currently holds, labels maps an enclosing region label
   to its block, recur-loops is the stack of enclosing (header params) recur loops, and
   the region stack and tree record the nesting of the source body."
  (blocks nil)
  (current 0)
  (values '())
  (value-count 0)
  (locals '())
  (labels '())
  (recur-loops '())
  (region-stack '())
  (region-tree '()))

(defun ssa-new-builder ()
  "A fresh builder holding the single entry block at index 0."
  (let ((b (make-ssa-builder)))
    (setf (ssa-builder-blocks b) (make-array 8 :adjustable t :fill-pointer 0))
    (ssa-builder-new-block b)
    (setf (ssa-builder-current b) 0)
    b))

(defun ssa-builder-block (b index)
  "The block of the builder b at the dense index index."
  (aref (ssa-builder-blocks b) index))

(defun ssa-builder-current-block (b)
  "The block the builder b currently writes into."
  (ssa-builder-block b (ssa-builder-current b)))

(defun ssa-builder-current-region (b)
  "The region tag of the innermost open region of the builder b, or nil at top level."
  (first (ssa-builder-region-stack b)))

(defun ssa-builder-new-block (b)
  "Append one empty block to the graph of b and return its dense index."
  (let ((index (length (ssa-builder-blocks b))))
    (vector-push-extend (make-ssa-block :index index
                                        :region-tag (ssa-builder-current-region b))
                        (ssa-builder-blocks b))
    index))

(defun ssa-builder-enter-region (b kind label)
  "Record one region of kind and label in pre-order and open it."
  (let ((depth (length (ssa-builder-region-stack b))))
    (setf (ssa-builder-region-tree b)
          (append (ssa-builder-region-tree b) (list (list kind label depth))))
    (push label (ssa-builder-region-stack b))))

(defun ssa-builder-exit-region (b)
  "Close the innermost open region of b."
  (pop (ssa-builder-region-stack b)))

(defun ssa-builder-lookup-label (b label)
  "The block index the enclosing region labelled label names, or nil."
  (let ((entry (and (stringp label)
                    (assoc label (ssa-builder-labels b) :test #'string=))))
    (cdr entry)))

(defun ssa-new-value (b type def-kind def)
  "One fresh ssa-value of the builder b, numbered in creation order."
  (let ((value (make-ssa-value :index (ssa-builder-value-count b)
                               :type type
                               :def-kind def-kind
                               :def def)))
    (incf (ssa-builder-value-count b))
    (push value (ssa-builder-values b))
    value))

(defun ssa-bind-local (b name value)
  "Let the source local name hold the ssa-value value in the builder b."
  (when (stringp name)
    (push (cons name value) (ssa-builder-locals b)))
  value)

(defun ssa-local-value (b name)
  "The ssa-value the source local name currently holds, or nil."
  (let ((entry (and (stringp name)
                    (assoc name (ssa-builder-locals b) :test #'string=))))
    (cdr entry)))

(defun ssa-type-text (node)
  "The Core IR type text one type node names, or nil."
  (cond
    ((null node) nil)
    ((ir-symbol-name node) (ir-symbol-name node))
    ((ir-node-list-p node) (ir-head node))
    (t nil)))

(defun ssa-literal-type (node)
  "The Core IR type text of one literal node, or nil."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((member (ast-node-kind node) '(:int :float) :test #'eq)
     (getf (ast-node-value node) :type))
    ((eq :bool (ast-node-kind node)) "bool")
    ((eq :unit (ast-node-kind node)) "unit")
    ((eq :string (ast-node-kind node)) "str")
    ((eq :bytes (ast-node-kind node)) "bytes")
    (t nil)))

(defun ssa-resolve-operand (b node)
  "The ssa-value one operand node denotes, or nil when it denotes none. A symbol resolves
   to the value its source local holds, and a literal becomes one literal value; anything
   else is unknown to the graph."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((ir-node-list-p node) nil)
    ((eq :symbol (ast-node-kind node))
     (ssa-local-value b (ast-node-value node)))
    (t (ssa-new-value b (ssa-literal-type node) :literal node))))

(defun ssa-block-append-instr (block instr)
  "Append instr to the instruction list of block, keeping the source order."
  (setf (ssa-block-instrs block) (append (ssa-block-instrs block) (list instr)))
  instr)

(defun ssa-block-open-p (block)
  "True when block has no terminator yet."
  (null (ssa-block-term block)))

(defun ssa-set-term (block term)
  "Give block the terminator term when it has none yet and return its terminator."
  (when (null (ssa-block-term block))
    (setf (ssa-block-term block) term))
  (ssa-block-term block))

(defun ssa-target (index args)
  "One terminator target entry: the block index and the values the edge supplies."
  (list index args))

(defun ssa-connect-jump (from to args span)
  "Terminate the block from with a jump to the block to when from is still open."
  (when (ssa-block-open-p from)
    (ssa-set-term from (make-ssa-term :kind :jump
                                      :targets (list (ssa-target to args))
                                      :span span)))
  from)

(defun ssa-connect-fallthrough (from to span)
  "Terminate the block from with a jump to the block to when from is still open. Fall
   through carries no value, so it targets only a block with no parameter."
  (ssa-connect-jump from to '() span))

(defun ssa-extract-instr-operands (head node)
  "The operand nodes of one linear instruction, in source order."
  (let* ((kids (ir-children node))
         (rest-kids (rest kids)))
    (cond
      ((null head) rest-kids)
      ((member head '("let" "const") :test #'string=)
       (let ((value-node (car (last rest-kids))))
         (if value-node (list value-node) '())))
      ((member head '("binop" "unop") :test #'string=) (cddr kids))
      ((find #\. head) rest-kids)
      ((and (member head *ssa-callee-first-heads* :test #'string=)
            (ir-symbol-name (first rest-kids)))
       (rest rest-kids))
      (t (remove-if-not (lambda (kid)
                          (and kid (ast-node-p kid) (not (ir-node-list-p kid))))
                        rest-kids)))))

(defun ssa-operand-refs (b node acc)
  "The acc list extended with one (symbol-node . ssa-value) pair per symbol occurrence
   inside the operand expression node, in source order. A literal occurrence reads no
   value, and a symbol the builder never bound reads none either, so the whole value
   graph stays a function of the source body alone."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((eq :symbol (ast-node-kind node))
     (let ((value (ssa-local-value b (ast-node-value node))))
       (if value (append acc (list (cons node value))) acc)))
    ((ir-node-list-p node)
     (let ((inner acc))
       (dolist (child (ir-children node) inner)
         (setf inner (ssa-operand-refs b child inner)))))
    (t acc)))

(defun ssa-make-instr (b node op operands result)
  "Build one ssa-instr of the instruction node, record the uses its operands make, and
   append it to the current block. The span of node is kept field for field."
  (let* ((effect-node (if (member op '("let" "const") :test #'string=)
                          (first operands)
                          node))
         (meta (ssa-classify-instr effect-node))
         (refs (let ((acc '()))
                 (dolist (operand operands acc)
                   (setf acc (ssa-operand-refs b operand acc)))))
         (instr (make-ssa-instr :node node
                                :op op
                                :operands operands
                                :operand-refs refs
                                :result result
                                :pure-p (getf meta :pure-p)
                                :trapping-p (getf meta :trapping-p)
                                :reads-memory-p (getf meta :reads-memory-p)
                                :writes-memory-p (getf meta :writes-memory-p)
                                :barrier-p (getf meta :barrier-p)
                                :span (ir-span node))))
    (dolist (ref refs)
      (push instr (ssa-value-uses (cdr ref))))
    (ssa-block-append-instr (ssa-builder-current-block b) instr)
    instr))

(defun ssa-lower-sequence (b nodes)
  "Lower one instruction sequence into the current block of b and return the block index
   execution falls into. An instruction after a terminated block is not lowered."
  (dolist (node nodes)
    (when (and node (ssa-block-open-p (ssa-builder-current-block b)))
      (ssa-lower-instruction b node)))
  (ssa-builder-current b))

(defun ssa-lower-instruction (b node)
  "Lower one instruction node of the body of b."
  (when (ir-node-list-p node)
    (ssa-lower-list-instruction b node)))

(defun ssa-lower-list-instruction (b node)
  "Lower one list instruction node of the body of b."
  (let ((head (ir-head node)))
    (cond
      ((null head) nil)
      ((string= head "if") (ssa-lower-if b node))
      ((string= head "block") (ssa-lower-block b node))
      ((string= head "loop") (ssa-lower-loop b node))
      ((string= head "br") (ssa-lower-br b node))
      ((string= head "br-if") (ssa-lower-br-if b node))
      ((string= head "recur") (ssa-lower-recur b node))
      ((string= head "return") (ssa-lower-return b node))
      ((string= head "unreachable") (ssa-lower-trap b node :unreachable))
      ((string= head "trap") (ssa-lower-trap b node :trap))
      ((string= head "let") (ssa-lower-let b node))
      ((string= head "const") (ssa-lower-const b node))
      (t (ssa-lower-linear b node)))))

(defun ssa-lower-linear (b node)
  "Record one linear instruction in the current block of b and return it."
  (let ((head (ir-head node)))
    (ssa-make-instr b node head (ssa-extract-instr-operands head node) nil)))

(defun ssa-lower-binding (b node kids)
  "Lower one binding whose children are (name type rhs) or (name rhs). node is the AST node
   whose span the recorded instruction keeps, and one ssa-value is its result."
  (let* ((name (ir-symbol-name (first kids)))
         (value-node (and (> (length kids) 1) (car (last kids))))
         (type-node (and (> (length kids) 2) (second kids)))
         (value (ssa-new-value b (ssa-type-text type-node) :instr node)))
    (ssa-make-instr b node "let" (if value-node (list value-node) '()) value)
    (ssa-bind-local b name value)
    node))

(defun ssa-lower-let (b node)
  "Lower one let form. A binding list lowers its bindings in order and then its body, and
   a simple binding lowers into one value of the current block."
  (let* ((kids (ir-children node))
         (rest-kids (rest kids)))
    (cond
      ((null rest-kids) nil)
      ((ir-node-list-p (first rest-kids))
       (dolist (entry (ir-children (first rest-kids)))
         (when (and entry (ir-node-list-p entry))
           (ssa-lower-binding b entry (ir-children entry))))
       (ssa-lower-sequence b (rest rest-kids)))
      (t (ssa-lower-binding b node rest-kids)))))

(defun ssa-lower-const (b node)
  "Lower one const form into one value of the current block."
  (let ((rest-kids (rest (ir-children node))))
    (if (null rest-kids)
        nil
        (ssa-lower-binding b node rest-kids))))

(defun ssa-lower-if (b node)
  "Lower one (if cond (then ...) (else ...)) form into a diamond and return its join
   block. The then block is created before the else block, and the join block after both."
  (let* ((kids (ir-children node))
         (cond-value (ssa-resolve-operand b (second kids)))
         (entry (ssa-builder-current-block b))
         (then-block (ssa-builder-new-block b))
         (else-block (ssa-builder-new-block b))
         (span (ir-span node)))
    (ssa-set-term entry (make-ssa-term :kind :branch
                                       :cond cond-value
                                       :targets (list (ssa-target then-block '())
                                                      (ssa-target else-block '()))
                                       :span span))
    (setf (ssa-builder-current b) then-block)
    (ssa-lower-sequence b (opt-arm-nodes (third kids)))
    (let ((then-end (ssa-builder-current b)))
      (setf (ssa-builder-current b) else-block)
      (ssa-lower-sequence b (opt-arm-nodes (fourth kids)))
      (let* ((else-end (ssa-builder-current b))
             (join (ssa-builder-new-block b)))
        (ssa-connect-fallthrough (ssa-builder-block b then-end) join span)
        (ssa-connect-fallthrough (ssa-builder-block b else-end) join span)
        (setf (ssa-builder-current b) join)
        join))))

(defun ssa-lower-block (b node)
  "Lower one (block $label body ...) region and return its exit block. A br to the label
   leaves the region, so the exit block is created when the form is entered."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (span (ir-span node))
         (saved-labels (ssa-builder-labels b))
         (exit (ssa-builder-new-block b)))
    (when label
      (push (cons label exit) (ssa-builder-labels b)))
    (ssa-builder-enter-region b :block label)
    (ssa-lower-sequence b (cddr kids))
    (ssa-connect-fallthrough (ssa-builder-block b (ssa-builder-current b)) exit span)
    (ssa-builder-exit-region b)
    (setf (ssa-builder-labels b) saved-labels)
    (setf (ssa-builder-current b) exit)
    exit))

(defun ssa-lower-loop (b node)
  "Lower one loop form: the checked loop (loop ((i i32 init) ...) body ...) of issue #46 or
   the labelled WebAssembly loop form (loop $label body ...)."
  (if (ir-node-list-p (second (ir-children node)))
      (ssa-lower-recur-loop b node)
      (ssa-lower-labelled-loop b node)))

(defun ssa-lower-recur-loop (b node)
  "Lower one (loop ((i i32 init) ...) body ...) form. The header block carries one
   parameter per loop variable, the preheader supplies its initial values, and every recur
   jumps back to the header with one value per parameter."
  (let* ((kids (ir-children node))
         (bindings (ir-children (second kids)))
         (span (ir-span node))
         (names '())
         (params '())
         (inits '()))
    (ssa-builder-enter-region b :loop :recur)
    (let ((header (ssa-builder-new-block b)))
      (dolist (entry bindings)
        (let* ((entry-kids (and (ir-node-list-p entry) (ir-children entry)))
               (value (ssa-new-value b (ssa-type-text (second entry-kids)) :param entry)))
          (push (ir-symbol-name (first entry-kids)) names)
          (push value params)
          (push (ssa-resolve-operand b (third entry-kids)) inits)))
      (setf names (nreverse names)
            params (nreverse params)
            inits (nreverse inits))
      (setf (ssa-block-params (ssa-builder-block b header)) params)
      (ssa-connect-jump (ssa-builder-current-block b) header inits span)
      (let ((saved-locals (ssa-builder-locals b)))
        (loop for name in names
              for value in params
              do (ssa-bind-local b name value))
        (push (cons header params) (ssa-builder-recur-loops b))
        (setf (ssa-builder-current b) header)
        (ssa-lower-sequence b (cddr kids))
        (pop (ssa-builder-recur-loops b))
        (ssa-builder-exit-region b)
        (let ((exit (ssa-builder-new-block b)))
          (ssa-connect-fallthrough (ssa-builder-block b (ssa-builder-current b)) exit span)
          (setf (ssa-builder-locals b) saved-locals)
          (setf (ssa-builder-current b) exit)
          exit)))))

(defun ssa-lower-labelled-loop (b node)
  "Lower one (loop $label body ...) form. A br to the label jumps back to the header block
   of the loop, and falling off the end of the body leaves the loop."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (span (ir-span node))
         (saved-labels (ssa-builder-labels b)))
    (ssa-builder-enter-region b :loop label)
    (let ((header (ssa-builder-new-block b)))
      (ssa-connect-jump (ssa-builder-current-block b) header '() span)
      (when label
        (push (cons label header) (ssa-builder-labels b)))
      (setf (ssa-builder-current b) header)
      (ssa-lower-sequence b (cddr kids))
      (ssa-builder-exit-region b)
      (setf (ssa-builder-labels b) saved-labels)
      (let ((exit (ssa-builder-new-block b)))
        (ssa-connect-fallthrough (ssa-builder-block b (ssa-builder-current b)) exit span)
        (setf (ssa-builder-current b) exit)
        exit))))

(defun ssa-lower-br (b node)
  "Lower one (br $label) instruction into a jump to the block the label names."
  (let* ((label (ir-symbol-name (second (ir-children node))))
         (target (ssa-builder-lookup-label b label)))
    (when target
      (ssa-connect-jump (ssa-builder-current-block b) target '() (ir-span node)))
    node))

(defun ssa-lower-br-if (b node)
  "Lower one (br-if $label cond) instruction into a branch to the block the label names
   and to one fresh fall-through block."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (target (ssa-builder-lookup-label b label)))
    (when target
      (let* ((cond-value (ssa-resolve-operand b (third kids)))
             (entry (ssa-builder-current-block b))
             (fall (ssa-builder-new-block b)))
        (ssa-set-term entry (make-ssa-term :kind :branch
                                           :cond cond-value
                                           :targets (list (ssa-target target '())
                                                          (ssa-target fall '()))
                                           :span (ir-span node)))
        (setf (ssa-builder-current b) fall)))
    node))

(defun ssa-lower-recur (b node)
  "Lower one (recur ...) instruction into a jump back to the header of the innermost
   enclosing checked loop."
  (let ((loop (first (ssa-builder-recur-loops b))))
    (when loop
      (ssa-connect-jump (ssa-builder-current-block b)
                        (car loop)
                        (mapcar (lambda (arg) (ssa-resolve-operand b arg))
                                (rest (ir-children node)))
                        (ir-span node)))
    node))

(defun ssa-lower-return (b node)
  "Lower one (return value) instruction into a return terminator."
  (let ((value-node (second (ir-children node))))
    (ssa-set-term (ssa-builder-current-block b)
                  (make-ssa-term :kind :return
                                 :value (and value-node (ssa-resolve-operand b value-node))
                                 :span (ir-span node))))
  node)

(defun ssa-lower-trap (b node kind)
  "Lower one trap instruction of kind into a terminator."
  (ssa-set-term (ssa-builder-current-block b) (make-ssa-term :kind kind :span (ir-span node)))
  node)

(defun ssa-fn-member (fn-node head)
  "The first member of one (ir-fn ...) node headed by head, or nil."
  (find-if (lambda (kid) (and (ir-node-list-p kid) (equal head (ir-head kid))))
           (ir-children fn-node)))

(defun ssa-vector-copy (vector)
  "A simple vector holding the same elements as vector."
  (let* ((n (length vector))
         (copy (make-array n)))
    (dotimes (i n copy)
      (setf (aref copy i) (aref vector i)))))

(defun ssa-build-edges (blocks n)
  "Fill the sorted predecessor and successor lists of every block from the terminators."
  (dotimes (i n)
    (let ((block (aref blocks i)))
      (setf (ssa-block-preds block) '()
            (ssa-block-succs block) '())))
  (dotimes (i n)
    (let ((block (aref blocks i))
          (term (ssa-block-term (aref blocks i))))
      (when term
        (dolist (target (ssa-term-targets term))
          (let ((j (first target)))
            (when (and (integerp j) (>= j 0) (< j n))
              (push j (ssa-block-succs block))
              (push i (ssa-block-preds (aref blocks j)))))))))
  (dotimes (i n)
    (let ((block (aref blocks i)))
      (setf (ssa-block-succs block) (ssa-sorted-unique (ssa-block-succs block))
            (ssa-block-preds block) (ssa-sorted-unique (ssa-block-preds block)))))
  blocks)

(defun ssa-note-term-uses (blocks)
  "Record the values read by the terminators of blocks, so that the use list of a value
   counts a branch condition, a return value, or a jump argument. Never signals and
   returns blocks."
  (dotimes (i (length blocks))
    (let ((term (ssa-block-term (aref blocks i))))
      (when term
        (let ((cond (ssa-term-cond term))
              (value (ssa-term-value term)))
          (when cond (push term (ssa-value-uses cond)))
          (when value (push term (ssa-value-uses value))))
        (dolist (target (ssa-term-targets term))
          (dolist (arg (second target))
            (when arg (push term (ssa-value-uses arg))))))))
  blocks)

(defun ssa-build-fn-cfg (fn-node)
  "Build the deterministic control flow graph of one Core IR (ir-fn ...) node.

   Returns its ssa-fn with the blocks, their edges, the region tree, and the value table
   filled in. The analyses of section 3.3 are left to ssa-compute-dominance, so a caller
   reads either the graph alone or the graph with its dominance cache."
  (let* ((params-member (ssa-fn-member fn-node "params"))
         (body-member (ssa-fn-member fn-node "body"))
         (params (and params-member (rest (ir-children params-member))))
         (body (and body-member (rest (ir-children body-member))))
         (b (ssa-new-builder)))
    ;; the parameters of the function are values defined at entry, in declaration order
    (dolist (param params)
      (let* ((entry-kids (and (ir-node-list-p param) (ir-children param)))
             (value (ssa-new-value b (ssa-type-text (second entry-kids)) :param param)))
        (ssa-bind-local b (ir-symbol-name (first entry-kids)) value)))
    (ssa-lower-sequence b body)
    ;; close the tail block when execution can fall off the end of the body
    (let ((tail (ssa-builder-current-block b)))
      (when (ssa-block-open-p tail)
        (ssa-set-term tail (make-ssa-term :kind :unreachable
                                          :span (ir-span body-member)))))
    (let* ((blocks (ssa-builder-blocks b))
           (n (length blocks)))
      (ssa-build-edges blocks n)
      (ssa-note-term-uses blocks)
      ;; the use lists of one value are in encounter order
      (dolist (value (ssa-builder-values b))
        (setf (ssa-value-uses value) (nreverse (ssa-value-uses value))))
      (make-ssa-fn :fn-node fn-node
                   :blocks (ssa-vector-copy blocks)
                   :entry 0
                   :region-tree (ssa-builder-region-tree b)
                   :values (coerce (reverse (ssa-builder-values b)) 'vector)))))

;;; -------------------------------------------------------------------------------------
;;; Dominance analysis of section 3.3
;;; -------------------------------------------------------------------------------------

(defun ssa-compute-reachable (blocks n entry)
  "A vector of reachability flags for the n blocks of blocks, computed by a worklist that
   visits the blocks in ascending successor index order."
  (let ((reachable (make-array n :initial-element nil))
        (valid (and (integerp entry) (>= entry 0) (< entry n)))
        (worklist '()))
    (when valid
      (setf (aref reachable entry) t)
      (setf worklist (list entry)))
    (loop while worklist do
      (let* ((b (pop worklist))
             (succs (ssa-block-succs (aref blocks b))))
        (dolist (s succs)
          (unless (aref reachable s)
            (setf (aref reachable s) t)
            (setf worklist (append worklist (list s)))))))
    reachable))

(defun ssa-compute-rpo (blocks n entry reachable)
  "The deterministic reverse post-order of the reachable blocks: a depth first walk from
   the entry that pushes the successors of a block in ascending block index order. A block
   that is unreachable is never listed."
  (let ((visited (make-array n :initial-element nil))
        (order '())
        (stack '()))
    (when (and (integerp entry) (>= entry 0) (< entry n) (aref reachable entry))
      (setf (aref visited entry) t)
      (push (list entry 0) stack)
      (loop while stack do
        (let* ((frame (first stack))
               (b (first frame))
               (i (second frame))
               (succs (ssa-block-succs (aref blocks b))))
          (if (< i (length succs))
              (let ((s (nth i succs)))
                (setf (second frame) (1+ i))
                (when (and (aref reachable s) (not (aref visited s)))
                  (setf (aref visited s) t)
                  (push (list s 0) stack)))
              (progn (push b order) (pop stack))))))
    ;; a block is pushed when its walk finishes, so the accumulated list already runs
    ;; from the entry block to the last leaf: it is the reverse post-order.
    order))

(defun ssa-idom-meet (a b idom dfn)
  "The nearest common dominator of the two blocks a and b, by the standard intersection
   over the reverse post-order numbering dfn."
  (let ((x a)
        (y b))
    (loop while (/= x y) do
      (loop while (> (aref dfn x) (aref dfn y)) do (setf x (aref idom x)))
      (loop while (> (aref dfn y) (aref dfn x)) do (setf y (aref idom y))))
    x))

(defun ssa-idom-candidate (blocks b idom dfn reachable)
  "The immediate dominator candidate of the block b from the successors of its reachable
   predecessors, or nil when no predecessor has an immediate dominator yet."
  (let ((result nil))
    (dolist (p (ssa-block-preds (aref blocks b)))
      (when (and (aref reachable p) (>= (aref dfn p) 0) (>= (aref idom p) 0))
        (setf result (if (null result)
                         p
                         (ssa-idom-meet result p idom dfn)))))
    result))

(defun ssa-compute-idom (blocks n entry rpo reachable)
  "The immediate dominator vector of the blocks of blocks, computed by the iterative
   intersection over the reverse post-order until no immediate dominator changes.
   Returns (values idom iters), with iters the number of iterations of the fixed point."
  (let ((dfn (make-array n :initial-element -1))
        (idom (make-array n :initial-element -1))
        (position 0)
        (iters 0)
        (changed t))
    (dolist (b rpo)
      (setf (aref dfn b) position)
      (incf position))
    (when (and (integerp entry) (>= entry 0) (< entry n))
      (setf (aref idom entry) entry))
    (loop while changed do
      (setf changed nil)
      (incf iters)
      (dolist (b rpo)
        (unless (= b entry)
          (let ((candidate (ssa-idom-candidate blocks b idom dfn reachable)))
            (when (and candidate (/= candidate (aref idom b)))
              (setf (aref idom b) candidate)
              (setf changed t))))))
    (values idom iters)))

(defun ssa-compute-dom-tree (n idom reachable entry)
  "The entry and exit stamps of a pre-order walk over the dominator tree, so that the
   dominates query of section 3.3 is O(1). Returns (values tin tout)."
  (let ((children (make-array n :initial-element nil))
        (tin (make-array n :initial-element -1))
        (tout (make-array n :initial-element -1))
        (clock 0))
    (dotimes (i n)
      (when (and (aref reachable i) (>= (aref idom i) 0) (/= i (aref idom i)))
        (push i (aref children (aref idom i)))))
    (dotimes (i n)
      (setf (aref children i) (ssa-sorted-unique (aref children i))))
    (labels ((walk (b)
               (setf (aref tin b) clock)
               (incf clock)
               (dolist (child (aref children b))
                 (walk child))
               (setf (aref tout b) clock)
               (incf clock)))
      (when (and (integerp entry) (>= entry 0) (< entry n) (aref reachable entry))
        (walk entry)))
    (values tin tout)))

(defun ssa-compute-dominance-frontiers (blocks n idom reachable entry)
  "The dominance frontier of every block, each an ascending block index list. For every
   block with two or more reachable predecessors, the walk climbs the immediate dominator
   chain from each predecessor up to the immediate dominator of the block itself."
  (let ((frontiers (make-array n :initial-element nil)))
    (dotimes (i n)
      (let ((preds (remove-if-not (lambda (p) (and (aref reachable p) (>= (aref idom p) 0)))
                                  (ssa-block-preds (aref blocks i)))))
        (when (>= (length preds) 2)
          (dolist (p preds)
            (let ((runner p))
              (loop while (and (>= runner 0)
                               (/= runner (aref idom i))
                               (/= runner entry)
                               (>= (aref idom runner) 0)
                               (aref reachable runner))
                    do (push i (aref frontiers runner))
                       (setf runner (aref idom runner))))))))
    (dotimes (i n)
      (setf (aref frontiers i) (ssa-sorted-unique (aref frontiers i))))
    frontiers))

(defun ssa-compute-dominance (sfn)
  "Fill the reachability, reverse post-order, immediate dominator, dominator tree, and
   dominance frontier caches of sfn in place and return sfn."
  (let* ((blocks (ssa-fn-blocks sfn))
         (n (length blocks))
         (entry (ssa-fn-entry sfn))
         (reachable (ssa-compute-reachable blocks n entry))
         (rpo (ssa-compute-rpo blocks n entry reachable)))
    (multiple-value-bind (idom iters) (ssa-compute-idom blocks n entry rpo reachable)
      (multiple-value-bind (tin tout) (ssa-compute-dom-tree n idom reachable entry)
        (setf (ssa-fn-reachable sfn) reachable
              (ssa-fn-rpo sfn) rpo
              (ssa-fn-idom sfn) idom
              (ssa-fn-idom-iters sfn) iters
              (ssa-fn-dom-tin sfn) tin
              (ssa-fn-dom-tout sfn) tout
              (ssa-fn-dom-frontiers sfn)
              (ssa-compute-dominance-frontiers blocks n idom reachable entry))
        sfn))))

(defun ssa-dominates-p (sfn a b)
  "True when the block a dominates the block b, in O(1) from the entry and exit stamps of
   the dominator tree of sfn. A block dominates itself."
  (let ((tin (ssa-fn-dom-tin sfn))
        (tout (ssa-fn-dom-tout sfn))
        (reachable (ssa-fn-reachable sfn)))
    (and (integerp a)
         (integerp b)
         (>= a 0)
         (< a (length tin))
         (>= b 0)
         (< b (length tin))
         (aref reachable a)
         (aref reachable b)
         (<= (aref tin a) (aref tin b))
         (>= (aref tout a) (aref tout b)))))

;;; -------------------------------------------------------------------------------------
;;; Block parameter well formedness of section 3.4
;;; -------------------------------------------------------------------------------------

(defun ssa-roundtrip-check (sfn)
  "Verify the block parameter form of one ssa-fn: every block ends with exactly one
   terminator, every terminator target names an existing block, and every incoming edge
   supplies one value per parameter of its target. Never signals: returns
   (values ok-p reason), with reason nil when ok-p is true."
  (handler-case
      (if (null sfn)
          (values nil "no ssa-fn")
          (let* ((blocks (ssa-fn-blocks sfn))
                 (n (length blocks))
                 (ok t)
                 (reason nil))
            (if (zerop n)
                (values nil "no blocks")
                (progn
                  (dotimes (i n)
                    (when ok
                      (let ((term (ssa-block-term (aref blocks i))))
                        (if (null term)
                            (progn
                              (setf ok nil)
                              (setf reason (format nil "block ~D has no terminator" i)))
                            (dolist (target (ssa-term-targets term))
                              (when ok
                                (let ((j (first target))
                                      (args (second target)))
                                  (cond
                                    ((not (and (integerp j) (>= j 0) (< j n)))
                                     (setf ok nil)
                                     (setf reason
                                           (format nil "block ~D jumps to missing block ~A"
                                                   i j)))
                                    ((/= (length args)
                                         (length (ssa-block-params (aref blocks j))))
                                     (setf ok nil)
                                     (setf reason
                                           (format nil
                                                   "block ~D supplies ~D values to block ~D with ~D parameters"
                                                   i (length args) j
                                                   (length (ssa-block-params (aref blocks j))))))))))))))
                  (values ok reason)))))
    (error (condition)
      (values nil (format nil "internal error: ~A" condition)))))

;;; -------------------------------------------------------------------------------------
;;; P2 copy and constant propagation, and P7 dead pure instruction elimination (phase M3)
;;; -------------------------------------------------------------------------------------
;;;
;;; The passes of docs/SSA_OPTIMIZER.md sections 4.3, 4.4 and 4.8 are run here over the
;;; facts the SSA form of section 3 proves about one function:
;;;
;;;   constant propagation   an ssa-value is constant when it is a literal, when its
;;;                          definition binds a literal, or when its definition applies the
;;;                          audited folding set of opt-fold-opcode-node to constants. A
;;;                          block parameter is constant when every incoming edge supplies
;;;                          the same constant of the same type and the same bits.
;;;   copy propagation       an ssa-value whose definition copies another value, or which
;;;                          is the identity result of a pure integer operator, is
;;;                          congruent to that other value and inherits its constant. A
;;;                          block parameter whose incoming edges all name one value is
;;;                          congruent to that value.
;;;   dead pure elimination  a binding whose result value no use reads, whose temporary
;;;                          name the rest of the body never mentions, and whose effect
;;;                          metadata is strictly pure is removed.
;;;
;;; No pass here removes a trapping, reading, writing, allocating, barrier, call, or
;;; fuel-tick instruction: ssa-instr-pure-p is false for every one of them, so the removal
;;; test rejects them whatever their use count is. No pass reads a hash table, a clock, or
;;; any host state: every traversal runs over the ascending block index, the ascending
;;; value index, or the source instruction order, so two runs over one input emit the same
;;; module and report the same counters.

(defparameter *ssa-identity-zero-ops*
  '("add" "sub" "or" "xor" "shl" "shr-s" "shr-u")
  "The integer operators that return the left operand unchanged when the right operand is
   zero, per docs/SSA_OPTIMIZER.md section 4.4.")

(defparameter *ssa-identity-one-ops* '("mul")
  "The integer operators that return the left operand unchanged when the right operand is
   one, per docs/SSA_OPTIMIZER.md section 4.4.")

(defparameter *ssa-identity-all-ones-ops* '("and")
  "The integer operators that return the left operand unchanged when the right operand is
   all ones of the operand width, per docs/SSA_OPTIMIZER.md section 4.4.")

(defun ssa-ref-value (node refs)
  "The ssa-value the operand node reads through the operand reference list refs, or nil."
  (let ((entry (and node (assoc node refs :test #'eq))))
    (and entry (cdr entry))))

(defun ssa-const-index (value const)
  "The constant literal node the ssa-value value holds in the table const, or nil."
  (let ((index (and value (ssa-value-index value))))
    (if (and (integerp index) (>= index 0) (< index (length const)))
        (aref const index)
        nil)))

(defun ssa-operand-const (node refs const)
  "The constant literal node the operand node evaluates to under the table const, or nil.
   A literal operand is its own constant, and a symbol operand is constant when the value
   it reads is."
  (cond
    ((null node) nil)
    ((opt-int-literal-p node) node)
    ((opt-bool-literal-p node) node)
    (t (ssa-const-index (ssa-ref-value node refs) const))))

(defun ssa-rhs-opcode (node)
  "The typed opcode head of one value expression node and its argument nodes, as
   (values opcode args). Returns (values nil nil) when the node applies no typed opcode."
  (if (not (and node (ir-node-list-p node)))
      (values nil nil)
      (let ((head (ir-head node))
            (kids (ir-children node)))
        (cond
          ((null head) (values nil nil))
          ((find #\. head) (values head (rest kids)))
          ((member head '("binop" "unop") :test #'string=)
           (let ((op (ir-symbol-name (second kids))))
             (if op (values op (cddr kids)) (values nil nil))))
          (t (values nil nil))))))

(defun ssa-identity-source (prefix op args refs)
  "The ssa-value an integer identity operator returns unchanged, or nil.
   The left operand must be pure and non trapping, so the rewrite can neither move nor
   remove a trap, and the right operand must be the identity element of the operand width.
   A float operator is never rewritten this way, because of NaN and the signed zero."
  (when (and (member prefix *ir-integer-prefixes* :test #'string=)
             (stringp op)
             (= (length args) 2)
             (not (ir-trapping-op-p op)))
    (let* ((left-node (first args))
           (right-node (second args))
           (width (opt-width prefix))
           (right-p (and (opt-int-literal-p right-node)
                         (string= prefix (opt-int-type right-node))))
           (value (and right-p (opt-int-value right-node)))
           (identity-p (and right-p
                            (cond
                              ((member op *ssa-identity-zero-ops* :test #'string=)
                               (= value 0))
                              ((member op *ssa-identity-one-ops* :test #'string=)
                               (= value 1))
                              ((member op *ssa-identity-all-ones-ops* :test #'string=)
                               (= (opt-unsigned-value value width) (1- (ash 1 width))))
                              (t nil)))))
      (when (and identity-p (opt-pure-rhs-p left-node))
        (ssa-ref-value left-node refs)))))

(defun ssa-definition-constant (node refs const)
  "The definition facts of one `let` or `const` binding node under the constant table
   const, as (values constant source), where constant is the literal node the binding
   computes and source is the ssa-value it copies. Both are nil when the binding proves
   neither."
  (let* ((kids (ir-children node))
         (rhs (and (> (length kids) 1) (car (last kids)))))
    (cond
      ((null rhs) (values nil nil))
      ((opt-int-literal-p rhs) (values rhs nil))
      ((opt-bool-literal-p rhs) (values rhs nil))
      ((and (ast-node-p rhs) (eq :symbol (ast-node-kind rhs)))
       (values nil (ssa-ref-value rhs refs)))
      (t
       (multiple-value-bind (opcode args) (ssa-rhs-opcode rhs)
         (if (null opcode)
             (values nil nil)
             (let ((folded (let ((operands (mapcar (lambda (arg)
                                                     (ssa-operand-const arg refs const))
                                                   args)))
                             (when (and args (every #'identity operands))
                               (opt-fold-opcode-node opcode operands (ir-span rhs))))))
               (if folded
                   (values folded nil)
                   (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
                     (values nil (and prefix op
                                      (ssa-identity-source prefix op args refs))))))))))))

(defun ssa-instruction-const (instr const)
  "The definition facts of one ssa-instr under the constant table const, as
   (values constant source) exactly like ssa-definition-constant. An instruction that is
   not a binding proves no definition at all."
  (let ((node (ssa-instr-node instr)))
    (if (and node
             (ir-node-list-p node)
             (member (ir-head node) '("let" "const") :test #'string=))
        (ssa-definition-constant node (ssa-instr-operand-refs instr) const)
        (values nil nil))))

(defun ssa-block-param-incoming (blocks)
  "A vector mapping a block index of blocks to the list of the argument lists of every
   edge that targets it, in ascending source block index order."
  (let ((incoming (make-array (length blocks) :initial-element '())))
    (dotimes (i (length blocks))
      (let ((term (ssa-block-term (aref blocks i))))
        (when term
          (dolist (target (ssa-term-targets term))
            (let ((j (first target)))
              (when (and (integerp j) (>= j 0) (< j (length blocks)))
                (setf (aref incoming j)
                      (append (aref incoming j) (list (second target))))))))))
    incoming))

(defun ssa-block-instrs-ordered (sfn)
  "Every ssa-instr of sfn in ascending block index order and source instruction order."
  (let ((blocks (ssa-fn-blocks sfn))
        (acc '()))
    (dotimes (i (length blocks))
      (dolist (instr (ssa-block-instrs (aref blocks i)))
        (push instr acc)))
    (nreverse acc)))

(defun ssa-propagate-const (sfn)
  "The constant table of sfn: a vector mapping one ssa-value index to the literal node the
   value is known to hold in every run of the function, or nil when it is unknown. The
   table is computed by a fixed point over the ascending value index, at most twice the
   *opt-max-passes* cap of section 4.11, and stops as soon as one round proves nothing new."
  (let* ((values (ssa-fn-values sfn))
         (n (length values))
         (const (make-array n :initial-element nil))
         (rep (make-array n :initial-element -1))
         (blocks (ssa-fn-blocks sfn))
         (incoming (ssa-block-param-incoming blocks))
         (instrs (ssa-block-instrs-ordered sfn))
         (changed t)
         (rounds 0))
    ;; a literal value is its own constant
    (dotimes (i n)
      (let ((value (aref values i)))
        (when (eq :literal (ssa-value-def-kind value))
          (let ((node (ssa-value-def value)))
            (when (or (opt-int-literal-p node) (opt-bool-literal-p node))
              (setf (aref const i) node))))))
    (loop while (and changed (< rounds (* 2 *opt-max-passes*))) do
      (setf changed nil)
      (incf rounds)
      ;; the definitions of the bindings, in source order
      (dolist (instr instrs)
        (let* ((result (ssa-instr-result instr))
               (index (and result (ssa-value-index result))))
          (when (and (integerp index) (>= index 0) (< index n)
                     (null (aref const index)))
            (multiple-value-bind (constant source) (ssa-instruction-const instr const)
              (when constant
                (setf (aref const index) constant
                      changed t))
              (when (and source (integerp (ssa-value-index source))
                         (= (aref rep index) -1))
                (setf (aref rep index) (ssa-value-index source)
                      changed t))))))
      ;; a copy inherits the constant of the value it is congruent to
      (dotimes (i n)
        (let ((source (aref rep i)))
          (when (and (null (aref const i))
                     (integerp source) (>= source 0) (< source n)
                     (aref const source))
            (setf (aref const i) (aref const source)
                  changed t))))
      ;; a block parameter is constant when every edge agrees, and is a copy when every
      ;; edge supplies the same value
      (dotimes (i (length blocks))
        (let ((params (ssa-block-params (aref blocks i)))
              (edges (aref incoming i)))
          (when (and params (> (length edges) 0))
            (loop for param in params
                  for k from 0
                  do (let ((index (ssa-value-index param)))
                       (when (and (integerp index) (>= index 0) (< index n))
                         (let* ((first-args (first edges))
                                (first-arg (and (> (length first-args) k)
                                                (nth k first-args)))
                                (first-const (ssa-const-index first-arg const)))
                           (when (and (null (aref const index))
                                      first-const
                                      (every (lambda (args)
                                               (let ((other (and (> (length args) k)
                                                                 (ssa-const-index
                                                                  (nth k args) const))))
                                                 (and other
                                                      (opt-node-same-p other first-const))))
                                             edges))
                             (setf (aref const index) first-const
                                   changed t))
                           (when (and (= (aref rep index) -1)
                                      first-arg
                                      (every (lambda (args)
                                               (and (> (length args) k)
                                                    (eq (nth k args) first-arg)))
                                             edges))
                             (setf (aref rep index) (ssa-value-index first-arg)
                                   changed t))))))))))
    const))

(defun ssa-rewrite-children (nodes repl drops)
  "Rebuild the child list nodes, replacing every operand node of the alist repl by its
   constant and dropping every node of the list drops. Returns (values new-nodes
   changed-p)."
  (let ((changed nil)
        (acc '()))
    (dolist (node nodes)
      (if (and node (member node drops :test #'eq))
          (setf changed t)
          (multiple-value-bind (new-node node-changed)
              (ssa-rewrite-node node repl drops)
            (when node-changed (setf changed t))
            (push new-node acc))))
    (values (nreverse acc) changed)))

(defun ssa-rewrite-node (node repl drops)
  "Rewrite one node: an operand of repl becomes its constant, a list node is rebuilt from
   its rewritten children, and any other node is returned unchanged. Returns (values
   node changed-p)."
  (cond
    ((null node) (values node nil))
    ((not (ast-node-p node)) (values node nil))
    ((not (ir-node-list-p node))
     (let ((replacement (assoc node repl :test #'eq)))
       (if replacement (values (cdr replacement) t) (values node nil))))
    (t
     (let ((replacement (assoc node repl :test #'eq)))
       (if replacement
           (values (cdr replacement) t)
           (multiple-value-bind (kids changed)
               (ssa-rewrite-children (ir-children node) repl drops)
             (if changed
                 (values (opt-make-list-node (ast-node-kind node) kids
                                             (ast-node-span node))
                         t)
                 (values node nil))))))))

(defun ssa-binding-node-p (node)
  "True when node is a whole `let` or `const` binding instruction, the only shape the dead
   pure elimination of section 4.8 removes. A binding entry of a binding list is not one,
   because dropping it alone could leave an empty binding list behind."
  (and node
       (ir-node-list-p node)
       (let ((head (ir-head node)))
         (and (stringp head)
              (or (string= head "let") (string= head "const"))))))

(defun ssa-binding-rhs (node)
  "The right hand side of one binding instruction node, or nil."
  (let ((kids (and node (ir-node-list-p node) (ir-children node))))
    (and kids (> (length kids) 1) (car (last kids)))))

(defun ssa-binding-atom-rhs-p (instr)
  "True when the right hand side of the binding instr is one symbol or one literal.
   Such a right hand side reads a value and traps nothing, so the binding is pure even
   though the shared classifier of section 3.5 records an atom as an unknown head and
   therefore as a barrier."
  (let ((rhs (ssa-binding-rhs (ssa-instr-node instr))))
    (and rhs (ast-node-p rhs) (not (ir-node-list-p rhs)) t)))

(defun ssa-binding-pure-p (instr)
  "True when the value the binding instr computes is strictly pure: an atom right hand
   side, or a compound right hand side whose own effect metadata says pure and says it
   neither traps, reads, writes, allocates, nor acts as a barrier."
  (or (ssa-binding-atom-rhs-p instr)
      (and (ssa-instr-pure-p instr)
           (not (ssa-instr-trapping-p instr))
           (not (ssa-instr-barrier-p instr))
           (not (ssa-instr-writes-memory-p instr))
           (not (ssa-instr-reads-memory-p instr)))))

(defun ssa-removable-p (instr names)
  "True when the binding instr is a dead pure instruction of section 4.8: its result
   value no use reads, its bound name the rest of the body never mentions, and its effect
   metadata strictly pure. An effectful, trapping, reading, writing, allocating, barrier,
   call, or fuel-tick instruction is never removable, whatever its use count is."
  (let ((node (ssa-instr-node instr))
        (result (ssa-instr-result instr)))
    (and (ssa-binding-node-p node)
         (ssa-binding-pure-p instr)
         (null (ssa-value-uses result))
         (let ((name (ir-symbol-name (second (ir-children node)))))
           (and name (not (member name names :test #'string=)))))))

(defun ssa-optimize-fn-node (fn-node stats)
  "Run the copy and constant propagation of section 4.3 and the dead pure elimination of
   section 4.8 over one (ir-fn ...) node and return the rewritten node, or fn-node itself
   when the pass rewrote nothing. stats is the mutable count list of this round, whose
   third field counts the removed instructions. Never signals."
  (handler-case
      (if (not (and fn-node (ir-node-list-p fn-node) (equal "ir-fn" (ir-head fn-node))))
          fn-node
          (let* ((body-member (ssa-fn-member fn-node "body"))
                 (sfn (ssa-compute-dominance (ssa-build-fn-cfg fn-node)))
                 (const (ssa-propagate-const sfn))
                 (instrs (ssa-block-instrs-ordered sfn))
                 (names (and body-member
                             (opt-referenced-names (rest (ir-children body-member)))))
                 (repl '())
                 (drops '()))
            ;; constant substitution at every operand occurrence the table proves, and at
            ;; the whole right hand side of a binding whose result value the table proves
            (dolist (instr instrs)
              (dolist (ref (ssa-instr-operand-refs instr))
                (let ((constant (ssa-const-index (cdr ref) const)))
                  (when constant
                    (push (cons (car ref) constant) repl))))
              (let* ((rhs (ssa-binding-rhs (ssa-instr-node instr)))
                     (constant (ssa-const-index (ssa-instr-result instr) const)))
                (when (and constant rhs (ast-node-p rhs)
                           (not (opt-node-same-p rhs constant)))
                  (push (cons rhs constant) repl))))
            ;; dead pure binding removal, in source order
            (dolist (instr instrs)
              (when (ssa-removable-p instr names)
                (push (ssa-instr-node instr) drops)))
            (if (not (and body-member (or repl drops)))
                fn-node
                (multiple-value-bind (kids changed)
                    (ssa-rewrite-children (rest (ir-children body-member)) repl drops)
                  (if (not changed)
                      fn-node
                      (let ((new-body
                             (opt-rebuild
                              body-member
                              (cons (first (ir-children body-member)) kids))))
                        (incf (first stats))
                        (when drops
                          (incf (third stats) (length drops)))
                        (opt-rebuild
                         fn-node
                         (mapcar (lambda (kid)
                                   (if (eq kid body-member) new-body kid))
                                 (ir-children fn-node)))))))))
    (error () fn-node)))

(defun ssa-optimize-fns-member (member stats)
  "Rewrite every ir-fn declaration of one (fns ...) member with the SSA passes."
  (let ((kids (ir-children member)))
    (if (null kids)
        member
        (opt-rebuild member
                     (cons (first kids)
                           (mapcar (lambda (entry)
                                     (ssa-optimize-fn-node entry stats))
                                   (rest kids)))))))

(defun ssa-optimize-module (node stats)
  "Rewrite every function body of one ir-module node with the SSA passes."
  (if (and (ir-node-list-p node) (equal "ir-module" (ir-head node)))
      (opt-rebuild node
                   (mapcar (lambda (member)
                             (if (and (ir-node-list-p member)
                                      (equal "fns" (ir-head member)))
                                 (ssa-optimize-fns-member member stats)
                                 member))
                           (ir-children node)))
      node))

(defun optimize-ir-pipeline (node &key (level :O0))
  "Optimize one Core IR module node with the pipeline of docs/SSA_OPTIMIZER.md section 4 at
   the optimization level of section 2.2.

   LEVEL is one of the four keywords :O0, :O1, :O2, or :Os. Returns (values node stats),
   where stats is the plist (:folded N :branches N :dce N :passes K :ssa-dce N).

   :O0 is the pure identity of section 2.2: it returns node itself, unchanged, and reports
   every counter as zero. Every optimizing level runs the #72 rewrite set and then the SSA
   constant propagation, copy propagation, and dead pure instruction elimination of
   sections 4.3, 4.4 and 4.8 to a fixed point of at most *opt-max-passes* rounds. The
   result is re-validated by the output verification of section 4.10, and the input is
   returned unchanged whenever that check fails, so the pipeline never emits a module the
   validator rejects."
  (let ((effective (or level :O0)))
    (cond
      ((null node)
       (values node (list :folded 0 :branches 0 :dce 0 :passes 0 :ssa-rounds 0 :ssa-dce 0)))
      ((eq effective :O0)
       (values node (list :folded 0 :branches 0 :dce 0 :passes 0 :ssa-rounds 0 :ssa-dce 0)))
      (t
       (multiple-value-bind (rewritten stats) (optimize-ir-module node :level 1)
         (let ((current rewritten)
               (rounds 0)
               (ssa-dce 0)
               (done nil))
           (loop while (and (not done) (< rounds *opt-max-passes*)) do
             (let* ((counters (list 0 0 0 0))
                    (next (ssa-optimize-module current counters)))
               (incf rounds)
               (if (zerop (+ (first counters) (third counters)))
                   (setf done t)
                   (progn
                     (incf ssa-dce (third counters))
                     (setf current next)))))
           (if (not (check-ir-module current))
               (values node (list :folded 0 :branches 0 :dce 0 :passes 0 :ssa-rounds 0
                                  :ssa-dce 0))
               (values current
                       (list :folded (getf stats :folded)
                             :branches (getf stats :branches)
                             :dce (getf stats :dce)
                             :passes (getf stats :passes)
                             :ssa-rounds rounds
                             :ssa-dce ssa-dce)))))))))
