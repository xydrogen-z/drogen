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
;;;   (def-macro name (param ...) body)                   declare a single clause macro
;;;   (def-macro name (param ...) (rule (pat tmpl) ...))  declare a multi clause macro
;;;   (name arg ...)                      invoke a declared macro
;;;   (call-macro name arg ...)           invoke a macro, reporting DRG-E2001 when unknown
;;;   (expand-macro name arg ...)         alias of call-macro
;;;
;;; A (def-macro ...) declaration is registered in the module macro table and stripped
;;; from the expanded output. A multi clause declaration carries one or more
;;; (pattern template) pairs, tried in written order; the first pattern that matches the
;;; invocation form (name arg ...) wins, and a declaration whose patterns all fail is
;;; reported as DRG-E2001 with reason no-matching-rule. Pattern slots, template holes,
;;; and their rendering follow section 2.3 of docs/MACROS.md. Template bodies may use two
;;; built-ins:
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
;;;   DRG-E2001  unknown macro, or no rule of the macro matches the invocation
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
  (depth 1 :type integer)
  (span nil)
  (before "" :type string)
  (after "" :type string)
  (marks-added '()))

(defstruct macro-rule
  "One (pattern template) clause of a multi clause macro declaration."
  (pattern nil)
  (template nil))

(defstruct macro-definition
  "A macro registered by one (def-macro ...) declaration.
   BODY holds the single template of a legacy (def-macro name (param ...) body)
   declaration. RULES holds the clauses of a (def-macro name (param ...) (rule ...))
   declaration, in written order, and is nil for a legacy declaration."
  (name "" :type string)
  (params '())
  (body nil)
  (rules '())
  (rule-form-p nil))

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

(defun rule-form-p (body)
  "True when BODY is a (rule (pattern template) ...) clause list."
  (and (node-list-p body)
       (equal (node-symbol-name (first (node-children body))) "rule")))

(defun rule-clause-list (body)
  "The (pattern template) clauses of a (rule (pattern template) ...) body.
   Returns nil when BODY is not a rule form, so the caller keeps the legacy single
   template declaration. A clause that is not a list of exactly two nodes is dropped,
   so a declaration with no well formed clause matches no invocation."
  (when (rule-form-p body)
    (let ((clauses '()))
      (dolist (clause (rest (node-children body)))
        (when (and (node-list-p clause)
                   (= (length (node-children clause)) 2))
          (push (make-macro-rule :pattern (first (node-children clause))
                                 :template (second (node-children clause)))
                clauses)))
      (nreverse clauses))))

(defun register-macro-form (state node)
  "Register NODE in the module macro table when it is a (def-macro ...) declaration.
   The first declaration of a name wins."
  (when (def-macro-form-p node)
    (let* ((children (ast-node-value node))
           (name (node-symbol-name (second children)))
           (params (param-name-list (third children)))
           (body (fourth children))
           (rules (rule-clause-list body)))
      (when (and name body (null (find-macro state name)))
        (setf (macro-expansion-state-macros state)
              (append (macro-expansion-state-macros state)
                      (list (if (rule-form-p body)
                                (make-macro-definition :name name
                                                       :params params
                                                       :rules rules
                                                       :rule-form-p t)
                                (make-macro-definition :name name
                                                       :params params
                                                       :body body))))))))
  state)

;;; -------------------------------------------------------------------------------------
;;; Pattern matching
;;;
;;; A pattern is matched structurally against the invocation form (name arg ...). A
;;; symbol written in the pattern that is listed in the macro parameters is a pattern
;;; variable and binds the matched node; every other pattern node is a literal that must
;;; match the invocation node structurally. Matching never mutates its input and never
;;; consults anything outside its arguments, so rule selection is deterministic.
;;; -------------------------------------------------------------------------------------

(defun node-kind (node)
  "The AST kind of NODE, or NIL when NODE is not a node."
  (and node (ast-node-kind node)))

(defun nodes-equal-p (a b)
  "Structural equality of the AST nodes A and B, ignoring spans."
  (cond
    ((and (null a) (null b)) t)
    ((or (null a) (null b)) nil)
    ((not (eq (ast-node-kind a) (ast-node-kind b))) nil)
    ((member (ast-node-kind a) '(:list :bracket-list) :test #'eq)
     (let ((left (ast-node-value a))
           (right (ast-node-value b)))
       (and (= (length left) (length right))
            (every #'nodes-equal-p left right))))
    (t (equal (ast-node-value a) (ast-node-value b)))))

(defun match-pattern (pattern node params bindings)
  "Match the pattern PATTERN against the invocation NODE.
   PARAMS is the macro parameter list and BINDINGS the alist of bindings collected so
   far. Returns two values: true when the pattern matches, and the extended binding alist.
   A pattern variable bound twice must bind structurally equal nodes."
  (cond
    ((null pattern) (values (null node) bindings))
    ((eq (node-kind pattern) :symbol)
     (let ((name (node-symbol-name pattern)))
       (cond
         ((null name) (values nil nil))
         ((member name params :test #'string=)
          (let ((existing (assoc name bindings :test #'string=)))
            (cond
              (existing
               (if (nodes-equal-p (cdr existing) node)
                   (values t bindings)
                   (values nil nil)))
              ((null node) (values nil nil))
              (t (values t (append bindings (list (cons name node))))))))
         (t (values (and (eq (node-kind node) :symbol)
                         (equal (node-symbol-name node) name))
                    bindings)))))
    ((member (node-kind pattern) '(:list :bracket-list) :test #'eq)
     (let ((pattern-kids (node-children pattern))
           (node-kids (node-children node))
           (current bindings)
           (ok t))
       (cond
         ((not (eq (node-kind node) (node-kind pattern))) (values nil nil))
         ((/= (length pattern-kids) (length node-kids)) (values nil nil))
         (t
          (mapc (lambda (pattern-child node-child)
                  (when ok
                    (multiple-value-bind (matched extended)
                        (match-pattern pattern-child node-child params current)
                      (if matched
                          (setf current extended)
                          (setf ok nil)))))
                pattern-kids
                node-kids)
          (if ok
              (values t current)
              (values nil nil))))))
    (t (values (nodes-equal-p pattern node) bindings))))

(defun select-rule (def node)
  "The first rule of the multi clause macro DEF whose pattern matches NODE.
   Returns two values: the macro-rule, or nil when no rule matches, and its bindings."
  (when (macro-definition-rule-form-p def)
    (dolist (rule (macro-definition-rules def))
      (multiple-value-bind (matched bindings)
          (match-pattern (macro-rule-pattern rule) node
                         (macro-definition-params def) '())
        (when matched
          (return-from select-rule (values rule bindings))))))
  nil)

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

(defun instantiate-template (state def node arg-alist invocation-id bindings counter)
  "Instantiate the template NODE of macro DEF for one invocation.
   ARG-ALIST is the alist from parameter name to the caller node bound by the pattern,
   BINDINGS the template introduced binding names, and COUNTER a one element list
   holding the per invocation (gensym) counter."
  (let ((kind (ast-node-kind node)))
    (cond
      ((eq kind :symbol)
       (let* ((name (if (stringp (ast-node-value node)) (ast-node-value node) ""))
              (parameter (member name (macro-definition-params def) :test #'string=))
              (binding (assoc name arg-alist :test #'string=)))
         (cond
           (binding (cdr binding))
           (parameter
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
                                     (instantiate-template state def child arg-alist
                                                           invocation-id bindings counter))
                                   children)
                           (ast-node-span node))))))
      (t node))))

(defun positional-arg-alist (def args)
  "The parameter bindings of a legacy declaration: parameter N is bound to ARGS[N].
   A parameter with no argument stays unbound, so instantiation reports it with
   DRG-E2003 unsubstituted-parameter exactly as before rule clauses existed."
  (let ((alist '())
        (index 0))
    (dolist (param (macro-definition-params def) (nreverse alist))
      (when (< index (length args))
        (push (cons param (nth index args)) alist))
      (setf index (+ index 1)))))

;;; -------------------------------------------------------------------------------------
;;; Expansion
;;; -------------------------------------------------------------------------------------

(declaim (ftype (function (t t t) t) expand-node))

(defun emit-no-matching-rule-diagnostic (state macro-name node)
  "Record DRG-E2001 with reason no-matching-rule for a multi clause macro invocation."
  (emit-expander-diagnostic
   state "DRG-E2001" node
   :expected (format nil "an invocation matching one rule of ~A" macro-name)
   :found macro-name
   :message (format nil "Macro ~A has no rule whose pattern matches ~A."
                    macro-name (print-node node))))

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
       (multiple-value-bind (template arg-alist)
           (if (macro-definition-rule-form-p def)
               (multiple-value-bind (rule bindings) (select-rule def node)
                 (if rule
                     (values (macro-rule-template rule) bindings)
                     (progn (emit-no-matching-rule-diagnostic state macro-name node)
                            (values nil nil))))
               (values (macro-definition-body def)
                       (positional-arg-alist def args)))
         (if (null template)
             node
             (let* ((invocation-id (+ (macro-expansion-state-invocation-count state) 1))
                    (step-id (+ (macro-expansion-state-step-count state) 1))
                    (bindings (collect-template-bindings template '()))
                    (counter (list 0))
                    (replacement nil))
               (setf (macro-expansion-state-invocation-count state) invocation-id)
               (setf (macro-expansion-state-step-count state) step-id)
               (setf replacement
                     (instantiate-template state def template
                                           arg-alist invocation-id bindings counter))
               (push (make-expansion-step :step-id step-id
                                          :macro macro-name
                                          :invocation-id invocation-id
                                          :depth depth
                                          :span (ast-node-span node)
                                          :before (print-node node)
                                          :after (print-node replacement)
                                          :marks-added (list (format nil "m#~D"
                                                                     invocation-id)))
                     (macro-expansion-state-trace state))
               (expand-node state replacement (+ depth 1)))))))))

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

;;; -------------------------------------------------------------------------------------
;;; Expansion trace serialization (docs/MACROS.md section 5)
;;;
;;; The trace document is a pure function of the recorded steps, the module name, and
;;; the presence of expander diagnostics. The JSON document of section 5.1 and the
;;; S-expression mirror of section 5.2 carry the same members in the same order, so a
;;; consumer can convert one into the other without loss.
;;; -------------------------------------------------------------------------------------

(defun trace-module-name (nodes)
  "The module name declared by the (module ...) or (ir-module ...) form among NODES.
   Returns the empty string when NODES declares no module form."
  (dolist (node nodes "")
    (when (eq (ast-node-kind node) :list)
      (let* ((children (node-children node))
             (head (node-symbol-name (first children))))
        (when (and head (member head '("module" "ir-module") :test #'string=))
          (let ((name (node-symbol-name (second children))))
            (when name (return-from trace-module-name name))))))))

(defun expansion-step-node (step)
  "The value tree node of one expansion step, with members in the documented order."
  (json-object
   (cons "step_id" (expansion-step-step-id step))
   (cons "macro" (expansion-step-macro step))
   (cons "invocation_id" (expansion-step-invocation-id step))
   (cons "depth" (expansion-step-depth step))
   (cons "span" (span-node (expansion-step-span step)))
   (cons "before" (or (expansion-step-before step) ""))
   (cons "after" (or (expansion-step-after step) ""))
   (cons "marks_added" (cons :array (mapcar (lambda (mark) (or mark ""))
                                            (expansion-step-marks-added step))))))

(defun expansion-trace-node (trace module diagnostics)
  "The envelope node of an expansion trace, with the status derived from DIAGNOSTICS."
  (json-object
   (cons "schema_version" "0.1")
   (cons "module" (or module ""))
   (cons "status" (json-bare (if diagnostics "error" "ok")))
   (cons "steps" (cons :array (mapcar #'expansion-step-node trace)))))

(defun format-expansion-trace-json (trace &key (module "") (diagnostics '()))
  "Serialize TRACE as the canonical v0.1 JSON envelope of docs/MACROS.md section 5.1.
   MODULE is the module name and DIAGNOSTICS the expander diagnostics; status is error
   when any diagnostic is present and ok otherwise. The result is a string with two
   space indentation, newline line endings, and one trailing newline."
  (with-output-to-string (out)
    (write-json-value (expansion-trace-node trace module diagnostics) 0 out)
    (terpri out)))

(defun write-trace-marks-sexp (marks stream)
  "Write MARKS, the marks added by one expansion step, as an S-expression list."
  (write-char #\( stream)
  (loop for mark in marks
        for first-p = t then nil
        do (unless first-p (write-char #\Space stream))
           (write-sexp-string (or mark "") stream))
  (write-char #\) stream))

(defun write-trace-sexp-step (step column stream)
  "Write one step of the S-expression trace. Its opening paren sits at COLUMN and every
   member form after the first starts on its own line at COLUMN + 1."
  (let ((writers
          (list
           (lambda ()
             (format stream "(step-id ~D)" (expansion-step-step-id step)))
           (lambda ()
             (write-string "(macro " stream)
             (write-sexp-string (or (expansion-step-macro step) "") stream)
             (write-char #\) stream))
           (lambda ()
             (format stream "(invocation-id ~D)"
                     (expansion-step-invocation-id step)))
           (lambda ()
             (format stream "(depth ~D)" (expansion-step-depth step)))
           (lambda ()
             (write-sexp-span (expansion-step-span step) (+ column 1) stream))
           (lambda ()
             (write-string "(before " stream)
             (write-sexp-string (or (expansion-step-before step) "") stream)
             (write-char #\) stream))
           (lambda ()
             (write-string "(after " stream)
             (write-sexp-string (or (expansion-step-after step) "") stream)
             (write-char #\) stream))
           (lambda ()
             (write-string "(marks-added " stream)
             (write-trace-marks-sexp (expansion-step-marks-added step) stream)
             (write-char #\) stream)))))
    (write-char #\( stream)
    (loop for writer in writers
          for first-p = t then nil
          do (unless first-p
               (terpri stream)
               (write-spaces stream (+ column 1)))
             (funcall writer))
    (write-char #\) stream)))

(defun format-expansion-trace-sexp (trace &key (module "") (diagnostics '()))
  "Serialize TRACE as the canonical v0.1 S-expression mirror of
   docs/MACROS.md section 5.2. The arguments behave exactly as in
   format-expansion-trace-json, and the result is readable by the Drogen reader."
  (with-output-to-string (out)
    (write-string "(macro-trace" out)
    (terpri out)
    (write-spaces out 2)
    (write-string "(schema-version \"0.1\")" out)
    (terpri out)
    (write-spaces out 2)
    (write-string "(module " out)
    (write-sexp-string (or module "") out)
    (write-char #\) out)
    (terpri out)
    (write-spaces out 2)
    (format out "(status ~A)" (if diagnostics "error" "ok"))
    (terpri out)
    (write-spaces out 2)
    (write-string "(steps" out)
    (dolist (step trace)
      (terpri out)
      (write-spaces out 4)
      (write-trace-sexp-step step 4 out))
    (write-char #\) out)
    (write-char #\) out)
    (terpri out)))
