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
