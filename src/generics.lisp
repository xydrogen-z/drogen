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

(defparameter *generics-max-depth* 32
  "The ceiling on the nesting depth of generic instantiation chains (docs/GENERICS.md
   section 5.4). A request seeded from a non-generic site has depth 1; a request produced
   while expanding a request of depth d has depth d + 1.")

(defparameter *generics-reserved-heads*
  '("let" "match" "try" "if" "loop" "recur" "do"
    "module" "version" "imports" "exports"
    "def-fn" "def-struct" "def-enum" "def-array" "def-const" "def-global" "def-extern" "def-callback"
    "def-test" "def-macro" "def-trait" "def-impl" "impl"
    ;; the surface type constructors of docs/SPEC.md section 3.2 spell their parameters in
    ;; a bracket list too, as (fn [i32] -> i32 ! (pure)) does, so they never name a
    ;; generic declaration either. The closure type of issue #88 spells its parameters the
    ;; same way.
    "fn" "closure" "closure-call" "captures" "opt" "res" "slice" "ptr" "mut-ptr"
    "own" "borrow" "borrow-mut")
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
    "def-fn" "def-struct" "def-enum" "def-array" "def-const" "def-global" "def-extern" "def-callback"
    "def-test" "def-macro" "def-trait" "def-impl" "impl"
    "fn" "closure" "closure-call" "captures" "opt" "res" "slice" "ptr" "mut-ptr"
    "own" "borrow" "borrow-mut"
    "pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "Reserved surface symbols that must not be used as generic type parameter names.")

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

(defun generics-compound-type-arg-p (node)
  "True when NODE is a surface compound type argument such as (opt T), (res T E),
   (slice T), (ptr T), or (mut-ptr T)."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let* ((kids (node-children node))
              (head (node-symbol-name (first kids))))
         (and head
              (cond
                ((member head '("opt" "slice" "ptr" "mut-ptr") :test #'string=)
                 (= (length kids) 2))
                ((string= head "res")
                 (= (length kids) 3))
                (t nil))))))

(defun generics-nested-instantiation-p (node)
  "True when NODE is a nested generic type instantiation (name [arg ...]) with no value args."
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
  "The canonical mangle segment for a type argument node."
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
    ((generics-compound-type-arg-p node)
     (let* ((kids (node-children node))
            (head (substitute #\_ #\- (node-symbol-name (first kids))))
            (parts (mapcar #'generics-type-arg-mangle (rest kids))))
       (and (every #'stringp parts)
            (format nil "~A_~{~A~^_~}" head parts))))
    ((generics-nested-instantiation-p node)
     (let* ((kids (node-children node))
            (head (substitute #\_ #\/ (node-symbol-name (first kids))))
            (parts (mapcar #'generics-type-arg-mangle (node-children (second kids)))))
       (and parts (every #'stringp parts)
            (generics-mangle head parts))))
    (t nil)))

(defun generics-type-arg-base-name (node)
  "The concrete base type name inside a type argument node (unwrapping ownership)."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) (and (stringp node) node))
    ((node-symbol-name node) (node-symbol-name node))
    ((generics-ownership-type-arg-p node)
     (generics-type-arg-base-name (second (node-children node))))
    ((generics-nested-instantiation-p node)
     (node-symbol-name (first (node-children node))))
    (t nil)))

(defun generics-type-arg-size (node)
  "Structural AST size of a type argument node, used to detect growing instantiation cycles."
  (cond
    ((null node) 0)
    ((not (ast-node-p node)) 1)
    ((node-symbol-name node) 1)
    ((node-list-p node)
     (let ((sum 1))
       (dolist (child (node-children node) sum)
         (incf sum (generics-type-arg-size child)))))
    (t 1)))

(defun generics-type-args-total-size (nodes)
  "Total structural size of a list of type argument nodes."
  (let ((sum 0))
    (dolist (node nodes sum)
      (incf sum (generics-type-arg-size node)))))

(defun generics-type-arg-names (bracket)
  "The (values names ok) of a bracket list of concrete type arguments. OK is false when
   the node is not a bracket list, when it is empty, or when an element is not a valid
   type argument."
  (if (not (generics-bracket-p bracket))
      (values nil nil)
      (let ((names '())
            (ok t))
        (dolist (child (node-children bracket))
          (let ((name (generics-type-arg-mangle child)))
            (if name (push name names) (setf ok nil))))
        (values (nreverse names) (and ok (not (null names)))))))

(defun generics-lowercase-name-p (name)
  "True when NAME contains no uppercase characters (docs/GENERICS.md section 4.1)."
  (and (stringp name)
       (every (lambda (ch) (not (upper-case-p ch))) name)))

(defun generics-reserved-sep-p (name)
  "True when NAME contains the reserved double-underscore mangling separator."
  (and (stringp name) (not (null (search "__" name)))))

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
  "One generic declaration: its name, its type parameters, its kind, and its surface node."
  (name "" :type string)
  (kind :fn)
  (params '() :type list)
  (node nil))

(defstruct generics-request
  "One pending specialization: the mangled name, the kind, type arguments, and chain."
  (mangled "" :type string)
  (kind :fn)
  (name "" :type string)
  (type-names '() :type list)
  (type-nodes '() :type list)
  (depth 1 :type fixnum)
  (chain '() :type list)
  (chain-sizes '() :type list))

(defstruct generics-context
  "The state of one monomorphization run."
  (fn-templates (make-hash-table :test #'equal) :type hash-table)
  (struct-templates (make-hash-table :test #'equal) :type hash-table)
  (enum-templates (make-hash-table :test #'equal) :type hash-table)
  (seen (make-hash-table :test #'equal) :type hash-table)
  (specializations (make-hash-table :test #'equal) :type hash-table)
  (type-names (make-hash-table :test #'equal) :type hash-table)
  (decl-names (make-hash-table :test #'equal) :type hash-table)
  (all-template-params (make-hash-table :test #'equal) :type hash-table)
  (exempt-decl-names '() :type list)
  (external-generics '() :type list)
  (pending '() :type list)
  (current-depth 0 :type fixnum)
  (current-chain '() :type list)
  (current-chain-sizes '() :type list)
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

(defun generics-find-template (name context)
  "Return (values template kind) for NAME across fn, struct, and enum pools."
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

(defun generics-any-template-p (name context)
  "True when NAME is registered in any generic template table of CONTEXT."
  (and (stringp name)
       (or (gethash name (generics-context-fn-templates context))
           (gethash name (generics-context-struct-templates context))
           (gethash name (generics-context-enum-templates context)))))

(defun generics-has-templates-p (context)
  "True when CONTEXT holds at least one generic declaration."
  (or (plusp (hash-table-count (generics-context-fn-templates context)))
      (plusp (hash-table-count (generics-context-struct-templates context)))
      (plusp (hash-table-count (generics-context-enum-templates context)))))

(defun generics-node-matches-self-p (node name params)
  "True when NODE is an instantiation (NAME [P1 ... Pn]) matching NAME and PARAMS."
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
  "True when type NODE contains an instantiation of NAME at identical PARAMS."
  (cond
    ((null node) nil)
    ((generics-node-matches-self-p node name params) t)
    ((node-list-p node)
     (some (lambda (child) (generics-type-contains-self-p child name params))
           (node-children node)))
    (t nil)))

(defun generics-check-template-recursive-layout (node name kind params)
  "Reject a generic def-struct or def-enum whose field or variant payload directly
   references its own instantiation at the identical type-argument vector (DRG-E3017)."
  (when (member kind '(:struct :enum))
    (dolist (entry (cdddr (node-children node)))
      (when (node-list-p entry)
        (let ((type-node (second (node-children entry))))
          (when (and type-node (generics-type-contains-self-p type-node name params))
            (generics-diag type-node "DRG-E3017"
                           :expected "finite layout"
                           :found (generics-mangle name params)
                           :message (format nil "The generic ~A ~A has a recursive layout referencing ~A."
                                            (if (eq kind :enum) "enum" "struct")
                                            name
                                            (generics-mangle name params))
                           :repair-hint "break the direct self-reference or remove the recursive payload")
            (return nil)))))))

(defun generics-register-template (node kind context)
  "Register one generic declaration NODE of KIND in CONTEXT, or report a diagnostic."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (bracket (third kids)))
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
                        :expected "a bracket list of type parameter names or bounds"
                        :found (generics-describe (or err-node bracket))
                        :message (format nil "The type parameter list of ~A is malformed: ~A."
                                         name (or err-msg "invalid syntax"))
                        :repair-hint "write [t], [t: eq], or [a: eq b: ord]"))
        ((some (lambda (p) (not (generics-lowercase-name-p p))) params)
         (let ((bad (find-if-not #'generics-lowercase-name-p params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "lowercase type parameter names"
                          :found bad
                          :message (format nil "Type parameter ~A in ~A must be lowercase." bad name)
                          :repair-hint (format nil "rename ~A to ~A" bad (string-downcase bad)))))
        ((some (lambda (p)
                 (or (member p *generics-reserved-param-names* :test #'string=)
                     (member p *generics-scalar-types* :test #'string=)))
               params)
         (let ((bad (find-if (lambda (p)
                               (or (member p *generics-reserved-param-names* :test #'string=)
                                   (member p *generics-scalar-types* :test #'string=)))
                             params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "a non-reserved, non-scalar type parameter name"
                          :found bad
                          :message (format nil "Type parameter ~A in ~A cannot reuse a reserved or scalar name." bad name)
                          :repair-hint "choose a fresh lowercase parameter name such as t, u, a, or b")))
        ((not (generics-distinct-p params))
         (generics-diag bracket "DRG-E3003"
                        :expected "distinct type parameter names"
                        :found (format nil "the names ~{~A~^ ~}" params)
                        :message (format nil "The type parameter ~A is declared twice in ~A."
                                         (generics-first-duplicate params) name)
                        :repair-hint "rename one of the two type parameters"))
        ((gethash name (generics-template-pool context kind))
         (generics-diag name-node "DRG-E3003"
                        :expected "a distinct generic declaration name"
                        :found name
                        :message (format nil "The generic name ~A is declared twice in this module." name)
                        :repair-hint "rename one of the two declarations"))
        ((generics-any-template-p name context)
         (generics-diag name-node "DRG-E3003"
                        :expected "a distinct generic declaration name"
                        :found (format nil "multiple generic declarations named ~A" name)
                        :message (format nil "The name ~A names two generic declarations in this module." name)
                        :repair-hint "rename one of the two declarations"))
        (t
         (setf (gethash name (generics-template-pool context kind))
               (make-generics-template :name name :kind kind :params params :node node))
         (dolist (p params)
           (push name (gethash p (generics-context-all-template-params context))))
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
;;; Type parameter substitution
;;; -------------------------------------------------------------------------------------

(defun generics-closure-generic-p (node)
  "True when NODE is a generic closure form (closure [t ...] (captures ...) ...)."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let ((kids (node-children node)))
         (and (>= (length kids) 2)
              (equal "closure" (node-symbol-name (first kids)))
              (generics-bracket-p (second kids))
              ;; Distinguish from closure type (closure [T] -> R ! (eff))
              (not (equal "->" (node-symbol-name (third kids))))))))

(defun generics-subst-node (node substitutions)
  "NODE with every type parameter of SUBSTITUTIONS replaced by its concrete type name.
   The head of a :list form is left alone, so an operator or callee is never renamed;
   every child of a :bracket-list is substituted, because a bracket list of a generic
   body holds types and type arguments. Generic closures shadow their own parameters."
  (cond
    ((null node) node)
    ((eq (ast-node-kind node) :symbol)
     (let ((replacement (cdr (assoc (ast-node-value node) substitutions :test #'string=))))
       (cond
         ((null replacement) node)
         ((ast-node-p replacement) replacement)
         (t (make-ast-node :symbol replacement (ast-node-span node))))))
    ((node-list-p node)
     (let* ((children (node-children node)))
       (when (generics-closure-generic-p node)
         (multiple-value-bind (cparams ok)
             (generics-type-arg-names (second children))
           (when ok
             (let ((filtered (remove-if (lambda (pair)
                                          (member (car pair) cparams :test #'string=))
                                        substitutions)))
               (return-from generics-subst-node
                 (make-ast-node :list
                                (append (list (first children) (second children))
                                        (mapcar (lambda (child)
                                                  (generics-subst-node child filtered))
                                                (cddr children)))
                                (ast-node-span node)))))))
       (let* (;; a list whose head is a symbol is an operator form, so its head is left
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
                        (ast-node-span node)))))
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
;;; Generic closures and capture checks (docs/GENERICS.md section 4.4)
;;; -------------------------------------------------------------------------------------

(defun generics-type-ast-equal-p (a b)
  "True when two surface type AST nodes A and B are structurally identical."
  (cond
    ((and (null a) (null b)) t)
    ((or (null a) (null b)) nil)
    ((and (ast-node-p a) (ast-node-p b))
     (and (eq (ast-node-kind a) (ast-node-kind b))
          (cond
            ((node-list-p a)
             (let ((ka (node-children a))
                   (kb (node-children b)))
               (and (= (length ka) (length kb))
                    (every #'generics-type-ast-equal-p ka kb))))
            (t (equal (ast-node-value a) (ast-node-value b))))))
    (t (equal a b))))

(defun generics-validate-closure-params (closure-node context)
  "Validate the type parameter list of a generic closure form.
   Returns (values params ok)."
  (let ((bracket (second (node-children closure-node))))
    (multiple-value-bind (params bounds ok err-node err-msg)
        (generics-parse-bounded-params bracket)
      (declare (ignore bounds))
      (cond
        ((not ok)
         (generics-diag (or err-node bracket) "DRG-E3003"
                        :expected "a bracket list of type parameter names"
                        :found (generics-describe (or err-node bracket))
                        :message (format nil "Malformed closure type parameter list: ~A."
                                         (or err-msg "invalid syntax"))
                        :repair-hint "write (closure [t] (captures ...) ((x t)) -> t ! (alloc) body)")
         (values nil nil))
        ((some (lambda (p) (not (generics-lowercase-name-p p))) params)
         (let ((bad (find-if-not #'generics-lowercase-name-p params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "lowercase type parameter names"
                          :found bad
                          :message (format nil "Closure type parameter ~A must be lowercase." bad)
                          :repair-hint (format nil "rename ~A to ~A" bad (string-downcase bad)))
           (values nil nil)))
        ((some (lambda (p)
                 (or (member p *generics-reserved-param-names* :test #'string=)
                     (member p *generics-scalar-types* :test #'string=)
                     (gethash p (generics-context-decl-names context))))
               params)
         (let ((bad (find-if (lambda (p)
                               (or (member p *generics-reserved-param-names* :test #'string=)
                                   (member p *generics-scalar-types* :test #'string=)
                                   (gethash p (generics-context-decl-names context))))
                             params)))
           (generics-diag bracket "DRG-E3003"
                          :expected "a fresh lowercase type parameter name"
                          :found bad
                          :message (format nil "Closure type parameter ~A reuses a reserved, scalar, or declared name." bad)
                          :repair-hint "choose a fresh lowercase parameter name such as u or a")
           (values nil nil)))
        ((not (generics-distinct-p params))
         (generics-diag bracket "DRG-E3003"
                        :expected "distinct closure type parameter names"
                        :found (format nil "~{~A~^ ~}" params)
                        :message (format nil "Closure type parameter ~A is declared twice."
                                         (generics-first-duplicate params))
                        :repair-hint "rename one of the duplicate type parameters")
         (values nil nil))
        (t (values params t))))))

(defun generics-check-closure-captures (closure-node env context check-types-p)
  "Check captures of CLOSURE-NODE: forbid capturing a generic declaration, and when
   CHECK-TYPES-P is true, verify capture types match the enclosing raw binding types."
  (let* ((kids (node-children closure-node))
         (is-gen (generics-closure-generic-p closure-node))
         (captures-node (if is-gen (third kids) (second kids))))
    (when (and (node-list-p captures-node)
               (equal "captures" (node-symbol-name (first (node-children captures-node)))))
      (dolist (entry (rest (node-children captures-node)))
        (when (and (node-list-p entry) (>= (length (node-children entry)) 2))
          (let* ((parts (node-children entry))
                 (cap-name (node-symbol-name (first parts)))
                 (cap-type (second parts))
                 (bound (and cap-name (assoc cap-name env :test #'string=))))
            (when (and cap-name (generics-any-template-p cap-name context))
              (generics-diag entry "DRG-E3003"
                             :expected "a value binding of the enclosing scope"
                             :found (format nil "generic declaration ~A" cap-name)
                             :message (format nil "A closure must not capture generic declaration ~A." cap-name)
                             :repair-hint "call an explicit instantiation of the generic inside the closure body"))
            (when (and check-types-p bound
                       (not (generics-type-ast-equal-p (cdr bound) cap-type)))
              (generics-diag entry "DRG-E3003"
                             :expected (print-program (list (cdr bound)))
                             :found (print-program (list cap-type))
                             :message (format nil "Capture ~A does not repeat the exact declared type of the enclosing binding."
                                              cap-name)
                             :repair-hint "repeat the enclosing binding type verbatim, including type parameters"))))))))

(defun generics-check-template-closures (node env context)
  "Walk a generic def-fn body checking closure capture rules before substitution."
  (when (node-list-p node)
    (let* ((kids (node-children node))
           (head (node-symbol-name (first kids))))
      (cond
        ((equal head "closure")
         (when (not (equal "->" (node-symbol-name (third kids))))
           (generics-check-closure-captures node env context t)
           (let* ((is-gen (generics-closure-generic-p node))
                  (params-node (if is-gen (fourth kids) (third kids)))
                  (body-forms (if is-gen (nthcdr 8 kids) (nthcdr 7 kids)))
                  (inner-env (copy-list env)))
             (when (node-list-p params-node)
               (dolist (p (node-children params-node))
                 (when (and (node-list-p p) (= (length (node-children p)) 2))
                   (let ((pn (node-symbol-name (first (node-children p)))))
                     (when pn (push (cons pn (second (node-children p))) inner-env))))))
             (dolist (b body-forms)
               (generics-check-template-closures b inner-env context)))))
        ((equal head "let")
         (let ((bindings-node (second kids))
               (inner-env (copy-list env)))
           (when (node-list-p bindings-node)
             (dolist (b (node-children bindings-node))
               (when (and (node-list-p b) (= (length (node-children b)) 3))
                 (let* ((bparts (node-children b))
                        (bname (node-symbol-name (first bparts)))
                        (btype (second bparts))
                        (bval (third bparts)))
                   (generics-check-template-closures bval inner-env context)
                   (when bname (push (cons bname btype) inner-env))))))
           (dolist (body (cddr kids))
             (generics-check-template-closures body inner-env context))))
        (t
         (dolist (child kids)
           (generics-check-template-closures child env context)))))))

(defun generics-closure-rewrite-body (closure-node type-args-bracket context)
  "Specialize a generic closure form (closure [u ...] (captures ...) ...) at TYPE-ARGS-BRACKET."
  (multiple-value-bind (cparams cok) (generics-validate-closure-params closure-node context)
    (multiple-value-bind (type-names tok) (generics-type-arg-names type-args-bracket)
      (cond
        ((not cok) closure-node)
        ((not tok)
         (generics-diag type-args-bracket "DRG-E3003"
                        :expected "a non-empty bracket list of concrete type names"
                        :found (generics-describe type-args-bracket)
                        :message "Type arguments for a generic closure must be a non-empty bracket list of types."
                        :repair-hint "write (closure-call f [i32] x)")
         closure-node)
        ((/= (length type-names) (length cparams))
         (generics-diag type-args-bracket "DRG-E3002"
                        :expected (format nil "~D type arguments" (length cparams))
                        :found (format nil "~D type arguments" (length type-names))
                        :message (format nil "Generic closure expects ~D type arguments, not ~D."
                                         (length cparams) (length type-names))
                        :repair-hint "supply one concrete type argument per closure type parameter")
         closure-node)
        (t
         (let* ((arg-nodes (node-children type-args-bracket))
                (substs (mapcar #'cons cparams
                                (mapcar (lambda (arg)
                                          (or (node-symbol-name arg)
                                              (generics-type-arg-mangle arg)))
                                        arg-nodes)))
                (kids (node-children closure-node)))
           (make-ast-node :list
                          (cons (first kids)
                                (mapcar (lambda (kid) (generics-subst-node kid substs))
                                        (cddr kids)))
                          (ast-node-span closure-node))))))))

(defun generics-closure-type-specialize (closure-type-node type-params type-args-bracket)
  "Substitute TYPE-PARAMS with TYPE-ARGS-BRACKET inside a (closure [...] -> R ! (eff)) type node."
  (let* ((arg-nodes (node-children type-args-bracket))
         (substs (mapcar #'cons type-params
                         (mapcar (lambda (arg)
                                   (or (node-symbol-name arg)
                                       (generics-type-arg-mangle arg)))
                                 arg-nodes))))
    (generics-subst-node closure-type-node substs)))

(defun generics-expand-generic-closures (node env context)
  "Expand let-bound and inline generic closures within expression NODE.
   ENV is an alist mapping binding-name -> (params closure-type-node closure-expr-node table)."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    (t
     (let* ((kids (node-children node))
            (head (node-symbol-name (first kids))))
       (cond
         ;; Inline generic closure call: (closure-call (closure [u] ...) [i32] arg ...)
         ((and (equal head "closure-call")
               (>= (length kids) 3)
               (generics-closure-generic-p (second kids))
               (generics-bracket-p (third kids)))
          (let* ((spec-closure (generics-closure-rewrite-body (second kids) (third kids) context))
                 (rewritten-closure (generics-expand-generic-closures spec-closure env context))
                 (rewritten-args (mapcar (lambda (a)
                                           (generics-expand-generic-closures a env context))
                                         (cdddr kids))))
            (make-ast-node :list
                           (cons (first kids) (cons rewritten-closure rewritten-args))
                           (ast-node-span node))))
         ;; Call to let-bound generic closure: (closure-call f [i32] arg ...) or missing bracket
         ((and (equal head "closure-call")
               (>= (length kids) 2)
               (let ((cname (node-symbol-name (second kids))))
                 (and cname (assoc cname env :test #'string=))))
          (let* ((cname (node-symbol-name (second kids)))
                 (entry (cdr (assoc cname env :test #'string=)))
                 (cparams (first entry))
                 (table (fourth entry)))
            (if (not (and (>= (length kids) 3) (generics-bracket-p (third kids))))
                (progn
                  (generics-diag node "DRG-E3003"
                                 :expected (format nil "explicit type arguments for generic closure ~A" cname)
                                 :found (generics-describe node)
                                 :message (format nil "Call to generic closure ~A requires explicit type arguments." cname)
                                 :repair-hint (format nil "write (closure-call ~A [i32] ...)" cname))
                  node)
                (multiple-value-bind (type-names tok) (generics-type-arg-names (third kids))
                  (cond
                    ((not tok)
                     (generics-diag (third kids) "DRG-E3003"
                                    :expected "a non-empty bracket list of concrete type names"
                                    :found (generics-describe (third kids))
                                    :message (format nil "Invalid type arguments for generic closure ~A." cname)
                                    :repair-hint (format nil "write (closure-call ~A [i32] ...)" cname))
                     node)
                    ((/= (length type-names) (length cparams))
                     (generics-diag (third kids) "DRG-E3002"
                                    :expected (format nil "~D type arguments for ~A" (length cparams) cname)
                                    :found (format nil "~D type arguments" (length type-names))
                                    :message (format nil "Generic closure ~A expects ~D type arguments, not ~D."
                                                     cname (length cparams) (length type-names))
                                    :repair-hint "supply one concrete type argument per closure type parameter")
                     node)
                    (t
                     (let ((mangled (generics-mangle cname type-names)))
                       (unless (gethash mangled table)
                         (setf (gethash mangled table)
                               (cons (third kids)
                                     (generics-closure-rewrite-body (third entry) (third kids) context))))
                       (make-ast-node :list
                                      (cons (first kids)
                                            (cons (make-ast-node :symbol mangled (ast-node-span (second kids)))
                                                  (mapcar (lambda (a)
                                                            (generics-expand-generic-closures a env context))
                                                          (cdddr kids))))
                                      (ast-node-span node)))))))))
         ;; Bare generic closure form not immediately applied: validate its params
         ((generics-closure-generic-p node)
          (generics-validate-closure-params node context)
          (make-ast-node (ast-node-kind node)
                         (cons (first kids)
                               (cons (second kids)
                                     (mapcar (lambda (c) (generics-expand-generic-closures c env context))
                                             (cddr kids))))
                         (ast-node-span node)))
         ;; let form: intercept bindings whose RHS is a generic closure
         ((and (equal head "let") (node-list-p (second kids)))
          (let ((new-env (copy-list env))
                (binding-records '()))
            (dolist (b (node-children (second kids)))
              (if (and (node-list-p b)
                       (= (length (node-children b)) 3)
                       (generics-closure-generic-p (third (node-children b))))
                  (let* ((bparts (node-children b))
                         (bname (node-symbol-name (first bparts)))
                         (btype (second bparts))
                         (bval (third bparts)))
                    (multiple-value-bind (cparams cok) (generics-validate-closure-params bval context)
                      (when (and bname cok)
                        (let ((entry (list cparams btype bval (make-hash-table :test #'equal))))
                          (push (cons bname entry) new-env)
                          (push (list :generic b bname entry) binding-records)))))
                  (let ((rewritten-b (if (and (node-list-p b) (= (length (node-children b)) 3))
                                         (let ((bp (node-children b)))
                                           (make-ast-node :list
                                                          (list (first bp)
                                                                (second bp)
                                                                (generics-expand-generic-closures
                                                                 (third bp) new-env context))
                                                          (ast-node-span b)))
                                         (generics-expand-generic-closures b new-env context))))
                    (push (list :normal rewritten-b) binding-records))))
            (let* ((new-bodies (mapcar (lambda (body)
                                         (generics-expand-generic-closures body new-env context))
                                       (cddr kids)))
                   (final-bindings '()))
              (dolist (rec (nreverse binding-records))
                (if (eq (first rec) :normal)
                    (push (second rec) final-bindings)
                    (let* ((orig-b (second rec))
                           (entry (fourth rec))
                           (cparams (first entry))
                           (btype (second entry))
                           (table (fourth entry))
                           (pairs '()))
                      (maphash (lambda (k v) (push (cons k v) pairs)) table)
                      (dolist (pair (sort pairs #'string< :key #'car))
                        (let* ((mangled (car pair))
                               (bracket (car (cdr pair)))
                               (spec-rhs (cdr (cdr pair)))
                               (spec-type (generics-closure-type-specialize btype cparams bracket)))
                          (push (make-ast-node :list
                                               (list (make-ast-node :symbol mangled (ast-node-span orig-b))
                                                     spec-type
                                                     spec-rhs)
                                               (ast-node-span orig-b))
                                final-bindings))))))
              (if (null final-bindings)
                  (if (= (length new-bodies) 1)
                      (first new-bodies)
                      (make-ast-node :list
                                     (cons (make-ast-node :symbol "do" (ast-node-span node))
                                           new-bodies)
                                     (ast-node-span node)))
                  (make-ast-node :list
                                 (cons (first kids)
                                       (cons (make-ast-node (ast-node-kind (second kids))
                                                            (nreverse final-bindings)
                                                            (ast-node-span (second kids)))
                                             new-bodies))
                                 (ast-node-span node))))))
         (t
          (make-ast-node (ast-node-kind node)
                         (mapcar (lambda (c) (generics-expand-generic-closures c env context))
                                 kids)
                         (ast-node-span node))))))))

;;; -------------------------------------------------------------------------------------
;;; Instantiation sites
;;; -------------------------------------------------------------------------------------

(defun generics-external-generic-entry (name context)
  "Look up NAME (e.g. geo/id) in CONTEXT's external-generics alist, or nil."
  (and (stringp name)
       (generics-context-external-generics context)
       (cdr (assoc name (generics-context-external-generics context) :test #'string=))))

(defun generics-instantiation-p (node &optional context)
  "True when NODE is an instantiation site: a list whose head is a name and whose second
   element is a bracket list of type arguments. A qualified head Type/member of issue #175
   is never an instantiation site here unless CONTEXT knows it as an imported generic."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (let ((head (node-symbol-name (first (node-children node)))))
         (and head
              (not (member head *generics-reserved-heads* :test #'string=))
              (generics-bracket-p (second (node-children node)))
              (or (not (find #\/ head))
                  (and context (generics-external-generic-entry head context)))))))

(defun generics-validate-type-arg (arg-node context)
  "Validate one type argument node ARG-NODE (scalar, declared type, or nested instantiation).
   Returns (values ok bad-name)."
  (cond
    ((null arg-node) (values nil "nothing"))
    ((not (ast-node-p arg-node))
     (if (and (stringp arg-node) (gethash arg-node (generics-context-type-names context)))
         (values t nil)
         (values nil (princ-to-string arg-node))))
    ((node-symbol-name arg-node)
     (let ((sym (node-symbol-name arg-node)))
       (cond
         ((gethash sym (generics-context-type-names context))
          (values t nil))
         ((gethash sym (generics-context-all-template-params context))
          (generics-diag arg-node "DRG-E3014"
                         :expected "a concrete type name in scope"
                         :found sym
                         :message (format nil "Type variable ~A is not in scope here." sym)
                         :repair-hint "bind the type parameter on the enclosing declaration or pass a concrete type")
          (values nil :reported))
         (t (values nil sym)))))
    ((generics-ownership-type-arg-p arg-node)
     (generics-validate-type-arg (second (node-children arg-node)) context))
    ((generics-compound-type-arg-p arg-node)
     (dolist (child (rest (node-children arg-node)) (values t nil))
       (multiple-value-bind (ok bad) (generics-validate-type-arg child context)
         (unless ok (return-from generics-validate-type-arg (values nil bad))))))
    ((generics-nested-instantiation-p arg-node)
     (let* ((head (node-symbol-name (first (node-children arg-node))))
            (mangled (generics-request arg-node context)))
       (if mangled
           (progn
             (setf (gethash mangled (generics-context-type-names context)) t)
             (values t nil))
           (values nil (or head "nested instantiation")))))
    (t (values nil (generics-describe arg-node)))))

(defun generics-check-cycle (name arg-nodes context)
  "Check if requesting NAME at ARG-NODES forms a strictly growing recursive cycle.
   Returns non-nil (and emits DRG-E3012) when a growing cycle is detected."
  (let* ((chain (generics-context-current-chain context))
         (sizes (generics-context-current-chain-sizes context))
         (pos (position name chain :test #'string=)))
    (when pos
      (let ((prev-size (nth pos sizes))
            (new-size (generics-type-args-total-size arg-nodes)))
        (when (and prev-size (> new-size prev-size))
          (let ((cycle (format nil "~{~A~^ -> ~} -> ~A"
                               (subseq chain pos) name)))
            (setf (generics-context-aborted context) t)
            (generics-diag (first arg-nodes) "DRG-E3012"
                           :expected (format nil "at most ~D specializations without a growing cycle"
                                             *generics-max-specializations*)
                           :found (format nil "cycle ~A" cycle)
                           :message (format nil "Generic instantiation cycle detected: ~A." cycle)
                           :repair-hint "break the strictly growing recursive instantiation")
            t))))))

(defun generics-check-depth (node name context)
  "Check if adding one step to the current instantiation chain exceeds *generics-max-depth*.
   Returns non-nil (and emits DRG-E3011) when the depth limit is exceeded."
  (let ((next-depth (1+ (generics-context-current-depth context))))
    (when (> next-depth *generics-max-depth*)
      (let ((chain-text (format nil "~{~A~^ -> ~}"
                                (append (generics-context-current-chain context)
                                        (list name)))))
        (setf (generics-context-aborted context) t)
        (generics-diag node "DRG-E3011"
                       :expected (format nil "depth at most ~D" *generics-max-depth*)
                       :found (format nil "depth ~D" next-depth)
                       :message (format nil "Generic instantiation depth limit (~D) exceeded along chain: ~A."
                                        *generics-max-depth* chain-text)
                       :repair-hint "reduce the nesting depth of generic calls")
        t))))

(defun generics-request (node context)
  "Validate the instantiation site NODE and enqueue its specialization, or report a
   diagnostic. Returns the mangled name when the request was accepted."
  (let* ((children (node-children node))
         (name (node-symbol-name (first children)))
         (ext-entry (generics-external-generic-entry name context)))
    (when ext-entry
      (let ((ext-params (third ext-entry))
            (ext-kind (second ext-entry)))
        (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
          (cond
            ((not ok)
             (generics-diag (second children) "DRG-E3003"
                            :expected "a bracket list of concrete type names"
                            :found (generics-describe (second children))
                            :message (format nil "The type arguments of ~A must be a non empty bracket list of type names." name)
                            :repair-hint "write (alias/name [i32] x)")
             (return-from generics-request nil))
            ((/= (length type-names) (length ext-params))
             (generics-diag node "DRG-E3015"
                            :expected (format nil "~D type arguments (~{~A~^ ~}) for ~A"
                                              (length ext-params) ext-params name)
                            :found (format nil "~D type arguments: ~{~A~^ ~}"
                                           (length type-names) type-names)
                            :message (format nil "Cross-module instantiation of ~A expects ~D type arguments, not ~D."
                                             name (length ext-params) (length type-names))
                            :repair-hint "match the exported generic's type parameter count")
             (return-from generics-request nil))
            ((and (member ext-kind '(:struct :enum)) (not (= (length children) 2)))
             (generics-diag node "DRG-E3003"
                            :expected (format nil "a bare type instantiation (~A [T ...])" name)
                            :found (format nil "~D elements" (length children))
                            :message (format nil "The generic type ~A takes no value arguments." name)
                            :repair-hint "write the type argument list right after the type name")
             (return-from generics-request nil))
            (t
             (let ((arg-ok t))
               (dolist (arg-node (node-children (second children)))
                 (multiple-value-bind (valid bad) (generics-validate-type-arg arg-node context)
                   (unless valid
                     (unless (eq bad :reported)
                       (generics-diag (second children) "DRG-E3003"
                                      :expected "a concrete scalar or declared type name"
                                      :found (format nil "the type argument ~A" bad)
                                      :message (format nil "The type argument of ~A is not a concrete type name of this module." name)
                                      :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64, str, bytes, or a declared type"))
                     (setf arg-ok nil))))
               (when arg-ok
                 (return-from generics-request
                   (if (eq ext-kind :fn)
                       (let ((slash (position #\/ name)))
                         (format nil "~A/~A"
                                 (subseq name 0 slash)
                                 (generics-mangle (subseq name (1+ slash)) type-names)))
                       (let ((slash (position #\/ name)))
                         (generics-mangle (subseq name (1+ slash)) type-names)))))
               (return-from generics-request nil)))))))
    (multiple-value-bind (template kind) (generics-find-template name context)
      (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
        (cond
          ((not ok)
           (generics-diag (second children) "DRG-E3003"
                          :expected "a bracket list of concrete type names"
                          :found (generics-describe (second children))
                          :message (format nil "The type arguments of ~A must be a non empty bracket list of type names." name)
                          :repair-hint "write (identity [i32] x)"))
          ((null template)
           (generics-diag node "DRG-E3003"
                          :expected "a generic declaration of this module"
                          :found (format nil "the non generic name ~A" name)
                          :message (format nil "~A is not declared as a generic, so it takes no type arguments." name)
                          :repair-hint "declare it with (def-fn name [T] ...) or drop the type arguments"))
          ((eq kind :conflict)
           (generics-diag node "DRG-E3003"
                          :expected "one generic declaration per name"
                          :found (format nil "multiple generic declarations named ~A" name)
                          :message (format nil "The name ~A names multiple generic declarations." name)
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
                          :expected (format nil "a bare type instantiation (~A [i32 ...])" name)
                          :found (format nil "~D elements" (length children))
                          :message (format nil "The generic ~A ~A is instantiated in a type position, which takes no value argument."
                                           (if (eq kind :enum) "enum" "struct") name)
                          :repair-hint "write the type argument list right after the type name"))
          (t
           (let ((arg-nodes (node-children (second children)))
                 (args-ok t))
             (dolist (arg-node arg-nodes)
               (multiple-value-bind (valid bad) (generics-validate-type-arg arg-node context)
                 (unless valid
                   (unless (eq bad :reported)
                     (generics-diag (second children) "DRG-E3003"
                                    :expected "a concrete scalar or declared struct/enum type name"
                                    :found (format nil "the type argument ~A" bad)
                                    :message (format nil "The type argument of ~A is not a concrete type name of this module." name)
                                    :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64, str, bytes, or a declared struct/enum"))
                   (setf args-ok nil))))
             (when (and args-ok (not (generics-context-aborted context)))
               (let ((mangled (generics-mangle name type-names)))
                 (unless (gethash mangled (generics-context-seen context))
                   (cond
                     ((generics-check-cycle name arg-nodes context)
                      (return-from generics-request nil))
                     ((generics-check-depth node name context)
                      (return-from generics-request nil))
                     ((>= (hash-table-count (generics-context-seen context))
                          *generics-max-specializations*)
                      (setf (generics-context-aborted context) t)
                      (generics-diag node "DRG-E3012"
                                     :expected (format nil "at most ~D specializations"
                                                       *generics-max-specializations*)
                                     :found (format nil "~D specializations"
                                                    (1+ (hash-table-count (generics-context-seen context))))
                                     :message (format nil "Generic instantiation budget (~D) exceeded."
                                                      *generics-max-specializations*)
                                     :repair-hint "reduce the number of distinct instantiations")
                      (return-from generics-request nil))
                     (t
                      (setf (gethash mangled (generics-context-seen context))
                            (make-generics-request
                             :mangled mangled
                             :kind kind
                             :name name
                             :type-names type-names
                             :type-nodes (copy-list arg-nodes)
                             :depth (1+ (generics-context-current-depth context))
                             :chain (append (generics-context-current-chain context)
                                            (list name))
                             :chain-sizes (append (generics-context-current-chain-sizes context)
                                                  (list (generics-type-args-total-size arg-nodes)))))
                      (push mangled (generics-context-pending context)))))
                 mangled)))))))))

(defun generics-check-match-arms (node context)
  "Check that a match form does not mix different instantiations of the same generic enum."
  (let* ((kids (node-children node))
         (seen-by-enum (make-hash-table :test #'equal)))
    (dolist (arm (cdddr kids))
      (when (node-list-p arm)
        (let ((pat (first (node-children arm))))
          (when (and (node-list-p pat)
                     (generics-instantiation-p pat context))
            (let* ((pname (node-symbol-name (first (node-children pat)))))
              (when (and pname (gethash pname (generics-context-enum-templates context)))
                (multiple-value-bind (tn ok) (generics-type-arg-names (second (node-children pat)))
                  (when ok
                    (let ((mangled (generics-mangle pname tn))
                          (prev (gethash pname seen-by-enum)))
                      (if (and prev (not (string= prev mangled)))
                          (generics-diag pat "DRG-E3003"
                                         :expected prev
                                         :found mangled
                                         :message (format nil "Match arms mix different instantiations of ~A: ~A and ~A."
                                                          pname prev mangled)
                                         :repair-hint "use the same type arguments on every arm of this match")
                          (setf (gethash pname seen-by-enum) mangled)))))))))))))

(defun generics-check-unbound-type-param-use (node context)
  "Report DRG-E3014 when a bare generic parameter name appears in a non-generic type position
   outside any declaration that binds it."
  (when (node-list-p node)
    (let* ((kids (node-children node))
           (head (node-symbol-name (first kids))))
      (cond
        ((equal head "def-fn")
         (let ((params-node (third kids))
               (ret-node (fifth kids)))
           (when (node-list-p params-node)
             (dolist (p (node-children params-node))
               (when (and (node-list-p p) (= (length (node-children p)) 2))
                 (let ((tn (node-symbol-name (second (node-children p)))))
                   (when (and tn
                              (not (gethash tn (generics-context-type-names context)))
                              (gethash tn (generics-context-all-template-params context)))
                     (generics-diag (second (node-children p)) "DRG-E3014"
                                    :expected "a concrete type name in scope"
                                    :found tn
                                    :message (format nil "Type parameter ~A is not in scope in non-generic function ~A."
                                                     tn (or (node-symbol-name (second kids)) "<fn>"))
                                    :repair-hint "declare the type parameter on this function or use a concrete type"))))))
           (let ((rtn (node-symbol-name ret-node)))
             (when (and rtn
                        (not (gethash rtn (generics-context-type-names context)))
                        (gethash rtn (generics-context-all-template-params context)))
               (generics-diag ret-node "DRG-E3014"
                              :expected "a concrete type name in scope"
                              :found rtn
                              :message (format nil "Type parameter ~A is not in scope in non-generic function ~A."
                                               rtn (or (node-symbol-name (second kids)) "<fn>"))
                              :repair-hint "declare the type parameter on this function or use a concrete type")))))))))

(defun generics-scan (node context)
  "Visit every instantiation site of NODE and enqueue its specialization in CONTEXT."
  (when (node-list-p node)
    (let ((head (node-symbol-name (first (node-children node)))))
      (cond
        ((equal head "closure")
         (when (not (equal "->" (node-symbol-name (third (node-children node)))))
           (generics-check-closure-captures node nil context nil))
         (dolist (child (node-children node))
           (generics-scan child context)))
        ((equal head "match")
         (generics-check-match-arms node context)
         (dolist (child (node-children node))
           (generics-scan child context)))
        ((generics-instantiation-p node context)
         (generics-request node context)
         (dolist (child (cddr (node-children node)))
           (generics-scan child context)))
        (t
         (dolist (child (node-children node))
           (generics-scan child context)))))))

(defun generics-check-specialized-recursive-layout (member name kind mangled)
  "Check that a specialized struct or enum does not directly reference itself (DRG-E3017)."
  (when (member kind '(:struct :enum))
    (dolist (entry (cddr (node-children member)))
      (when (node-list-p entry)
        (let ((type-node (second (node-children entry))))
          (when (and type-node (equal (generics-type-arg-mangle type-node) mangled))
            (generics-diag type-node "DRG-E3017"
                           :expected "finite layout"
                           :found mangled
                           :message (format nil "The specialization ~A of generic ~A ~A has a recursive layout."
                                            mangled (if (eq kind :enum) "enum" "struct") name)
                           :repair-hint "break the self-referential payload or field")
            (return nil)))))))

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
                                                ((and (ast-node-p arg) (node-symbol-name arg))
                                                 (node-symbol-name arg))
                                                ((and (ast-node-p arg)
                                                      (generics-nested-instantiation-p arg))
                                                 (generics-type-arg-mangle arg))
                                                (t arg)))
                                            type-args)))
             (mangled (generics-request-mangled request))
             (member (generics-instantiate-node template mangled substitutions)))
        (generics-check-specialized-recursive-layout
         member (generics-request-name request) (generics-request-kind request) mangled)
        (setf (gethash mangled (generics-context-specializations context)) member)
        (setf (gethash mangled (generics-context-type-names context)) t)
        (let ((saved-depth (generics-context-current-depth context))
              (saved-chain (generics-context-current-chain context))
              (saved-sizes (generics-context-current-chain-sizes context)))
          (setf (generics-context-current-depth context) (generics-request-depth request)
                (generics-context-current-chain context) (generics-request-chain request)
                (generics-context-current-chain-sizes context) (generics-request-chain-sizes request))
          (generics-scan member context)
          (setf (generics-context-current-depth context) saved-depth
                (generics-context-current-chain context) saved-chain
                (generics-context-current-chain-sizes context) saved-sizes))))))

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
    ((generics-instantiation-p node context)
     (let* ((children (node-children node))
            (name (node-symbol-name (first children)))
            (ext-entry (generics-external-generic-entry name context)))
       (if ext-entry
           (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
             (let ((ext-kind (second ext-entry))
                   (slash (position #\/ name)))
               (cond
                 ((not ok) node)
                 ((eq ext-kind :fn)
                  (let ((mangled (format nil "~A/~A"
                                         (subseq name 0 slash)
                                         (generics-mangle (subseq name (1+ slash)) type-names))))
                    (make-ast-node :list
                                   (cons (make-ast-node :symbol mangled (ast-node-span node))
                                         (mapcar (lambda (arg)
                                                   (generics-rewrite-node arg context))
                                                 (cddr children)))
                                   (ast-node-span node))))
                 ((= (length children) 2)
                  (make-ast-node :symbol
                                 (generics-mangle (subseq name (1+ slash)) type-names)
                                 (ast-node-span node)))
                 (t node))))
           (multiple-value-bind (template kind) (generics-find-template name context)
             (multiple-value-bind (type-names ok) (generics-type-arg-names (second children))
               (let ((usable (and ok template (not (eq kind :conflict))
                                  (or (eq kind :fn)
                                      (= (length children) 2)))))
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
                                     (ast-node-span node))))))))))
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
  "The (exports ...) member MEMBER with every generic def-fn name replaced by the sorted
   list of its concrete specializations, and every generic def-struct/def-enum name
   removed from the Core IR exports list (it remains in the surface module interface)."
  (let ((children (node-children member))
        (entries '()))
    (dolist (entry (rest children))
      (let ((name (node-symbol-name entry)))
        (cond
          ((and name (gethash name (generics-context-fn-templates context)))
           (dolist (mangled (generics-specialization-names context name))
             (push (make-ast-node :symbol mangled (ast-node-span entry)) entries)))
          ((and name (or (gethash name (generics-context-struct-templates context))
                         (gethash name (generics-context-enum-templates context))))
           nil)
          (t
           (push (generics-rewrite-node entry context) entries)))))
    (make-ast-node :list
                   (cons (first children) (nreverse entries))
                   (ast-node-span member))))

(defun generics-check-collisions (members context)
  "Check reserved __ separator and specialization name collisions (DRG-E3013)."
  (when (or (generics-has-templates-p context)
            (plusp (hash-table-count (generics-context-specializations context))))
    (dolist (member members)
      (when (and (node-list-p member)
                 (member (node-symbol-name (first (node-children member)))
                         '("def-fn" "def-struct" "def-enum" "def-array"
                           "def-const" "def-global" "def-extern")
                         :test #'string=)
                 (not (generics-template-member-p member)))
        (let ((name (node-symbol-name (second (node-children member)))))
          (when name
            (cond
              ((gethash name (generics-context-specializations context))
               (generics-diag (second (node-children member)) "DRG-E3013"
                              :expected "unique emitted name"
                              :found name
                              :message (format nil "Declaration ~A collides with the mangled generic specialization ~A."
                                               name name)
                              :repair-hint "rename the declaration or the generic"))
              ((and (generics-reserved-sep-p name)
                    (not (member name (generics-context-exempt-decl-names context)
                                 :test #'string=)))
               (generics-diag (second (node-children member)) "DRG-E3013"
                              :expected "a declaration name without __"
                              :found name
                              :message (format nil "Declaration name ~A contains the reserved __ separator in a module with generics."
                                               name)
                              :repair-hint "replace __ with - or _ in the declaration name")))))))))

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

(defun generics-collect-domain (members context &optional external-types)
  "Record every concrete type name the module declares, so a type argument can name it."
  (dolist (name *generics-scalar-types*)
    (setf (gethash name (generics-context-type-names context)) t))
  (dolist (name external-types)
    (when (stringp name)
      (setf (gethash name (generics-context-type-names context)) t)))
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

(defun generics-enqueue-extra-requests (extra-requests context)
  "Seed CONTEXT with cross-module generic instantiation requests.
   Each entry of EXTRA-REQUESTS is a list (decl-name type-nodes)."
  (dolist (entry extra-requests)
    (let* ((name (first entry))
           (type-nodes (second entry)))
      (multiple-value-bind (template kind) (generics-find-template name context)
        (when (and template (not (eq kind :conflict)))
          (let* ((type-names (mapcar #'generics-type-arg-mangle type-nodes))
                 (mangled (generics-mangle name type-names)))
            (unless (gethash mangled (generics-context-seen context))
              (setf (gethash mangled (generics-context-seen context))
                    (make-generics-request
                     :mangled mangled
                     :kind kind
                     :name name
                     :type-names type-names
                     :type-nodes (copy-list type-nodes)
                     :depth 1
                     :chain (list name)
                     :chain-sizes (list (generics-type-args-total-size type-nodes))))
              (push mangled (generics-context-pending context)))))))))

(defun generics-node-has-generic-closure-p (node)
  "True when NODE contains a generic closure form (closure [t ...] ...)."
  (cond
    ((null node) nil)
    ((not (node-list-p node)) nil)
    ((generics-closure-generic-p node) t)
    (t (some #'generics-node-has-generic-closure-p (node-children node)))))

(defun generics-collect-module-decls (form exports)
  "Inspect a surface module FORM and return a list of generic declaration plists:
   (:name name :kind kind :params params :node node :exported-p bool)."
  (let ((decls '()))
    (dolist (member (cddr (node-children form)))
      (let ((kind (cond
                    ((generics-generic-decl-p member "def-fn") :fn)
                    ((generics-generic-decl-p member "def-struct") :struct)
                    ((generics-generic-decl-p member "def-enum") :enum)
                    (t nil))))
        (when kind
          (let* ((kids (node-children member))
                 (name (node-symbol-name (second kids)))
                 (bracket (third kids)))
            (when name
              (multiple-value-bind (params bounds ok)
                  (generics-parse-bounded-params bracket)
                (declare (ignore bounds))
                (when ok
                  (push (list :name name
                              :kind kind
                              :params params
                              :node member
                              :exported-p (not (null (member name exports :test #'string=))))
                        decls))))))))
    (nreverse decls)))

(defun monomorphize-module (nodes &key exempt-decl-names extra-requests
                                    external-types external-generics)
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
               (context (make-generics-context
                         :exempt-decl-names exempt-decl-names
                         :external-generics external-generics)))
          (generics-collect-domain members context external-types)
          (dolist (member members)
            (cond
              ((generics-generic-decl-p member "def-fn")
               (generics-register-template member :fn context))
              ((generics-generic-decl-p member "def-struct")
               (generics-register-template member :struct context))
              ((generics-generic-decl-p member "def-enum")
               (generics-register-template member :enum context))))
          ;; Check generic closure captures inside generic def-fn templates
          (when (generics-has-templates-p context)
            (maphash (lambda (name tmpl)
                       (declare (ignore name))
                       (let* ((tkids (node-children (generics-template-node tmpl)))
                              (params-node (fourth tkids))
                              (body-forms (nthcdr 8 tkids))
                              (env '()))
                         (when (node-list-p params-node)
                           (dolist (p (node-children params-node))
                             (when (and (node-list-p p) (= (length (node-children p)) 2))
                               (let ((pn (node-symbol-name (first (node-children p)))))
                                 (when pn (push (cons pn (second (node-children p))) env))))))
                         (dolist (b body-forms)
                           (generics-check-template-closures b env context))))
                     (generics-context-fn-templates context)))
          (let* ((has-gen-closures (some #'generics-node-has-generic-closure-p members))
                 (working-members (if has-gen-closures
                                      (mapcar (lambda (m)
                                                (if (generics-template-member-p m)
                                                    m
                                                    (generics-expand-generic-closures m nil context)))
                                              members)
                                      members)))
            (when extra-requests
              (generics-enqueue-extra-requests extra-requests context))
            (dolist (member working-members)
              (unless (generics-template-member-p member)
                (generics-scan member context)
                (when (generics-has-templates-p context)
                  (generics-check-unbound-type-param-use member context))))
            (generics-expand context)
            (generics-check-collisions members context)
            (cond
              (*generics-diagnostics*
               (values nil (nreverse *generics-diagnostics*)))
              ((and (not (generics-has-templates-p context))
                    (not has-gen-closures)
                    (null extra-requests)
                    (null external-generics)
                    (zerop (hash-table-count (generics-context-specializations context))))
               (values nodes nil))
              (t
               (let ((working-module (if has-gen-closures
                                         (make-ast-node :list
                                                        (append (list (first (node-children module))
                                                                      (second (node-children module)))
                                                                working-members)
                                                        (ast-node-span module))
                                         module)))
                 (values (generics-replace-module nodes
                                                  module
                                                  (generics-rebuild-module working-module context))
                         nil)))))))))

(defun monomorphize-source (source &key (file "<input>"))
  "Read surface SOURCE text and monomorphize its generics.
   Returns (values nodes diagnostics), where NODES is the program the lowerer would see:
   every instantiation resolved to a concrete specialization and no generic declaration
   left. Reader diagnostics are returned as recorded."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (monomorphize-module nodes))))
