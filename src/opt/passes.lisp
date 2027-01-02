;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic SSA passes of phases M4 and M5 of docs/SSA_OPTIMIZER.md section 9.2.
;;;
;;; Four transformations are implemented here on top of the SSA scaffolding of
;;; src/opt/optimize.lisp:
;;;
;;;   global value numbering   section 4.6: two pure, non trapping instructions that
;;;                            agree on their opcode, their operand value numbers, and
;;;                            their result type are one value, and the later of the two
;;;                            is redirected to the earlier one when the earlier block
;;;                            dominates the later one.
;;;   function inlining        section 4.5: a call to a small, pure, non recursive
;;;                            module function is opened up at its call site under the
;;;                            deterministic size, depth, and frame caps of that section.
;;;   loop invariant motion    section 4.7: a pure, non trapping binding whose operands
;;;                            are all defined outside a loop is moved into the preheader
;;;                            of that loop, which is the enclosing instruction sequence.
;;;   unreachable functions    section 4.8: a function no export, address taken
;;;                            reference, or reachable call reaches is removed from the
;;;                            fns member of the module.
;;;
;;; Every one of the four is a pure function of the module: no pass reads a clock, the
;;; environment, the file system, or the iteration order of a hash table. Every traversal
;;; runs over the ascending block index, the ascending value index, or the source
;;; instruction order, and every table is an ordered alist. Nothing here removes a
;;; trapping, reading, writing, allocating, barrier, call, or fuel-tick instruction, and
;;; nothing here moves a trap.

;;; -------------------------------------------------------------------------------------
;;; Shared node helpers
;;; -------------------------------------------------------------------------------------

(defun ssa-fn-name-of (fn-node)
  "The declared name of one (ir-fn ...) node, or nil."
  (and fn-node
       (ir-node-list-p fn-node)
       (ir-symbol-name (second (ir-children fn-node)))))

(defun ssa-fn-member-kids (fn-node head)
  "The children of the member of the (ir-fn ...) node headed by head, or nil."
  (let ((member (ssa-fn-member fn-node head)))
    (and member (ir-children member))))

(defun ssa-fn-body-instrs (fn-node)
  "The body instructions of one (ir-fn ...) node, in source order."
  (let ((kids (ssa-fn-member-kids fn-node "body")))
    (if kids (rest kids) '())))

(defun ssa-copy-node (node)
  "A fresh copy of the AST node node: every list node, symbol node, and literal node of
   the result is a new object, so two uses of one copied node never share node identity.
   The spans are kept field for field."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) node)
    ((ir-node-list-p node)
     (make-ast-node (ast-node-kind node)
                    (mapcar #'ssa-copy-node (ir-children node))
                    (ast-node-span node)))
    ((eq :symbol (ast-node-kind node))
     (make-ast-node :symbol (ast-node-value node) (ast-node-span node)))
    (t (make-ast-node (ast-node-kind node) (ast-node-value node) (ast-node-span node)))))

(defun ssa-binding-bound-name (node)
  "The name one binding instruction or binding entry binds, or nil.
   A simple (let name type rhs) or (const name type value) instruction names its binding
   in its second child, and a binding entry (name type expr) of a binding list names it in
   its first child."
  (let ((kids (and (ir-node-list-p node) (ir-children node))))
    (when (and kids (> (length kids) 1))
      (let ((head (ir-head node)))
        (cond
          ((and head (or (string= head "let") (string= head "const")))
           (ir-symbol-name (second kids)))
          ((and head (not (find #\. head)) (not (member head '("if" "block" "loop" "then" "else")
                                                          :test #'string=)))
           (ir-symbol-name (first kids)))
          (t nil))))))

(defun ssa-subst-walk (node table)
  "Return node with every symbol occurrence whose name is a key of the alist table
   replaced by a fresh copy of that key's replacement node. Every other node is rebuilt
   with rebuilt children, so no node of the result is shared with node."
  (cond
    ((null node) node)
    ((not (ast-node-p node)) node)
    ((ir-node-list-p node)
     (let ((entry (and (eq :symbol (ast-node-kind node))
                       (assoc (ast-node-value node) table :test #'string=))))
       (if entry
           (ssa-copy-node (cdr entry))
           (make-ast-node (ast-node-kind node)
                          (mapcar (lambda (kid) (ssa-subst-walk kid table))
                                  (ir-children node))
                          (ast-node-span node)))))
    ((eq :symbol (ast-node-kind node))
     (let ((entry (assoc (ast-node-value node) table :test #'string=)))
       (if entry
           (ssa-copy-node (cdr entry))
           (ssa-copy-node node))))
    (t (ssa-copy-node node))))

(defun ssa-rename-walk (node renames drops)
  "Return (values new-node changed-p): new-node is node with every symbol occurrence
   whose name is a key of the alist renames replaced by a fresh symbol node of the new
   name, and with every binding instruction whose bound name is in the list drops removed
   from the sequence that holds it. A span is never invented: a renamed symbol keeps the
   span of the occurrence it replaces."
  (cond
    ((null node) (values node nil))
    ((not (ast-node-p node)) (values node nil))
    ((not (ir-node-list-p node))
     (let ((hit (and (eq :symbol (ast-node-kind node))
                     (assoc (ast-node-value node) renames :test #'string=))))
       (if hit
           (values (make-ast-node :symbol (cdr hit) (ast-node-span node)) t)
           (values node nil))))
    (t
     (let ((changed nil)
           (acc '()))
       (dolist (child (ir-children node))
         (cond
           ((and (ir-node-list-p child)
                 (let ((head (ir-head child)))
                   (and head (or (string= head "let") (string= head "const"))))
                 (let ((name (ssa-binding-bound-name child)))
                   (and name (member name drops :test #'string=) (> (length (ir-children child)) 2))))
            (setf changed t))
           (t
            (multiple-value-bind (new-child child-changed)
                (ssa-rename-walk child renames drops)
              (when child-changed (setf changed t))
              (push new-child acc)))))
       (if changed
           (values (opt-make-list-node (ast-node-kind node) (nreverse acc)
                                       (ast-node-span node))
                   t)
           (values node nil))))))

;;; -------------------------------------------------------------------------------------
;;; P5 global value numbering and common subexpression elimination (section 4.6)
;;; -------------------------------------------------------------------------------------

(defun ssa-cse-candidate-p (instr)
  "True when instr is a binding instruction whose value the value numbering of section
   4.6 may number: its result value exists, its effect metadata is strictly pure, and its
   right hand side applies a pure, non trapping typed opcode."
  (let ((node (ssa-instr-node instr))
        (result (ssa-instr-result instr)))
    (and result
         (ssa-binding-node-p node)
         (ssa-binding-pure-p instr)
         (not (ssa-binding-atom-rhs-p instr))
         (multiple-value-bind (opcode args) (ssa-rhs-opcode (ssa-binding-rhs node))
           (and opcode args (ssa-opcode-pure-p opcode))))))

(defun ssa-node-key (node refs vn)
  "The value numbering key of one operand node or right hand side node, or nil when the
   node reads a value the numbering cannot name. A literal is keyed by its type and its
   bits, a symbol by the value number of the ssa-value it reads, and a pure typed opcode
   by its head and the keys of its operands."
  (cond
    ((null node) nil)
    ((opt-int-literal-p node) (list :k (opt-int-type node) (opt-int-value node)))
    ((opt-bool-literal-p node) (list :k "bool" (if (opt-bool-value node) 1 0)))
    ((not (ast-node-p node)) nil)
    ((eq :symbol (ast-node-kind node))
     (let* ((value (ssa-ref-value node refs))
            (index (and value (ssa-value-index value))))
       (if (and (integerp index) (>= index 0) (< index (length vn)))
           (aref vn index)
           nil)))
    ((ir-node-list-p node)
     (multiple-value-bind (opcode args) (ssa-rhs-opcode node)
       (if (and opcode args (ssa-opcode-pure-p opcode))
           (let ((keys (mapcar (lambda (arg) (ssa-node-key arg refs vn)) args)))
             (if (every #'identity keys) (cons (list :op opcode) keys) nil))
           nil)))
    (t nil)))

(defun ssa-gvn-cse-key (instr vn)
  "The congruence key of one candidate instruction, or nil when its operands cannot be
   numbered. Two instructions are congruent when the keys agree, per section 4.6."
  (let* ((node (ssa-instr-node instr))
         (rhs (ssa-binding-rhs node))
         (refs (ssa-instr-operand-refs instr))
         (type-node (let ((kids (ir-children node)))
                      (and (= (length kids) 4) (third kids))))
         (type-text (ssa-type-text type-node))
         (operand-key (ssa-node-key rhs refs vn)))
    (when operand-key
      (list :cse type-text operand-key))))

(defun ssa-gvn-collect (sfn const)
  "The value numbering of sfn under the constant table const. Returns (values vn cse),
   where vn is the vector that maps one ssa-value index to the key of its congruence
   class, and cse is the ascending list of (later-name . earlier-name) pairs the pass
   proved congruent. A pair is recorded only when the earlier binding dominates the later
   one, so a value numbered before a store, a call, or a branch never reaches a path that
   did not compute it."
  (let* ((values (ssa-fn-values sfn))
         (n (length values))
         (blocks (ssa-fn-blocks sfn))
         (vn (make-array n :initial-element nil))
         (table '())
         (cse '()))
    ;; a value the constant table proves is keyed by its bits, and every other value is
    ;; keyed by its own index, which is unique
    (dotimes (i n)
      (let ((constant (aref const i)))
        (setf (aref vn i)
              (if constant
                  (list :k (or (opt-int-type constant) "bool")
                        (if (opt-int-literal-p constant)
                            (opt-int-value constant)
                            (if (opt-bool-value constant) 1 0)))
                  (list :v i)))))
    (dotimes (bi (length blocks))
      (dolist (instr (ssa-block-instrs (aref blocks bi)))
        (when (ssa-cse-candidate-p instr)
          (let* ((result (ssa-instr-result instr))
                 (index (ssa-value-index result))
                 (key (ssa-gvn-cse-key instr vn)))
            (when (and key (integerp index) (>= index 0) (< index n)
                       (null (aref const index)))
              (let* ((entry (assoc key table :test #'equal))
                     (hit (and entry
                               (find-if (lambda (candidate)
                                          (ssa-dominates-p sfn (second candidate) bi))
                                        (cdr entry)))))
                (if hit
                    (let ((later (ssa-binding-bound-name (ssa-instr-node instr)))
                          (earlier (third hit)))
                      (setf (aref vn index) (first hit))
                      (when (and later earlier (not (string= later earlier)))
                        (push (cons later earlier) cse)))
                    (let ((name (ssa-binding-bound-name (ssa-instr-node instr))))
                      (if entry
                          (setf (cdr entry)
                                (append (cdr entry) (list (list (aref vn index) bi name))))
                          (setf table
                                (append table
                                        (list (cons key
                                                    (list (list (aref vn index) bi name)))))))))))))))
    (values vn (nreverse cse))))

(defun ssa-gvn-fn (fn-node counters)
  "Global value numbering and common subexpression elimination of section 4.6 over one
   (ir-fn ...) node. A congruent later binding is redirected to the earlier binding and
   removed, and the fourth counter field counts one rewrite per redirected binding.
   Returns fn-node itself when the pass rewrote nothing. Never signals."
  (handler-case
      (if (not (and fn-node (ir-node-list-p fn-node) (equal "ir-fn" (ir-head fn-node))))
          fn-node
          (let* ((sfn (ssa-compute-dominance (ssa-build-fn-cfg fn-node)))
                 (const (ssa-propagate-const sfn))
                 (body-member (ssa-fn-member fn-node "body")))
            (multiple-value-bind (vn cse) (ssa-gvn-collect sfn const)
              (declare (ignore vn))
              (if (or (null cse) (null body-member))
                  fn-node
                  (let* ((renames cse)
                         (drops (mapcar #'car cse)))
                    (multiple-value-bind (kids changed)
                        (ssa-rename-walk body-member renames drops)
                      (if (not changed)
                          fn-node
                          (progn
                            (incf (fourth counters) (length cse))
                            (opt-rebuild
                             fn-node
                             (mapcar (lambda (kid)
                                       (if (eq kid body-member) kids kid))
                                     (ir-children fn-node)))))))))))
    (error () fn-node)))

;;; -------------------------------------------------------------------------------------
;;; P6 loop invariant code motion (section 4.7)
;;; -------------------------------------------------------------------------------------

(defun ssa-hoistable-binding-p (node)
  "True when node is one binding instruction of a loop body whose value the loop motion
   of section 4.7 may move: a simple binding whose right hand side is strictly pure and
   non trapping, so the move can neither create, remove, nor reorder a trap."
  (and (ir-node-list-p node)
       (let ((head (ir-head node)))
         (and head (string= head "let")))
       (let ((kids (ir-children node)))
         (and (= (length kids) 4)
              (not (ir-node-list-p (second kids)))
              (ir-symbol-name (second kids))
              (opt-pure-rhs-p (fourth kids))))))

(defun ssa-loop-bound-names (loop-node)
  "The names a loop binds: its loop variables and every name a binding instruction of its
   body binds, in encounter order."
  (let ((kids (ir-children loop-node))
        (acc '()))
    (when (and (> (length kids) 1) (ir-node-list-p (second kids)))
      (dolist (entry (ir-children (second kids)))
        (let ((name (and (ir-node-list-p entry) (ir-symbol-name (first (ir-children entry))))))
          (when name (push name acc)))))
    (dolist (instr (cddr kids) (nreverse acc))
      (setf acc (ssa-collect-bound-names instr acc)))))

(defun ssa-collect-bound-names (node acc)
  "The name every binding instruction inside node binds, consed onto acc in encounter
   order."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((not (ir-node-list-p node)) acc)
    (t
     (let ((head (ir-head node))
           (inner acc))
       (when (and head (or (string= head "let") (string= head "const")))
         (let ((name (ssa-binding-bound-name node)))
           (when name (setf inner (cons name inner))))
         (when (and (> (length (ir-children node)) 1)
                    (ir-node-list-p (second (ir-children node))))
           (dolist (entry (ir-children (second (ir-children node))))
             (let ((name (ssa-binding-bound-name entry)))
               (when name (setf inner (cons name inner)))))))
       (dolist (child (ir-children node) inner)
         (setf inner (ssa-collect-bound-names child inner)))))))

(defun ssa-licm-loop (loop-node counters)
  "Hoist the loop invariant pure bindings of one loop form into the sequence that holds
   it. Returns (values hoisted new-loop-node changed-p), where hoisted is the ascending
   list of binding instructions to place immediately before the loop form."
  (let* ((kids (ir-children loop-node))
         (body (cddr kids)))
    (if (or (null body) (< (length kids) 3))
        (values '() loop-node nil)
        (let ((bound (ssa-loop-bound-names loop-node))
              (hoisted '())
              (staying '()))
          (dolist (instr body)
            (let ((name (and (ssa-hoistable-binding-p instr)
                             (ir-symbol-name (second (ir-children instr))))))
              (if (and name
                       (not (intersect-names-p (opt-collect-names (fourth (ir-children instr)) '())
                                               bound)))
                  (progn
                    (setf bound (remove name bound :test #'string=))
                    (push instr hoisted))
                  (push instr staying))))
          (if (null hoisted)
              (values '() loop-node nil)
              (progn
                (incf (sixth counters) (length hoisted))
                (values (nreverse hoisted)
                        (opt-rebuild loop-node
                                     (append (subseq kids 0 2) (nreverse staying)))
                        t)))))))

(defun intersect-names-p (names bound)
  "True when one name of the list names is a member of the list bound."
  (dolist (name names nil)
    (when (member name bound :test #'string=)
      (return t))))

(defun ssa-licm-walk (node counters)
  "Rewrite node: every loop form inside it is transformed by ssa-licm-loop and the
   bindings it hoists are placed immediately before it in the sequence that holds it.
   Never signals and never reorders any other instruction."
  (if (not (ir-node-list-p node))
      node
      (let ((changed nil)
            (acc '()))
        (dolist (child (ir-children node))
          (if (and (ir-node-list-p child)
                   (let ((head (ir-head child))) (and head (string= head "loop"))))
              (multiple-value-bind (hoisted new-child loop-changed)
                  (handler-case (ssa-licm-loop child counters) (error () (values '() child nil)))
                (dolist (bind hoisted) (push bind acc))
                (push new-child acc)
                (when (or hoisted loop-changed) (setf changed t)))
              (let ((new-child (ssa-licm-walk child counters)))
                (when (not (eq new-child child)) (setf changed t))
                (push new-child acc))))
        (if changed
            (opt-make-list-node (ast-node-kind node) (nreverse acc) (ast-node-span node))
            node))))

(defun ssa-licm-fn (fn-node counters)
  "Loop invariant code motion of section 4.7 over one (ir-fn ...) node. Returns fn-node
   itself when the pass moved nothing. Never signals."
  (handler-case
      (if (not (and fn-node (ir-node-list-p fn-node) (equal "ir-fn" (ir-head fn-node))))
          fn-node
          (let ((body-member (ssa-fn-member fn-node "body")))
            (if (null body-member)
                fn-node
                (let ((new-body (ssa-licm-walk body-member counters)))
                  (if (eq new-body body-member)
                      fn-node
                      (opt-rebuild fn-node
                                   (mapcar (lambda (kid)
                                             (if (eq kid body-member) new-body kid))
                                           (ir-children fn-node))))))))
    (error () fn-node)))

;;; -------------------------------------------------------------------------------------
;;; P4 deterministic function inlining (section 4.5)
;;; -------------------------------------------------------------------------------------

(defparameter *opt-inline-max-body* 12
  "The largest callee body, counted in instructions, that an :O2 inliner opens up. The
   bound is the size cost model of docs/SSA_OPTIMIZER.md section 4.5 and keeps the frame
   of the caller inside a fixed budget.")

(defparameter *opt-inline-max-body-os* 4
  "The largest callee body, counted in instructions, that the :Os size guard of section
   2.2 lets the inliner open up. It is stricter than the :O2 bound, so a size build never
   grows a call site by more than the small inline it replaced.")

(defparameter *opt-inline-max-fn-size* 96
  "The largest caller body, counted in instructions, the inliner may grow to. A call site
   whose open up would pass this bound is refused and counted as a refusal, never as an
   error.")

(defparameter *opt-inline-max-params* 6
  "The largest parameter list a callee may have to stay eligible for inlining.")

(defparameter *opt-inline-max-locals* 16
  "The largest local list a callee may have to stay eligible for inlining.")

(defparameter *opt-inline-max-sites* 8
  "The largest number of call sites the inliner opens up inside one function in one
   round. The cap is fixed, so the inliner always terminates.")

(defun ssa-module-fn-alist (module)
  "The alist of function name to (ir-fn ...) node of one ir-module node, in declaration
   order."
  (let ((members (and (ir-node-list-p module) (ir-children module)))
        (acc '()))
    (dolist (member members (nreverse acc))
      (when (and (ir-node-list-p member) (equal "fns" (ir-head member)))
        (dolist (entry (rest (ir-children member)))
          (let ((name (ssa-fn-name-of entry)))
            (when name (push (cons name entry) acc))))))))

(defun ssa-callee-refs (node acc)
  "The list acc extended with the function names node calls directly or takes the address
   of, in encounter order."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((not (ir-node-list-p node)) acc)
    (t
     (let* ((head (ir-head node))
            (inner (if (and head (member head '("call" "fn-ref") :test #'string=))
                       (let ((name (ir-symbol-name (second (ir-children node)))))
                         (if name (cons name acc) acc))
                       acc)))
       (dolist (child (ir-children node) inner)
         (setf inner (ssa-callee-refs child inner)))))))

(defun ssa-fn-direct-callees (fn-node local-names)
  "The module-local names the function fn-node calls or takes the address of, in
   encounter order and without duplicates."
  (remove-duplicates
   (remove-if-not (lambda (name) (member name local-names :test #'string=))
                  (ssa-callee-refs fn-node '()))
   :test #'string= :from-end t))

(defun ssa-call-graph (module)
  "The call graph of one ir-module node as an alist of function name to the ascending
   list of module-local names that function calls or addresses."
  (let* ((fns (ssa-module-fn-alist module))
         (names (mapcar #'car fns)))
    (mapcar (lambda (entry)
              (cons (car entry) (ssa-fn-direct-callees (cdr entry) names)))
            fns)))

(defun ssa-reachable-names (graph start)
  "The set of function names reachable from start in the call graph graph, as a list of
   names in discovery order."
  (let ((seen '())
        (queue (list start)))
    (loop while queue do
      (let ((name (pop queue)))
        (unless (member name seen :test #'string=)
          (push name seen)
          (dolist (callee (cdr (assoc name graph :test #'string=)))
            (unless (member callee seen :test #'string=)
              (setf queue (append queue (list callee))))))))
    (nreverse seen)))

(defun ssa-recursive-names (module)
  "The names of the functions of module that lie on a cycle of the call graph, including
   a direct self call."
  (let ((graph (ssa-call-graph module))
        (acc '()))
    (dolist (entry graph (nreverse acc))
      (let ((name (car entry)))
        (when (member name (ssa-reachable-names graph name) :test #'string=)
          (when (member name (cdr entry) :test #'string=)
            (push name acc))
          (let ((indirect nil))
            (dolist (callee (cdr entry))
              (when (and (not (string= callee name))
                         (member name (ssa-reachable-names graph callee) :test #'string=))
                (setf indirect t)))
            (when indirect (push name acc))))))))

(defun ssa-effect-tags (fn-node)
  "The declared effect tags of one (ir-fn ...) node, or nil when the member is absent."
  (let ((kids (ssa-fn-member-kids fn-node "effects")))
    (and kids (mapcar #'ir-symbol-name (rest kids)))))

(defun ssa-count-heads (node head acc)
  "The count of occurrences of the instruction head inside node, plus acc."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((not (ir-node-list-p node)) acc)
    (t
     (let ((inner (if (equal head (ir-head node)) (1+ acc) acc)))
       (dolist (child (ir-children node) inner)
         (setf inner (ssa-count-heads child head inner)))))))

(defun ssa-single-return-p (fn-node)
  "True when the body of fn-node has exactly one return instruction, and that return is
   the last top-level instruction of the body. Such a body is the single entry, single
   exit region of docs/SSA_OPTIMIZER.md section 4.5."
  (let* ((body-member (ssa-fn-member fn-node "body"))
         (instrs (and body-member (rest (ir-children body-member))))
         (last-instr (car (last instrs))))
    (and instrs
         last-instr
         (ir-node-list-p last-instr)
         (equal "return" (ir-head last-instr))
         (= 1 (ssa-count-heads body-member "return" 0)))))

(defun ssa-inline-eligible-p (callee-fn recursive level)
  "True when the callee callee-fn may be opened up at a call site at level, per the
   eligibility rules of docs/SSA_OPTIMIZER.md section 4.5: a pure, non recursive,
   single exit function whose body and frame stay inside the deterministic caps."
  (and callee-fn
       (let* ((name (ssa-fn-name-of callee-fn))
              (effects (ssa-effect-tags callee-fn))
              (params (rest (ssa-fn-member-kids callee-fn "params")))
              (locals (rest (ssa-fn-member-kids callee-fn "locals")))
              (body (ssa-fn-body-instrs callee-fn))
              (limit (if (eq level :Os) *opt-inline-max-body-os* *opt-inline-max-body*)))
         (and name
              (not (member name recursive :test #'string=))
              effects
              (= 1 (length effects))
              (string= "pure" (first effects))
              (not (null body))
              (<= (length body) limit)
              (<= (length params) *opt-inline-max-params*)
              (<= (length locals) *opt-inline-max-locals*)
              (ssa-single-return-p callee-fn)
              (= 0 (ssa-count-heads callee-fn "fuel-tick" 0))
              (= 0 (ssa-count-heads callee-fn "call-indirect" 0))
              (= 0 (ssa-count-heads callee-fn "unreachable" 0))
              (= 0 (ssa-count-heads callee-fn "trap" 0))))))

(defun ssa-collect-local-decls (node acc)
  "The alist of bound name to declared type node for every binding inside node that
   carries an explicit type annotation, in encounter order."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((not (ir-node-list-p node)) acc)
    (t
     (let ((head (ir-head node))
           (kids (ir-children node))
           (inner acc))
       (cond
         ((and head (string= head "let") (= (length kids) 4)
               (not (ir-node-list-p (second kids))))
          (let ((name (ir-symbol-name (second kids))))
            (when name (setf inner (cons (cons name (third kids)) inner)))))
         ((and head (string= head "const") (= (length kids) 4))
          (let ((name (ir-symbol-name (second kids))))
            (when name (setf inner (cons (cons name (third kids)) inner)))))
         ((and head (string= head "let") (> (length kids) 1)
               (ir-node-list-p (second kids)))
          (dolist (entry (ir-children (second kids)))
            (let* ((parts (and (ir-node-list-p entry) (ir-children entry)))
                   (name (ir-symbol-name (first parts))))
              (when (and name (= (length parts) 3))
                (setf inner (cons (cons name (second parts)) inner)))))))
       (dolist (child kids inner)
         (setf inner (ssa-collect-local-decls child inner)))))))

(defun ssa-inline-site-call (instr)
  "When instr is a call instruction bound by a let form, the list (name type-node
   call-node) of that call site, and nil for every other instruction."
  (let ((kids (and (ir-node-list-p instr) (ir-children instr))))
    (when (and kids (equal "let" (ir-head instr)) (> (length kids) 2))
      (let* ((value-node (car (last kids)))
             (type-node (and (= (length kids) 4) (third kids)))
             (name (ir-symbol-name (second kids))))
        (when (and name
                   value-node
                   (ir-node-list-p value-node)
                   (equal "call" (ir-head value-node)))
          (list name type-node value-node))))))

(defun ssa-locals-entries (decls)
  "The (name type) member entries of the (name . type-node) alist decls, in order."
  (mapcar (lambda (decl)
            (make-ast-node :list
                           (list (make-ast-node :symbol (car decl) nil)
                                 (ssa-copy-node (cdr decl)))
                           nil))
          decls))

(defun ssa-inline-expand (site-name site-type call-node callee-fn prefix span)
  "The instruction list that replaces one call site, or nil when the call cannot be
   opened up. site-name and site-type name the result binding of the call, call-node is
   the (call name args ...) node, callee-fn is the eligible callee, prefix is the fresh
   name prefix of this site, and span is the span of the call instruction. Every name the
   callee binds is renamed, so no name of the caller is shadowed, and every argument node
   is copied, so no node is shared with the call site."
  (let* ((args (cddr (ir-children call-node)))
         (params (rest (ssa-fn-member-kids callee-fn "params")))
         (body-member (ssa-fn-member callee-fn "body"))
         (body (and body-member (rest (ir-children body-member))))
         (ret-instr (car (last body)))
         (ret-value (and ret-instr (second (ir-children ret-instr)))))
    (when (and (= (length args) (length params))
               ret-value
               body)
      (let* ((table '())
             (params-ok t))
        ;; the parameters take the argument atoms of the call site, in declaration order
        (loop for entry in params
              for arg in args
              do (let* ((parts (and (ir-node-list-p entry) (ir-children entry)))
                        (name (ir-symbol-name (first parts))))
                   (if name
                       (setf table (append table (list (cons name arg))))
                       (setf params-ok nil))))
        (when params-ok
          ;; every name the callee body binds becomes a fresh name of this site
          (dolist (name (ssa-collect-bound-names body-member '()))
            (setf table (append table
                                (list (cons name
                                            (make-ast-node :symbol
                                                           (concatenate 'string prefix name)
                                                           span))))))
          (let* ((new-ret (ssa-subst-walk ret-value table))
                 (type-node (or site-type
                                (let ((kids (ssa-fn-member-kids callee-fn "ret")))
                                  (and kids (second kids)))))
                 (result-binding
                  (make-ast-node
                   :list
                   (if type-node
                       (list (make-ast-node :symbol "let" span)
                             (make-ast-node :symbol site-name span)
                             (ssa-copy-node type-node)
                             new-ret)
                       (list (make-ast-node :symbol "let" span)
                             (make-ast-node :symbol site-name span)
                             new-ret))
                   span))
                 (copies (mapcar (lambda (instr) (ssa-subst-walk instr table))
                                 (butlast body))))
            (append copies (list result-binding))))))))

(defun ssa-inline-walk (node state level fn-alist recursive)
  "Open up every eligible call site inside the list node node, at any nesting depth of the
   instruction sequences it holds. state is the mutable list whose four fields are the
   site counter, the remaining size budget, the local declarations the open ups added, and
   the change flag. Returns node itself when nothing was opened up. Never signals."
  (if (not (ir-node-list-p node))
      node
      (let ((changed nil)
            (acc '()))
        (dolist (child (ir-children node))
          (let* ((spec (ssa-inline-site-call child))
                 (callee (and spec
                              (assoc (ir-symbol-name (second (ir-children (third spec))))
                                     fn-alist
                                     :test #'string=)))
                 (callee-fn (and callee (cdr callee)))
                 (size (and callee-fn (length (ssa-fn-body-instrs callee-fn)))))
            (if (and spec
                     callee-fn
                     (< (first state) *opt-inline-max-sites*)
                     (ssa-inline-eligible-p callee-fn recursive level)
                     (<= size (second state)))
                (let* ((prefix (format nil "__drg_inl~D_" (first state)))
                       (expansion (ssa-inline-expand (first spec) (second spec)
                                                     (third spec) callee-fn prefix
                                                     (ir-span child))))
                  (if expansion
                      (progn
                        (setf changed t
                              (fourth state) t)
                        (incf (first state))
                        (decf (second state) size)
                        (dolist (new-instr expansion) (push new-instr acc))
                        (dolist (decl (ssa-collect-local-decls callee-fn '()))
                          (when (cdr decl)
                            (push (cons (concatenate 'string prefix (car decl))
                                        (cdr decl))
                                  (third state)))))
                      (push child acc)))
                (let ((new-child (ssa-inline-walk child state level fn-alist recursive)))
                  (when (not (eq new-child child))
                    (setf changed t
                          (fourth state) t))
                  (push new-child acc)))))
        (if changed
            (opt-make-list-node (ast-node-kind node) (nreverse acc) (ast-node-span node))
            node))))

(defun ssa-inline-fn (fn-node counters level fn-alist recursive)
  "Open up every eligible call site of one (ir-fn ...) node with the deterministic size,
   depth, and frame caps of section 4.5, at any nesting depth of the body. Returns
   fn-node itself when the pass opened up nothing. Never signals."
  (handler-case
      (if (not (and fn-node (ir-node-list-p fn-node) (equal "ir-fn" (ir-head fn-node))))
          fn-node
          (let* ((body-member (ssa-fn-member fn-node "body"))
                 (instrs (and body-member (rest (ir-children body-member))))
                 (state (list 0
                              (- *opt-inline-max-fn-size* (length instrs))
                              '()
                              nil)))
            (if (null body-member)
                fn-node
                (let ((new-body (ssa-inline-walk body-member state level fn-alist recursive)))
                  (if (not (fourth state))
                      fn-node
                      (let* ((locals-member (ssa-fn-member fn-node "locals"))
                             (new-locals (if (or (null (third state)) (null locals-member))
                                             locals-member
                                             (opt-rebuild
                                              locals-member
                                              (append (ir-children locals-member)
                                                      (ssa-locals-entries
                                                       (nreverse (third state)))))))
                             (fn-children
                              (mapcar (lambda (kid)
                                        (cond
                                          ((eq kid body-member) new-body)
                                          ((eq kid locals-member) (or new-locals kid))
                                          (t kid)))
                                      (ir-children fn-node))))
                        (incf (fifth counters) (first state))
                        (opt-rebuild fn-node fn-children)))))))
    (error () fn-node)))

;;; -------------------------------------------------------------------------------------
;;; P7 unreachable function elimination (section 4.8)
;;; -------------------------------------------------------------------------------------

(defun ssa-module-member (module head)
  "The first member of one ir-module node headed by head, or nil."
  (find-if (lambda (kid) (and (ir-node-list-p kid) (equal head (ir-head kid))))
           (ir-children module)))

(defun ssa-exported-names (module)
  "Every name the exports member of module exports, in declaration order."
  (let ((member (ssa-module-member module "exports"))
        (acc '()))
    (when member
      (dolist (entry (rest (ir-children member)) (nreverse acc))
        (let ((name (cond
                      ((ir-symbol-name entry) (ir-symbol-name entry))
                      ((ir-node-list-p entry) (ir-symbol-name (first (ir-children entry))))
                      (t nil))))
          (when name (push name acc)))))))

(defun ssa-collect-all-symbols (node acc)
  "The list acc extended with every symbol name node mentions, in encounter order."
  (cond
    ((null node) acc)
    ((not (ast-node-p node)) acc)
    ((not (ir-node-list-p node))
     (if (eq :symbol (ast-node-kind node))
         (cons (ast-node-value node) acc)
         acc))
    (t
     (let ((inner acc))
       (dolist (child (ir-children node) inner)
         (setf inner (ssa-collect-all-symbols child inner)))))))

(defun ssa-ufe-roots (module fns)
  "The root function names of the unreachable function elimination of section 4.8: every
   exported name, every module function a member other than fns names, every runtime entry
   point of the __drg_ namespace, and, when the module contains a call-indirect, every
   function, because the target of an indirect call is not statically known."
  (let ((names (mapcar #'car fns))
        (indirect (> (ssa-count-heads module "call-indirect" 0) 0))
        (acc '()))
    (when indirect
      (setf acc (append names acc)))
    (dolist (name (ssa-exported-names module))
      (push name acc))
    (dolist (member (ir-children module))
      (when (and (ir-node-list-p member) (not (equal "fns" (ir-head member))))
        (dolist (symbol (ssa-collect-all-symbols member '()))
          (when (member symbol names :test #'string=)
            (push symbol acc)))))
    (dolist (name names)
      (when (and (>= (length name) 6) (string= "__drg_" name :end1 6 :end2 6))
        (push name acc)))
    (remove-duplicates acc :test #'string= :from-end t)))

(defun ssa-eliminate-unreachable-fns (module)
  "Remove every function of the fns member of module that no root of section 4.8 reaches
   directly or through the call graph. Returns (values new-module removed-count), where
   new-module is module itself when nothing was removed. The surviving functions keep
   their declaration order, no global is renumbered, and no other member is touched."
  (handler-case
      (if (not (and (ir-node-list-p module) (equal "ir-module" (ir-head module))))
          (values module 0)
          (let* ((fns (ssa-module-fn-alist module))
                 (fns-member (ssa-module-member module "fns")))
            (if (or (null fns) (null fns-member))
                (values module 0)
                (let* ((graph (ssa-call-graph module))
                       (roots (ssa-ufe-roots module fns))
                       (reachable '()))
                  (dolist (name roots)
                    (when (member name (mapcar #'car fns) :test #'string=)
                      (setf reachable (union reachable (ssa-reachable-names graph name)
                                             :test #'string=))))
                  (let* ((kept (remove-if-not (lambda (entry)
                                                (member (car entry) reachable :test #'string=))
                                              fns))
                         (removed (- (length fns) (length kept))))
                    (if (zerop removed)
                        (values module 0)
                        (let ((new-member
                               (opt-rebuild
                                fns-member
                                (cons (first (ir-children fns-member))
                                      (mapcar #'cdr kept)))))
                          (values (opt-rebuild
                                   module
                                   (mapcar (lambda (kid)
                                             (if (eq kid fns-member) new-member kid))
                                           (ir-children module)))
                                  removed))))))))
    (error () (values module 0))))

;;; -------------------------------------------------------------------------------------
;;; The level pipeline of section 4.1
;;; -------------------------------------------------------------------------------------

(defun ssa-optimize-fn-at (fn-node counters level fn-alist recursive)
  "Run one round of the SSA passes of section 4.1 over one function: the inlining of
   section 4.5, the value numbering of section 4.6, and the loop motion of section 4.7 at
   an optimizing level above :O1, and the copy and constant propagation with the dead
   pure elimination of section 4.3 and 4.8 at every optimizing level. Never signals."
  (let ((fn fn-node))
    (when (and (member level '(:O2 :Os))
               (ir-node-list-p fn)
               (equal "ir-fn" (ir-head fn)))
      (setf fn (ssa-inline-fn fn counters level fn-alist recursive))
      (setf fn (ssa-gvn-fn fn counters))
      (setf fn (ssa-licm-fn fn counters)))
    (ssa-optimize-fn-node fn counters)))

(defun ssa-optimize-fns-at (member counters level fn-alist recursive)
  "Rewrite every ir-fn declaration of one (fns ...) member with one round of the SSA
   passes."
  (let ((kids (ir-children member)))
    (if (null kids)
        member
        (opt-rebuild member
                     (cons (first kids)
                           (mapcar (lambda (entry)
                                     (if (and (ir-node-list-p entry)
                                              (equal "ir-fn" (ir-head entry)))
                                         (ssa-optimize-fn-at entry counters level
                                                             fn-alist recursive)
                                         entry))
                                   (rest kids)))))))

(defun ssa-optimize-module-at (node counters level)
  "Run one round of the SSA passes of section 4.1 over one ir-module node."
  (if (and (ir-node-list-p node) (equal "ir-module" (ir-head node)))
      (let ((fn-alist (ssa-module-fn-alist node))
            (recursive (ssa-recursive-names node)))
        (opt-rebuild node
                     (mapcar (lambda (member)
                               (if (and (ir-node-list-p member)
                                        (equal "fns" (ir-head member)))
                                   (ssa-optimize-fns-at member counters level
                                                        fn-alist recursive)
                                   member))
                             (ir-children node))))
      node))

(declaim (ftype (function (t &key (:level t)) (values t t)) optimize-ir-bce-escape)
         (ftype (function (t &optional t) t) opt-empty-report-plist))

(defun ssa-pipeline-stats (folded branches dce passes rounds ssa-dce gvn inlined licm ufe
                           &optional (bce-elided-constant 0) (bce-elided-range 0)
                                     (bce-kept 0) (escape-promoted 0)
                                     (escape-promoted-bytes 0) (escape-fallback 0))
  "The statistics record of one pipeline run, in one fixed key order."
  (list :folded folded :branches branches :dce dce :passes passes
        :ssa-rounds rounds :ssa-dce ssa-dce
        :gvn gvn :inlined inlined :licm licm :ufe ufe
        :bce-elided-constant bce-elided-constant
        :bce-elided-range bce-elided-range
        :bce-kept bce-kept
        :escape-promoted escape-promoted
        :escape-promoted-bytes escape-promoted-bytes
        :escape-fallback escape-fallback))

(defun optimize-ir-pipeline-with-report (node &key (level :O0))
  "Optimize one Core IR module node with the pipeline of docs/SSA_OPTIMIZER.md section 4
   and the BCE/escape passes of docs/BCE_ESCAPE.md (#190).

   Returns (values optimized-node stats-plist report-plist). :O0 is the strict identity:
   it returns node itself unchanged, with all stats and report counters zero."
  (let ((effective (or level :O0)))
    (cond
      ((null node)
       (values node
               (ssa-pipeline-stats 0 0 0 0 0 0 0 0 0 0)
               (opt-empty-report-plist :O0 nil)))
      ((eq effective :O0)
       (values node
               (ssa-pipeline-stats 0 0 0 0 0 0 0 0 0 0)
               (opt-empty-report-plist :O0 node)))
      (t
       (multiple-value-bind (rewritten stats) (optimize-ir-module node :level 1)
         (let ((current rewritten)
               (rounds 0)
               (ssa-dce 0)
               (gvn 0)
               (inlined 0)
               (licm 0)
               (ufe 0)
               (done nil))
           (loop while (and (not done) (< rounds *opt-max-passes*)) do
             (let* ((counters (list 0 0 0 0 0 0))
                    (next (ssa-optimize-module-at current counters effective)))
               (incf rounds)
               (if (zerop (+ (first counters) (third counters) (fourth counters)
                             (fifth counters) (sixth counters)))
                   (setf done t)
                   (progn
                     (incf ssa-dce (third counters))
                     (incf gvn (fourth counters))
                     (incf inlined (fifth counters))
                     (incf licm (sixth counters))
                     (setf current next)))))
           (when (member effective '(:O2 :Os))
             (multiple-value-bind (next removed) (ssa-eliminate-unreachable-fns current)
               (when (> removed 0)
                 (setf current next)
                 (incf ufe removed))))
           ;; Run BCE (at :O1/:O2/:Os) and escape promotion (at :O2/:Os), guarded by
           ;; check-ir-module inside optimize-ir-bce-escape.
           (multiple-value-bind (after-be report)
               (optimize-ir-bce-escape current :level effective)
             (let ((final (if (check-ir-module after-be) after-be nil)))
               (if (null final)
                   (values node
                           (ssa-pipeline-stats 0 0 0 0 0 0 0 0 0 0)
                           (opt-empty-report-plist effective node))
                   (let ((bce (getf report :bce))
                         (esc (getf report :escape)))
                     (values final
                             (ssa-pipeline-stats (getf stats :folded)
                                                 (getf stats :branches)
                                                 (getf stats :dce)
                                                 (getf stats :passes)
                                                 rounds ssa-dce gvn inlined licm ufe
                                                 (or (getf bce :elided-constant) 0)
                                                 (or (getf bce :elided-range) 0)
                                                 (or (getf bce :kept) 0)
                                                 (or (getf esc :promoted) 0)
                                                 (or (getf esc :promoted-bytes) 0)
                                                 (or (getf esc :fallback) 0))
                             report)))))))))))

(defun optimize-ir-pipeline (node &key (level :O0))
  "Optimize one Core IR module node with the pipeline of docs/SSA_OPTIMIZER.md section 4 at
   the optimization level of section 2.2, including BCE and escape analysis (#190).

   LEVEL is one of the four keywords :O0, :O1, :O2, or :Os. Returns (values node stats).
   :O0 is the pure identity of section 2.2: it returns node itself, unchanged, and reports
   every counter as zero."
  (multiple-value-bind (optimized stats report)
      (optimize-ir-pipeline-with-report node :level level)
    (declare (ignore report))
    (values optimized stats)))
