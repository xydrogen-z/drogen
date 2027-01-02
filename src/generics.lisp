;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic monomorphization of parametric generics (issue #87).
;;;
;;; A generic declaration names its type parameters explicitly, in square brackets right
;;; after the declared name:
;;;
;;;   (def-fn identity [T] ((x T)) -> T ! (pure) x)
;;;   (def-struct pair [A B] (first A) (second B))
;;;
;;; An instantiation names the type arguments the same way at the call site, and a type
;;; position of a generic struct names them the same way too:
;;;
;;;   (identity [i32] 42i32)
;;;   (identity [f64] 3.5f64)
;;;   (pair [i32 i64])
;;;
;;; The pass of this file runs on the surface AST before lowering and produces a program
;;; that holds no generic declaration and no type argument at all: every instantiation is
;;; replaced by a call to a concrete specialization, and every specialization is spelled
;;; out as an ordinary def-fn or def-struct member. The mangled name of one specialization
;;; is its declared name, two underscores, and its type arguments joined by underscores:
;;;
;;;   (identity [i32])      -> identity__i32
;;;   (pair [i32 i64])      -> pair__i32_i64
;;;
;;; Three properties make the output deterministic:
;;;
;;;   1. One specialization per mangled name. Two calls that instantiate the same generic
;;;      at the same types share the one emitted declaration, so the number of
;;;      declarations never depends on how often a call site appears.
;;;   2. Specializations are emitted in lexicographic order of their mangled names, so the
;;;      order of the call sites in the source cannot reorder the output.
;;;   3. The type arguments are concrete type names only. No type constructor can produce
;;;      a new type name, so the set of reachable instantiations is finite and the
;;;      fixpoint below terminates; a hard cap backs that argument up.
;;;
;;; A program that declares no generic and instantiates nothing is returned unchanged,
;;; node for node, so a non generic module keeps its byte identical output.

;;; -------------------------------------------------------------------------------------
;;; Diagnostics and small helpers
;;; -------------------------------------------------------------------------------------

(defparameter *generics-diagnostics* nil
  "The diagnostics of the monomorphization run in progress, most recent first.")

(defparameter *generics-max-specializations* 1024
  "The ceiling on the number of specializations one module may require. Every type
   argument is a concrete type name, so the reachable set is finite; the cap turns a
   pathological module into a deterministic diagnostic instead of a long build.")

(defparameter *generics-reserved-heads*
  '("let" "match" "try" "if" "loop" "recur" "do"
    "module" "version" "imports" "exports"
    "def-fn" "def-struct" "def-enum" "def-array" "def-const" "def-global" "def-extern"
    "def-test" "def-macro"
    ;; the surface type constructors of docs/SPEC.md section 3.2 spell their parameters in
    ;; a bracket list too, as (fn [i32] -> i32 ! (pure)) does, so they never name a
    ;; generic declaration either. The closure type of issue #88 spells its parameters the
    ;; same way.
    "fn" "closure" "opt" "res" "slice" "own" "borrow" "borrow-mut")
  "The form heads that never name a generic declaration, so a list headed by one of them
   is never read as an instantiation site even when its second element is a bracket
   list, as the binding list of a let is.")

(defparameter *generics-scalar-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
  "The concrete scalar type names a type argument may name. The list matches the scalar
   types of the v0.1 lowering subset; the pass keeps its own copy so it stays loadable
   before src/lower/lower.lisp.")

(defparameter *generics-reserved-param-names*
  '("let" "match" "try" "if" "loop" "recur" "do" "when" "self"
    "module" "version" "imports" "exports"
    "def-fn" "def-struct" "def-enum" "def-array" "def-const" "def-global" "def-extern"
    "def-test" "def-macro"
    "fn" "closure" "captures" "opt" "res" "slice" "own" "borrow" "borrow-mut"
    "pure" "alloc" "io" "panic" "unsafe")
  "The reserved surface symbols and effect names a generic type parameter MUST NOT reuse
   (docs/GENERICS.md section 4.1). Scalar type names are checked separately against
   *generics-scalar-types*.")

(defun generics-diag (node code &key expected found (message "") repair-hint)
  "Record one diagnostic of stage generics at NODE and return nil."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "generics"
                         :span (and node (ast-node-p node) (ast-node-span node))
                         :expected expected
                         :found found
                         :message message
                         :repair-hint repair-hint)
        *generics-diagnostics*)
  nil)

(defun generics-describe (node)
  "A short deterministic description of NODE, for the found field of a diagnostic."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((node-symbol-name node) (format nil "symbol ~A" (node-symbol-name node)))
    ((node-list-p node)
     (format nil "list headed by ~A"
             (or (node-symbol-name (first (node-children node))) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun generics-bracket-p (node)
  "True when NODE is a square bracket list."
  (and node (eq (ast-node-kind node) :bracket-list)))

(defun generics-bound-param-token-p (name)
  "True when NAME is a bounded generic parameter header ending in a colon, such as t:."
  (and (stringp name)
       (> (length name) 1)
       (char= (char name (1- (length name))) #\:)))

(defun generics-parse-bounded-params (bracket)
  "Parse a generic type parameter list that may include trait bounds:
   [t], [t: eq], [t: eq hash], [a: eq b: ord], [a b: eq].
   Returns (values param-names bounds-alist ok error-node error-message).
   PARAM-NAMES lists every parameter name in source order; BOUNDS-ALIST maps each
   bounded parameter name to its list of trait names (in source order)."
  (if (not (generics-bracket-p bracket))
      (values nil nil nil bracket "the type parameter list must be a bracket list")
      (let ((children (node-children bracket)))
        (if (null children)
            (values nil nil nil bracket "the type parameter list must not be empty")
            (let ((params '())
                  (bounds '())
                  (current-param nil)
                  (current-bounds '()))
              (flet ((flush-current ()
                       (when current-param
                         (if (null current-bounds)
                             (return-from generics-parse-bounded-params
                               (values nil nil nil bracket
                                       (format nil "bounded type parameter ~A must name at least one trait"
                                               current-param)))
                             (push (cons current-param (nreverse current-bounds)) bounds))
                         (setf current-param nil
                               current-bounds '()))))
                (dolist (child children)
                  (let ((name (node-symbol-name child)))
                    (cond
                      ((null name)
                       (return-from generics-parse-bounded-params
                         (values nil nil nil child
                                 "each entry in a type parameter list must be a symbol")))
                      ((generics-bound-param-token-p name)
                       (flush-current)
                       (let ((bare (subseq name 0 (1- (length name)))))
                         (push bare params)
                         (setf current-param bare
                               current-bounds '())))
                      (current-param
                       (push name current-bounds))
                      (t
                       (push name params)))))
                (flush-current)
                (values (nreverse params) (nreverse bounds) t nil nil)))))))

(defun generics-ownership-type-arg-p (node)
  "True when NODE is a surface ownership type argument (own T), (borrow T), or
   (borrow-mut T) of issue #180."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let ((kids (node-children node)))
         (and (= (length kids) 2)
              (member (node-symbol-name (first kids))
                      '("own" "borrow" "borrow-mut") :test #'string=)
              (or (not (null (node-symbol-name (second kids))))
                  (generics-ownership-type-arg-p (second kids)))))))

(defun generics-nested-instantiation-p (node)
  "True when NODE is a (name [arg ...]) generic type instantiation used as a type
   argument, with no value arguments (docs/GENERICS.md section 6.1)."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let ((kids (node-children node)))
         (and (= (length kids) 2)
              (let ((head (node-symbol-name (first kids))))
                (and head
                     (not (member head *generics-reserved-heads* :test #'string=))
                     (generics-bracket-p (second kids))
                     (not (null (node-children (second kids))))))))))

(defun generics-type-arg-mangle (node)
  "The canonical mangle segment for a type argument node. A nested instantiation such as
   (pair [i32 i64]) spells its full generic mangle pair__i32_i64 (section 6.1)."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) (and (stringp node) node))
    ((node-symbol-name node) (node-symbol-name node))
    ((generics-ownership-type-arg-p node)
     (let ((kids (node-children node)))
       (let ((inner (generics-type-arg-mangle (second kids))))
         (and inner
              (format nil "~A_~A"
                      (substitute #\_ #\- (node-symbol-name (first kids)))
                      inner)))))
    ((generics-nested-instantiation-p node)
     (let* ((kids (node-children node))
            (head (node-symbol-name (first kids)))
            (parts (mapcar #'generics-type-arg-mangle
                           (node-children (second kids)))))
       (and head parts (every #'stringp parts)
            (generics-mangle head parts))))
    (t nil)))

(defun generics-type-arg-base-name (node)
  "The concrete base type name inside a type argument node (unwrapping ownership and a
   nested instantiation)."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) (and (stringp node) node))
    ((node-symbol-name node) (node-symbol-name node))
    ((generics-ownership-type-arg-p node)
     (generics-type-arg-base-name (second (node-children node))))
    ((generics-nested-instantiation-p node)
     (node-symbol-name (first (node-children node))))
    (t nil)))

(defun generics-lowercase-name-p (name)
  "True when NAME contains no uppercase character (docs/GENERICS.md section 4.1)."
  (and (stringp name)
       (every (lambda (ch) (not (upper-case-p ch))) name)))

(defun generics-type-arg-names (bracket)
  "The (values names ok) of a bracket list of concrete type arguments. OK is false when
   the node is not a bracket list, when it is empty, or when an element is neither a bare
   symbol nor an ownership wrapper type argument."
  (if (not (generics-bracket-p bracket))
      (values nil nil)
      (let ((names '())
            (ok t))
        (dolist (child (node-children bracket))
          (let ((name (generics-type-arg-mangle child)))
            (if name (push name names) (setf ok nil))))
        (values (nreverse names) (and ok (not (null names)))))))

(defun generics-distinct-p (names)
  "True when every string of NAMES appears exactly once."
  (let ((seen '()))
    (dolist (name names t)
      (when (member name seen :test #'string=)
        (return nil))
      (push name seen))))

(defun generics-mangle (name type-names)
  "The canonical mangled name of one instantiation of NAME at TYPE-NAMES."
  (format nil "~A__~{~A~^_~}" name type-names))

;;; -------------------------------------------------------------------------------------
;;; Templates, requests, and the monomorphization context
;;; -------------------------------------------------------------------------------------

(defstruct generics-template
  "One generic declaration: its name, its type parameters, and its surface node."
  (name "" :type string)
  (params '() :type list)
  (node nil))

(defstruct generics-request
  "One pending specialization: the mangled name, the kind, and the type arguments."
  (mangled "" :type string)
  (kind :fn)
  (name "" :type string)
  (type-names '() :type list)
  (type-nodes '() :type list))

(defstruct generics-context
  "The state of one monomorphization run."
  (fn-templates (make-hash-table :test #'equal) :type hash-table)
  (struct-templates (make-hash-table :test #'equal) :type hash-table)
  (enum-templates (make-hash-table :test #'equal) :type hash-table)
  (seen (make-hash-table :test #'equal) :type hash-table)
  (specializations (make-hash-table :test #'equal) :type hash-table)
  (type-names (make-hash-table :test #'equal) :type hash-table)
  (decl-names (make-hash-table :test #'equal) :type hash-table)
  (pending '() :type list)
  (aborted nil))

(defun generics-generic-decl-p (node head)
  "True when NODE is a generic (HEAD name [T ...] ...) declaration."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (equal head (node-symbol-name (first (node-children node))))
       (generics-bracket-p (third (node-children node)))))

(defun generics-template-member-p (node)
  "True when NODE is a generic def-fn, def-struct, or def-enum declaration."
  (or (generics-generic-decl-p node "def-fn")
      (generics-generic-decl-p node "def-struct")
      (generics-generic-decl-p node "def-enum")))

(defun generics-exports-member-p (node)
  "True when NODE is the surface (exports ...) member."
  (and (node-list-p node)
       (equal "exports" (node-symbol-name (first (node-children node))))))

(defun generics-module-p (node)
  "True when NODE is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (node-symbol-name (first (node-children node))))))

(defun generics-template-pool (context kind)
  "The template table of CONTEXT that holds the declarations of KIND."
  (ecase kind
    (:fn (generics-context-fn-templates context))
    (:struct (generics-context-struct-templates context))
    (:enum (generics-context-enum-templates context))))

(defun generics-template-kind-of (name context)
  "The kind (:fn, :struct, or :enum) of the generic template NAME in CONTEXT, or nil."
  (cond
    ((gethash name (generics-context-fn-templates context)) :fn)
    ((gethash name (generics-context-struct-templates context)) :struct)
    ((gethash name (generics-context-enum-templates context)) :enum)
    (t nil)))

(defun generics-find-template (name context)
  "Return (values template kind) for NAME across the fn, struct, and enum pools. KIND is
   :conflict when the same name is registered in more than one pool."
  (let ((fn (gethash name (generics-context-fn-templates context)))
        (st (gethash name (generics-context-struct-templates context)))
        (en (gethash name (generics-context-enum-templates context))))
    (cond
      ((or (and fn st) (and fn en) (and st en))
       (values (or fn st en) :conflict))
      (fn (values fn :fn))
      (st (values st :struct))
      (en (values en :enum))
      (t (values nil nil)))))

(defun generics-register-template (node kind context)
  "Register one generic declaration NODE of KIND in CONTEXT, or report a diagnostic.
   KIND is :fn, :struct, or :enum. The type parameter rules of docs/GENERICS.md
   section 4.1 are checked here: non-empty symbol list (the parser), lowercase names,
   distinct names, and names that are neither reserved/scalar nor an existing declaration."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (bracket (third kids))
         (existing-kind (and name (generics-template-kind-of name context))))
    (multiple-value-bind (params bounds ok err-node err-msg)
        (generics-parse-bounded-params bracket)
      (declare (ignore bounds))
      (cond
        ((null name)
         (generics-diag name-node "DRG-E3003"
                        :expected "a generic declaration name symbol"
                        :found (generics-describe name-node)
                        :message "A generic declaration must name itself with a symbol."
                        :repair-hint "write (def-fn identity [t] ((x t)) -> t ! (pure) x)"))
        ((not ok)
         (generics-diag (or err-node bracket) "DRG-E3003"
                        :expected "a non-empty bracket list of lowercase type parameter symbols"
                        :found (generics-describe (or err-node bracket))
                        :message (format nil "The type parameter list of ~A is malformed: ~A."
                                         name (or err-msg "invalid syntax"))
                        :repair-hint "write [t], or [a b] with one lowercase symbol per parameter"))
        ((some (lambda (p) (not (generics-lowercase-name-p p))) params)
         (let ((bad (find-if-not #'generics-lowercase-name-p params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "lowercase type parameter names"
                          :found bad
                          :message (format nil "The type parameter ~A in ~A must be a lowercase symbol."
                                           bad name)
                          :repair-hint (format nil "rename ~A to a lowercase name such as ~A"
                                               bad (string-downcase bad)))))
        ((some (lambda (p)
                 (or (member p *generics-reserved-param-names* :test #'string=)
                     (member p *generics-scalar-types* :test #'string=)))
               params)
         (let ((bad (find-if (lambda (p)
                               (or (member p *generics-reserved-param-names* :test #'string=)
                                   (member p *generics-scalar-types* :test #'string=)))
                             params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "a type parameter name that is not reserved or scalar"
                          :found bad
                          :message (format nil "The type parameter ~A in ~A reuses a reserved, effect, or scalar type name."
                                           bad name)
                          :repair-hint "choose a fresh lowercase parameter name such as t, u, a, or b")))
        ((some (lambda (p) (gethash p (generics-context-decl-names context))) params)
         (let ((bad (find-if (lambda (p) (gethash p (generics-context-decl-names context)))
                             params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "a type parameter name distinct from every declaration of this module"
                          :found bad
                          :message (format nil "The type parameter ~A in ~A is already the name of a declaration in this module."
                                           bad name)
                          :repair-hint "rename the type parameter or the conflicting declaration")))
        ((not (generics-distinct-p params))
         (generics-diag bracket "DRG-E3003"
                        :expected "distinct type parameter names"
                        :found (format nil "the names ~{~A~^ ~}" params)
                        :message (format nil "The type parameter ~A is declared twice in ~A."
                                         (generics-first-duplicate params) name)
                        :repair-hint "rename one of the two type parameters"))
        ((eq existing-kind kind)
         (generics-diag name-node "DRG-E3003"
                        :expected "a distinct generic declaration name"
                        :found name
                        :message (format nil "The generic name ~A is declared twice in this module." name)
                        :repair-hint "rename one of the two declarations"))
        (existing-kind
         (generics-diag name-node "DRG-E3003"
                        :expected "one generic declaration per name"
                        :found (format nil "a generic ~A and a generic ~A both named ~A"
                                       existing-kind kind name)
                        :message (format nil "The name ~A names two generic declarations in this module." name)
                        :repair-hint "rename one of the two declarations"))
        (t
         (setf (gethash name (generics-template-pool context kind))
               (make-generics-template :name name :params params :node node))
         (generics-check-template-recursive-layout node name kind params)
         name)))))

(defun generics-first-duplicate (names)
  "The first name of NAMES that appears more than once, or nil."
  (let ((seen '()))
    (dolist (name names nil)
      (when (member name seen :test #'string=)
        (return name))
      (push name seen))))

;;; -------------------------------------------------------------------------------------
;;; Recursive layout (docs/GENERICS.md section 4.2 and 7.2, DRG-E3017)
;;; -------------------------------------------------------------------------------------

(defun generics-node-matches-self-p (node name params)
  "True when NODE is an instantiation (NAME [P1 ... Pn]) of NAME at exactly PARAMS, the
   identical type-argument vector the declaration itself introduced."
  (and (generics-nested-instantiation-p node)
       (let* ((kids (node-children node))
              (head (node-symbol-name (first kids)))
              (args (node-children (second kids))))
         (and (string= head name)
              (= (length args) (length params))
              (every (lambda (arg param)
                       (equal (node-symbol-name arg) param))
                     args params)))))

(defun generics-type-contains-self-p (node name params)
  "True when the type NODE contains an instantiation of NAME at the identical PARAMS
   vector, at any depth."
  (cond
    ((null node) nil)
    ((generics-node-matches-self-p node name params) t)
    ((node-list-p node)
     (some (lambda (child) (generics-type-contains-self-p child name params))
           (node-children node)))
    (t nil)))

(defun generics-check-template-recursive-layout (node name kind params)
  "Reject a generic def-enum variant payload or def-struct field that carries the
   declaration's own instantiation at the identical type-argument vector (DRG-E3017),
   because its layout would never terminate. A recursion through a different vector is
   left to the bounded fixpoint (section 5.4)."
  (when (member kind '(:struct :enum))
    (dolist (entry (cdddr (node-children node)))
      (when (node-list-p entry)
        (let ((type-node (second (node-children entry))))
          (when (and type-node
                     (generics-type-contains-self-p type-node name params))
            (generics-diag type-node "DRG-E3017"
                           :expected "finite layout"
                           :found (generics-mangle name params)
                           :message (format nil "The generic ~A ~A has a recursive layout: a payload references ~A at the same type-argument vector."
                                            (if (eq kind :enum) "enum" "struct")
                                            name (generics-mangle name params))
                           :repair-hint "break the direct self reference, or recurse through a different type-argument vector")
            (return-from generics-check-template-recursive-layout nil))))))
  t)

;;; -------------------------------------------------------------------------------------
;;; Type parameter substitution
;;; -------------------------------------------------------------------------------------

(defun generics-subst-node (node substitutions)
  "NODE with every type parameter of SUBSTITUTIONS replaced by its concrete type name.
   The head of a :list form is left alone, so an operator or callee is never renamed;
   every child of a :bracket-list is substituted, because a bracket list of a generic
   body holds types and type arguments."
  (cond
    ((null node) node)
    ((eq (ast-node-kind node) :symbol)
     (let ((replacement (cdr (assoc (ast-node-value node) substitutions :test #'string=))))
       (cond
         ((null replacement) node)
         ((ast-node-p replacement) replacement)
         (t (make-ast-node :symbol replacement (ast-node-span node))))))
    ((node-list-p node)
     (let* ((children (node-children node))
            ;; a list whose head is a symbol is an operator form, so its head is left
            ;; alone. A list whose head is itself a list, such as a parameter list, has no
            ;; operator to protect and every child is substituted.
            (keep-head (and (eq (ast-node-kind node) :list)
                            (not (null (node-symbol-name (first children))))))
            (rewritten (mapcar (lambda (child)
                                 (generics-subst-node child substitutions))
                               (if keep-head (rest children) children))))
       (make-ast-node (ast-node-kind node)
                      (if keep-head
                          (cons (first children) rewritten)
                          rewritten)
                      (ast-node-span node))))
    (t node)))

(defun generics-instantiate-node (template mangled substitutions)
  "The specialization member node of TEMPLATE at MANGLED with SUBSTITUTIONS applied.
   The declaration keeps its head, its keyword, and its signature, and only its name and
   its type parameters change."
  (let* ((node (generics-template-node template))
         (children (node-children node)))
    (make-ast-node :list
                   (cons (first children)
                         (cons (make-ast-node :symbol mangled (ast-node-span node))
                               (mapcar (lambda (kid)
                                         (generics-subst-node kid substitutions))
                                       (cdddr children))))
                   (ast-node-span node))))

;;; -------------------------------------------------------------------------------------
;;; Instantiation sites
;;; -------------------------------------------------------------------------------------

(defun generics-instantiation-p (node)
  "True when NODE is an instantiation site: a list whose head is a name and whose second
   element is a bracket list of type arguments. A qualified head, the Type/member spelling
   of the associated functions of issue #175, is never an instantiation site here: the pass
   of src/assoc-fn.lisp instantiates a generic member right after this one."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let ((head (node-symbol-name (first (node-children node)))))
         (and head
              (not (member head *generics-reserved-heads* :test #'string=))
              (not (find #\/ head))
              (generics-bracket-p (second (node-children node)))))))

(defun generics-validate-type-arg (arg-node context)
  "Validate one concrete type argument ARG-NODE: a scalar or declared type name, an
   ownership wrapper, or a nested generic instantiation such as (pair [i32 i64]).
   Returns (values ok bad-name). A nested instantiation is enqueued as a request as a
   side effect, so its own specialization is emitted (docs/GENERICS.md section 4.7)."
  (cond
    ((null arg-node) (values nil "nothing"))
    ((not (ast-node-p arg-node))
     (if (and (stringp arg-node)
              (gethash arg-node (generics-context-type-names context)))
         (values t nil)
         (values nil (princ-to-string arg-node))))
    ((node-symbol-name arg-node)
     (let ((sym (node-symbol-name arg-node)))
       (if (gethash sym (generics-context-type-names context))
           (values t nil)
           (values nil sym))))
    ((generics-ownership-type-arg-p arg-node)
     (generics-validate-type-arg (second (node-children arg-node)) context))
    ((generics-nested-instantiation-p arg-node)
     (let* ((kids (node-children arg-node))
            (head (node-symbol-name (first kids)))
            (mangled (generics-request arg-node context)))
       (if mangled
           (progn
             (setf (gethash mangled (generics-context-type-names context)) t)
             (values t nil))
           (values nil (or head "nested instantiation")))))
    (t (values nil (generics-describe arg-node)))))

(defun generics-request (node context)
  "Validate the instantiation site NODE and enqueue its specialization in CONTEXT, or
   report a diagnostic. Returns the mangled name when the request was accepted. The same
   path serves generic def-fn calls and generic def-struct/def-enum type positions."
  (let* ((children (node-children node))
         (name (node-symbol-name (first children))))
    (multiple-value-bind (template kind) (generics-find-template name context)
      (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
        (cond
          ((not ok)
           (generics-diag (second children) "DRG-E3003"
                          :expected "a non-empty bracket list of concrete type names"
                          :found (generics-describe (second children))
                          :message (format nil "The type arguments of ~A must be a non empty bracket list of type names." name)
                          :repair-hint "write (identity [i32] x) or (maybe [i32])"))
          ((null template)
           (generics-diag node "DRG-E3003"
                          :expected "a generic declaration of this module"
                          :found (format nil "the non generic name ~A" name)
                          :message (format nil "~A is not declared as a generic, so it takes no type arguments." name)
                          :repair-hint "declare it with (def-fn name [T] ...), (def-struct name [T] ...), or (def-enum name [T] ...), or drop the type arguments"))
          ((eq kind :conflict)
           (generics-diag node "DRG-E3003"
                          :expected "one generic declaration per name"
                          :found (format nil "multiple generic declarations named ~A" name)
                          :message (format nil "The name ~A names more than one generic declaration." name)
                          :repair-hint "rename one of the generic declarations"))
          ((/= (length type-names) (length (generics-template-params template)))
           (generics-diag node "DRG-E3002"
                          :expected (format nil "~D type arguments for ~A"
                                            (length (generics-template-params template))
                                            name)
                          :found (format nil "~D type arguments: ~{~A~^ ~}" (length type-names) type-names)
                          :message (format nil "The instantiation of ~A takes ~D type arguments, not ~D."
                                           name
                                           (length (generics-template-params template))
                                           (length type-names))
                          :repair-hint "list one type argument per type parameter"))
          ((and (member kind '(:struct :enum)) (not (= (length children) 2)))
           (generics-diag node "DRG-E3003"
                          :expected (format nil "a bare type instantiation (~A [T ...])" name)
                          :found (format nil "~D elements" (length children))
                          :message (format nil "The generic ~A ~A is instantiated in a type position, which takes no value argument."
                                           (if (eq kind :enum) "enum" "struct") name)
                          :repair-hint "write the type argument list right after the type name"))
          (t
           (let ((arg-nodes (node-children (second children)))
                 (args-ok t))
             (dolist (arg-node arg-nodes)
               (multiple-value-bind (valid bad)
                   (generics-validate-type-arg arg-node context)
                 (unless valid
                   (generics-diag (second children) "DRG-E3003"
                                  :expected "a concrete scalar or declared struct/enum type name"
                                  :found (format nil "the type argument ~A" bad)
                                  :message (format nil "The type argument of ~A is not a concrete type name of this module." name)
                                  :repair-hint "use a scalar, a declared struct/enum, or a nested generic instantiation")
                   (setf args-ok nil))))
             (when (and args-ok (not (generics-context-aborted context)))
               (let ((mangled (generics-mangle name type-names)))
                 (unless (gethash mangled (generics-context-seen context))
                   (setf (generics-context-aborted context)
                         (>= (hash-table-count (generics-context-seen context))
                             *generics-max-specializations*))
                   (unless (generics-context-aborted context)
                     (setf (gethash mangled (generics-context-seen context))
                           (make-generics-request :mangled mangled
                                                  :kind kind
                                                  :name name
                                                  :type-names type-names
                                                  :type-nodes (copy-list arg-nodes)))
                     (push mangled (generics-context-pending context))))
                 (when (generics-context-aborted context)
                   (generics-diag node "DRG-E3003"
                                  :expected (format nil "at most ~D specializations"
                                                    *generics-max-specializations*)
                                  :found "more"
                                  :message "The generic instantiations of this module do not converge to a bounded set."
                                  :repair-hint "reduce the number of distinct instantiations"))
                 mangled)))))))))

(defun generics-check-match-arms (node context)
  "Reject a match whose arm patterns name different instantiations of one generic enum
   (docs/GENERICS.md section 4.2, DRG-E3003). An arm pattern may itself be the enum
   instantiation, as in ((maybe [i32]) body); ordinary variant arms omit the type
   arguments because the match type position fixes the single instantiation. Two arms of
   one match naming different vectors of the same enum are the conflict this detects."
  (let ((kids (node-children node))
        (seen-by-enum (make-hash-table :test #'equal)))
    (dolist (arm (cdddr kids))
      (when (node-list-p arm)
        (let ((pat (first (node-children arm))))
          (when (and (node-list-p pat) (generics-instantiation-p pat))
            (let ((enum-name (node-symbol-name (first (node-children pat)))))
              (when (and enum-name
                         (gethash enum-name (generics-context-enum-templates context)))
                (multiple-value-bind (type-names ok)
                    (generics-type-arg-names (second (node-children pat)))
                  (when ok
                    (let ((mangled (generics-mangle enum-name type-names))
                          (previous (gethash enum-name seen-by-enum)))
                      (if (and previous (not (string= previous mangled)))
                          (generics-diag pat "DRG-E3003"
                                         :expected previous
                                         :found mangled
                                         :message (format nil "The match arms mix different instantiations of the generic enum ~A: ~A and ~A."
                                                          enum-name previous mangled)
                                         :repair-hint "use the same type arguments on every arm, or omit them on ordinary variant arms")
                          (setf (gethash enum-name seen-by-enum) mangled)))))))))))))

(defun generics-scan (node context)
  "Visit every instantiation site of NODE and enqueue its specialization in CONTEXT.
   Match forms are checked for conflicting generic-enum arm instantiations first."
  (when (node-list-p node)
    (let ((head (node-symbol-name (first (node-children node)))))
      (when (equal head "match")
        (generics-check-match-arms node context))
      (when (generics-instantiation-p node)
        (generics-request node context))
      (dolist (child (node-children node))
        (generics-scan child context)))))

(defun generics-instantiate (request context)
  "Emit the concrete specialization of REQUEST in CONTEXT and scan it for further
   instantiations, which is how a generic that calls another generic is monomorphized."
  (let* ((template-table (generics-template-pool context (generics-request-kind request)))
         (template (gethash (generics-request-name request) template-table)))
    (when template
      (let* ((type-args (or (generics-request-type-nodes request)
                            (generics-request-type-names request)))
             (substitutions (mapcar #'cons (generics-template-params template)
                                    (mapcar (lambda (arg)
                                              (cond
                                                ((and (ast-node-p arg)
                                                      (node-symbol-name arg))
                                                 (node-symbol-name arg))
                                                ((and (ast-node-p arg)
                                                      (generics-nested-instantiation-p arg))
                                                 (generics-type-arg-mangle arg))
                                                (t arg)))
                                            type-args)))
             (mangled (generics-request-mangled request))
             (member (generics-instantiate-node template mangled substitutions)))
        (setf (gethash mangled (generics-context-specializations context)) member)
        (setf (gethash mangled (generics-context-type-names context)) t)
        (generics-scan member context)))))

(defun generics-expand (context)
  "Instantiate every pending request of CONTEXT to the fixpoint. Each round processes the
   pending requests in lexicographic order of their mangled names, so the order the call
   sites appear in never leaks into the emitted declarations."
  (loop
    (let ((batch (sort (copy-list (generics-context-pending context)) #'string<)))
      (setf (generics-context-pending context) '())
      (unless batch (return nil))
      (dolist (mangled batch)
        (let ((request (gethash mangled (generics-context-seen context))))
          (when request (generics-instantiate request context))))
      (when (generics-context-aborted context)
        (setf (generics-context-pending context) '())
        (return nil)))))

;;; -------------------------------------------------------------------------------------
;;; Rewriting the module
;;; -------------------------------------------------------------------------------------

(defun generics-rewrite-node (node context)
  "NODE with every instantiation site replaced by its mangled concrete name, or by a call
   to it when the instantiation names a generic function."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    ((generics-instantiation-p node)
     (let* ((children (node-children node))
            (name (node-symbol-name (first children)))
            (kind (generics-template-kind-of name context)))
       (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
         (let ((usable (and ok (or (eq kind :fn)
                                   (and (member kind '(:struct :enum))
                                        (= (length children) 2))))))
           (cond
             ((not usable) node)
             ((eq kind :fn)
              (make-ast-node :list
                             (cons (make-ast-node :symbol (generics-mangle name type-names)
                                                  (ast-node-span node))
                                   (mapcar (lambda (arg)
                                             (generics-rewrite-node arg context))
                                           (cddr children)))
                             (ast-node-span node)))
             (t (make-ast-node :symbol (generics-mangle name type-names)
                               (ast-node-span node))))))))
    (t (make-ast-node (ast-node-kind node)
                      (mapcar (lambda (child) (generics-rewrite-node child context))
                              (node-children node))
                      (ast-node-span node)))))

(defun generics-sorted-specializations (context)
  "Every emitted specialization of CONTEXT in lexicographic order of its mangled name.
   Each one is rewritten too, so a generic that calls another generic reaches the lowerer
   through the mangled name of the callee instead of through a type argument list."
  (let ((entries '()))
    (maphash (lambda (key value) (push (cons key value) entries))
             (generics-context-specializations context))
    (mapcar (lambda (entry)
              (generics-rewrite-node (cdr entry) context))
            (sort entries #'string< :key #'car))))

(defun generics-specialization-names (context name)
  "Every mangled name of CONTEXT that instantiates the generic NAME, sorted."
  (let ((prefix (concatenate 'string name "__"))
        (matches '()))
    (maphash (lambda (key value)
               (declare (ignore value))
               (when (and (>= (length key) (length prefix))
                          (string= prefix key :end1 (length prefix) :end2 (length prefix)))
                 (push key matches)))
             (generics-context-specializations context))
    (sort matches #'string<)))

(defun generics-rewrite-exports (member context)
  "The (exports ...) member MEMBER with every generic name replaced by the sorted list of
   its concrete specializations. A generic that nothing instantiates exports nothing."
  (let ((children (node-children member))
        (entries '()))
    (dolist (entry (rest children))
      (let ((name (node-symbol-name entry)))
        (cond
          ((and name (gethash name (generics-context-fn-templates context)))
           (dolist (mangled (generics-specialization-names context name))
             (push (make-ast-node :symbol mangled (ast-node-span entry)) entries)))
          ;; A generic def-struct or def-enum names a type, not a callable Core IR export.
          ;; Its bare entry is removed here; the concrete specializations are ordinary
          ;; types the function exports reference by their mangled name (section 4.6).
          ((and name
                (or (gethash name (generics-context-struct-templates context))
                    (gethash name (generics-context-enum-templates context))))
           nil)
          (t
           (push (generics-rewrite-node entry context) entries)))))
    (make-ast-node :list
                   (cons (first children) (nreverse entries))
                   (ast-node-span member))))

(defun generics-rebuild-module (module context)
  "The (module ...) node MODULE with the generic declarations removed, the sorted
   specializations inserted where the first generic declaration stood, and every
   instantiating member rewritten."
  (let* ((children (node-children module))
         (specializations (generics-sorted-specializations context))
         (emitted nil)
         (members '()))
    (dolist (member (cddr children))
      (cond
        ((generics-template-member-p member)
         (unless emitted
           (setf members (append (reverse specializations) members))
           (setf emitted t)))
        ((generics-exports-member-p member)
         (push (generics-rewrite-exports member context) members))
        (t
         (push (generics-rewrite-node member context) members))))
    (unless emitted
      (setf members (append (reverse specializations) members)))
    (make-ast-node :list
                   (append (list (first children) (second children))
                           (nreverse members))
                   (ast-node-span module))))

(defun generics-replace-module (nodes old new)
  "The top level list NODES with the module node OLD replaced by NEW."
  (mapcar (lambda (node) (if (eq node old) new node)) nodes))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun generics-context-tail-p (nodes)
  "True when NODES holds exactly one surface module form, and so is the shape the
   monomorphization pass rewrites. A program of any other shape is returned untouched
   and the lowerer reports its own diagnostic about it."
  (= 1 (length (remove-if-not #'generics-module-p nodes))))

(defun generics-collect-domain (members context)
  "Record every concrete type name the module declares, so a type argument can name it."
  (dolist (name *generics-scalar-types*)
    (setf (gethash name (generics-context-type-names context)) t))
  (dolist (member members)
    (when (and (node-list-p member)
               (member (node-symbol-name (first (node-children member)))
                       '("def-fn" "def-struct" "def-enum" "def-array"
                         "def-const" "def-global" "def-extern")
                       :test #'string=))
      (let ((name (node-symbol-name (second (node-children member)))))
        (when name
          (setf (gethash name (generics-context-decl-names context)) t))
        (when (and name
                   (member (node-symbol-name (first (node-children member)))
                           '("def-struct" "def-enum" "def-array")
                           :test #'string=)
                   (not (generics-template-member-p member)))
          (setf (gethash name (generics-context-type-names context)) t))))))

(defun monomorphize-module (nodes)
  "Monomorphize the generic declarations and instantiation sites of the surface AST NODES.
   Returns (values new-nodes diagnostics). NEW-NODES is the very same list NODES whenever
   the program declares no generic and instantiates nothing, so a non generic module is
   passed to the lowerer node for node and stays byte identical. When any diagnostic is
   recorded NEW-NODES is nil, so a rejected program never yields a partial tree."
  (let ((*generics-diagnostics* nil))
    (if (not (generics-context-tail-p nodes))
        (values nodes nil)
        (let* ((module (find-if #'generics-module-p nodes))
               (members (cddr (node-children module)))
               (context (make-generics-context)))
          (generics-collect-domain members context)
          (dolist (member members)
            (cond
              ((generics-generic-decl-p member "def-fn")
               (generics-register-template member :fn context))
              ((generics-generic-decl-p member "def-struct")
               (generics-register-template member :struct context))
              ((generics-generic-decl-p member "def-enum")
               (generics-register-template member :enum context))))
          (dolist (member members)
            (unless (generics-template-member-p member)
              (generics-scan member context)))
          (generics-expand context)
          (cond
            (*generics-diagnostics*
             (values nil (nreverse *generics-diagnostics*)))
            ((and (zerop (hash-table-count (generics-context-fn-templates context)))
                  (zerop (hash-table-count (generics-context-struct-templates context)))
                  (zerop (hash-table-count (generics-context-enum-templates context)))
                  (zerop (hash-table-count (generics-context-specializations context))))
             (values nodes nil))
            (t
             (values (generics-replace-module nodes
                                              module
                                              (generics-rebuild-module module context))
                     nil)))))))

(defun monomorphize-source (source &key (file "<input>"))
  "Read surface SOURCE text and monomorphize its generics.
   Returns (values nodes diagnostics), where NODES is the program the lowerer would see:
   every instantiation resolved to a concrete specialization and no generic declaration
   left. Reader diagnostics are returned as recorded."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (monomorphize-module nodes))))
