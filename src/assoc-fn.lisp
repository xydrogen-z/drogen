;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Explicit associated functions and qualified Type/method syntax (issue #175).
;;;
;;; An impl declaration attaches functions to one named type of the declaring module:
;;;
;;;   (impl point
;;;     (def-fn distance ((self i32) (other i32)) -> i32 ! (alloc) body)
;;;     (def-fn origin () -> i32 ! (pure) 0i32))
;;;
;;; A member is reached by the qualified spelling Type/member, never by an unqualified
;;; name. Lookup is purely lexical: the qualifier names a type of the calling module (or
;;; a primitive type name), and the member must be a member of the impl set of that type.
;;; Nothing in the resolution depends on the argument expressions, so there is no
;;; argument-dependent lookup, no overload set, and no dynamic dispatch.
;;;
;;; This file is a surface to surface pass. It runs right after the monomorphization pass
;;; of src/generics.lisp and right before the lowerer, and it produces a module that holds
;;; no impl declaration and no qualified type call at all:
;;;
;;;   - every declared member becomes one ordinary top-level def-fn whose name is
;;;     Type::member. The two colons cannot appear in a surface symbol, so the association
;;;     is unrepresentable in the surface name space and cannot collide with a
;;;     module-level declaration of the same module;
;;;   - every qualified call becomes a call to that mangled name, so the lowerer, the
;;;     checker, and both backends see one ordinary call instruction and one ordinary
;;;     ir-fn record;
;;;   - an exported Type/member entry becomes an export of the mangled name, so the
;;;     multi-module loader of issue #69 mangles it to <module>__Type::member like any
;;;     other declaration of an imported module.
;;;
;;; A generic member is instantiated at the type-argument list of its call site exactly
;;; like a generic function of docs/SPEC.md section 4.9, and its specialization is named
;;; Type::member__t1_t2. The four properties of the deterministic output of the generic
;;; pass carry over: one record per mangled name, lexicographic emission order, a
;;; transitive fixpoint, and a bounded number of instantiations.
;;;
;;; A module that declares no impl and writes no qualified type call is returned node for
;;; node, so every program that predates this facility keeps its byte identical output and
;;; its unchanged build cache key.

;;; -------------------------------------------------------------------------------------
;;; Diagnostics and small helpers
;;; -------------------------------------------------------------------------------------

(defparameter *assoc-diagnostics* nil
  "The diagnostics of the associated function run in progress, most recent first.")

(defparameter *assoc-stage* "assoc"
  "The stage name of the associated function pass. docs/DIAGNOSTICS.md section 4.6.3
   registers it next to the stage of the monomorphization pass.")

(defparameter *assoc-max-instantiations* 512
  "The ceiling on the number of generic member instantiations one module may require.")

(defparameter *assoc-primitive-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
  "The primitive type names of docs/SPEC.md section 3.1. The pass keeps its own copy so it
   stays loadable before src/lower/lower.lisp.")

(defparameter *assoc-reserved-members*
  '("module" "version" "exports" "imports" "def-type" "def-const" "def-global" "def-fn"
    "def-test" "def-struct" "def-enum" "def-array" "def-extern" "def-callback" "def-macro" "def-impl"
    "let" "if" "match" "loop" "recur" "do" "try" "defer" "global-set"
    "pre" "post" "invariant"
    "fn" "tuple" "struct" "enum" "slice" "array" "opt" "res"
    "impl" "self"
    "unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes"
    "macro" "mac" "closure" "pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "The symbols a member of an impl declaration MUST NOT be named with. It is the reserved
   table of docs/SPEC.md section 4.1 plus the two symbols this facility reserves, impl and
   self, and the effect tag names.")

(defvar *assoc-silent* nil
  "True while the pass collects the generic instantiations of the module without reporting
   diagnostics, so one rejected call never produces two identical records.")

(defun assoc-diag (node code &key expected found (message "") repair-hint)
  "Record one diagnostic of stage assoc at NODE and return nil."
  (unless *assoc-silent*
    (push (make-diagnostic :severity :error
                           :code code
                           :stage *assoc-stage*
                           :span (and node (ast-node-p node) (ast-node-span node))
                           :expected expected
                           :found found
                           :message message
                           :repair-hint repair-hint)
          *assoc-diagnostics*))
  nil)

(defun assoc-describe (node)
  "A short deterministic description of NODE, for the found field of a diagnostic."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((node-symbol-name node) (format nil "symbol ~A" (node-symbol-name node)))
    ((node-list-p node)
     (format nil "list headed by ~A"
             (or (node-symbol-name (first (node-children node))) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun assoc-bracket-p (node)
  "True when NODE is a square bracket list."
  (and node (eq (ast-node-kind node) :bracket-list)))

(defun assoc-bracket-names (bracket)
  "The (values names ok) of a bracket list of bare type names."
  (if (not (assoc-bracket-p bracket))
      (values nil nil)
      (let ((names '())
            (ok t))
        (dolist (child (node-children bracket))
          (let ((name (node-symbol-name child)))
            (if name (push name names) (setf ok nil))))
        (values (nreverse names) (and ok (not (null names)))))))

(defun assoc-split (text separator)
  "The list of segments of TEXT between every SEPARATOR character."
  (let ((segments '())
        (start 0))
    (loop
      for position = (position separator text :start start)
      do (if position
             (progn (push (subseq text start position) segments)
                    (setf start (1+ position)))
             (return (nreverse (cons (subseq text start) segments)))))))

(defun assoc-slash-count (text)
  "The number of qualifier separators of the symbol name TEXT."
  (count #\/ text))

(defun assoc-mangle (type-name member-name)
  "The Core IR name of the member MEMBER-NAME of the target type TYPE-NAME."
  (format nil "~A::~A" type-name member-name))

(defun assoc-mangle-instantiation (type-name member-name type-args)
  "The Core IR name of one instantiation of a generic member."
  (format nil "~A::~A__~{~A~^_~}" type-name member-name type-args))

(defun assoc-sorted-name-list (names)
  "NAMES sorted lexicographically, as the expected field of DRG-E8001 requires."
  (sort (copy-list names) #'string<))

(defun assoc-prefix-p (prefix text)
  "True when TEXT starts with PREFIX."
  (and (stringp text)
       (stringp prefix)
       (>= (length text) (length prefix))
       (string= prefix text :end1 (length prefix) :end2 (length prefix))))

;;; -------------------------------------------------------------------------------------
;;; Members, impl sets, and the elaboration context
;;; -------------------------------------------------------------------------------------

(defstruct assoc-member
  "One member of an impl declaration: its target type, its name, and its surface node."
  (type-name "" :type string)
  (name "" :type string)
  (node nil)
  (params '() :type list)
  (type-params '() :type list)
  (receiver "" :type string))

(defstruct assoc-context
  "The state of one associated function elaboration run."
  ;; the type names of the qualifier namespace: name -> receiver type name, or nil when the
  ;; name is not a type the qualifier namespace holds
  (types (make-hash-table :test #'equal) :type hash-table)
  ;; the type names this module itself declares, which are the names a qualifier may name
  ;; with ownership of an impl set
  (declared-types (make-hash-table :test #'equal) :type hash-table)
  ;; the impl set of every target type: type name -> list of assoc-member in source order
  (member-sets (make-hash-table :test #'equal) :type hash-table)
  ;; type name -> member name -> assoc-member
  (members (make-hash-table :test #'equal) :type hash-table)
  ;; mangled name -> emitted def-fn node of a generic member instantiation
  (specializations (make-hash-table :test #'equal) :type hash-table)
  ;; mangled name -> the pending request that produced it
  (requests (make-hash-table :test #'equal) :type hash-table)
  (pending '() :type list)
  ;; the import aliases of this module and the function table the loader of issue #69 built
  (import-aliases '() :type list)
  (import-fn-table nil)
  (impl-seen nil)
  (aborted nil))

(defun assoc-member-set (context type-name)
  "The impl set of TYPE-NAME in CONTEXT, or nil when the type has no impl declaration."
  (gethash type-name (assoc-context-member-sets context)))

(defun assoc-member-sort (context type-name)
  "The members of the impl set of TYPE-NAME in CONTEXT, in source order."
  (assoc-member-set context type-name))

(defun assoc-find-member (context type-name member-name)
  "The member MEMBER-NAME of the impl set of TYPE-NAME, or nil."
  (let ((set (assoc-member-set context type-name)))
    (find-if (lambda (member) (string= member-name (assoc-member-name member))) set)))

(defun assoc-type-receiver (context type-name)
  "The receiver type name of the target TYPE-NAME, or nil when TYPE-NAME is not a type of
   the qualifier namespace of docs/ASSOCIATED_FUNCTIONS.md section 3.1."
  (gethash type-name (assoc-context-types context)))

;;; -------------------------------------------------------------------------------------
;;; Types of the qualifier namespace
;;; -------------------------------------------------------------------------------------

(defun assoc-member-head (node)
  "The head symbol name of the module member NODE, or nil."
  (and (node-list-p node) (node-symbol-name (first (node-children node)))))

(defun assoc-collect-types (members context)
  "Record the type names the module declares, so a qualifier can name one, and the
   primitives every module may qualify with."
  (dolist (name *assoc-primitive-types*)
    (unless (string= name "unit")
      (setf (gethash name (assoc-context-types context)) name)))
  (dolist (member members)
    (let ((head (assoc-member-head member)))
      (cond
        ((member head '("def-struct" "def-enum" "def-array") :test #'string=)
         (let ((name (node-symbol-name (second (node-children member)))))
           (when name
             ;; a generic declaration is never a valid target, so it is recorded as a
             ;; declared type without a receiver, and the target check of section 2.4 of
             ;; docs/ASSOCIATED_FUNCTIONS.md reports it.
             (setf (gethash name (assoc-context-declared-types context)) t)
             (unless (assoc-bracket-p (third (node-children member)))
               (setf (gethash name (assoc-context-types context)) "i32")))))
        ((equal head "def-type")
         (let* ((name (node-symbol-name (second (node-children member))))
                (body-name (node-symbol-name (third (node-children member)))))
           (when name
             (setf (gethash name (assoc-context-declared-types context)) t)
             (when (and body-name (member body-name *assoc-primitive-types* :test #'string=))
               (setf (gethash name (assoc-context-types context)) body-name)))))))))

(defun assoc-import-aliases (import-fn-table)
  "The import aliases of the function table the loader of issue #69 built."
  (let ((aliases '()))
    (dolist (entry import-fn-table)
      (let ((key (first entry)))
        (when (and (stringp key) (find #\/ key))
          (let ((alias (subseq key 0 (position #\/ key))))
            (unless (member alias aliases :test #'string=)
              (push alias aliases))))))
    (nreverse aliases)))

(defun assoc-check-qualifier-collisions (module context)
  "Report DRG-E8002 for every import alias that is also a type name this module declares."
  (let ((imports (find-if (lambda (member) (equal "imports" (assoc-member-head member)))
                          (cddr (node-children module)))))
    (dolist (alias (assoc-context-import-aliases context))
      (when (gethash alias (assoc-context-declared-types context))
        (assoc-diag (or imports module)
                    "DRG-E8002"
                    :expected "unique declaration"
                    :found (format nil "type ~A and import alias ~A" alias alias)
                    :message (format nil "The name ~A names both a type this module declares and an import alias, so a qualifier cannot resolve deterministically." alias)
                    :repair-hint "rename the import alias or the type")))))

;;; -------------------------------------------------------------------------------------
;;; The impl declaration
;;; -------------------------------------------------------------------------------------

(defun assoc-impl-form-p (node)
  "True when NODE is a surface (impl Type (def-fn ...) ...) declaration."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (equal "impl" (assoc-member-head node))))

(defun assoc-param-parts (node)
  "The (name type) strings of one (name type) parameter, or nil when NODE is not one."
  (when (node-list-p node)
    (let ((kids (node-children node)))
      (when (= (length kids) 2)
        (let ((name (node-symbol-name (first kids)))
              (type (node-symbol-name (second kids))))
          (when (and name type)
            (list name type)))))))

(defun assoc-parse-params (node)
  "The (values pairs ok) of the parameter list NODE. PAIRS is nil for a member that takes
   no parameter, which is a valid associated function, and OK is nil for a parameter list
   that is not a list of (name type) pairs."
  (if (not (node-list-p node))
      (values nil nil)
      (let ((pairs '())
            (ok t))
        (dolist (entry (node-children node))
          (let ((parts (assoc-param-parts entry)))
            (if parts (push parts pairs) (setf ok nil))))
        (values (and ok (nreverse pairs)) ok))))

(defun assoc-check-self-convention (member node)
  "Report DRG-E8004 when the member MEMBER binds self in a position or with a type the
   self convention of docs/ASSOCIATED_FUNCTIONS.md section 3.3 does not allow."
  (let* ((params (assoc-member-params member))
         (receiver (assoc-member-receiver member))
         (selfs (loop for param in params
                      for index from 0
                      when (string= (first param) "self")
                        collect (cons index param)))
         (ok t))
    (dolist (entry selfs)
      (let ((index (car entry))
            (declared (second (cdr entry))))
        (cond
          ((/= index 0)
           (setf ok nil)
           (assoc-diag node "DRG-E8004"
                       :expected (format nil "(self ~A)" receiver)
                       :found (format nil "self as parameter ~D" (1+ index))
                       :message (format nil "The member ~A of ~A binds self in a position other than its first parameter."
                                        (assoc-member-name member) (assoc-member-type-name member))
                       :repair-hint (format nil "write self as the first parameter with type ~A" receiver)))
          ((not (string= declared receiver))
           (setf ok nil)
           (assoc-diag node "DRG-E8004"
                       :expected (format nil "(self ~A)" receiver)
                       :found (format nil "(self ~A)" declared)
                       :message (format nil "The receiver self of the member ~A of ~A has type ~A, but the receiver type of ~A is ~A."
                                        (assoc-member-name member) (assoc-member-type-name member)
                                        declared (assoc-member-type-name member) receiver)
                       :repair-hint (format nil "declare the receiver as (self ~A)" receiver))))))
    (when (> (length selfs) 1)
      (setf ok nil)
      (assoc-diag node "DRG-E8004"
                  :expected (format nil "one (self ~A) parameter" receiver)
                  :found (format nil "~D self parameters" (length selfs))
                  :message (format nil "The member ~A of ~A binds self more than once."
                                   (assoc-member-name member) (assoc-member-type-name member))
                  :repair-hint "bind self exactly once, as the first parameter"))
    ok))

(defun assoc-register-member (type-name receiver node context)
  "Validate one member NODE of the impl set of TYPE-NAME and register it in CONTEXT."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (bracket (and (assoc-bracket-p (third kids)) (third kids)))
         (params-node (if bracket (fourth kids) (third kids))))
    (cond
      ((null name)
       (assoc-diag name-node "DRG-E8003"
                   :expected "a member name symbol"
                   :found (assoc-describe name-node)
                   :message (format nil "A member of the impl set of ~A must name itself with a symbol." type-name)
                   :repair-hint "write (impl T (def-fn name ((self i32)) -> i32 ! (pure) body))")
       nil)
      ((member name *assoc-reserved-members* :test #'string=)
       (assoc-diag name-node "DRG-E8003"
                   :expected "a member name that is not a reserved symbol"
                   :found name
                   :message (format nil "The member ~A of ~A is a reserved symbol of the language." name type-name)
                   :repair-hint "rename the member with a name that is not in the reserved table")
       nil)
      (t
       (multiple-value-bind (bracket-names bracket-ok)
           (if bracket (assoc-bracket-names bracket) (values nil nil))
         (multiple-value-bind (params params-ok) (assoc-parse-params params-node)
           (let* ((existing (assoc-find-member context type-name name))
                  (member (make-assoc-member :type-name type-name
                                             :name name
                                             :node node
                                             :params params
                                             :type-params (and bracket-ok bracket-names)
                                             :receiver receiver)))
             (cond
             (existing
              (assoc-diag name-node "DRG-E8002"
                          :expected "unique declaration"
                          :found (format nil "~A/~A and ~A/~A" type-name name type-name name)
                          :message (format nil "The type ~A declares the member ~A twice." type-name name)
                          :repair-hint "rename one of the two members")
              nil)
             ((and bracket (not bracket-ok))
              (assoc-diag bracket "DRG-E8003"
                          :expected "a bracket list of type parameter names"
                          :found (assoc-describe bracket)
                          :message (format nil "The type parameter list of the member ~A of ~A must be a non empty bracket list of symbols." name type-name)
                          :repair-hint "write [t] or [a b]")
              nil)
             ((and bracket-ok (not (assoc-distinct-p bracket-names)))
              (assoc-diag bracket "DRG-E8003"
                          :expected "distinct type parameter names"
                          :found (format nil "the names ~{~A~^ ~}" bracket-names)
                          :message (format nil "The type parameter list of the member ~A of ~A repeats a name." name type-name)
                          :repair-hint "rename one of the two type parameters")
              nil)
             ((not params-ok)
              (assoc-diag params-node "DRG-E8003"
                          :expected "a parameter list of (name type) pairs"
                          :found (assoc-describe params-node)
                          :message (format nil "The member ~A of ~A must carry a parameter list of (name type) pairs." name type-name)
                          :repair-hint "write ((self i32)) for a method or () for an associated function")
              nil)
             ((not (assoc-check-self-convention member node)) nil)
             (t
              (setf (gethash type-name (assoc-context-member-sets context))
                    (append (gethash type-name (assoc-context-member-sets context))
                            (list member)))
              (setf (gethash (assoc-mangle type-name name)
                             (assoc-context-members context))
                    member)
              member)))))))))

(defun assoc-distinct-p (names)
  "True when every string of NAMES appears exactly once."
  (let ((seen '()))
    (dolist (name names t)
      (when (member name seen :test #'string=)
        (return nil))
      (push name seen))))

(defun assoc-register-impl (node context)
  "Validate one (impl Type member ...) declaration NODE and register its members."
  (let* ((kids (node-children node))
         (target-node (second kids))
         (target (node-symbol-name target-node))
         (members (cddr kids)))
    (setf (assoc-context-impl-seen context) t)
    (cond
      ((null target)
       (assoc-diag target-node "DRG-E8003"
                   :expected "a type name this module owns"
                   :found (assoc-describe target-node)
                   :message "An impl declaration must name its target type with one symbol."
                   :repair-hint "write (impl point (def-fn distance ...))"))
      ((not (assoc-type-receiver context target))
       (assoc-diag target-node "DRG-E8003"
                   :expected "a primitive type name, or a struct, enum, or type alias this module declares"
                   :found target
                   :message (format nil "The impl target ~A is not a type the qualifier namespace holds." target)
                   :repair-hint "target a primitive type name or a type this module declares"))
      (t
       (let ((receiver (assoc-type-receiver context target)))
         (dolist (member members)
           (if (equal "def-fn" (assoc-member-head member))
               (assoc-register-member target receiver member context)
               (assoc-diag member "DRG-E8003"
                           :expected "a (def-fn ...) member"
                           :found (or (assoc-member-head member) (assoc-describe member))
                           :message (format nil "The impl declaration of ~A holds a member that is not a def-fn." target)
                           :repair-hint "write every member as a (def-fn ...) declaration"))))))))

;;; -------------------------------------------------------------------------------------
;;; Qualified call resolution
;;; -------------------------------------------------------------------------------------

(defun assoc-import-alias-p (context name)
  "True when NAME is an import alias of the calling module."
  (not (null (member name (assoc-context-import-aliases context) :test #'string=))))

(defun assoc-import-entry (context head)
  "The function table entry the loader of issue #69 built for the qualified name HEAD."
  (find-if (lambda (entry) (equal head (first entry))) (assoc-context-import-fn-table context)))

(defun assoc-import-keys-with-prefix (context prefix)
  "Every key of the loader function table of CONTEXT that starts with PREFIX."
  (remove-if-not (lambda (entry) (assoc-prefix-p prefix (first entry)))
                 (assoc-context-import-fn-table context)))

(defun assoc-member-names-text (context type-name)
  "The sorted member names of the impl set of TYPE-NAME, as one printable list."
  (assoc-sorted-name-list (mapcar #'assoc-member-name (assoc-member-set context type-name))))

(defun assoc-missing-member-diag (node context type-name member-name)
  "The DRG-E8001 diagnostic for a member the impl set of TYPE-NAME does not declare."
  (let ((names (assoc-member-names-text context type-name)))
    (assoc-diag node "DRG-E8001"
                :expected (if names names "no member")
                :found member-name
                :message (format nil "The type ~A has no member ~A; its members are ~A."
                                 type-name member-name
                                 (if names
                                     (format nil "~{~A~^, ~}" names)
                                     "none"))
                :repair-hint (if names
                                  (format nil "call one of ~{~A~^, ~}"
                                          (mapcar (lambda (one)
                                                    (format nil "~A/~A" type-name one))
                                                  names))
                                  "declare the member in an impl declaration of the type"))))

(defun assoc-instance-mismatch (node member type-names)
  "The DRG-E8005 diagnostic for a type-argument list that does not match MEMBER."
  (let ((type-params (assoc-member-type-params member)))
    (assoc-diag node "DRG-E8005"
                :expected (format nil "~D type arguments: ~{~A~^ ~}"
                                  (length type-params) type-params)
                :found (if type-names
                           (format nil "~D type arguments: ~{~A~^ ~}"
                                   (length type-names) type-names)
                           "no type argument list")
                :message (format nil "The generic member ~A takes ~D type arguments, not ~D."
                                 (assoc-member-name member) (length type-params)
                                 (length type-names))
                :repair-hint (format nil "write the type arguments as ~{~A~^ ~}"
                                     (mapcar (lambda (one) (format nil "[~A]" one))
                                             type-params)))))

(defun assoc-request-instantiation (node member type-names context)
  "Enqueue the instantiation of the generic member MEMBER at TYPE-NAMES and return its
   mangled name, or nil after a diagnostic."
  (cond
    ((not (assoc-distinct-p type-names))
     (assoc-diag node "DRG-E8005"
                 :expected (format nil "~D distinct type arguments: ~{~A~^ ~}"
                                   (length (assoc-member-type-params member))
                                   (assoc-member-type-params member))
                 :found (format nil "the repeated type argument list ~{~A~^ ~}" type-names)
                 :message (format nil "The instantiation of the generic member ~A repeats a type argument."
                                  (assoc-member-name member))
                 :repair-hint "list one distinct concrete type per type parameter"))
    ((notevery (lambda (one) (assoc-type-receiver context one)) type-names)
     (assoc-diag node "DRG-E8005"
                 :expected (format nil "~D concrete type names: ~{~A~^ ~}"
                                   (length (assoc-member-type-params member))
                                   (assoc-member-type-params member))
                 :found (format nil "the type argument ~A"
                                (find-if-not (lambda (one) (assoc-type-receiver context one))
                                             type-names))
                 :message (format nil "The type argument of the generic member ~A is not a concrete type name of this module."
                                  (assoc-member-name member))
                 :repair-hint "use a primitive type name or a type this module declares"))
    (t
     (let ((mangled (assoc-mangle-instantiation (assoc-member-type-name member)
                                                (assoc-member-name member)
                                                type-names)))
       (unless (gethash mangled (assoc-context-requests context))
         (setf (assoc-context-aborted context)
               (>= (hash-table-count (assoc-context-requests context))
                   *assoc-max-instantiations*))
         (unless (assoc-context-aborted context)
           (setf (gethash mangled (assoc-context-requests context))
                 (list member type-names))
           (push mangled (assoc-context-pending context))))
       (when (assoc-context-aborted context)
         (assoc-diag node "DRG-E8005"
                     :expected (format nil "at most ~D instantiations" *assoc-max-instantiations*)
                     :found "more"
                     :message "The generic member instantiations of this module do not converge to a bounded set."
                     :repair-hint "reduce the number of distinct instantiations"))
       mangled))))

(defun assoc-resolve-member-call (node context type-name member-name args)
  "Resolve one Type/member call. Returns (values new-head-name remaining-args) or nil
   after a diagnostic."
  (let ((member (assoc-find-member context type-name member-name)))
    (cond
      ((null member)
       (assoc-missing-member-diag node context type-name member-name)
       nil)
      ((assoc-member-type-params member)
       (multiple-value-bind (type-names ok) (assoc-bracket-names (first args))
         (cond
           ((not ok)
            (assoc-instance-mismatch node member nil)
            nil)
           ((/= (length type-names) (length (assoc-member-type-params member)))
            (assoc-instance-mismatch node member type-names)
            nil)
           (t
            (let ((mangled (assoc-request-instantiation node member type-names context)))
              (if mangled
                  (values mangled (rest args))
                  nil))))))
      ((assoc-bracket-p (first args))
       (assoc-diag (first args) "DRG-E8005"
                   :expected "no type argument list"
                   :found "a type argument list"
                   :message (format nil "The member ~A of ~A declares no type parameter, so it takes no type argument list."
                                    member-name type-name)
                   :repair-hint "drop the bracket list")
       nil)
      (t (values (assoc-mangle type-name member-name) args)))))

(defun assoc-foreign-qualifier-p (context name)
  "True when NAME is a reserved type constructor of docs/SPEC.md section 3.2 such as the
   opt and res of the constructor spellings opt/some and res/ok. Those spellings name a
   built-in constructor and never an associated function, so the pass leaves them alone."
  (and (member name *assoc-reserved-members* :test #'string=)
       (not (member name *assoc-primitive-types* :test #'string=))
       (not (assoc-import-alias-p context name))))

(defun assoc-resolve-qualified (node context head args)
  "Resolve the qualified call head HEAD of NODE. Returns (values new-head-name
   remaining-args) or nil after a diagnostic. A nil new-head-name with a non nil
   remaining-args means the call belongs to the multi-module loader and is left alone."
  (let ((parts (assoc-split head #\/)))
    (cond
      ((= (length parts) 2)
       (let ((qualifier (first parts))
             (member-name (second parts)))
         (cond
           ((assoc-foreign-qualifier-p context qualifier)
            (values nil args))
           ((assoc-type-receiver context qualifier)
            (assoc-resolve-member-call node context qualifier member-name args))
           ((assoc-import-alias-p context qualifier)
            (values nil args))
           (t
            (assoc-diag node "DRG-E3001"
                        :expected "a type name of this module or an import alias"
                        :found qualifier
                        :message (format nil "The qualifier ~A of the qualified call ~A names no type and no import alias."
                                         qualifier head)
                        :repair-hint "qualify the call with a type this module declares")
            nil))))
      ((= (length parts) 3)
       (let* ((alias (first parts))
              (type-name (second parts))
              (member-name (third parts)))
         (cond
           ((not (assoc-import-alias-p context alias))
            (assoc-diag node "DRG-E3001"
                        :expected "an import alias of this module"
                        :found alias
                        :message (format nil "The qualifier ~A of the qualified call ~A names no imported module."
                                         alias head)
                        :repair-hint "import the module that declares the type")
            nil)
           (t
            (let ((entry (assoc-import-entry context
                                             (format nil "~A/~A::~A" alias type-name member-name))))
              (cond
                ((and entry (eq (sixth entry) :ok))
                 ;; the function table key of the loader keeps the alias as its qualifier, so
                 ;; the rewritten head is that key and the lowerer resolves it to the mangled
                 ;; declaration of the imported module
                 (values (first entry) args))
                ((and entry (eq (sixth entry) :unexported))
                 (assoc-diag node "DRG-E6003"
                             :expected (format nil "an associated function exported by module ~A" alias)
                             :found head
                             :message (format nil "The associated function ~A/~A is declared by module ~A but not exported."
                                              type-name member-name (seventh entry))
                             :repair-hint (format nil "export ~A/~A in module ~A"
                                                  type-name member-name (seventh entry)))
                 nil)
                ((null (assoc-import-keys-with-prefix context (format nil "~A/" alias)))
                 (assoc-diag node "DRG-E3001"
                             :expected "an import alias of this module"
                             :found alias
                             :message (format nil "The qualifier ~A of the qualified call ~A names no imported module."
                                              alias head)
                             :repair-hint "import the module that declares the type")
                 nil)
                ((null (assoc-import-keys-with-prefix context (format nil "~A/~A::" alias type-name)))
                 (assoc-diag node "DRG-E8003"
                             :expected (format nil "a type exported by module ~A" alias)
                             :found type-name
                             :message (format nil "Module ~A exports no type named ~A, so the associated function ~A does not resolve."
                                              alias type-name head)
                             :repair-hint (format nil "export the type ~A in module ~A" type-name alias))
                 nil)
                (t
                 (assoc-diag node "DRG-E8001"
                             :expected (format nil "an associated function of the type ~A exported by module ~A"
                                               type-name alias)
                             :found (format nil "~A/~A" type-name member-name)
                             :message (format nil "The type ~A of module ~A has no exported associated function ~A."
                                              type-name alias member-name)
                             :repair-hint (format nil "export ~A/~A in module ~A"
                                                  type-name member-name alias))
                 nil)))))))
      (t (values nil args)))))

(defun assoc-qualified-head-p (head)
  "True when the symbol name HEAD holds a qualifier separator."
  (and (stringp head) (find #\/ head)))

(defun assoc-rewrite-call (node context)
  "Rewrite the qualified call NODE into one call of the mangled Core IR name, or return
   NODE unchanged when the call belongs to the multi-module loader."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (args (rest kids)))
    (multiple-value-bind (new-head remaining) (assoc-resolve-qualified node context head args)
      (if (null new-head)
          (make-ast-node (ast-node-kind node)
                         (cons (first kids)
                               (mapcar (lambda (arg) (assoc-rewrite-node arg context)) args))
                         (ast-node-span node))
          (make-ast-node (ast-node-kind node)
                         (cons (make-ast-node :symbol new-head (ast-node-span (first kids)))
                               (mapcar (lambda (arg) (assoc-rewrite-node arg context))
                                       remaining))
                         (ast-node-span node))))))

(defun assoc-rewrite-node (node context)
  "NODE with every qualified type call rewritten to the Core IR name of its member."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    (t
     (let ((head (node-symbol-name (first (node-children node)))))
       (if (assoc-qualified-head-p head)
           (assoc-rewrite-call node context)
           (make-ast-node (ast-node-kind node)
                          (mapcar (lambda (child) (assoc-rewrite-node child context))
                                  (node-children node))
                          (ast-node-span node)))))))

;;; -------------------------------------------------------------------------------------
;;; Generic member instantiations
;;; -------------------------------------------------------------------------------------

(defun assoc-member-instantiate (member type-names mangled)
  "The def-fn node of the specialization of MEMBER at TYPE-NAMES, named MANGLED."
  (let* ((node (assoc-member-node member))
         (kids (node-children node))
         (name-node (second kids))
         (rest (if (assoc-member-type-params member) (cdddr kids) (cddr kids)))
         (type-params (assoc-member-type-params member))
         (substitutions '()))
    (loop for param in type-params
          for value in type-names
          do (push (cons param value) substitutions))
    (make-ast-node :list
                   (cons (first kids)
                         (cons (make-ast-node :symbol mangled (ast-node-span name-node))
                               (mapcar (lambda (kid)
                                         (generics-subst-node kid substitutions))
                                       rest)))
                   (ast-node-span node))))

(defun assoc-expand (context)
  "Instantiate every pending request of CONTEXT to the fixpoint, in lexicographic order
   of the mangled names so the order of the call sites never leaks into the output."
  (loop
    (let ((batch (sort (copy-list (assoc-context-pending context)) #'string<)))
      (setf (assoc-context-pending context) '())
      (unless batch (return nil))
      (dolist (mangled batch)
        (let ((request (gethash mangled (assoc-context-requests context))))
          (when request
            (let* ((member (first request))
                   (type-names (second request))
                   (node (assoc-member-instantiate member type-names mangled))
                   (rewritten (assoc-rewrite-node node context)))
              (setf (gethash mangled (assoc-context-specializations context)) rewritten)
              ;; a specialization may call another qualified member, so its own qualified
              ;; calls are resolved too, which is how the fixpoint closes.
              (assoc-rescan rewritten context)))))
      (when (assoc-context-aborted context)
        (setf (assoc-context-pending context) '())
        (return nil)))))

;;; -------------------------------------------------------------------------------------
;;; Scanning and rewriting the module
;;; -------------------------------------------------------------------------------------

(defun assoc-scan-node (node context)
  "Visit every qualified call of NODE and resolve it, enqueueing generic instantiations."
  (when (node-list-p node)
    (let ((head (node-symbol-name (first (node-children node)))))
      (when (assoc-qualified-head-p head)
        (assoc-resolve-qualified node context head (rest (node-children node)))))
    (dolist (child (node-children node))
      (assoc-scan-node child context))))

(defun assoc-rescan (node context)
  "Resolve the qualified calls of an instantiated specialization body."
  (assoc-scan-node node context))

(defun assoc-interesting-call-p (node context)
  "True when NODE holds a qualified call this pass is responsible for."
  (if (not (node-list-p node))
      nil
      (let ((head (node-symbol-name (first (node-children node)))))
        (if (and (assoc-qualified-head-p head)
                 (let ((parts (assoc-split head #\/)))
                   (or (= (length parts) 3)
                       (and (= (length parts) 2)
                            (not (assoc-import-alias-p context (first parts)))
                            (not (assoc-foreign-qualifier-p context (first parts)))))))
            t
            (some (lambda (child) (assoc-interesting-call-p child context))
                  (node-children node))))))

(defun assoc-emitted-members (context)
  "Every def-fn record this elaboration emits, in lexicographic order of its Core IR name."
  (let ((entries '()))
    (maphash (lambda (key member)
               (declare (ignore key))
               (unless (assoc-member-type-params member)
                 (let* ((mangled (assoc-mangle (assoc-member-type-name member)
                                               (assoc-member-name member)))
                        (node (assoc-member-node member))
                        (kids (node-children node))
                        (renamed (make-ast-node :list
                                                (cons (first kids)
                                                      (cons (make-ast-node :symbol mangled
                                                                           (ast-node-span (second kids)))
                                                            (cddr kids)))
                                                (ast-node-span node))))
                   ;; the body of a declared member may call another qualified member, so it
                   ;; goes through the same rewrite the call sites of the module do
                   (push (cons mangled (assoc-rewrite-node renamed context))
                         entries))))
             (assoc-context-members context))
    (maphash (lambda (mangled node)
               (push (cons mangled node) entries))
             (assoc-context-specializations context))
    (mapcar #'cdr (sort entries #'string< :key #'car))))

(defun assoc-specializations-of (context type-name member-name)
  "The mangled names of every emitted instantiation of the generic member
   TYPE-NAME/member-name, sorted."
  (let ((prefix (assoc-mangle type-name member-name))
        (matches '()))
    (maphash (lambda (key value)
               (declare (ignore value))
               (when (assoc-prefix-p prefix key)
                 (push key matches)))
             (assoc-context-specializations context))
    (sort matches #'string<)))

(defun assoc-export-replacement (context entry name)
  "The (values done names) of one surface export entry: DONE is true when the pass owns
   the entry, and NAMES is then the list of mangled names it exports. A done entry with an
   empty NAMES list was rejected with a diagnostic."
  (let ((parts (assoc-split name #\/)))
    (if (and (= (length parts) 2)
             (assoc-type-receiver context (first parts)))
        (let* ((type-name (first parts))
               (member-name (second parts))
               (member (assoc-find-member context type-name member-name)))
          (cond
            ((null member)
             (assoc-missing-member-diag entry context type-name member-name)
             (values t '()))
            ((assoc-member-type-params member)
             (values t (assoc-specializations-of context type-name member-name)))
            (t (values t (list (assoc-mangle type-name member-name))))))
        (values nil '()))))

(defun assoc-rewrite-exports (member context)
  "The (exports ...) member MEMBER with every Type/member entry replaced by the mangled
   name of its member."
  (let ((entries '()))
    (dolist (entry (node-children member))
      (if (null (node-symbol-name entry))
          (push entry entries)
          (multiple-value-bind (done names) (assoc-export-replacement context entry
                                                                      (node-symbol-name entry))
            (if (not done)
                (push (assoc-rewrite-node entry context) entries)
                (dolist (name names)
                  (push (make-ast-node :symbol name (ast-node-span entry)) entries))))))
    (make-ast-node :list (nreverse entries) (ast-node-span member))))

(defun assoc-exports-member-p (node)
  "True when NODE is the surface (exports ...) member."
  (equal "exports" (assoc-member-head node)))

(defun assoc-rebuild-module (module context)
  "The (module ...) node MODULE with the impl declarations removed, the mangled members
   emitted at the position of the first impl declaration, and every qualified call and
   every Type/member export rewritten."
  (let* ((kids (node-children module))
         (emitted nil)
         (members '())
         (emitted-members (assoc-emitted-members context)))
    (dolist (member (cddr kids))
      (cond
        ((assoc-impl-form-p member)
         (unless emitted
           (setf emitted t)
           (dolist (one emitted-members)
             (push one members))))
        ((assoc-exports-member-p member)
         (push (assoc-rewrite-exports member context) members))
        (t (push (assoc-rewrite-node member context) members))))
    (unless emitted
      (dolist (one emitted-members)
        (push one members)))
    (make-ast-node :list
                   (append (list (first kids) (second kids))
                           (nreverse members))
                   (ast-node-span module))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun assoc-module-p (node)
  "True when NODE is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (assoc-member-head node))))

(defun assoc-module-tail-p (nodes)
  "True when NODES holds exactly one surface module form, the shape the pass rewrites. A
   program of any other shape is returned untouched, and the lowerer reports its own
   diagnostic about it."
  (= 1 (length (remove-if-not #'assoc-module-p nodes))))

(defun assoc-fn-elaborate-module (nodes &key import-fn-table)
  "Elaborate the associated functions of the surface AST NODES.
   Returns (values new-nodes diagnostics). NEW-NODES is the very same list NODES whenever
   the program declares no impl and writes no qualified type call, so a module that
   predates this facility reaches the lowerer node for node and stays byte identical.
   When any diagnostic is recorded NEW-NODES is nil, so a rejected program never yields a
   partial tree. IMPORT-FN-TABLE is the function table of the multi-module loader of issue
   #69, and it lets a three-segment call resolve to an exported associated function of an
   imported module."
  (let ((*assoc-diagnostics* nil))
    (if (not (assoc-module-tail-p nodes))
        (values nodes nil)
        (let* ((module (find-if #'assoc-module-p nodes))
               (members (cddr (node-children module)))
               (context (make-assoc-context :import-fn-table import-fn-table
                                            :import-aliases (assoc-import-aliases import-fn-table))))
          (assoc-collect-types members context)
          (assoc-check-qualifier-collisions module context)
          (dolist (member members)
            (when (assoc-impl-form-p member)
              (assoc-register-impl member context)))
          ;; the scan collects every generic member instantiation the module needs without
          ;; reporting anything, because the rewrite below reaches every one of these call
          ;; sites again and reports the first failure there exactly once
          (let ((*assoc-silent* t))
            (assoc-scan-node module context))
          (assoc-expand context)
          (let ((rewritten (and (or (assoc-context-impl-seen context)
                                    (some (lambda (member)
                                            (assoc-interesting-call-p member context))
                                          members))
                                (assoc-rebuild-module module context))))
            (cond
              (*assoc-diagnostics*
               (values nil (nreverse *assoc-diagnostics*)))
              ((null rewritten) (values nodes nil))
              (t (values (mapcar (lambda (node)
                                   (if (eq node module) rewritten node))
                                 nodes)
                         nil))))))))

(defun assoc-fn-elaborate-source (source &key (file "<input>") import-fn-table)
  "Read surface SOURCE text and elaborate its associated functions.
   Returns (values nodes diagnostics), where NODES is the program the lowerer would see:
   every impl declaration expanded into mangled top-level functions and every qualified
   Type/member call rewritten to the mangled name."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (assoc-fn-elaborate-module nodes :import-fn-table import-fn-table))))
