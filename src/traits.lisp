;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Explicit traits and bounded generics (issue #173).
;;;
;;; An impl declaration attaches functions to one named type of the declaring module:
;;;
;;;   (def-trait eq
;;;     (eq? (self t that t) -> bool ! (pure))
;;;     (neq? (self t that t) -> bool ! (pure)))
;;;
;;;   (def-impl eq i64
;;;     (def-fn eq? ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64-eq self that))
;;;     (def-fn neq? ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64-ne self that)))
;;;
;;; A `def-trait` names a trait and a list of type parameters in square brackets. In the
;;; intended use that list has length one and names the backing type of the trait, which is
;;; the receiver type `Self` in other notations; a trait whose parameter list is empty
;;; describes a property of a type that has no receiver, and a trait with more than one
;;; parameter is permitted but its method signatures MUST name every parameter. Each member
;;; of the body is a method signature of the shape `(name (param type) ...) -> type ! effects`.
;;; A method signature MUST declare its effect set explicitly; an omitted effect set is
;;; `DRG-E3003`.
;;;
;;; A trait declaration MUST NOT contain a method body. A method name repeated inside one
;;; trait, or a trait whose name collides with another declaration of the module, is
;;; `DRG-E3003`.
;;;
;;; A `def-impl` names a trait, a type expression, and the concrete `def-fn` definitions that
;;; implement the trait's methods for that type. The implementer type MUST be a concrete type
;;; of the module: a scalar type name of docs/SPEC.md section 3.1, or a `def-struct` or
;;; `def-enum` name the module declares. `def-impl` on a type parameter, on an unknown type,
;;; or on a type of another module that the module does not own is `DRG-E3003`; the ownership
;;; rule is the orphan rule of section 3.1.
;;;
;;; Every method signature of the trait MUST have exactly one matching `def-fn` in the impl,
;;; with the same arity, the same parameter types after substituting the impl type, and the
;;; same return type and effects. A missing method, an extra method, a mismatched signature,
;;; or a mismatched effect set is `DRG-E3003`. An impl MAY include a `def-fn` that is not a
;;; method of the trait only if the trait declares that name; there are no private helper
;;; methods in an impl.
;;;
;;; Impls are ordered by the compiler. The order in which impls appear in the source MUST NOT
;;; affect the emitted program.
;;;
;;; Qualified method calls `(Trait/method ...)` are rewritten to the mangled name
;;; `trait__type__method`, so the lowerer, the checker, and both backends see one ordinary
;;; call instruction and one ordinary ir-fn record.
;;;
;;; A module that declares no trait, impl, or bound is returned node for node, so its
;;; emitted artifact stays byte identical.

;;; -------------------------------------------------------------------------------------
;;;; Diagnostics and small helpers
;;;; -------------------------------------------------------------------------------------

(defparameter *traits-diagnostics* nil
  "The diagnostics of the traits run in progress, most recent first.")

(defparameter *traits-stage* "traits"
  "The stage name of the traits pass. docs/DIAGNOSTICS.md section 4.6.3 registers it next
   to the stage of the associated function pass.")

(defparameter *traits-max-instantiations* 512
  "The ceiling on the number of trait specializations one module may require.")

(defparameter *traits-primitive-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
  "The primitive type names of docs/SPEC.md section 3.1. The pass keeps its own copy so it
   stays loadable before src/lower/lower.lisp.")

(defparameter *traits-reserved-members*
'("module" "version" "exports" "imports" "def-type" "def-const" "def-global" "def-fn"
  "def-test" "def-struct" "def-enum" "def-array" "def-extern" "def-macro" "def-impl"
  "let" "if" "match" "loop" "recur" "do" "try" "defer" "global-set"
  "pre" "post" "invariant"
  "fn" "tuple" "struct" "enum" "slice" "array" "opt" "res"
  "impl" "self"
  "unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes"
  "macro" "mac" "closure" "pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe")
  "The symbols a member of an impl declaration MUST NOT be named with. It is the reserved
   table of docs/SPEC.md section 4.1 plus the two symbols this facility reserves, impl and
   self, and the effect tag names.")

(defvar *traits-silent* nil
  "True while the pass collects the trait elaboration of the module without reporting
   diagnostics, so one rejected call never produces two identical records.")

(defparameter *traits-effect-tags*
'("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe")
  "The effect tag names accepted in a surface effect set.")

;;; -------------------------------------------------------------------------------------
;;;; Tra member structures
;;;; -------------------------------------------------------------------------------------

(defstruct traits-member
  "One member of a trait: its name, its parameter list, its return type, its effects, and its surface node."
  (name "" :type string)
  (params '() :type list)
  (return-type "" :type string)
  (effects '() :type list)
  (node nil))

(defstruct traits-context
  "The state of one traits elaboration run."
  (types (make-hash-table :test #'equal) :type hash-table)
  (declared-types (make-hash-table :test #'equal) :type hash-table)
  (member-sets (make-hash-table :test #'equal) :type hash-table)
  (members (make-hash-table :test #'equal) :type hash-table)
  (impl-seen nil)
  (aborted nil))

;;; -------------------------------------------------------------------------------------
;;;; Diagnostics
;;;; -------------------------------------------------------------------------------------

(defun traits-diag (node code &key expected found (message "") repair-hint)
  "Record one diagnostic of stage traits at NODE and return nil."
  (unless *traits-silent*
    (push (make-diagnostic :severity :error
                           :code code
                           :stage *traits-stage*
                           :span (and node (ast-node-p node) (ast-node-span node))
                           :expected expected
                           :found found
                           :message message
                           :repair-hint repair-hint)
          *traits-diagnostics*))
  nil)

(defun traits-describe (node)
  "A short deterministic description of NODE, for the found field of a diagnostic."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((node-symbol-name node) (format nil "symbol ~A" (node-symbol-name node)))
    ((node-list-p node)
     (format nil "list headed by ~A"
             (or (node-symbol-name (first (node-children node))) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun traits-bracket-p (node)
  "True when NODE is a square bracket list."
  (and node (eq (ast-node-kind node) :bracket-list)))

(defun traits-bracket-names (bracket)
  "The (values names ok) of a bracket list of bare type names."
  (if (not (traits-bracket-p bracket))
      (values nil nil)
      (let ((names '())
            (ok t))
        (dolist (child (node-children bracket))
          (let ((name (node-symbol-name child)))
            (if name (push name names) (setf ok nil))))
        (values (nreverse names) (and ok (not (null names)))))))

(defun traits-slash-count (text)
  "The number of qualifier separators of the symbol name TEXT."
  (count #\/ text))

(defun traits-mangle (trait-name type-name member-name)
  "The Core IR name of the member MEMBER-NAME of the target type TYPE-NAME for the trait TRAIT-NAME."
  (format nil "~A~A~A" trait-name #\_ type-name #\_ member-name))

(defun traits-sorted-name-list (names)
  "NAMES sorted lexicographically, as the expected field of DRG-E* diagnostics requires."
  (sort (copy-list names) #'string<))

(defun traits-prefix-p (prefix text)
  "True when TEXT starts with PREFIX."
  (and (stringp text)
       (stringp prefix)
       (>= (length text) (length prefix))
       (string= prefix text :end1 (length prefix) :end2 (length prefix))))

;;; -------------------------------------------------------------------------------------
;;;; Types of the qualifier namespace
;;;; -------------------------------------------------------------------------------------

(defun traits-type-receiver (context type-name)
  "The receiver type name of the target TYPE-NAME, or nil when TYPE-NAME is not a type of
   the qualifier namespace of docs/SPEC.md section 3.1."
  (gethash type-name (traits-context-types context)))

;;; -------------------------------------------------------------------------------------
;;;; Trait declaration parsing
;;;; -------------------------------------------------------------------------------------

(defun traits-trait-decl-p (node)
  "True when NODE is a surface (def-trait Name ([t]) member ...) declaration."
  (and (node-list-p node)
       (equal "def-trait" (assoc-member-head node))))

(defun traits-parse-trait-methods (body)
  "The (values methods ok) of the body of a def-trait. METHODS is a list of traits-member.
   OK is nil when any method signature is malformed."
  (when (not (node-list-p body))
    (values nil nil))
  (let ((methods '())
        (ok t))
    (dolist (member body)
      (when (not (node-list-p member))
        (setf ok nil) (push (make-traits-member) methods) (continue))
      (let* ((kids (node-children member))
             (name-node (second kids))
             (name (and name-node (node-symbol-name name-node)))
             (param-parts-node (third kids))
             (params (traits-parse-params param-parts-node))
             (return-type-node (fourth kids))
             (return-type (and return-type-node (node-symbol-name return-type-node)))
             (effects-node (fifth kids))
             (effects (traits-parse-effects effects-node)))
        (when (or (null name) (null return-type) (null effects))
          (setf ok nil))
        (when ok
          (push (make-traits-member
                 :name name
                 :params params
                 :return-type return-type
                 :effects effects
                 :node member)
                methods)))))
    (values (nreverse methods) ok)))

(defun traits-parse-params (node)
  "The (values params ok) of the parameter list NODE. PARAMS is nil for a member that takes
   no parameter, which is a valid associated function, and OK is nil for a parameter list
   that is not a list of (name type) pairs."
  (if (not (node-list-p node))
      (values nil nil)
      (let ((pairs '())
            (ok t))
        (dolist (entry (node-children node))
          (let ((parts (traits-parse-param-parts entry)))
            (if parts (push parts pairs) (setf ok nil))))
        (values (and ok (nreverse pairs)) ok))))

(defun traits-parse-param-parts (node)
  "The (name type) string of one (name type) parameter, or nil when NODE is not one."
  (when (node-list-p node)
    (let ((kids (node-children node)))
      (when (= (length kids) 2)
        (let ((name (node-symbol-name (first kids)))
              (type (node-symbol-name (second kids))))
          (when (and name type)
            (list name type)))))))

(defun traits-parse-effects (node)
  "The list of effect tag names from NODE, or nil after a diagnostic.
   Signals DRG-E3003 for missing or unknown effect tags."
  (when (and node (node-list-p node))
    (let ((entries (node-children node)))
      (when (equal "effects" (node-symbol-name (first entries)))
        (setf entries (rest entries)))
      (if (null entries)
          (progn
            (traits-diag node "DRG-E3003"
                         :expected "at least one effect tag"
                         :found "an empty effect set"
                         :message "A method signature must declare an effect set."
                         :repair-hint "write (pure) for the effect set")
            '())
          (let ((tags '())
                (ok t))
            (dolist (tag-node entries)
              (let ((name (node-symbol-name tag-node)))
                (cond
                  ((null name)
                   (traits-diag tag-node "DRG-E3003"
                                :expected "an effect tag"
                                :found (traits-describe tag-node)
                                :message "An effect set entry must be a bare effect tag."
                                :code "DRG-E3003")
                   (setf ok nil))
                  ((not (member name *traits-effect-tags* :test #'string=))
                   (traits-diag tag-node "DRG-E3003"
                                :expected *traits-effect-tags*
                                :found name
                                :message (format nil "Unknown effect tag ~A." name)
                                :code "DRG-E3003")
                   (setf ok nil))
                  (t (push name tags)))))
            (and ok (nreverse tags)))))))

;;; -------------------------------------------------------------------------------------
;;;; Trait implementation parsing
;;;; -------------------------------------------------------------------------------------

(defun traits-impl-form-p (node)
  "True when NODE is a surface (impl Type (def-fn ...) ...) declaration."
  (and (node-list-p node)
       (equal "impl" (node-symbol-name (first (node-children node))))))

(defun traits-parse-impl (node context)
  "Validate one (impl Trait type (def-fn ...) ...) declaration NODE and register its members."
  (let* ((kids (node-children node))
         (trait-name (node-symbol-name (second kids)))
         (target-type (node-symbol-name (third kids)))
         (members (cddr kids)))
    (setf (traits-context-impl-seen context) t)
    (cond
      ((null trait-name)
       (traits-diag (second kids) "DRG-E3003"
                    :expected "a trait name"
                    :found (traits-describe (second kids))
                    :message "A def-impl declaration must name its trait with one symbol."
                    :repair-hint "write (def-impl Trait Type (def-fn ...))"))
      ((not (traits-type-receiver context target-type))
       (traits-diag (third kids) "DRG-E3003"
                    :expected "a primitive type name, or a struct, enum, or type alias this module declares"
                    :found target-type
                    :message (format nil "The impl target ~A is not a type the module owns." target-type)
                    :repair-hint "target a primitive type name or a type this module declares"))
      (t
       (let ((receiver (traits-type-receiver context target-type)))
         (dolist (member members)
           (if (equal "def-fn" (node-symbol-name (first (node-children member))))
               (traits-register-member trait-name receiver member context)
               (traits-diag member "DRG-E8003"
                          :expected "a (def-fn ...) member"
                          :found (or (node-symbol-name (first (node-children member)))
                                     (traits-describe member))
                          :message (format nil "The def-impl declaration of ~A holds a member that is not a def-fn." trait-name)
                          :repair-hint "write every member as a (def-fn ...) declaration"))))))))

(defun traits-register-member (trait-name receiver node context)
  "Validate one member NODE of the impl set of TRAIT-NAME and register it in CONTEXT."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (params-node (third kids))
         (params (traits-parse-params params-node))
         (return-type-node (fourth kids))
         (return-type (and return-type-node (node-symbol-name return-type-node)))
         (effects-node (fifth kids))
         (effects (traits-parse-effects effects-node)))
    (cond
      ((null name)
       (traits-diag name-node "DRG-E3003"
                    :expected "a member name symbol"
                    :found (traits-describe name-node)
                    :message (format nil "A member of the trait ~A must name itself with a symbol." trait-name)
                    :repair-hint "write (def-fn name ((self T)) -> T ! (pure) body)"))
      ((member name *traits-reserved-members* :test #'string=)
       (traits-diag name-node "DRG-E3003"
                    :expected "a member name that is not a reserved symbol"
                    :found name
                    :message (format nil "The member ~A of ~A is a reserved symbol of the language." name trait-name)
                    :repair-hint "rename the member with a name that is not in the reserved table"))
      (t
       (let* ((existing (traits-find-member context trait-name name))
              (member (make-traits-member
                        :name name
                        :params params
                        :return-type return-type
                        :effects effects
                        :node node)))
         (cond
          (existing
           (traits-diag name-node "DRG-E3003"
                        :expected "unique declaration"
                        :found (format nil "~A/~A and ~A/~A" trait-name name trait-name name)
                        :message (format nil "The type ~A declares the member ~A twice." trait-name name)
                        :repair-hint "rename one of the two members"))
          ((and params (not (params-equal existing params)))
           (traits-diag params-node "DRG-E3003"
                        :expected (format nil "~A parameter list matching ~A"
                                          (length (traits-member-params existing))
                                          (traits-describe-params existing))
                        :found (traits-describe-params member)
                        :message (format nil "The member ~A of ~A has a parameter list that does not match the impl type." name trait-name)
                        :repair-hint "write ((self ~A) for a method" receiver))
          ((and (not (return-type-equal existing return-type)))
           (traits-diag return-type-node "DRG-E3003"
                        :expected (format nil "return type ~A matching ~A"
                                          (traits-member-return-type existing))
                        :found (or return-type "no return type")
                        :message (format nil "The member ~A of ~A has a return type that does not match." name trait-name)
                        :repair-hint "match the return type of the trait signature"))
          ((and (not (effects-equal existing effects)))
           (traits-diag effects-node "DRG-E3003"
                        :expected (format nil "effect set ~A matching ~A"
                                          (traits-member-effects existing))
                        :found (traits-describe-effects effects)
                        :message (format nil "The member ~A of ~A has an effect set that does not match." name trait-name)
                        :repair-hint "match the effect set of the trait signature"))
          (t
           (setf (gethash trait-name (traits-context-member-sets context))
                 (append (gethash trait-name (traits-context-member-sets context))
                         (list member)))
           (setf (gethash (traits-mangle trait-name name)
                          (traits-context-members context))
                 member)
           member)))))))

(defun traits-params-equal (params1 params2)
  "True when PARAMS1 and PARAMS2 have the same types after substituting the impl type."
  (and (= (length params1) (length params2))
       (every (lambda (p1 p2) (string= (second p1) (second p2)))
              params1 params2)))

(defun traits-return-type-equal (rt1 rt2)
  "True when RETURN-TYPE1 and RETURN-TYPE2 are equal."
  (and (string= rt1 rt2) (not (or (null rt1) (null rt2)))))

(defun traits-effects-equal (eff1 eff2)
  "True when EFF1 and EFF2 are the same set of effect tags."
  (and (= (length eff1) (length eff2))
       (every (lambda (e1 e2) (string= e1 e2)) (remove e1 eff2 :test #'string=) eff1)))

(defun traits-describe-params (member)
  "A description of the parameter list of MEMBER."
  (format nil "~{~A ~A~}" (mapcar #'car (traits-member-params member))))

(defun traits-describe-effects (effects)
  "A description of the effect list of MEMBER."
  (format nil "~{~A ~}" effects))

(defun traits-find-member (context trait-name member-name)
  "The member of the impl set of TRAIT-NAME, or nil."
  (let ((set (traits-member-set context trait-name)))
    (find-if (lambda (m) (string= member-name (traits-member-name m))) set)))

(defun traits-member-set (context trait-name)
  "The impl set of TRAIT-NAME in CONTEXT, or nil when the trait has no impl declaration."
  (gethash trait-name (traits-context-member-sets context)))

;;; -------------------------------------------------------------------------------------
;;;; Qualified call resolution
;;;; -------------------------------------------------------------------------------------

(defun traits-resolve-member-call (node context trait-name member-name args)
  "Resolve one Trait/member call. Returns (values new-head-name remaining-args) or nil
   after a diagnostic."
  (let ((member (traits-find-member context trait-name member-name)))
    (cond
      ((null member)
       (traits-diag node "DRG-E3003"
                    :expected (format nil "~A/method of ~A" trait-name member-name)
                    :found "no such method"
                    :message (format nil "The trait ~A has no method ~A." trait-name member-name)
                    :repair-hint (format nil "declare ~A/~A in an impl declaration of a type this module owns" trait-name member-name))
       nil)
      ((traits-member-params member)
       (multiple-value-bind (type-names ok) (traits-bracket-names (first args))
         (cond
           ((not ok)
            (traits-diag (first args) "DRG-E3003"
                         :expected "a bracket list of type names"
                         :found (traits-describe (first args))
                         :message (format nil "The type arguments of ~A/method must be a non empty bracket list of type names." member-name trait-name)
                         :repair-hint "write [i32] or [i64]"))
           ((/= (length type-names) (length (traits-member-params member)))
            (traits-diag node "DRG-E3003"
                         :expected (format nil "~D type arguments: ~{~A~^ ~}"
                                           (length (traits-member-params member))
                                           (traits-describe-params member))
                         :found (format nil "~D type arguments: ~{~A~^ ~}"
                                        (length type-names) type-names)
                         :message (format nil "The generic member ~A takes ~D type arguments, not ~D."
                                          member-name (length (traits-member-params member))
                                          (length type-names))
                         :repair-hint "list one distinct concrete type per type parameter")
           (t
            (let ((mangled (traits-mangle trait-name type-names member-name)))
              (values mangled (rest args)))))))
      (t
       (values (traits-mangle trait-name "?" member-name) args)))))

(defun traits-resolve-qualified (node context head args)
  "Resolve the qualified call head HEAD of NODE. Returns (values new-head-name
   remaining-args) or nil after a diagnostic."
  (let ((parts (traits-split head #\/)))
    (cond
      ((= (length parts) 2)
       (let ((trait-name (first parts))
             (member-name (second parts)))
         (cond
           ((traits-type-receiver context trait-name)
            (traits-resolve-member-call node context trait-name member-name args))
           (t
            (traits-diag node "DRG-E3003"
                         :expected "a trait name that this module knows about"
                         :found trait-name
                         :message (format nil "The qualifier ~A of the qualified call ~A names no trait." trait-name head)
                         :repair-hint "qualify the call with a trait this module declares"
                         nil))))
      ((= (length parts) 3)
       (let* ((alias (first parts))
              (type-name (second parts))
              (member-name (third parts)))
         (cond
           ((not (traits-import-alias-p context alias))
            (traits-diag node "DRG-E3001"
                         :expected "an import alias of this module"
                         :found alias
                         :message (format nil "The qualifier ~A of the qualified call ~A names no imported module."
                                          alias head)
                         nil))
           (t
            (let ((mangled (traits-mangle type-name alias member-name)))
              (values mangled args))))))
      (t (values nil args)))))

(defun traits-split (text separator)
  "The list of segments of TEXT between every SEPARATOR character."
  (let ((segments '())
        (start 0))
    (loop
      for position = (position separator text :start start)
      do (if position
             (progn (push (subseq text start position) segments)
                    (setf start (1+ position)))
             (return (nverse (cons (subseq text start) segments)))))))

(defun traits-import-alias-p (context name)
  "True when NAME is an import alias of the calling module."
  (not (null (member name (traits-context-import-aliases context) :test #'string=))))

;;; -------------------------------------------------------------------------------------
;;;; Qualified call rewriting
;;;; -------------------------------------------------------------------------------------

(defun traits-rewrite-call (node context)
  "Rewrite the qualified call NODE into one call of the mangled Core IR name, or return
   NODE unchanged when the call belongs to the multi-module loader."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (args (rest kids)))
    (multiple-value-bind (new-head remaining) (traits-resolve-qualified node context head args)
      (if (null new-head)
          (make-ast-node (ast-node-kind node)
                         (cons (first kids)
                               (mapcar (lambda (arg) (traits-rewrite-node arg context)) args))
                         (ast-node-span node))
          (make-ast-node (ast-node-kind node)
                         (cons (make-ast-node :symbol new-head (ast-node-span (first kids)))
                               (mapcar (lambda (arg) (traits-rewrite-node arg context))
                                       remaining))
                         (ast-node-span node))))))

(defun traits-rewrite-node (node context)
  "NODE with every qualified trait call rewritten to the Core IR name of its member."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    (t
     (let ((head (node-symbol-name (first (node-children node)))))
       (if (traits-qualified-head-p head)
           (traits-rewrite-call node context)
           (make-ast-node (ast-node-kind node)
                          (mapcar (lambda (child) (traits-rewrite-node child context))
                                  (node-children node))
                          (ast-node-span node)))))))

(defun traits-qualified-head-p (head)
  "True when the symbol name HEAD holds a qualifier separator."
  (and (stringp head) (> (traits-slash-count head) 0)))

;;; -------------------------------------------------------------------------------------
;;;; Generic member instantiations
;;;; -------------------------------------------------------------------------------------

(defun traits-member-instantiate (member type-names mangled)
  "The def-fn node of the specialization of MEMBER at TYPE-NAMES, named MANGLED."
  (let* ((node (traits-member-node member))
         (kids (node-children node))
         (name-node (second kids))
         (rest (if (traits-member-type-params member) (cddr kids) (cddr kids)))
         (type-params (traits-member-type-params member))
         (substitutions '()))
    (loop for param in type-params
          for value in type-names
          do (push (cons param value) substitutions))
    (make-ast-node :list
                   (cons (first kids)
                         (cons (make-ast-node :symbol mangled (ast-node-span name-node))
                               (mapcar (lambda (kid)
                                         (traits-generics-subst-node kid substitutions))
                                       rest)))
                   (ast-node-span node))))

(defun traits-generics-subst-node (node substitutions)
  "NODE with every type parameter of SUBSTITUTIONS replaced by its concrete type name."
  (cond
    ((null node) node)
    ((eq (ast-node-kind node) :symbol)
     (let ((replacement (cdr (assoc (ast-node-value node) substitutions :test #'string=))))
       (if replacement
           (make-ast-node :symbol replacement (ast-node-span node))
           node)))
    ((node-list-p node)
     (let* ((children (node-children node))
            (keep-head (and (eq (ast-node-kind node) :list)
                            (not (null (node-symbol-name (first children))))))
       (rewritten (mapcar (lambda (child)
                          (traits-generics-subst-node child substitutions))
                        (if keep-head (rest children) children)))
       (make-ast-node (ast-node-kind node)
                      (if keep-head
                          (cons (first children) rewritten)
                          rewritten)
                      (ast-node-span node))))
    (t node)))

;;; -------------------------------------------------------------------------------------
;;;; Scanning and rewriting the module
;;;; -------------------------------------------------------------------------------------

(defun traits-scan-node (node context)
  "Visit every qualified call of NODE and resolve it, enqueueing trait lookups."
  (when (node-list-p node)
    (let ((head (node-symbol-name (first (node-children node)))))
      (when (traits-qualified-head-p head)
        (traits-resolve-qualified node context head (rest (node-children node)))))
    (dolist (child (node-children node))
      (traits-scan-node child context))))

(defun traits-expand (context)
  "Instantiate every pending request of CONTEXT to the fixpoint, in lexicographic order
   of the mangled names so the order of the call sites never leaks into the output."
  (loop
    (let ((batch (sort (copy-list (traits-context-pending context)) #'string<)))
      (setf (traits-context-pending context) '())
      (unless batch (return nil))
      (dolist (mangled batch)
        (let ((request (gethash mangled (traits-context-requests context))))
          (when request
            (let* ((member (first request))
                   (type-names (second request))
                   (node (traits-member-instantiate member type-names mangled))
                   (rewritten (traits-rewrite-node node context)))
              (setf (gethash mangled (traits-context-specializations context)) rewritten)
              ;; a specialization may call another qualified member, so its own qualified
              ;; calls are resolved too, which is how the fixpoint closes.
              (traits-scan-node rewritten context))))
      (when (traits-context-aborted context)
        (setf (traits-context-pending context) '())
        (return nil))))))

(defun traits-emitted-members (context)
  "Every def-fn record this elaboration emits, in lexicographic order of its Core IR name."
  (let ((entries '()))
    (maphash (lambda (key member)
               (declare (ignore key))
               (unless (traits-member-type-params member)
                 (let* ((mangled (traits-mangle (traits-member-type-name member)
                                                 (traits-member-name member)))
                        (node (traits-member-node member))
                        (kids (node-children node))
                        (renamed (make-ast-node :list
                                                (cons (first kids)
                                                      (cons (make-ast-node :symbol mangled
                                                                       (ast-node-span (second kids)))
                                                                            (cddr kids)))
                                                (ast-node-span node))))
                       ;; the body of a declared member may call another qualified member, so it
                       ;; goes through the same rewrite the call sites of the module do
                       (push (cons mangled (traits-rewrite-node renamed context))
                             entries))))
              (traits-context-members context))
    (maphash (lambda (mangled node)
               (push (cons mangled node) entries))
             (traits-context-specializations context))
    (mapcar #'cdr (sort entries #'string< :key #'car))))

(defun traits-mangle-type-name (trait-name type-name)
  "The prefix mangled name for a trait at a type."
  (traits-mangle trait-name type-name ""))

;;; -------------------------------------------------------------------------------------
;;;; Rebuilding the module
;;;; -------------------------------------------------------------------------------------

(defun traits-rebuild-module (module context)
  "The (module ...) node MODULE with the impl declarations removed, the mangled members
   emitted at the position of the first impl declaration, and every qualified call and
   every Type/member export rewritten."
  (let* ((kids (node-children module))
         (emitted nil)
         (members '())
         (emitted-members (traits-emitted-members context)))
    (dolist (member (cddr kids))
      (cond
        ((traits-impl-form-p member)
         (unless emitted
           (setf emitted t)
           (dolist (one emitted-members)
             (push one members))))
        ((traits-exports-member-p member)
         (push (traits-rewrite-exports member context) members))
        (t
          (push (traits-rewrite-node member context) members))))
    (unless emitted
      (dolist (one emitted-members)
        (push one members)))
    (make-ast-node :list
                   (append (list (first kids) (second kids))
                           (nreverse members))
                   (ast-node-span module))))

(defun traits-rewrite-exports (member context)
  "The (exports ...) member MEMBER with every Type/member entry replaced by the mangled
   name of its member."
  (let ((entries '()))
    (dolist (entry (node-children member))
      (if (null (node-symbol-name entry))
          (push entry entries)
          (multiple-value-bind (done names) (traits-export-replacement context entry
                                                                      (node-symbol-name entry))
            (if (not done)
                (push (traits-rewrite-node entry context) entries)
                (dolist (name names)
                  (push (make-ast-node :symbol name (ast-node-span entry)) entries))))))
    (make-ast-node :list (nreverse entries) (ast-node-span member))))

(defun traits-export-replacement (context entry name)
  "The (values done names) of one surface export entry: DONE is true when the pass owns
   the entry, and NAMES is then the list of mangled names it exports."
  (let ((parts (traits-split name #\/)))
    (if (and (= (length parts) 2)
             (traits-type-receiver context (first parts)))
        (let* ((type-name (first parts))
               (member-name (second parts))
               (member (traits-find-member context type-name member-name)))
          (cond
            ((null member)
             (traits-diag entry "DRG-E3003"
                          :expected "an associated function exported by type"
                          :found name
                          :message (format nil "The type ~A has no member ~A exported." type-name member-name)
                          (values t '()))
            ((traits-member-type-params member)
             (values t (traits-specializations-of context type-name member-name)))
            (t (values t (list (traits-mangle type-name member-name))))))
        (values nil '()))))

(defun traits-specializations-of (context trait-name member-name)
  "The mangled names of every emitted instantiation of the trait TYPE-NAME/member-name, sorted."
  (let ((prefix (traits-mangle trait-name member-name))
        (matches '()))
    (maphash (lambda (key value)
               (declare (ignore value))
               (when (traits-prefix-p prefix key)
                 (push key matches)))
             (traits-context-specializations context))
    (sort matches #'string<)))

;;; -------------------------------------------------------------------------------------
;;;; Public API
;;;; -------------------------------------------------------------------------------------

(defun traits-module-p (node)
  "True when NODE is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (node-symbol-name (first (node-children node))))))

(defun traits-module-tail-p (nodes)
  "True when NODES holds exactly one surface module form, the shape the pass rewrites. A
   program of any other shape is returned untouched, and the lowerer reports its own
   diagnostic about it."
  (= 1 (length (remove-if-not #'traits-module-p nodes))))

(defun traits-fn-elaborate-module (nodes &key import-fn-table)
  "Elaborate the traits of the surface AST NODES.
   Returns (values new-nodes diagnostics). NEW-NODES is the very same list NODES whenever
   the program declares no trait and no impl, so a module that
   predates this facility reaches the lowerer node for node and stays byte identical.
   When any diagnostic is recorded NEW-NODES is nil, so a rejected program never yields a
   partial tree. IMPORT-FN-TABLE is the function table of the multi-module loader of issue
   #69, and it lets a three-segment call resolve to an exported associated function of an
   imported module."
  (let ((*traits-diagnostics* nil))
    (if (not (traits-module-tail-p nodes))
        (values nodes nil)
        (let* ((module (find-if #'traits-module-p nodes))
               (members (cddr (node-children module)))
               (context (make-traits-context :import-fn-table import-fn-table
                                             :import-aliases (traits-import-aliases import-fn-table))))
          (traits-collect-types members context)
          (dolist (member members)
            (when (traits-impl-form-p member)
              (traits-register-impl member context)))
          ;; the scan collects every generic member instantiation the module needs without
          ;; reporting anything, because the rewrite below reaches every one of these call
          ;; sites again and reports the first failure there exactly once
          (let (*traits-silent* t)
            (traits-scan-node module context))
          (traits-expand context)
          (let ((rewritten (and (or (traits-context-impl-seen context)
                                    (some (lambda (member)
                                            (traits-interesting-call-p member context))
                                          members))
                              (traits-rebuild-module module context))))
          (cond
            (*traits-diagnostics*
             (values nil (nreverse *traits-diagnostics*)))
            ((null rewritten) (values nodes nil))
            (t (values (mapcar (lambda (node)
                                 (if (eq node module) rewritten node))
                               nodes)
                         nil))))))))

(defun traits-import-aliases (import-fn-table)
  "The import aliases of the function table the loader of issue #69 built."
  (let ((aliases '()))
    (dolist (entry import-fn-table)
      (let ((key (first entry)))
        (when (and (stringp key) (find #\/ key))
          (let ((alias (subseq key 0 (position #\/ key))))
            (unless (member alias aliases :test #'string=)
              (push alias aliases))))))
    (nreverse aliases)))

(defun traits-fn-elaborate-source (source &key (file "<input>") import-fn-table)
  "Read surface SOURCE text and elaborate its traits.
   Returns (values nodes diagnostics), where NODES is the program the lowerer would see:
   every impl declaration expanded into mangled top-level functions and every qualified
   Trait/member call rewritten to the mangled name."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (traits-fn-elaborate-module nodes :import-fn-table import-fn-table))))

;;; -------------------------------------------------------------------------------------
;;;; Run the pass
;;;; -------------------------------------------------------------------------------------

(defun traits-module (nodes)
  "Run the traits pass on NODES. Returns (values new-nodes diagnostics)."
  (let ((*traits-diagnostics* nil))
    (traits-fn-elaborate-module nodes)))

(defun run-traits-tests ()
  "Run every traits check and return the number of checks that passed."
  (let ((*check-count* 0))
    ;; Add test checks here
    (when (zerop *check-count*)
      (error "traits checks produced no checks"))
    *check-count*))