;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic hygienic macro expander (issue #24).
;;;
;;; The expander maps a module AST produced by the reader to an expanded module AST plus
;;; a machine readable expansion trace and the structured diagnostics of the expansion
;;; stage. It is a pure compile time function of its input: the only state it carries is
;;; the monotonic invocation counter, the monotonic step counter, and the expansion depth.
;;;
;;; Surface forms understood by this version:
;;;
;;;   (def-macro name (param ...) body)   declare a macro for the rest of the module
;;;   (name arg ...)                      invoke a declared macro
;;;   (call-macro name arg ...)           invoke a macro, reporting DRG-E2001 when unknown
;;;   (expand-macro name arg ...)         alias of call-macro
;;;
;;; A (def-macro ...) declaration is registered in the module macro table and stripped
;;; from the expanded output. Template bodies may use two built-ins:
;;;
;;;   (gensym)                            a fresh symbol g<N>__m<invocation-id>
;;;   (unhygienic name)                   reserved marker, always rejected with DRG-E2003
;;;
;;; Hygiene: every identifier written inside a macro template that names a binding the
;;; template introduces is renamed to name__m<invocation-id>, where <invocation-id> comes
;;; from a counter that starts at 1 for every module. Caller arguments are substituted
;;; unchanged, so a caller variable can never be captured by a template binding.
;;;
;;; Diagnostics of stage "expander":
;;;
;;;   DRG-E2001  unknown macro
;;;   DRG-E2002  expansion depth or step limit exceeded
;;;   DRG-E2003  hygiene violation

;;; -------------------------------------------------------------------------------------
;;; Limits and data types
;;; -------------------------------------------------------------------------------------

(defparameter *default-max-macro-depth* 64
  "Default maximum nesting depth of recursive macro expansion below one top level form.")

(defparameter *default-max-macro-steps* 4096
  "Default maximum number of recorded expansion steps for one module.")

(defstruct expansion-step
  "One recorded macro expansion step of the expansion trace."
  (step-id 0 :type integer)
  (macro "" :type string)
  (invocation-id 0 :type integer)
  (span nil)
  (before "" :type string)
  (after "" :type string)
  (marks-added '()))

(defstruct macro-definition
  "A macro registered by one (def-macro ...) declaration."
  (name "" :type string)
  (params '())
  (body nil))

(defstruct (macro-expansion-state
             (:constructor make-expansion-state
                 (&key (max-depth *default-max-macro-depth*)
                       (max-steps *default-max-macro-steps*))))
  (macros '())
  (trace '())
  (diagnostics '())
  (step-count 0 :type integer)
  (invocation-count 0 :type integer)
  (max-depth 64 :type integer)
  (max-steps 4096 :type integer)
  (aborted nil))

;;; -------------------------------------------------------------------------------------
;;; AST helpers
;;; -------------------------------------------------------------------------------------

(defun node-symbol-name (node)
  "The symbol name of NODE, or NIL when NODE is not a symbol node."
  (when (and node
             (eq (ast-node-kind node) :symbol)
             (stringp (ast-node-value node)))
    (ast-node-value node)))

(defun node-list-p (node)
  (and node (member (ast-node-kind node) '(:list :bracket-list) :test #'eq)))

(defun node-children (node)
  (if (node-list-p node)
      (ast-node-value node)
      '()))

;;; -------------------------------------------------------------------------------------
;;; Diagnostics
;;; -------------------------------------------------------------------------------------

(defun emit-expander-diagnostic (state code node &key expected found (message ""))
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "expander"
                         :span (if node (ast-node-span node) nil)
                         :expected expected
                         :found found
                         :message message)
        (macro-expansion-state-diagnostics state))
  state)

(defun emit-limit-diagnostic (state limit-name limit-value observed node)
  "Record DRG-E2002 and stop all further expansion of the module."
  (setf (macro-expansion-state-aborted state) t)
  (emit-expander-diagnostic
   state "DRG-E2002" node
   :expected limit-name
   :found (format nil "~D" observed)
   :message (format nil "Macro expansion exceeded ~A: ~D is above the limit ~D."
                    limit-name observed limit-value)))

(defun emit-unknown-macro-diagnostic (state name node)
  (emit-expander-diagnostic
   state "DRG-E2001" node
   :expected "a declared macro"
   :found name
   :message (format nil "Unknown macro ~A: no (def-macro ~A ...) declaration is in scope."
                    name name)))

(defun emit-hygiene-diagnostic (state macro-name invocation-id identifier kind node)
  (emit-expander-diagnostic
   state "DRG-E2003" node
   :expected "a hygienic macro template"
   :found identifier
   :message (format nil "Macro ~A invocation ~D attempted an unhygienic capture of ~A (~A)."
                    macro-name invocation-id identifier kind)))

;;; -------------------------------------------------------------------------------------
;;; Macro table
;;; -------------------------------------------------------------------------------------

(defun find-macro (state name)
  (and name
       (find name
             (macro-expansion-state-macros state)
             :key #'macro-definition-name
             :test #'string=)))

(defun def-macro-form-p (node)
  (and (eq (ast-node-kind node) :list)
       (let ((children (node-children node)))
         (and (>= (length children) 3)
              (equal (node-symbol-name (first children)) "def-macro")))))

(defun param-name-list (node)
  (when (node-list-p node)
    (let ((names '()))
      (dolist (child (ast-node-value node))
        (let ((name (node-symbol-name child)))
          (when name (push name names))))
      (nreverse names))))

(defun register-macro-form (state node)
  "Register NODE in the module macro table when it is a (def-macro ...) declaration.
   The first declaration of a name wins."
  (when (def-macro-form-p node)
    (let* ((children (ast-node-value node))
           (name (node-symbol-name (second children)))
           (params (param-name-list (third children)))
           (body (fourth children)))
      (when (and name body (null (find-macro state name)))
        (setf (macro-expansion-state-macros state)
              (append (macro-expansion-state-macros state)
                      (list (make-macro-definition :name name
                                                   :params params
                                                   :body body)))))))
  state)

;;; -------------------------------------------------------------------------------------
;;; Template instantiation
;;; -------------------------------------------------------------------------------------

(defun template-let-form-p (children)
  (and (consp children)
       (>= (length children) 2)
       (equal (node-symbol-name (first children)) "let")))

(defun collect-let-binding-names (clauses acc)
  (when (node-list-p clauses)
    (dolist (clause (ast-node-value clauses))
      (when (node-list-p clause)
        (let ((name (node-symbol-name (first (ast-node-value clause)))))
          (when (and name (not (member name acc :test #'string=)))
            (push name acc))))))
  acc)

(defun collect-template-bindings (node acc)
  "Collect the identifiers that a macro template introduces as lexical bindings.
   In this version only (let (clause ...) body) introduces bindings."
  (if (node-list-p node)
      (let ((children (ast-node-value node)))
        (when (template-let-form-p children)
          (setf acc (collect-let-binding-names (second children) acc)))
        (dolist (child children)
          (setf acc (collect-template-bindings child acc)))
        acc)
      acc))

(defun instantiate-template (state def node args invocation-id bindings counter)
  "Instantiate the template NODE of macro DEF for one invocation.
   ARGS are the caller argument nodes, BINDINGS the template introduced binding names, and
   COUNTER a one element list holding the per invocation (gensym) counter."
  (let ((kind (ast-node-kind node)))
    (cond
      ((eq kind :symbol)
       (let* ((name (if (stringp (ast-node-value node)) (ast-node-value node) ""))
              (position (position name (macro-definition-params def) :test #'string=)))
         (cond
           ((and position (< position (length args)))
            (nth position args))
           (position
            (emit-hygiene-diagnostic state (macro-definition-name def) invocation-id
                                     name "unsubstituted-parameter" node)
            node)
           ((member name bindings :test #'string=)
            (make-ast-node :symbol
                           (concatenate 'string name "__m" (format nil "~D" invocation-id))
                           (ast-node-span node)))
           (t node))))
      ((member kind '(:list :bracket-list) :test #'eq)
       (let* ((children (ast-node-value node))
              (head (node-symbol-name (first children))))
         (cond
           ((and head (null (rest children)) (string= head "gensym"))
            (let ((index (car counter)))
              (setf (car counter) (+ index 1))
              (make-ast-node :symbol
                             (format nil "g~D__m~D" index invocation-id)
                             (ast-node-span node))))
           ((and head (string= head "unhygienic"))
            (emit-hygiene-diagnostic state (macro-definition-name def) invocation-id
                                     (if (rest children)
                                         (print-node (second children))
                                         "?")
                                     "template-binds-caller-name" node)
            node)
           (t
            (make-ast-node kind
                           (mapcar (lambda (child)
                                     (instantiate-template state def child args
                                                           invocation-id bindings counter))
                                   children)
                           (ast-node-span node))))))
      (t node))))

;;; -------------------------------------------------------------------------------------
;;; Expansion
;;; -------------------------------------------------------------------------------------

(declaim (ftype (function (t t t) t) expand-node))

(defun expand-macro-invocation (state node depth macro-name args)
  "Expand the invocation NODE of macro MACRO-NAME with argument nodes ARGS.
   Returns the expanded replacement, or NODE itself when a limit stopped the expansion."
  (let ((def (find-macro state macro-name)))
    (cond
      ((null def)
       (emit-unknown-macro-diagnostic state macro-name node)
       node)
      ((> depth (macro-expansion-state-max-depth state))
       (emit-limit-diagnostic state "max-depth"
                              (macro-expansion-state-max-depth state)
                              depth node)
       node)
      ((>= (macro-expansion-state-step-count state)
           (macro-expansion-state-max-steps state))
       (emit-limit-diagnostic state "max-steps"
                              (macro-expansion-state-max-steps state)
                              (+ (macro-expansion-state-step-count state) 1)
                              node)
       node)
      (t
       (let* ((invocation-id (+ (macro-expansion-state-invocation-count state) 1))
              (step-id (+ (macro-expansion-state-step-count state) 1))
              (bindings (collect-template-bindings (macro-definition-body def) '()))
              (counter (list 0))
              (replacement nil))
         (setf (macro-expansion-state-invocation-count state) invocation-id)
         (setf (macro-expansion-state-step-count state) step-id)
         (setf replacement
               (instantiate-template state def (macro-definition-body def)
                                     args invocation-id bindings counter))
         (push (make-expansion-step :step-id step-id
                                    :macro macro-name
                                    :invocation-id invocation-id
                                    :span (ast-node-span node)
                                    :before (print-node node)
                                    :after (print-node replacement)
                                    :marks-added (list (format nil "m#~D" invocation-id)))
               (macro-expansion-state-trace state))
         (expand-node state replacement (+ depth 1)))))))

(defun expand-explicit-invocation (state node depth head-name)
  "Expand (HEAD-NAME macro-name arg ...) where HEAD-NAME is call-macro or expand-macro."
  (let* ((children (ast-node-value node))
         (rest-args (rest children))
         (name-node (first rest-args))
         (name (node-symbol-name name-node)))
    (cond
      ((null name)
       (emit-expander-diagnostic
        state "DRG-E2001" node
        :expected "a declared macro"
        :found (if name-node (print-node name-node) head-name)
        :message (format nil "~A requires a symbol naming a declared macro." head-name))
       node)
      ((null (find-macro state name))
       (emit-unknown-macro-diagnostic state name node)
       node)
      (t (expand-macro-invocation state node depth name (rest rest-args))))))

(defun walk-children (state node depth)
  "Expand the children of NODE left to right and rebuild NODE when anything changed."
  (let ((kind (ast-node-kind node)))
    (if (member kind '(:list :bracket-list) :test #'eq)
        (let* ((children (ast-node-value node))
               (expanded (mapcar (lambda (child) (expand-node state child depth)) children)))
          (if (equal expanded children)
              node
              (make-ast-node kind expanded (ast-node-span node))))
        node)))

(defun expand-node (state node depth)
  "Expand NODE at expansion depth DEPTH, outer first and left to right."
  (cond
    ((macro-expansion-state-aborted state) node)
    ((not (eq (ast-node-kind node) :list)) (walk-children state node depth))
    (t
     (let* ((children (ast-node-value node))
            (head-name (node-symbol-name (first children))))
       (cond
         ((null head-name)
          (walk-children state node depth))
         ((member head-name '("call-macro" "expand-macro") :test #'string=)
          (expand-explicit-invocation state node depth head-name))
         ((find-macro state head-name)
          (expand-macro-invocation state node depth head-name (rest children)))
         (t (walk-children state node depth)))))))

;;; -------------------------------------------------------------------------------------
;;; Public entry points
;;; -------------------------------------------------------------------------------------

(defun expand-module (nodes
                      &key (max-depth *default-max-macro-depth*)
                           (max-steps *default-max-macro-steps*))
  "Expand every macro invocation of the module AST NODES.
   Returns three values: the expanded nodes, the expansion trace as a list of
   expansion-step records, and the expander diagnostics."
  (let ((state (make-expansion-state :max-depth max-depth :max-steps max-steps))
        (expanded '()))
    (dolist (node nodes)
      (register-macro-form state node))
    (dolist (node nodes)
      (unless (def-macro-form-p node)
        (push (expand-node state node 1) expanded)))
    (values (nreverse expanded)
            (nreverse (macro-expansion-state-trace state))
            (nreverse (macro-expansion-state-diagnostics state)))))

(defun expand-source (source
                      &key (file "<input>")
                           (max-depth *default-max-macro-depth*)
                           (max-steps *default-max-macro-steps*))
  "Read SOURCE and expand its macro invocations.
   Returns three values: the expanded nodes, the expansion trace, and the diagnostics of
   the reader followed by the diagnostics of the expander."
  (multiple-value-bind (nodes read-diagnostics)
      (read-source source :file file)
    (multiple-value-bind (expanded trace expander-diagnostics)
        (expand-module nodes :max-depth max-depth :max-steps max-steps)
      (values expanded trace (append read-diagnostics expander-diagnostics)))))
