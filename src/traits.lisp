;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Explicit traits and bounded generics (issue #173, docs/TRAITS.md).
;;;
;;; A trait declaration names a trait, an optional bracket list of type parameters,
;;; and a set of method signatures:
;;;
;;;   (def-trait eq [t]
;;;     (is-eq ((self t) (that t)) -> bool ! (pure))
;;;     (is-neq ((self t) (that t)) -> bool ! (pure)))
;;;
;;; Flat parameter lists like `(self t that t)` from docs/TRAITS.md section 2.1 are
;;; also accepted in method signatures. Multi-parameter traits such as
;;; `(def-trait conv [a b] (into ((self a)) -> b ! (pure)))` are supported with
;;; bracketed impl targets `(def-impl conv [i32 i64] ...)`.
;;;
;;; An implementation binds concrete def-fn definitions for an owned target:
;;;
;;;   (def-impl eq i64
;;;     (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64.eq self that))
;;;     (def-fn is-neq ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64.ne self that)))
;;;
;;; Bounded generic parameters constrain type parameters with one or more traits:
;;;
;;;   (def-fn max-of [t: eq] ((a t) (b t)) -> t ! (pure)
;;;     (if (is-eq a b) a b))
;;;
;;;   (def-fn eq-and-hash [t: eq hash] ((a t) (b t)) -> i64 ! (pure)
;;;     (if (is-eq a b) (hash-code a) 0i64))
;;;
;;; This pass integrates with src/generics.lisp in two steps:
;;;
;;;   1. traits-elaborate-pre-monomorph runs right before monomorphize-module:
;;;      - validates def-trait, def-impl, cross-module trait visibility, orphan rules,
;;;        and overlapping-impl coherence (DRG-E3003 / DRG-E3004);
;;;      - validates bounded generic parameters [t: eq hash] and instantiation sites;
;;;      - resolves unqualified trait method calls inside bounded generic bodies and
;;;        checks method effect sets against caller effect sets (DRG-E3004);
;;;      - rewrites unqualified trait calls to canonical qualified calls referencing
;;;        the type parameter so monomorphize-module substitutes concrete types;
;;;      - rewrites concrete qualified calls directly to mangled impl def-fns;
;;;      - removes def-trait, def-impl, and exported trait names, strips bounds from
;;;        generic parameter brackets, and emits all local impl def-fns sorted
;;;        lexicographically by mangled name;
;;;      - returns (values nodes nil nil) untouched (eq) when the module has no trait,
;;;        no impl, no bounded generic, and no reference to an imported trait.
;;;
;;;   2. traits-rewrite-post-monomorph runs right after monomorphize-module:
;;;      - rewrites every remaining qualified trait call whose type arguments were
;;;        substituted by monomorphization to a direct call to the concrete mangled
;;;        impl def-fn, leaving zero runtime overhead;
;;;      - returns (values nodes nil) untouched (eq) when the pre-pass returned nil.
;;;
;;; The legacy Stage-1 entry points traits-fn-elaborate-module and
;;; traits-fn-elaborate-source remain exported and run both steps for standalone callers.

;;; -------------------------------------------------------------------------------------
;;; Diagnostics and constants
;;; -------------------------------------------------------------------------------------

(defparameter *traits-diagnostics* nil
  "Diagnostics recorded during the current traits pass, most recent first.")

(defparameter *traits-stage* "traits"
  "The stage name attached to diagnostics emitted by src/traits.lisp.")

(defparameter *traits-primitive-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
  "Primitive type names of docs/SPEC.md section 3.1.")

(defparameter *traits-effect-tags*
  '("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "Effect tags accepted in a surface effect set.")

(defparameter *traits-reserved-members*
  '("module" "version" "exports" "imports" "def-type" "def-const" "def-global" "def-fn"
    "def-test" "def-struct" "def-enum" "def-array" "def-extern" "def-callback" "def-macro" "def-trait"
    "def-impl" "let" "if" "match" "loop" "recur" "do" "try" "defer" "global-set"
    "pre" "post" "invariant"
    "fn" "tuple" "struct" "enum" "slice" "array" "opt" "res"
    "impl" "self"
    "unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes"
    "macro" "mac" "closure" "pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "Reserved surface symbols that trait and method names must not reuse.")

(defparameter *traits-top-level-decls*
  '("def-fn" "def-struct" "def-enum" "def-array" "def-type"
    "def-const" "def-global" "def-extern" "def-callback")
  "Module declaration heads checked for name collisions with def-trait.")

(defparameter *traits-special-expr-heads*
  '("let" "if" "match" "loop" "recur" "do" "try" "defer" "return" "break"
    "global-set" "global-get" "pre" "post" "invariant" "unsafe" "assert"
    "struct-new" "struct-get" "struct-set" "struct-size"
    "array-new" "array-get" "array-set" "array-len"
    "slice-get" "slice-len" "str-len" "str-byte-at"
    "enum-tag" "enum-payload" "opt-some" "opt-none" "res-ok" "res-err"
    "load" "store" "alloc" "free" "print-i32" "print-i64" "print-str"
    "call-indirect" "fn-ref" "cast" "comptime"
    "to-dyn" "dyn-call" "dyn")
  "Surface expression heads that never name a trait method call.")

;;; -------------------------------------------------------------------------------------
;;; Structures
;;; -------------------------------------------------------------------------------------

(defstruct traits-method-sig
  "One method signature declared inside a def-trait."
  (name "" :type string)
  (params '() :type list)
  (return-type "" :type string)
  (effects '() :type list)
  (node nil))

(defstruct traits-trait-def
  "One validated def-trait declaration."
  (name "" :type string)
  (owner-module "" :type string)
  (type-params '() :type list)
  (methods '() :type list)
  (exported-p nil)
  (node nil))

(defstruct traits-impl-member
  "One validated def-fn method inside a def-impl declaration."
  (trait-name "" :type string)
  (type-name "" :type string)
  (name "" :type string)
  (params '() :type list)
  (return-type "" :type string)
  (effects '() :type list)
  (node nil))

(defstruct traits-impl-record
  "One validated def-impl record (local or imported)."
  (owner-module "" :type string)
  (trait-owner "" :type string)
  (trait-name "" :type string)
  (target-types '() :type list)
  (target-key "" :type string)
  (mangled-prefix "" :type string)
  (members '() :type list)
  (external-p nil)
  (node nil))

(defstruct traits-generic-info
  "Metadata for one generic def-fn or def-struct declaration."
  (name "" :type string)
  (kind :fn)
  (params '() :type list)
  (bounds '() :type list)
  (param-types '() :type list)
  (effects '() :type list)
  (node nil))

(defstruct traits-context
  "State for one traits elaboration run."
  (module-name "" :type string)
  (types (make-hash-table :test #'equal) :type hash-table)
  (owned-types (make-hash-table :test #'equal) :type hash-table)
  (generic-types (make-hash-table :test #'equal) :type hash-table)
  (type-owners (make-hash-table :test #'equal) :type hash-table)
  (decl-names (make-hash-table :test #'equal) :type hash-table)
  (local-fns (make-hash-table :test #'equal) :type hash-table)
  (traits (make-hash-table :test #'equal) :type hash-table)
  (imported-traits (make-hash-table :test #'equal) :type hash-table)
  (private-traits (make-hash-table :test #'equal) :type hash-table)
  (impls (make-hash-table :test #'equal) :type hash-table)
  (imported-impls (make-hash-table :test #'equal) :type hash-table)
  (generic-decls (make-hash-table :test #'equal) :type hash-table)
  (exported-names '() :type list)
  (exported-trait-names '() :type list)
  (import-fn-table nil)
  (traits-seen nil)
  (impl-seen nil)
  (bounds-seen nil)
  (import-trait-ref-seen nil)
  (dyn-seen nil)
  (dyn-traits-used '()))

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun traits-diag (node code &key expected found (message "") repair-hint)
  "Record one diagnostic at stage traits on NODE and return nil."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage *traits-stage*
                         :span (and node (ast-node-p node) (ast-node-span node))
                         :expected expected
                         :found found
                         :message message
                         :repair-hint repair-hint)
        *traits-diagnostics*)
  nil)

(defun traits-describe (node)
  "Short deterministic description of NODE for diagnostic found fields."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((node-symbol-name node) (format nil "symbol ~A" (node-symbol-name node)))
    ((node-list-p node)
     (format nil "list headed by ~A"
             (or (node-symbol-name (first (node-children node))) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun traits-member-head (node)
  "Head symbol name of a list AST node, or nil."
  (and (node-list-p node) (node-symbol-name (first (node-children node)))))

(defun traits-bracket-p (node)
  "True when NODE is a square bracket list."
  (and node (ast-node-p node) (eq (ast-node-kind node) :bracket-list)))

(defun traits-distinct-p (names)
  "True when every string in NAMES appears only once."
  (let ((seen '()))
    (dolist (name names t)
      (when (member name seen :test #'string=)
        (return nil))
      (push name seen))))

(defun traits-bracket-names (bracket)
  "Return (values names ok) for a bracket list of bare type parameter symbols."
  (if (not (traits-bracket-p bracket))
      (values nil nil)
      (let ((names '())
            (ok t))
        (dolist (child (node-children bracket))
          (let ((name (node-symbol-name child)))
            (if name (push name names) (setf ok nil))))
        (let ((ordered (nreverse names)))
          (values ordered (and ok (not (null ordered))))))))

(defun traits-split (text separator)
  "Split TEXT on every occurrence of SEPARATOR character."
  (let ((segments '())
        (start 0))
    (loop
      for position = (position separator text :start start)
      do (if position
             (progn (push (subseq text start position) segments)
                    (setf start (1+ position)))
             (return (nreverse (cons (subseq text start) segments)))))))

(defun traits-type-node-mangle (node)
  "Canonical string name for a trait target or type argument node.
   Accepts bare symbols (i32, key) and generic instantiations ((box [i32]) -> box__i32)."
  (cond
    ((null node) nil)
    ((node-symbol-name node) (node-symbol-name node))
    ((generics-nested-instantiation-p node) (generics-type-arg-mangle node))
    (t nil)))

(defun traits-type-node-base (node)
  "Base type name for orphan checking: box for (box [i32]), i32 for i32."
  (cond
    ((null node) nil)
    ((node-symbol-name node) (node-symbol-name node))
    ((generics-nested-instantiation-p node) (generics-type-arg-base-name node))
    (t nil)))

(defun traits-target-key (target-types)
  "Canonical string key joining TARGET-TYPES with underscores."
  (if (null target-types)
      ""
      (format nil "~{~A~^_~}" target-types)))

(defun traits-mangle (trait-name type-key method-name)
  "Core IR name of METHOD-NAME implementing TRAIT-NAME for TYPE-KEY."
  (if (zerop (length type-key))
      (format nil "~A__~A" trait-name method-name)
      (format nil "~A__~A__~A" trait-name type-key method-name)))

(defun traits-impl-prefix (trait-owner trait-name target-key context)
  "Compute the local mangled prefix ending in __ for an impl in CONTEXT."
  (let* ((local-owner (traits-context-module-name context))
         (need-owner (and (not (string= trait-owner local-owner))
                          (traits-bare-name-ambiguous-p trait-name context))))
    (if (zerop (length target-key))
        (if need-owner
            (format nil "~A__~A__" (substitute #\_ #\/ trait-owner) trait-name)
            (format nil "~A__" trait-name))
        (if need-owner
            (format nil "~A__~A__~A__"
                    (substitute #\_ #\/ trait-owner) trait-name target-key)
            (format nil "~A__~A__" trait-name target-key)))))

(defun traits-impl-key (trait-owner trait-name target-key)
  "Hash key uniquely identifying an impl of (TRAIT-OWNER, TRAIT-NAME, TARGET-KEY)."
  (format nil "~A::~A::~A" trait-owner trait-name target-key))

(defun traits-trait-canonical-ref (trait-def context)
  "Canonical trait reference string for rewritten calls between pre/post passes."
  (let ((owner (traits-trait-def-owner-module trait-def))
        (name (traits-trait-def-name trait-def)))
    (if (string= owner (traits-context-module-name context))
        name
        (format nil "~A/~A" owner name))))

(defun traits-subst-type (type-name substitutions)
  "Replace TYPE-NAME using association list SUBSTITUTIONS, or return TYPE-NAME."
  (or (cdr (assoc type-name substitutions :test #'string=))
      type-name))

(defun traits-find-sig (trait-def method-name)
  "Find the traits-method-sig named METHOD-NAME in TRAIT-DEF, or nil."
  (find-if (lambda (sig) (string= method-name (traits-method-sig-name sig)))
           (traits-trait-def-methods trait-def)))

(defun traits-lookup-impl (context trait-def target-key)
  "Find the traits-impl-record for (TRAIT-DEF, TARGET-KEY) in local or imported impls."
  (let ((key (traits-impl-key (traits-trait-def-owner-module trait-def)
                              (traits-trait-def-name trait-def)
                              target-key)))
    (or (gethash key (traits-context-impls context))
        (gethash key (traits-context-imported-impls context)))))

(defun traits-find-impl-member (context trait-def target-key method-name)
  "Return (values impl-record impl-member) for (TRAIT-DEF, TARGET-KEY, METHOD-NAME)."
  (let ((rec (traits-lookup-impl context trait-def target-key)))
    (when rec
      (let ((member (find-if (lambda (m) (string= method-name (traits-impl-member-name m)))
                             (traits-impl-record-members rec))))
        (when member
          (values rec member))))))

(defun traits-bare-name-ambiguous-p (bare-name context)
  "True when more than one trait with BARE-NAME exists in local or imported tables."
  (let ((count 0)
        (seen-owners '()))
    (let ((local (gethash bare-name (traits-context-traits context))))
      (when local
        (push (traits-trait-def-owner-module local) seen-owners)
        (incf count)))
    (maphash (lambda (key val)
               (declare (ignore key))
               (when (and (traits-trait-def-p val)
                          (string= bare-name (traits-trait-def-name val))
                          (not (member (traits-trait-def-owner-module val)
                                       seen-owners :test #'string=)))
                 (push (traits-trait-def-owner-module val) seen-owners)
                 (incf count)))
             (traits-context-imported-traits context))
    (> count 1)))

(defun traits-resolve-trait (name context)
  "Resolve trait NAME against local and imported traits.
   Returns (values trait-def status detail) where STATUS is:
     :ok        found TRAIT-DEF
     :ambiguous multiple imported traits share NAME
     :private   declared in module DETAIL but not exported
     :missing   not found."
  (let ((local (gethash name (traits-context-traits context))))
    (when local
      (return-from traits-resolve-trait (values local :ok nil))))
  (let ((imp (gethash name (traits-context-imported-traits context))))
    (cond
      ((traits-trait-def-p imp)
       (values imp :ok nil))
      ((eq imp :ambiguous)
       (values nil :ambiguous nil))
      (t
       (let ((priv (gethash name (traits-context-private-traits context))))
         (if priv
             (values nil :private priv)
             (values nil :missing nil)))))))

(defun traits-report-bad-trait (node name status detail context-label)
  "Emit a DRG-E3003 diagnostic explaining why trait NAME could not be resolved."
  (declare (ignore context-label))
  (cond
    ((eq status :ambiguous)
     (traits-diag node "DRG-E3003"
                  :expected "an unambiguous trait name"
                  :found name
                  :message (format nil "Trait name ~A is ambiguous across imported modules; qualify it as module/~A."
                                   name name)
                  :repair-hint (format nil "write module/~A" name)))
    ((eq status :private)
     (traits-diag node "DRG-E3003"
                  :expected (format nil "an exported trait from module ~A" detail)
                  :found name
                  :message (format nil "Trait ~A is declared by module ~A but not exported."
                                   name detail)
                  :repair-hint (format nil "add ~A to (exports ...) in module ~A" name detail)))
    (t
     (traits-diag node "DRG-E3003"
                  :expected "a declared trait name"
                  :found name
                  :message (format nil "Unknown trait ~A." name)
                  :repair-hint "declare the trait with def-trait or import its module"))))

(defun traits-trait-decl-p (node)
  "True when NODE is a surface (def-trait ...) form."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (equal "def-trait" (traits-member-head node))))

(defun traits-impl-decl-p (node)
  "True when NODE is a surface (def-impl ...) form."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (equal "def-impl" (traits-member-head node))))

(defun traits-module-p (node)
  "True when NODE is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (traits-member-head node))))

(defun traits-exports-member-p (node)
  "True when NODE is the surface (exports ...) member."
  (and (node-list-p node)
       (equal "exports" (traits-member-head node))))

(defun traits-module-tail-p (nodes)
  "True when NODES holds exactly one surface module form."
  (= 1 (length (remove-if-not #'traits-module-p nodes))))

(defun traits-effects-subset-p (impl-effects sig-effects)
  "True when every non-pure effect tag in IMPL-EFFECTS is declared in SIG-EFFECTS.
   The bottom tag pure is admissible inside any declared effect set."
  (every (lambda (tag)
           (or (string= tag "pure")
               (member tag sig-effects :test #'string=)))
         impl-effects))

(defun traits-generic-decl-head-p (node head)
  "True when NODE is (HEAD name [bracket] ...)."
  (and (node-list-p node)
       (eq (ast-node-kind node) :list)
       (equal head (traits-member-head node))
       (traits-bracket-p (third (node-children node)))))

(defun traits-import-fn-known-p (name context)
  "True when NAME is present in the module's import-fn-table."
  (let ((table (traits-context-import-fn-table context)))
    (and table (find-if (lambda (entry) (equal name (first entry))) table))))

(defun traits-all-visible-traits (context)
  "Return a deterministic list of all visible traits (local + imported), sorted by (owner, name)."
  (let ((seen (make-hash-table :test #'equal))
        (list '()))
    (flet ((add (td)
             (when (traits-trait-def-p td)
               (let ((k (format nil "~A::~A"
                                (traits-trait-def-owner-module td)
                                (traits-trait-def-name td))))
                 (unless (gethash k seen)
                   (setf (gethash k seen) t)
                   (push td list))))))
      (maphash (lambda (k v) (declare (ignore k)) (add v))
               (traits-context-traits context))
      (maphash (lambda (k v) (declare (ignore k)) (add v))
               (traits-context-imported-traits context)))
    (sort list (lambda (a b)
                 (let ((oa (traits-trait-def-owner-module a))
                       (ob (traits-trait-def-owner-module b)))
                   (if (string= oa ob)
                       (string< (traits-trait-def-name a) (traits-trait-def-name b))
                       (string< oa ob)))))))

(defun traits-find-traits-with-method (method-name context)
  "Return all visible traits that declare a method named METHOD-NAME."
  (remove-if-not (lambda (td) (traits-find-sig td method-name))
                 (traits-all-visible-traits context)))

;;; -------------------------------------------------------------------------------------
;;; Type and declaration collection
;;; -------------------------------------------------------------------------------------

(defun traits-collect-module-info (module members context import-traits private-traits
                                   import-impls import-types)
  "Record primitive, module-owned, and imported types, declaration names, traits, and impls."
  (let ((mod-name (or (and (plusp (length (traits-context-module-name context)))
                           (traits-context-module-name context))
                      (node-symbol-name (second (node-children module)))
                      "<local>")))
    (setf (traits-context-module-name context) mod-name))
  (dolist (name *traits-primitive-types*)
    (unless (string= name "unit")
      (setf (gethash name (traits-context-types context)) t)))
  (dolist (entry import-types)
    (let ((tname (if (consp entry) (car entry) entry))
          (towner (if (consp entry) (cdr entry) "imported")))
      (when (stringp tname)
        (setf (gethash tname (traits-context-types context)) t)
        (unless (gethash tname (traits-context-type-owners context))
          (setf (gethash tname (traits-context-type-owners context)) towner)))))
  (dolist (member members)
    (let ((head (traits-member-head member))
          (kids (and (node-list-p member) (node-children member))))
      (cond
        ((traits-exports-member-p member)
         (dolist (entry (rest kids))
           (let ((ename (node-symbol-name entry)))
             (when ename
               (push ename (traits-context-exported-names context))))))
        ((and head (member head *traits-top-level-decls* :test #'string=))
         (let ((name (node-symbol-name (second kids))))
           (when name
             (setf (gethash name (traits-context-decl-names context)) t)
             (when (equal head "def-fn")
               (setf (gethash name (traits-context-local-fns context)) t))
             (cond
               ((member head '("def-struct" "def-enum" "def-array") :test #'string=)
                (setf (gethash name (traits-context-owned-types context)) t)
                (setf (gethash name (traits-context-type-owners context))
                      (traits-context-module-name context))
                (if (traits-bracket-p (third kids))
                    (setf (gethash name (traits-context-generic-types context)) t)
                    (setf (gethash name (traits-context-types context)) t)))
               ((equal head "def-type")
                (setf (gethash name (traits-context-owned-types context)) t)
                (setf (gethash name (traits-context-type-owners context))
                      (traits-context-module-name context))
                (let ((body-name (node-symbol-name (third kids))))
                  (when (and body-name
                             (member body-name *traits-primitive-types* :test #'string=))
                    (setf (gethash name (traits-context-types context)) t)))))))))))
  ;; Populate imported exported traits (alist of (key . trait-def-or-:ambiguous))
  (dolist (entry import-traits)
    (let ((key (car entry))
          (val (cdr entry)))
      (let ((existing (gethash key (traits-context-imported-traits context))))
        (cond
          ((null existing)
           (setf (gethash key (traits-context-imported-traits context)) val))
          ((and (traits-trait-def-p existing)
                (traits-trait-def-p val)
                (string= (traits-trait-def-owner-module existing)
                         (traits-trait-def-owner-module val))
                (string= (traits-trait-def-name existing)
                         (traits-trait-def-name val)))
           nil)
          (t
           (setf (gethash key (traits-context-imported-traits context)) :ambiguous))))))
  ;; Populate private (unexported) traits (alist of (key . owner-module))
  (dolist (entry private-traits)
    (setf (gethash (car entry) (traits-context-private-traits context)) (cdr entry)))
  ;; Populate imported impls
  (dolist (rec import-impls)
    (let ((key (traits-impl-key (traits-impl-record-trait-owner rec)
                                (traits-impl-record-trait-name rec)
                                (traits-impl-record-target-key rec))))
      (unless (gethash key (traits-context-imported-impls context))
        (setf (gethash key (traits-context-imported-impls context)) rec)))))

;;; -------------------------------------------------------------------------------------
;;; Signature and effect parsing
;;; -------------------------------------------------------------------------------------

(defun traits-dyn-type-node-p (node)
  "If NODE is a (dyn T) type node, return (values trait-name t).
   If NODE is a malformed (dyn ...) list, return (values nil :malformed).
   Otherwise return (values nil nil)."
  (if (and (node-list-p node)
           (eq (ast-node-kind node) :list)
           (equal "dyn" (traits-member-head node)))
      (let ((kids (node-children node)))
        (if (and (= (length kids) 2) (node-symbol-name (second kids)))
            (values (node-symbol-name (second kids)) t)
            (values nil :malformed)))
      (values nil nil)))

(defun traits-type-node-text (node)
  "Return canonical type string for a symbol type or (dyn T) node, or nil."
  (multiple-value-bind (dyn-name dyn-status) (traits-dyn-type-node-p node)
    (cond
      ((eq dyn-status t) (format nil "(dyn ~A)" dyn-name))
      ((eq dyn-status :malformed) nil)
      (t (node-symbol-name node)))))

(defun traits-type-contains-dyn-p (node)
  "True when type NODE is or contains a (dyn ...) form."
  (cond
    ((null node) nil)
    ((not (node-list-p node)) nil)
    ((equal "dyn" (traits-member-head node)) t)
    (t (some #'traits-type-contains-dyn-p (rest (node-children node))))))

(defun traits-check-object-safety (trait-def node)
  "Validate all five object-safety rules of docs/DYN_TRAITS.md section 2.3 for TRAIT-DEF.
   Reports DRG-E3003 naming the trait, offending method, and rule violated.
   Returns t when object safe, nil otherwise."
  (let* ((tname (traits-trait-def-name trait-def))
         (tparams (traits-trait-def-type-params trait-def))
         (methods (traits-trait-def-methods trait-def)))
    ;; Rule 1: Exactly one type parameter.
    (when (/= (length tparams) 1)
      (traits-diag node "DRG-E3003"
                   :expected (format nil "an object-safe trait with exactly one type parameter")
                   :found (format nil "trait ~A with ~D type parameter(s)" tname (length tparams))
                   :message (format nil "Trait ~A is not object safe (rule 1: one type parameter): it declares ~D type parameter(s)."
                                    tname (length tparams))
                   :repair-hint (format nil "declare (def-trait ~A [t] ...) with exactly one type parameter" tname))
      (return-from traits-check-object-safety nil))
    (let ((tp (first tparams))
          (ok t))
      (dolist (sig methods)
        (let ((mname (traits-method-sig-name sig))
              (params (traits-method-sig-params sig))
              (ret (traits-method-sig-return-type sig))
              (effects (traits-method-sig-effects sig)))
          ;; Rule 5: Explicit non-empty effect set.
          (when (null effects)
            (traits-diag node "DRG-E3003"
                         :expected "an explicit effect set on every method"
                         :found (format nil "trait ~A method ~A has no effect set" tname mname)
                         :message (format nil "Trait ~A method ~A is not object safe (rule 5: explicit effects): missing effect set."
                                          tname mname)
                         :repair-hint "add ! (pure) or an explicit effect set")
            (setf ok nil))
          ;; Rule 4: Explicit receiver as first parameter with backing type parameter.
          (cond
            ((null params)
             (traits-diag node "DRG-E3003"
                          :expected (format nil "first parameter of type ~A" tp)
                          :found (format nil "trait ~A method ~A has no parameters" tname mname)
                          :message (format nil "Trait ~A method ~A is not object safe (rule 4: explicit receiver): method has no receiver parameter."
                                           tname mname)
                          :repair-hint (format nil "add (self ~A) as the first parameter" tp))
             (setf ok nil))
            ((not (string= (second (first params)) tp))
             (traits-diag node "DRG-E3003"
                          :expected (format nil "first parameter of type ~A" tp)
                          :found (format nil "first parameter of type ~A" (second (first params)))
                          :message (format nil "Trait ~A method ~A is not object safe (rule 4: explicit receiver): first parameter must have type ~A."
                                           tname mname tp)
                          :repair-hint (format nil "change the first parameter type to ~A" tp))
             (setf ok nil)))
          ;; Rule 3: No Self by value in return type or non-receiver parameter position.
          (when (string= ret tp)
            (traits-diag node "DRG-E3003"
                         :expected "a return type other than Self"
                         :found (format nil "return type ~A" ret)
                         :message (format nil "Trait ~A method ~A is not object safe (rule 3: no Self by value): method returns backing type ~A."
                                          tname mname tp)
                         :repair-hint "return a concrete type instead of the backing type parameter")
            (setf ok nil))
          (dolist (p (rest params))
            (when (string= (second p) tp)
              (traits-diag node "DRG-E3003"
                           :expected "no Self in non-receiver parameter position"
                           :found (format nil "parameter ~A of type ~A" (first p) (second p))
                           :message (format nil "Trait ~A method ~A is not object safe (rule 3: no Self by value): parameter ~A uses backing type ~A."
                                            tname mname (first p) tp)
                           :repair-hint "use a concrete type or another trait object instead of the backing type parameter")
              (setf ok nil)))))
      ok)))

(defun traits-record-dyn-trait (trait-def context)
  "Remember TRAIT-DEF as used in a (dyn T) position in CONTEXT."
  (when (and trait-def context)
    (let ((name (traits-trait-def-name trait-def)))
      (unless (member name (traits-context-dyn-traits-used context) :test #'string=)
        (push name (traits-context-dyn-traits-used context))))))

(defun traits-validate-dyn-type (node context &key forbidden-context)
  "Validate a type node that may contain (dyn T).
   When FORBIDDEN-CONTEXT is non-nil (e.g. \"def-impl\", \"generic\", \"def-extern\"),
   any (dyn ...) form is rejected with DRG-E3003.
   Returns (values trait-def ok) when NODE is a valid (dyn T), or (values nil t) if NODE
   contains no (dyn ...) form."
  (when (or (null node) (not (node-list-p node)))
    (return-from traits-validate-dyn-type (values nil t)))
  (let ((head (traits-member-head node)))
    (cond
      ((equal head "dyn")
       (setf (traits-context-dyn-seen context) t)
       (cond
         (forbidden-context
          (traits-diag node "DRG-E3003"
                       :expected (format nil "a concrete type (not a dyn trait object) in ~A" forbidden-context)
                       :found (traits-describe node)
                       :message (format nil "Trait object (dyn ...) is not allowed in ~A." forbidden-context)
                       :repair-hint "use a concrete type instead of (dyn Trait)")
          (values nil nil))
         (t
          (multiple-value-bind (tname dyn-status) (traits-dyn-type-node-p node)
            (if (not (eq dyn-status t))
                (progn
                  (traits-diag node "DRG-E3003"
                               :expected "(dyn Trait)"
                               :found (traits-describe node)
                               :message "A dynamic trait object type must have the form (dyn Trait)."
                               :repair-hint "write (dyn Trait)")
                  (values nil nil))
                (multiple-value-bind (tdef status detail)
                    (traits-resolve-trait tname context)
                  (cond
                    ((not (eq status :ok))
                     (traits-report-bad-trait node tname status detail "dyn")
                     (values nil nil))
                    (t
                     (unless (string= (traits-trait-def-owner-module tdef)
                                      (traits-context-module-name context))
                       (setf (traits-context-import-trait-ref-seen context) t))
                     (if (traits-check-object-safety tdef node)
                         (progn
                           (traits-record-dyn-trait tdef context)
                           (values tdef t))
                         (values nil nil))))))))))
      ((member head '("slice" "opt" "res" "ptr" "mut-ptr" "array" "own" "borrow" "borrow-mut")
               :test #'string=)
       (let ((ok t))
         (dolist (child (rest (node-children node)))
           (unless (nth-value 1 (traits-validate-dyn-type child context
                                                          :forbidden-context forbidden-context))
             (setf ok nil)))
         (values nil ok)))
      (t
       (values nil t)))))

(defun traits-scan-node-for-dyn-p (node)
  "True when AST NODE contains any (dyn ...), (to-dyn ...), or (dyn-call ...) form."
  (cond
    ((null node) nil)
    ((not (node-list-p node)) nil)
    ((member (traits-member-head node) '("dyn" "to-dyn" "dyn-call") :test #'string=) t)
    (t (some #'traits-scan-node-for-dyn-p (node-children node)))))

(defun traits-parse-param-pair (node)
  "Return (name type) for a two-element list NODE where type is a symbol, generic
   instantiation, or (dyn T), or nil."
  (when (and (node-list-p node) (eq (ast-node-kind node) :list))
    (let ((kids (node-children node)))
      (when (= (length kids) 2)
        (let ((name (node-symbol-name (first kids)))
              (type (if (nth-value 1 (traits-dyn-type-node-p (second kids)))
                        (traits-type-node-text (second kids))
                        (traits-type-node-mangle (second kids)))))
          (when (and name type)
            (list name type)))))))

(defun traits-parse-fn-params (node)
  "Parse a def-fn parameter list ((name type) ...). Return (values pairs ok)."
  (if (not (and (node-list-p node) (eq (ast-node-kind node) :list)))
      (values nil nil)
      (let ((pairs '())
            (ok t))
        (dolist (entry (node-children node))
          (let ((pair (traits-parse-param-pair entry)))
            (if pair
                (push pair pairs)
                (setf ok nil))))
        (values (and ok (nreverse pairs)) ok))))

(defun traits-parse-sig-params (node)
  "Parse a trait method parameter list: either ((name type) ...) or flat (name type ...).
   Return (values pairs ok)."
  (if (not (and (node-list-p node) (eq (ast-node-kind node) :list)))
      (values nil nil)
      (let ((entries (node-children node)))
        (cond
          ((null entries) (values nil t))
          ((node-list-p (first entries))
           (traits-parse-fn-params node))
          ((evenp (length entries))
           (let ((pairs '())
                 (ok t))
             (loop for rest on entries by #'cddr
                   for name = (node-symbol-name (first rest))
                   for type = (node-symbol-name (second rest))
                   do (if (and name type)
                          (push (list name type) pairs)
                          (setf ok nil)))
             (values (and ok (nreverse pairs)) ok)))
          (t (values nil nil))))))

(defun traits-parse-effects-silent (node)
  "Parse an effect set list NODE without emitting diagnostics.
   Return (values sorted-unique-tags ok)."
  (if (not (and node (node-list-p node) (eq (ast-node-kind node) :list)
                (not (null (node-children node)))))
      (values nil nil)
      (let ((tags '())
            (ok t))
        (dolist (tag-node (node-children node))
          (let ((name (node-symbol-name tag-node)))
            (if (and name (member name *traits-effect-tags* :test #'string=))
                (push name tags)
                (setf ok nil))))
        (if ok
            (values (sort (remove-duplicates tags :test #'string=) #'string<) t)
            (values nil nil)))))

(defun traits-parse-effects (node context-label)
  "Parse an effect set list NODE. Return (values sorted-unique-tags ok).
   Reports DRG-E3003 on missing, empty, or unknown effect tags."
  (declare (ignore context-label))
  (cond
    ((not (and node (node-list-p node) (eq (ast-node-kind node) :list)))
     (traits-diag node "DRG-E3003"
                  :expected "a non-empty effect set such as (pure)"
                  :found (traits-describe node)
                  :message "A trait method signature or impl method must declare an effect set."
                  :repair-hint "write ! (pure)")
     (values nil nil))
    ((null (node-children node))
     (traits-diag node "DRG-E3003"
                  :expected "at least one effect tag"
                  :found "an empty effect set"
                  :message "An effect set must declare at least one effect tag."
                  :repair-hint "write (pure)")
     (values nil nil))
    (t
     (let ((tags '())
           (ok t))
       (dolist (tag-node (node-children node))
         (let ((name (node-symbol-name tag-node)))
           (cond
             ((null name)
              (traits-diag tag-node "DRG-E3003"
                           :expected "an effect tag symbol"
                           :found (traits-describe tag-node)
                           :message "An effect set entry must be a bare effect tag symbol."
                           :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
              (setf ok nil))
             ((not (member name *traits-effect-tags* :test #'string=))
              (traits-diag tag-node "DRG-E3003"
                           :expected *traits-effect-tags*
                           :found name
                           :message (format nil "Unknown effect tag ~A." name)
                           :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
              (setf ok nil))
             (t (push name tags)))))
       (if ok
           (values (sort (remove-duplicates tags :test #'string=) #'string<) t)
           (values nil nil))))))

;;; -------------------------------------------------------------------------------------
;;; Trait declaration registration
;;; -------------------------------------------------------------------------------------

(defun traits-parse-method-sig (trait-name node seen-names &optional type-params)
  "Validate one method signature NODE inside def-trait TRAIT-NAME.
   Return a traits-method-sig or nil after recording a diagnostic."
  (if (not (and (node-list-p node) (eq (ast-node-kind node) :list)))
      (traits-diag node "DRG-E3003"
                   :expected "a method signature (name (params) -> ret ! (effects))"
                   :found (traits-describe node)
                   :message (format nil "Trait ~A contains a malformed method entry." trait-name)
                   :repair-hint "write (name ((self t)) -> bool ! (pure))")
      (let* ((kids (node-children node))
             (name-node (first kids))
             (name (node-symbol-name name-node))
             (params-node (second kids))
             (arrow-node (third kids))
             (ret-node (fourth kids))
             (ret-name (and ret-node (node-symbol-name ret-node)))
             (bang-node (fifth kids))
             (effects-node (sixth kids)))
        (cond
          ((null name)
           (traits-diag name-node "DRG-E3003"
                        :expected "a method name symbol"
                        :found (traits-describe name-node)
                        :message (format nil "A method signature in trait ~A must start with a symbol name." trait-name)
                        :repair-hint "write (name ((self t)) -> bool ! (pure))"))
          ((member name *traits-reserved-members* :test #'string=)
           (traits-diag name-node "DRG-E3003"
                        :expected "a non-reserved method name"
                        :found name
                        :message (format nil "Method name ~A in trait ~A is a reserved symbol." name trait-name)
                        :repair-hint "rename the method"))
          ((member name seen-names :test #'string=)
           (traits-diag name-node "DRG-E3003"
                        :expected "a unique method name"
                        :found name
                        :message (format nil "Trait ~A declares method ~A more than once." trait-name name)
                        :repair-hint "remove or rename the duplicate method signature"))
          ((and (= (length kids) 6) (traits-bracket-p (second kids)))
           (traits-diag (second kids) "DRG-E3003"
                        :expected "a non-generic method signature"
                        :found (format nil "generic method ~A in trait ~A" name trait-name)
                        :message (format nil "Trait ~A method ~A is not object safe (rule 2: no generic methods): method declares type parameters."
                                         trait-name name)
                        :repair-hint "remove the type parameter list from the method signature"))
          ((> (length kids) 6)
           (if (traits-bracket-p (second kids))
               (traits-diag (second kids) "DRG-E3003"
                            :expected "a non-generic method signature"
                            :found (format nil "generic method ~A in trait ~A" name trait-name)
                            :message (format nil "Trait ~A method ~A is not object safe (rule 2: no generic methods): method declares type parameters."
                                             trait-name name)
                            :repair-hint "remove the type parameter list from the method signature")
               (traits-diag node "DRG-E3003"
                            :expected "a method signature without a body"
                            :found (format nil "~D forms in method signature ~A" (length kids) name)
                            :message (format nil "Trait ~A method ~A must not contain a body." trait-name name)
                            :repair-hint "move the method body into a def-impl declaration")))
          ((/= (length kids) 6)
           (traits-diag node "DRG-E3003"
                        :expected "(name (params) -> ret ! (effects))"
                        :found (format nil "~D forms in method signature ~A" (length kids) name)
                        :message (format nil "Trait ~A method ~A is missing part of its signature or effect set." trait-name name)
                        :repair-hint "write (name ((self t)) -> bool ! (pure))"))
          ((not (equal "->" (node-symbol-name arrow-node)))
           (traits-diag arrow-node "DRG-E3003"
                        :expected "->"
                        :found (traits-describe arrow-node)
                        :message (format nil "Trait ~A method ~A requires -> before its return type." trait-name name)
                        :repair-hint "write -> before the return type"))
          ((null ret-name)
           (traits-diag ret-node "DRG-E3003"
                        :expected "a return type symbol"
                        :found (traits-describe ret-node)
                        :message (format nil "Trait ~A method ~A requires a return type symbol." trait-name name)
                        :repair-hint "specify a concrete type or trait type parameter"))
          ((not (equal "!" (node-symbol-name bang-node)))
           (traits-diag bang-node "DRG-E3003"
                        :expected "!"
                        :found (traits-describe bang-node)
                        :message (format nil "Trait ~A method ~A requires ! before its effect set." trait-name name)
                        :repair-hint "write ! (pure)"))
          (t
           (multiple-value-bind (params params-ok) (traits-parse-sig-params params-node)
             (if (not params-ok)
                 (traits-diag params-node "DRG-E3003"
                              :expected "a parameter list of (name type) pairs"
                              :found (traits-describe params-node)
                              :message (format nil "Trait ~A method ~A has a malformed parameter list." trait-name name)
                              :repair-hint "write ((self t) (that t)) or (self t that t)")
                 (multiple-value-bind (effects effects-ok) (traits-parse-effects effects-node name)
                   (when effects-ok
                     (let ((mentioned (cons ret-name (mapcar #'second params)))
                           (missing-param nil))
                       (when (> (length type-params) 1)
                         (dolist (tp type-params)
                           (unless (member tp mentioned :test #'string=)
                             (setf missing-param tp)
                             (return))))
                       (if missing-param
                           (traits-diag node "DRG-E3003"
                                        :expected (format nil "method signature naming all type parameters ~{~A~^ ~}"
                                                          type-params)
                                        :found (format nil "type parameter ~A omitted" missing-param)
                                        :message (format nil "Multi-parameter trait ~A method ~A must mention type parameter ~A."
                                                         trait-name name missing-param)
                                        :repair-hint "reference every trait type parameter in the parameter or return types")
                           (make-traits-method-sig :name name
                                                   :params params
                                                   :return-type ret-name
                                                   :effects effects
                                                   :node node))))))))))))

(defun traits-register-trait (node context)
  "Validate and register one (def-trait Name [t ...] (sig ...) ...) declaration."
  (setf (traits-context-traits-seen context) t)
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (has-bracket (traits-bracket-p (third kids)))
         (bracket-node (and has-bracket (third kids)))
         (body-nodes (if has-bracket (cdddr kids) (cddr kids))))
    (cond
      ((null name)
       (traits-diag name-node "DRG-E3003"
                    :expected "a trait name symbol"
                    :found (traits-describe name-node)
                    :message "A def-trait declaration must name its trait with a symbol."
                    :repair-hint "write (def-trait eq [t] ...)"))
      ((member name *traits-reserved-members* :test #'string=)
       (traits-diag name-node "DRG-E3003"
                    :expected "a non-reserved trait name"
                    :found name
                    :message (format nil "Trait name ~A is a reserved symbol." name)
                    :repair-hint "choose a different trait name"))
      ((gethash name (traits-context-decl-names context))
       (traits-diag name-node "DRG-E3003"
                    :expected "a unique declaration name"
                    :found name
                    :message (format nil "Trait name ~A collides with another declaration in this module." name)
                    :repair-hint "rename the trait or the conflicting declaration"))
      ((gethash name (traits-context-traits context))
       (traits-diag name-node "DRG-E3003"
                    :expected "a unique trait declaration"
                    :found name
                    :message (format nil "Trait ~A is declared more than once in this module." name)
                    :repair-hint "remove the duplicate def-trait declaration"))
      (t
       (multiple-value-bind (type-params params-ok)
           (if has-bracket
               (if (null (node-children bracket-node))
                   (values nil t)
                   (traits-bracket-names bracket-node))
               (values nil t))
         (cond
           ((and has-bracket (not params-ok))
            (traits-diag bracket-node "DRG-E3003"
                         :expected "a bracket list of type parameter symbols"
                         :found (traits-describe bracket-node)
                         :message (format nil "Trait ~A has a malformed type parameter list." name)
                         :repair-hint "write [t] or [a b]"))
           ((and has-bracket (not (traits-distinct-p type-params)))
            (traits-diag bracket-node "DRG-E3003"
                         :expected "distinct type parameter names"
                         :found (format nil "~{~A~^ ~}" type-params)
                         :message (format nil "Trait ~A repeats a type parameter name." name)
                         :repair-hint "give each type parameter a distinct name"))
           (t
            (let ((methods '())
                  (seen-names '())
                  (exported (not (null (member name (traits-context-exported-names context)
                                               :test #'string=)))))
              (dolist (sig-node body-nodes)
                (let ((sig (traits-parse-method-sig name sig-node seen-names type-params)))
                  (when sig
                    (push (traits-method-sig-name sig) seen-names)
                    (push sig methods))))
              (when exported
                (push name (traits-context-exported-trait-names context)))
              (setf (gethash name (traits-context-traits context))
                    (make-traits-trait-def :name name
                                           :owner-module (traits-context-module-name context)
                                           :type-params type-params
                                           :methods (nreverse methods)
                                           :exported-p exported
                                           :node node))))))))))

;;; -------------------------------------------------------------------------------------
;;; Implementation validation and registration
;;; -------------------------------------------------------------------------------------

(defun traits-params-match-p (sig-params impl-params substitutions)
  "True when IMPL-PARAMS match SIG-PARAMS after applying SUBSTITUTIONS to sig types."
  (and (= (length sig-params) (length impl-params))
       (every (lambda (sp ip)
                (string= (traits-subst-type (second sp) substitutions)
                         (second ip)))
              sig-params impl-params)))

(defun traits-parse-impl-targets (type-node trait-def)
  "Parse the target type(s) of a def-impl for TRAIT-DEF.
   Returns (values target-types target-bases ok)."
  (let ((arity (length (traits-trait-def-type-params trait-def))))
    (cond
      ((traits-bracket-p type-node)
       (let ((names '())
             (bases '())
             (ok t))
         (dolist (child (node-children type-node))
           (let ((name (traits-type-node-mangle child))
                 (base (traits-type-node-base child)))
             (if (and name base)
                 (progn (push name names) (push base bases))
                 (setf ok nil))))
         (let ((ordered (nreverse names))
               (ordered-bases (nreverse bases)))
           (values ordered ordered-bases (and ok (= (length ordered) arity))))))
      ((<= arity 1)
       (let ((name (traits-type-node-mangle type-node))
             (base (traits-type-node-base type-node)))
         (if (and name base)
             (values (list name) (list base) t)
             (values nil nil nil))))
      (t
       (values nil nil nil)))))

(defun traits-register-impl-member (trait-def target-label substitutions node seen-names)
  "Validate one (def-fn ...) member of a def-impl for TRAIT-DEF and TARGET-LABEL.
   Returns (values impl-member claimed-name)."
  (let ((trait-name (traits-trait-def-name trait-def)))
    (if (not (and (node-list-p node)
                  (eq (ast-node-kind node) :list)
                  (equal "def-fn" (traits-member-head node))))
        (progn
          (traits-diag node "DRG-E3003"
                       :expected "a (def-fn ...) member"
                       :found (traits-describe node)
                       :message (format nil "def-impl ~A ~A contains a member that is not a def-fn."
                                        trait-name target-label)
                       :repair-hint "write each impl member as (def-fn name ((self T)) -> R ! (eff) body)")
          (values nil nil))
        (let* ((kids (node-children node))
               (name-node (second kids))
               (name (node-symbol-name name-node))
               (params-node (third kids))
               (arrow-node (fourth kids))
               (ret-node (fifth kids))
               (ret-name (and ret-node (traits-type-node-mangle ret-node)))
               (bang-node (sixth kids))
               (effects-node (seventh kids))
               (body-forms (nthcdr 7 kids)))
          (cond
            ((null name)
             (traits-diag name-node "DRG-E3003"
                          :expected "a method name symbol"
                          :found (traits-describe name-node)
                          :message (format nil "A method in def-impl ~A ~A must have a symbol name."
                                           trait-name target-label)
                          :repair-hint "write (def-fn name ...)")
             (values nil nil))
            ((member name *traits-reserved-members* :test #'string=)
             (traits-diag name-node "DRG-E3003"
                          :expected "a non-reserved method name"
                          :found name
                          :message (format nil "Method name ~A in def-impl ~A ~A is a reserved symbol."
                                           name trait-name target-label)
                          :repair-hint "rename the method")
             (values nil nil))
            ((member name seen-names :test #'string=)
             (traits-diag name-node "DRG-E3003"
                          :expected "a unique method name"
                          :found name
                          :message (format nil "def-impl ~A ~A defines method ~A more than once."
                                           trait-name target-label name)
                          :repair-hint "remove the duplicate method definition")
             (values nil name))
            ((null (traits-find-sig trait-def name))
             (traits-diag name-node "DRG-E3003"
                          :expected (format nil "a method declared by trait ~A" trait-name)
                          :found name
                          :message (format nil "def-impl ~A ~A defines unknown method ~A."
                                           trait-name target-label name)
                          :repair-hint "remove the extra method or declare it in def-trait")
             (values nil nil))
            ((not (equal "->" (node-symbol-name arrow-node)))
             (traits-diag arrow-node "DRG-E3003"
                          :expected "->"
                          :found (traits-describe arrow-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires -> before its return type."
                                           name trait-name target-label)
                          :repair-hint "write -> before the return type")
             (values nil name))
            ((null ret-name)
             (traits-diag ret-node "DRG-E3003"
                          :expected "a return type symbol"
                          :found (traits-describe ret-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires a return type symbol."
                                           name trait-name target-label)
                          :repair-hint "specify the concrete return type")
             (values nil name))
            ((not (equal "!" (node-symbol-name bang-node)))
             (traits-diag bang-node "DRG-E3003"
                          :expected "!"
                          :found (traits-describe bang-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires ! before its effect set."
                                           name trait-name target-label)
                          :repair-hint "write ! (pure)")
             (values nil name))
            ((null body-forms)
             (traits-diag node "DRG-E3003"
                          :expected "a method body expression"
                          :found "no body expression"
                          :message (format nil "Method ~A in def-impl ~A ~A requires a body expression."
                                           name trait-name target-label)
                          :repair-hint "add the body expression after the effect set")
             (values nil name))
            (t
             (let ((sig (traits-find-sig trait-def name)))
               (multiple-value-bind (params params-ok) (traits-parse-fn-params params-node)
                 (if (not params-ok)
                     (progn
                       (traits-diag params-node "DRG-E3003"
                                    :expected "a parameter list of (name type) pairs"
                                    :found (traits-describe params-node)
                                    :message (format nil "Method ~A in def-impl ~A ~A has a malformed parameter list."
                                                     name trait-name target-label)
                                    :repair-hint "write ((self i64) (that i64))")
                       (values nil name))
                     (multiple-value-bind (effects effects-ok)
                         (traits-parse-effects effects-node name)
                       (if (not effects-ok)
                           (values nil name)
                           (let ((expected-ret (traits-subst-type
                                                (traits-method-sig-return-type sig)
                                                substitutions)))
                             (cond
                               ((not (traits-params-match-p
                                      (traits-method-sig-params sig)
                                      params
                                      substitutions))
                                (traits-diag params-node "DRG-E3003"
                                             :expected (format nil "~D parameters matching trait ~A method ~A"
                                                               (length (traits-method-sig-params sig))
                                                               trait-name name)
                                             :found (format nil "~D parameters" (length params))
                                             :message (format nil "Method ~A in def-impl ~A ~A does not match the parameter types of trait ~A."
                                                              name trait-name target-label trait-name)
                                             :repair-hint "match the parameter arity and types of the trait signature")
                                (values nil name))
                               ((not (string= expected-ret ret-name))
                                (traits-diag ret-node "DRG-E3003"
                                             :expected expected-ret
                                             :found ret-name
                                             :message (format nil "Method ~A in def-impl ~A ~A returns ~A, expected ~A."
                                                              name trait-name target-label ret-name expected-ret)
                                             :repair-hint (format nil "change the return type to ~A" expected-ret))
                                (values nil name))
                               ((not (traits-effects-subset-p
                                      effects
                                      (traits-method-sig-effects sig)))
                                (traits-diag effects-node "DRG-E3004"
                                             :expected (traits-method-sig-effects sig)
                                             :found effects
                                             :message (format nil "Method ~A in def-impl ~A ~A declares effects exceeding trait ~A."
                                                              name trait-name target-label trait-name)
                                             :repair-hint "restrict the effect set to match the trait signature")
                                (values nil name))
                               (t
                                (values (make-traits-impl-member :trait-name trait-name
                                                                 :type-name target-label
                                                                 :name name
                                                                 :params params
                                                                 :return-type ret-name
                                                                 :effects effects
                                                                 :node node)
                                        name)))))))))))))))

(defun traits-register-impl (node context)
  "Validate and register one (def-impl Trait Type (def-fn ...) ...) declaration."
  (setf (traits-context-impl-seen context) t)
  (let* ((kids (node-children node))
         (trait-node (second kids))
         (trait-name-raw (node-symbol-name trait-node))
         (type-node (third kids))
         (members (cdddr kids)))
    (when (null trait-name-raw)
      (traits-diag trait-node "DRG-E3003"
                   :expected "a trait name symbol"
                   :found (traits-describe trait-node)
                   :message "A def-impl declaration must name a trait with a symbol."
                   :repair-hint "write (def-impl eq i64 (def-fn ...))")
      (return-from traits-register-impl nil))
    (multiple-value-bind (trait-def status detail)
        (traits-resolve-trait trait-name-raw context)
      (unless (eq status :ok)
        (traits-report-bad-trait trait-node trait-name-raw status detail "def-impl")
        (return-from traits-register-impl nil))
      (let* ((trait-name (traits-trait-def-name trait-def))
             (trait-owner (traits-trait-def-owner-module trait-def))
             (current-mod (traits-context-module-name context))
             (foreign-trait-p (not (string= trait-owner current-mod)))
             (arity (length (traits-trait-def-type-params trait-def))))
        (when foreign-trait-p
          (setf (traits-context-import-trait-ref-seen context) t))
        (when (traits-type-contains-dyn-p type-node)
          (traits-validate-dyn-type type-node context :forbidden-context "def-impl")
          (return-from traits-register-impl nil))
        (multiple-value-bind (target-types target-bases targets-ok)
            (traits-parse-impl-targets type-node trait-def)
          (cond
            ((not targets-ok)
             (traits-diag type-node "DRG-E3003"
                          :expected (if (> arity 1)
                                        (format nil "a bracket list of ~D concrete type names" arity)
                                        "a concrete type name or generic instantiation")
                          :found (traits-describe type-node)
                          :message (format nil "def-impl ~A has invalid target type(s) for arity ~D."
                                           trait-name arity)
                          :repair-hint (if (> arity 1)
                                           "write (def-impl trait [type-a type-b] ...)"
                                           "target a primitive type, a type declared in this module, or a generic instantiation")))
            ((some (lambda (tname tbase)
                     (not (or (gethash tname (traits-context-types context))
                              (and (not (string= tname tbase))
                                   (gethash tbase (traits-context-generic-types context))))))
                   target-types target-bases)
             (let ((bad (loop for tname in target-types
                              for tbase in target-bases
                              unless (or (gethash tname (traits-context-types context))
                                         (and (not (string= tname tbase))
                                              (gethash tbase (traits-context-generic-types context))))
                                return tname)))
               (traits-diag type-node "DRG-E3003"
                            :expected "a primitive type or a concrete type declared in this module"
                            :found bad
                            :message (format nil "def-impl ~A targets unknown or unowned type ~A."
                                             trait-name bad)
                            :repair-hint "target a primitive scalar type or a struct/enum/array/type declared in this module")))
            (t
             (let* ((target-key (traits-target-key target-types))
                    (key (traits-impl-key trait-owner trait-name target-key))
                    (type-label (if (= (length target-types) 1)
                                    (first target-types)
                                    (format nil "[~{~A~^ ~}]" target-types)))
                    (existing-local (gethash key (traits-context-impls context)))
                    (existing-imp (gethash key (traits-context-imported-impls context))))
               (cond
                 (existing-local
                  (traits-diag node "DRG-E3003"
                               :expected "a unique (trait, type) implementation"
                               :found (format nil "def-impl ~A ~A" trait-name type-label)
                               :message (format nil "Duplicate impl of trait ~A for type ~A in module ~A."
                                                trait-name type-label current-mod)
                               :repair-hint "remove the overlapping def-impl declaration"))
                 (existing-imp
                  (let* ((other-mod (traits-impl-record-owner-module existing-imp))
                         (mods (sort (list current-mod other-mod) #'string<)))
                    (traits-diag node "DRG-E3003"
                                 :expected "a single coherent implementation across all linked modules"
                                 :found (format nil "conflicting impls of ~A for ~A in ~A and ~A"
                                                trait-name type-label (first mods) (second mods))
                                 :message (format nil "Overlapping impl of trait ~A for type ~A between modules ~A and ~A."
                                                  trait-name type-label (first mods) (second mods))
                                 :repair-hint "keep only one def-impl for this (trait, type) pair")))
                 ((and foreign-trait-p
                       (notany (lambda (tbase)
                                 (gethash tbase (traits-context-owned-types context)))
                               target-bases))
                  (traits-diag node "DRG-E3003"
                               :expected "either a local trait or a type declared in this module"
                               :found (format nil "orphan impl of ~A (owned by ~A) for ~A in module ~A"
                                              trait-name trait-owner type-label current-mod)
                               :message (format nil "Orphan impl rejected: module ~A owns neither trait ~A (owned by ~A) nor type ~A."
                                                current-mod trait-name trait-owner type-label)
                               :repair-hint "move the def-impl into the module that declares the trait or the type"))
                 (t
                  (let* ((type-params (traits-trait-def-type-params trait-def))
                         (substitutions (if type-params
                                            (mapcar #'cons type-params target-types)
                                            '()))
                         (registered '())
                         (seen-names '())
                         (prefix (traits-impl-prefix trait-owner trait-name target-key context)))
                    (dolist (member-node members)
                      (multiple-value-bind (member claimed-name)
                          (traits-register-impl-member
                           trait-def type-label substitutions member-node seen-names)
                        (when (and claimed-name
                                   (not (member claimed-name seen-names :test #'string=)))
                          (push claimed-name seen-names))
                        (when member
                          (push member registered))))
                    (dolist (sig (traits-trait-def-methods trait-def))
                      (let ((mname (traits-method-sig-name sig)))
                        (unless (member mname seen-names :test #'string=)
                          (traits-diag node "DRG-E3003"
                                       :expected (format nil "implementation of ~A/~A" trait-name mname)
                                       :found "missing method"
                                       :message (format nil "def-impl ~A ~A is missing required method ~A."
                                                        trait-name type-label mname)
                                       :repair-hint (format nil "add (def-fn ~A ...) to def-impl ~A ~A"
                                                            mname trait-name type-label)))))
                    (setf (gethash key (traits-context-impls context))
                          (make-traits-impl-record :owner-module current-mod
                                                   :trait-owner trait-owner
                                                   :trait-name trait-name
                                                   :target-types target-types
                                                   :target-key target-key
                                                   :mangled-prefix prefix
                                                   :members (nreverse registered)
                                                   :external-p nil
                                                   :node node)))))))))))))

;;; -------------------------------------------------------------------------------------
;;; Generic declaration registration (bounds checking)
;;; -------------------------------------------------------------------------------------

(defun traits-register-generic-decl (node kind context)
  "Inspect a generic (def-fn name [params/bounds] ...) or (def-struct name [params/bounds] ...).
   Registers traits-generic-info in CONTEXT and validates all bounds."
  (let* ((kids (node-children node))
         (name (node-symbol-name (second kids)))
         (bracket (third kids)))
    (when (and name (traits-bracket-p bracket))
      (multiple-value-bind (params bounds ok err-node err-msg)
          (generics-parse-bounded-params bracket)
        (cond
          ((not ok)
           ;; Record bounds-seen only if a colon token appears, so non-trait generics
           ;; keep letting src/generics.lisp report malformed brackets untouched.
           (when (some (lambda (child)
                         (generics-bound-param-token-p (node-symbol-name child)))
                       (node-children bracket))
             (setf (traits-context-bounds-seen context) t)
             (traits-diag (or err-node bracket) "DRG-E3003"
                          :expected "a valid bounded type parameter list"
                          :found (traits-describe (or err-node bracket))
                          :message (format nil "Malformed bounded type parameter list on ~A: ~A."
                                           name (or err-msg "invalid syntax"))
                          :repair-hint "write [t: eq] or [t: eq hash] or [a: eq b: ord]")))
          ((not (traits-distinct-p params))
           (when bounds
             (setf (traits-context-bounds-seen context) t)
             (traits-diag bracket "DRG-E3003"
                          :expected "distinct type parameter names"
                          :found (format nil "~{~A~^ ~}" params)
                          :message (format nil "Generic ~A declares a duplicate type parameter." name)
                          :repair-hint "give each type parameter a distinct name")))
          (t
           (let ((resolved-bounds '())
                 (param-types '())
                 (effects nil))
             (when bounds
               (setf (traits-context-bounds-seen context) t)
               (dolist (entry bounds)
                 (let ((tp (car entry))
                       (trait-names (cdr entry))
                       (resolved-for-tp '()))
                   (dolist (tname trait-names)
                     (multiple-value-bind (tdef status detail)
                         (traits-resolve-trait tname context)
                       (cond
                         ((not (eq status :ok))
                          (traits-report-bad-trait bracket tname status detail
                                                   (format nil "bound on ~A" tp)))
                         ((/= (length (traits-trait-def-type-params tdef)) 1)
                          (traits-diag bracket "DRG-E3003"
                                       :expected "a single-parameter trait for a parameter bound"
                                       :found (format nil "trait ~A with ~D parameters"
                                                      tname
                                                      (length (traits-trait-def-type-params tdef)))
                                       :message (format nil "Trait ~A has ~D type parameters and cannot bound single parameter ~A."
                                                        tname
                                                        (length (traits-trait-def-type-params tdef))
                                                        tp)
                                       :repair-hint "use a single-parameter trait [t] in parameter bounds"))
                         (t
                          (unless (string= (traits-trait-def-owner-module tdef)
                                           (traits-context-module-name context))
                            (setf (traits-context-import-trait-ref-seen context) t))
                          (unless (find-if (lambda (existing)
                                             (and (string= (traits-trait-def-owner-module existing)
                                                           (traits-trait-def-owner-module tdef))
                                                  (string= (traits-trait-def-name existing)
                                                           (traits-trait-def-name tdef))))
                                           resolved-for-tp)
                            (push tdef resolved-for-tp))))))
                   (push (cons tp (nreverse resolved-for-tp)) resolved-bounds))))
             (when (eq kind :fn)
               (multiple-value-bind (ppairs pp-ok) (traits-parse-fn-params (fourth kids))
                 (when pp-ok
                   (setf param-types ppairs)))
               (multiple-value-bind (effs eff-ok) (traits-parse-effects-silent (eighth kids))
                 (when eff-ok
                   (setf effects effs))))
             (setf (gethash name (traits-context-generic-decls context))
                   (make-traits-generic-info :name name
                                             :kind kind
                                             :params params
                                             :bounds (nreverse resolved-bounds)
                                             :param-types param-types
                                             :effects effects
                                             :node node)))))))))

(defun traits-strip-bounds-bracket (bracket params)
  "Replace bounded bracket node BRACKET with bare parameter symbols PARAMS."
  (make-ast-node :bracket-list
                 (mapcar (lambda (p)
                           (make-ast-node :symbol p (ast-node-span bracket)))
                         params)
                 (ast-node-span bracket)))

;;; -------------------------------------------------------------------------------------
;;; Expression type inference (lightweight, for disambiguating unqualified calls)
;;; -------------------------------------------------------------------------------------

(defun traits-infer-expr-type (node var-env)
  "Best-effort surface type name of NODE using VAR-ENV, or nil when unknown."
  (cond
    ((null node) nil)
    ((eq (ast-node-kind node) :symbol)
     (let ((name (ast-node-value node)))
       (cdr (assoc name var-env :test #'string=))))
    ((eq (ast-node-kind node) :int)
     (getf (ast-node-value node) :type))
    ((eq (ast-node-kind node) :float)
     (getf (ast-node-value node) :type))
    ((eq (ast-node-kind node) :bool) "bool")
    ((eq (ast-node-kind node) :unit) "unit")
    ((eq (ast-node-kind node) :string) "str")
    ((eq (ast-node-kind node) :bytes) "bytes")
    (t nil)))

;;; -------------------------------------------------------------------------------------
;;; Trait call resolution and checking
;;; -------------------------------------------------------------------------------------

(defun traits-split-qualified-call (head context)
  "If HEAD names `<trait>/<method>` or `<alias>/<trait>/<method>` for a visible trait,
   return (values trait-def method-name status detail raw-trait).
   Returns nil when HEAD does not refer to any known/private/ambiguous trait."
  (let ((parts (traits-split head #\/)))
    (cond
      ((= (length parts) 2)
       (let ((tname (first parts))
             (mname (second parts)))
         (multiple-value-bind (tdef status detail) (traits-resolve-trait tname context)
           (if (eq status :missing)
               nil
               (values tdef mname status detail tname)))))
      ((= (length parts) 3)
       (let ((tname (format nil "~A/~A" (first parts) (second parts)))
             (mname (third parts)))
         (multiple-value-bind (tdef status detail) (traits-resolve-trait tname context)
           (if (eq status :missing)
               nil
               (values tdef mname status detail tname)))))
      (t nil))))

(defun traits-parse-call-type-args (type-node trait-def)
  "Parse the type argument(s) of a qualified trait call.
   Returns (values type-names ok)."
  (let ((arity (length (traits-trait-def-type-params trait-def))))
    (cond
      ((traits-bracket-p type-node)
       (let ((names '())
             (ok t))
         (dolist (child (node-children type-node))
           (let ((name (node-symbol-name child)))
             (if name (push name names) (setf ok nil))))
         (let ((ordered (nreverse names)))
           (values ordered (and ok (= (length ordered) arity))))))
      ((and (= arity 1) (node-symbol-name type-node))
       (values (list (node-symbol-name type-node)) t))
      (t
       (values nil nil)))))

(defun traits-type-param-has-trait-p (type-param trait-def bounds)
  "True when TYPE-PARAM's bound list in BOUNDS contains TRAIT-DEF."
  (let ((entry (assoc type-param bounds :test #'string=)))
    (and entry
         (not (null (find-if (lambda (td)
                               (and (string= (traits-trait-def-owner-module td)
                                             (traits-trait-def-owner-module trait-def))
                                    (string= (traits-trait-def-name td)
                                             (traits-trait-def-name trait-def))))
                             (cdr entry)))))))

(defun traits-check-effect-call (node sig caller-effects context-label)
  "Report DRG-E3004 if SIG's declared effects exceed CALLER-EFFECTS."
  (when (and caller-effects
             (not (traits-effects-subset-p (traits-method-sig-effects sig)
                                           caller-effects)))
    (traits-diag node "DRG-E3004"
                 :expected caller-effects
                 :found (traits-method-sig-effects sig)
                 :message (format nil "Call to trait method ~A (~A) requires effect(s) ~{~A~^ ~}, which enclosing function declares as (~{~A~^ ~})."
                                  (traits-method-sig-name sig)
                                  context-label
                                  (traits-method-sig-effects sig)
                                  caller-effects)
                 :repair-hint (format nil "add ~{~A~^ ~} to the enclosing function's effect set"
                                      (traits-method-sig-effects sig)))
    nil))

(defun traits-rewrite-qualified-call (node context var-env generic-info caller-effects
                                      post-monomorph-p)
  "Validate and rewrite a qualified trait call (trait/method type arg ...)."
  (let* ((kids (node-children node))
         (head-node (first kids))
         (head (node-symbol-name head-node))
         (args (rest kids)))
    (multiple-value-bind (trait-def method-name status detail raw-trait)
        (traits-split-qualified-call head context)
      (cond
        ((null status)
         (make-ast-node (ast-node-kind node)
                        (cons head-node
                              (mapcar (lambda (arg)
                                        (traits-rewrite-expr arg context var-env
                                                             generic-info caller-effects
                                                             post-monomorph-p))
                                      args))
                        (ast-node-span node)))
        ((not (eq status :ok))
         (setf (traits-context-import-trait-ref-seen context) t)
         (traits-report-bad-trait head-node raw-trait status detail head)
         node)
        (t
         (let* ((trait-name (traits-trait-def-name trait-def))
                (sig (traits-find-sig trait-def method-name))
                (arity (length (traits-trait-def-type-params trait-def)))
                (type-node (if (zerop arity) nil (first args)))
                (value-args (if (zerop arity) args (rest args)))
                (rewritten-args
                  (mapcar (lambda (arg)
                            (traits-rewrite-expr arg context var-env
                                                 generic-info caller-effects
                                                 post-monomorph-p))
                          value-args)))
           (unless (string= (traits-trait-def-owner-module trait-def)
                            (traits-context-module-name context))
             (setf (traits-context-import-trait-ref-seen context) t))
           (cond
             ((null sig)
              (traits-diag node "DRG-E3003"
                           :expected (format nil "a method declared by trait ~A" trait-name)
                           :found method-name
                           :message (format nil "Trait ~A has no method ~A." trait-name method-name)
                           :repair-hint (format nil "declare ~A in def-trait ~A" method-name trait-name))
              node)
             ((zerop arity)
              (traits-check-effect-call node sig caller-effects head)
              (multiple-value-bind (impl-rec impl-member)
                  (traits-find-impl-member context trait-def "" method-name)
                (if (null impl-member)
                    (progn
                      (traits-diag node "DRG-E3003"
                                   :expected (format nil "def-impl ~A implementing ~A"
                                                     trait-name method-name)
                                   :found (format nil "no impl for ~A" trait-name)
                                   :message (format nil "Trait ~A is not implemented." trait-name)
                                   :repair-hint (format nil "add (def-impl ~A ...)" trait-name))
                      node)
                    (let ((mangled (concatenate 'string
                                                (traits-impl-record-mangled-prefix impl-rec)
                                                method-name)))
                      (make-ast-node (ast-node-kind node)
                                     (cons (make-ast-node :symbol mangled (ast-node-span head-node))
                                           rewritten-args)
                                     (ast-node-span node))))))
             (t
              (multiple-value-bind (target-types ok)
                  (traits-parse-call-type-args type-node trait-def)
                (cond
                  ((not ok)
                   (traits-diag node "DRG-E3003"
                                :expected (if (> arity 1)
                                              (format nil "a bracket list of ~D type names" arity)
                                              "a concrete type name as the first argument")
                                :found (traits-describe type-node)
                                :message (format nil "Qualified trait call ~A requires ~D type argument(s)."
                                                 head arity)
                                :repair-hint (if (> arity 1)
                                                 (format nil "write (~A [t1 t2] ...)" head)
                                                 (format nil "write (~A i64 ...)" head)))
                   node)
                  ;; Inside a generic body before monomorphization, if any type arg is a type parameter
                  ((and (not post-monomorph-p)
                        generic-info
                        (some (lambda (tname)
                                (member tname (traits-generic-info-params generic-info)
                                        :test #'string=))
                              target-types))
                   (when (= arity 1)
                     (let ((tp (first target-types)))
                       (unless (traits-type-param-has-trait-p
                                tp trait-def (traits-generic-info-bounds generic-info))
                         (traits-diag node "DRG-E3003"
                                      :expected (format nil "bound ~A on type parameter ~A"
                                                        trait-name tp)
                                      :found (format nil "unbound type parameter ~A" tp)
                                      :message (format nil "Trait ~A is not a bound of type parameter ~A in ~A."
                                                       trait-name tp
                                                       (traits-generic-info-name generic-info))
                                      :repair-hint (format nil "add bound [~A: ~A]" tp trait-name)))))
                   (traits-check-effect-call node sig caller-effects head)
                   (let ((canon-head (format nil "~A/~A"
                                             (traits-trait-canonical-ref trait-def context)
                                             method-name)))
                     (make-ast-node (ast-node-kind node)
                                    (cons (make-ast-node :symbol canon-head (ast-node-span head-node))
                                          (cons type-node rewritten-args))
                                    (ast-node-span node))))
                  ;; Concrete type argument(s): resolve impl directly
                  (t
                   (traits-check-effect-call node sig caller-effects head)
                   (let ((target-key (traits-target-key target-types)))
                     (multiple-value-bind (impl-rec impl-member)
                         (traits-find-impl-member context trait-def target-key method-name)
                       (if (null impl-member)
                           (let ((type-label (if (= (length target-types) 1)
                                                 (first target-types)
                                                 (format nil "[~{~A~^ ~}]" target-types))))
                             (traits-diag node "DRG-E3003"
                                          :expected (format nil "def-impl ~A ~A implementing ~A"
                                                            trait-name type-label method-name)
                                          :found (format nil "no impl for (~A, ~A)"
                                                         trait-name type-label)
                                          :message (format nil "Trait ~A is not implemented for type ~A."
                                                           trait-name type-label)
                                          :repair-hint (format nil "add (def-impl ~A ~A ...)"
                                                               trait-name type-label))
                             node)
                           (let ((mangled (concatenate 'string
                                                       (traits-impl-record-mangled-prefix impl-rec)
                                                       method-name)))
                             (make-ast-node (ast-node-kind node)
                                            (cons (make-ast-node :symbol mangled
                                                                 (ast-node-span head-node))
                                                  rewritten-args)
                                            (ast-node-span node)))))))))))))))))

(defun traits-check-instantiation-bounds (node context generic-info caller-effects)
  "Check that instantiation site (gen-name [type-args] ...) satisfies all bounds of gen-name."
  (declare (ignore caller-effects))
  (let* ((kids (node-children node))
         (name (node-symbol-name (first kids)))
         (bracket (second kids))
         (target-info (gethash name (traits-context-generic-decls context))))
    (when (and target-info (traits-generic-info-bounds target-info))
      (let* ((raw-args (and (traits-bracket-p bracket) (node-children bracket)))
             (type-names (mapcar #'traits-type-node-mangle raw-args))
             (ok (and raw-args (every #'stringp type-names))))
        (when (and ok (= (length type-names)
                         (length (traits-generic-info-params target-info))))
          (loop for param in (traits-generic-info-params target-info)
                for targ in type-names
                for req-entry = (assoc param (traits-generic-info-bounds target-info)
                                       :test #'string=)
                when req-entry
                do (dolist (req-trait (cdr req-entry))
                     (if (and generic-info
                              (member targ (traits-generic-info-params generic-info)
                                      :test #'string=))
                         ;; Type argument is an enclosing type parameter: check bound propagation
                         (unless (traits-type-param-has-trait-p
                                  targ req-trait (traits-generic-info-bounds generic-info))
                           (traits-diag node "DRG-E3003"
                                        :expected (format nil "bound ~A on type parameter ~A"
                                                          (traits-trait-def-name req-trait) targ)
                                        :found (format nil "type parameter ~A without bound ~A"
                                                       targ (traits-trait-def-name req-trait))
                                        :message (format nil "Type parameter ~A of ~A does not satisfy bound ~A required by ~A."
                                                         targ
                                                         (traits-generic-info-name generic-info)
                                                         (traits-trait-def-name req-trait)
                                                         name)
                                        :repair-hint (format nil "add ~A to ~A's bounds: [~A: ~A]"
                                                             (traits-trait-def-name req-trait)
                                                             targ targ
                                                             (traits-trait-def-name req-trait))))
                         ;; Concrete type argument: check impl exists
                         (unless (traits-lookup-impl context req-trait targ)
                           (traits-diag node "DRG-E3003"
                                        :expected (format nil "def-impl ~A ~A"
                                                          (traits-trait-def-name req-trait) targ)
                                        :found (format nil "no impl of ~A for ~A"
                                                       (traits-trait-def-name req-trait) targ)
                                        :message (format nil "Type ~A does not implement trait ~A required by ~A."
                                                         targ (traits-trait-def-name req-trait) name)
                                        :repair-hint (format nil "add (def-impl ~A ~A ...)"
                                                             (traits-trait-def-name req-trait)
                                                             targ)))))))))))

(defun traits-candidate-matches-args-p (type-param trait-def sig args var-env)
  "Score whether candidate (TYPE-PARAM, TRAIT-DEF, SIG) matches ARGS using VAR-ENV.
   Returns :exact, :compatible, or :mismatch."
  (let ((sig-params (traits-method-sig-params sig)))
    (if (/= (length sig-params) (length args))
        :mismatch
        (let* ((substs (list (cons (first (traits-trait-def-type-params trait-def))
                                   type-param)))
               (matched-tp nil)
               (ok t))
          (loop for sp in sig-params
                for arg in args
                for expected = (traits-subst-type (second sp) substs)
                for actual = (traits-infer-expr-type arg var-env)
                do (cond
                     ((null actual) nil)
                     ((string= actual expected)
                      (when (string= expected type-param)
                        (setf matched-tp t)))
                     (t (setf ok nil))))
          (cond
            ((not ok) :mismatch)
            (matched-tp :exact)
            (t :compatible))))))

(defun traits-rewrite-unqualified-call (node context var-env generic-info caller-effects)
  "Resolve unqualified trait method call (method arg ...) inside a bounded generic body."
  (let* ((kids (node-children node))
         (head-node (first kids))
         (head (node-symbol-name head-node))
         (args (rest kids))
         (rewritten-args
           (mapcar (lambda (arg)
                     (traits-rewrite-expr arg context var-env generic-info caller-effects nil))
                   args)))
    (if (or (null head)
            (member head *traits-special-expr-heads* :test #'string=)
            (member head *traits-reserved-members* :test #'string=)
            (find #\. head))
        (make-ast-node (ast-node-kind node) (cons head-node rewritten-args) (ast-node-span node))
        (let ((bounds (and generic-info (traits-generic-info-bounds generic-info)))
              (exact '())
              (compatible '()))
          (when bounds
            (dolist (entry bounds)
              (let ((tp (car entry))
                    (tdefs (cdr entry)))
                (dolist (tdef tdefs)
                  (let ((sig (traits-find-sig tdef head)))
                    (when sig
                      (let ((score (traits-candidate-matches-args-p tp tdef sig args var-env)))
                        (case score
                          (:exact (push (list tp tdef sig) exact))
                          (:compatible (push (list tp tdef sig) compatible))))))))))
          (let ((matches (or exact compatible)))
            (cond
              ;; Exactly one matching bound trait method
              ((= (length matches) 1)
               (destructuring-bind (tp tdef sig) (first matches)
                 (traits-check-effect-call node sig caller-effects
                                           (format nil "~A/~A"
                                                   (traits-trait-def-name tdef) head))
                 (let ((canon-head (format nil "~A/~A"
                                           (traits-trait-canonical-ref tdef context)
                                           head)))
                   (make-ast-node
                    (ast-node-kind node)
                    (cons (make-ast-node :symbol canon-head (ast-node-span head-node))
                          (cons (make-ast-node :symbol tp (ast-node-span head-node))
                                rewritten-args))
                    (ast-node-span node)))))
              ;; Multiple matching bound trait methods -> ambiguous
              ((> (length matches) 1)
               (traits-diag node "DRG-E3003"
                            :expected (format nil "a single unambiguous trait method for ~A" head)
                            :found (format nil "~D matching bound trait methods" (length matches))
                            :message (format nil "Ambiguous unqualified call to trait method ~A." head)
                            :repair-hint "qualify the call as (trait/method type arg ...)")
               (make-ast-node (ast-node-kind node)
                              (cons head-node rewritten-args)
                              (ast-node-span node)))
              ;; No bound match: check if this is a method of a known trait not in bounds
              (t
               (when (and bounds
                          (not (gethash head (traits-context-local-fns context)))
                          (not (traits-import-fn-known-p head context)))
                 (let ((owning-traits (traits-find-traits-with-method head context)))
                   (when owning-traits
                     (let* ((first-trait (first owning-traits))
                            (tname (traits-trait-def-name first-trait)))
                       (traits-diag node "DRG-E3003"
                                    :expected (format nil "trait bound ~A on a type parameter of ~A"
                                                      tname
                                                      (traits-generic-info-name generic-info))
                                    :found (format nil "call to unbound trait method ~A" head)
                                    :message (format nil "Method ~A belongs to trait ~A, which is not a bound on any type parameter of ~A."
                                                     head tname
                                                     (traits-generic-info-name generic-info))
                                    :repair-hint (format nil "add bound ~A to the type parameter list, e.g. [t: ~A]"
                                                         tname tname))))))
               (make-ast-node (ast-node-kind node)
                              (cons head-node rewritten-args)
                              (ast-node-span node)))))))))

(defun traits-rewrite-let-form (node context var-env generic-info caller-effects
                                post-monomorph-p)
  "Rewrite a (let [(x ty init) ...] body...) form while extending VAR-ENV."
  (let* ((kids (node-children node))
         (head-node (first kids))
         (bindings-node (second kids))
         (body (cddr kids))
         (new-env var-env))
    (if (not (and bindings-node (node-list-p bindings-node)))
        (make-ast-node (ast-node-kind node)
                       (cons head-node
                             (mapcar (lambda (child)
                                       (traits-rewrite-expr child context var-env
                                                            generic-info caller-effects
                                                            post-monomorph-p))
                                     (rest kids)))
                       (ast-node-span node))
        (let ((new-bindings '()))
          (dolist (clause (node-children bindings-node))
            (if (not (node-list-p clause))
                (push clause new-bindings)
                (let* ((ckids (node-children clause))
                       (vname (node-symbol-name (first ckids))))
                  (cond
                    ((= (length ckids) 3)
                     (let* ((ty-node (second ckids))
                            (ty-name (traits-type-node-text ty-node))
                            (init-node (traits-rewrite-expr (third ckids) context new-env
                                                            generic-info caller-effects
                                                            post-monomorph-p)))
                       (when (traits-type-contains-dyn-p ty-node)
                         (traits-validate-dyn-type ty-node context))
                       (push (make-ast-node (ast-node-kind clause)
                                            (list (first ckids) ty-node init-node)
                                            (ast-node-span clause))
                             new-bindings)
                       (when (and vname ty-name)
                         (push (cons vname ty-name) new-env))))
                    ((= (length ckids) 2)
                     (let* ((inferred (traits-infer-expr-type (second ckids) new-env))
                            (init-node (traits-rewrite-expr (second ckids) context new-env
                                                            generic-info caller-effects
                                                            post-monomorph-p)))
                       (push (make-ast-node (ast-node-kind clause)
                                            (list (first ckids) init-node)
                                            (ast-node-span clause))
                             new-bindings)
                       (when (and vname inferred)
                         (push (cons vname inferred) new-env))))
                    (t
                     (push clause new-bindings))))))
          (make-ast-node (ast-node-kind node)
                         (cons head-node
                               (cons (make-ast-node (ast-node-kind bindings-node)
                                                    (nreverse new-bindings)
                                                    (ast-node-span bindings-node))
                                     (mapcar (lambda (expr)
                                               (traits-rewrite-expr expr context new-env
                                                                    generic-info caller-effects
                                                                    post-monomorph-p))
                                             body)))
                         (ast-node-span node))))))

(defun traits-rewrite-match-form (node context var-env generic-info caller-effects
                                  post-monomorph-p)
  "Rewrite a (match scrutinee Type (pat body) ...) form without touching pattern heads."
  (let* ((kids (node-children node))
         (head-node (first kids))
         (scrutinee (second kids))
         (ty-node (third kids))
         (arms (cdddr kids)))
    (if (< (length kids) 3)
        node
        (let ((new-scrut (traits-rewrite-expr scrutinee context var-env
                                              generic-info caller-effects
                                              post-monomorph-p))
              (new-arms '()))
          (dolist (arm arms)
            (if (not (and (node-list-p arm) (>= (length (node-children arm)) 2)))
                (push arm new-arms)
                (let* ((akids (node-children arm))
                       (pat (first akids))
                       (body (rest akids)))
                  (push (make-ast-node (ast-node-kind arm)
                                       (cons pat
                                             (mapcar (lambda (expr)
                                                       (traits-rewrite-expr expr context var-env
                                                                            generic-info caller-effects
                                                                            post-monomorph-p))
                                                     body))
                                       (ast-node-span arm))
                        new-arms))))
          (make-ast-node (ast-node-kind node)
                         (cons head-node (cons new-scrut (cons ty-node (nreverse new-arms))))
                         (ast-node-span node))))))

(defun traits-rewrite-expr (node context var-env generic-info caller-effects
                            post-monomorph-p)
  "Recursively validate and rewrite expression NODE."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    ((null (node-children node)) node)
    (t
     (let* ((kids (node-children node))
            (head-node (first kids))
            (head (node-symbol-name head-node)))
       (cond
         ;; Dynamic coercion: (to-dyn (dyn T) expr)
         ((and (stringp head) (string= head "to-dyn"))
          (setf (traits-context-dyn-seen context) t)
          (let ((args (rest kids)))
            (cond
              ((/= (length args) 2)
               (traits-diag node "DRG-E3002"
                            :expected "(to-dyn (dyn Trait) expr)"
                            :found (format nil "~D operands" (length args))
                            :message "A to-dyn coercion takes exactly two operands: the target (dyn Trait) type and an expression."
                            :repair-hint "write (to-dyn (dyn Trait) expr)")
               node)
              (t
               (let ((target-node (first args))
                     (expr-node (second args)))
                 (multiple-value-bind (dyn-name dyn-status) (traits-dyn-type-node-p target-node)
                   (declare (ignore dyn-name))
                   (if (not (eq dyn-status t))
                       (traits-diag target-node "DRG-E3003"
                                    :expected "(dyn Trait)"
                                    :found (traits-describe target-node)
                                    :message "The target type of to-dyn must be a (dyn Trait) object type."
                                    :repair-hint "write (to-dyn (dyn Trait) expr)")
                       (traits-validate-dyn-type target-node context)))
                 (when (and caller-effects
                            (not (member "alloc" caller-effects :test #'string=)))
                   (traits-diag node "DRG-E3004"
                                :expected "effect alloc"
                                :found caller-effects
                                :message "A to-dyn coercion allocates a value copy and descriptor, so the enclosing function must declare the alloc effect."
                                :repair-hint "add alloc to the enclosing function's effect set"))
                 (make-ast-node (ast-node-kind node)
                                (list head-node
                                      target-node
                                      (traits-rewrite-expr expr-node context var-env
                                                           generic-info caller-effects
                                                           post-monomorph-p))
                                (ast-node-span node)))))))
         ;; Dynamic dispatch: (dyn-call Trait method obj arg ...)
         ((and (stringp head) (string= head "dyn-call"))
          (setf (traits-context-dyn-seen context) t)
          (let ((args (rest kids)))
            (if (< (length args) 3)
                (progn
                  (traits-diag node "DRG-E3002"
                               :expected "(dyn-call Trait method obj arg ...)"
                               :found (format nil "~D operands" (length args))
                               :message "A dyn-call requires a trait name, method name, and object operand."
                               :repair-hint "write (dyn-call Trait method obj arg ...)")
                  node)
                (let* ((trait-node (first args))
                       (method-node (second args))
                       (obj-node (third args))
                       (call-args (cdddr args))
                       (tname (node-symbol-name trait-node))
                       (mname (node-symbol-name method-node)))
                  (if (or (null tname) (null mname))
                      (traits-diag node "DRG-E3003"
                                   :expected "(dyn-call Trait method obj arg ...)"
                                   :found (traits-describe node)
                                   :message "A dyn-call requires bare symbol names for the trait and method."
                                   :repair-hint "write (dyn-call Trait method obj arg ...)")
                      (multiple-value-bind (tdef status detail)
                          (traits-resolve-trait tname context)
                        (cond
                          ((not (eq status :ok))
                           (traits-report-bad-trait trait-node tname status detail "dyn-call"))
                          (t
                           (unless (string= (traits-trait-def-owner-module tdef)
                                            (traits-context-module-name context))
                             (setf (traits-context-import-trait-ref-seen context) t))
                           (when (traits-check-object-safety tdef trait-node)
                             (traits-record-dyn-trait tdef context)
                             (let ((sig (traits-find-sig tdef mname)))
                               (cond
                                 ((null sig)
                                  (traits-diag method-node "DRG-E3003"
                                               :expected (format nil "a method declared by trait ~A" tname)
                                               :found mname
                                               :message (format nil "Trait ~A has no method ~A." tname mname)
                                               :repair-hint (format nil "declare ~A in def-trait ~A" mname tname)))
                                 (t
                                  (let ((expected-argc (1- (length (traits-method-sig-params sig)))))
                                    (when (/= (length call-args) expected-argc)
                                      (traits-diag node "DRG-E3002"
                                                   :expected (format nil "~D argument(s) for ~A/~A" expected-argc tname mname)
                                                   :found (format nil "~D argument(s)" (length call-args))
                                                   :message (format nil "dyn-call to ~A/~A expected ~D argument(s), got ~D."
                                                                    tname mname expected-argc (length call-args))
                                                   :repair-hint "supply the exact number of method arguments after the object")))
                                  (traits-check-effect-call node sig caller-effects
                                                            (format nil "dyn-call ~A/~A" tname mname))))))))))
                  (make-ast-node (ast-node-kind node)
                                 (cons head-node
                                       (cons trait-node
                                             (cons method-node
                                                   (cons (traits-rewrite-expr obj-node context var-env
                                                                              generic-info caller-effects
                                                                              post-monomorph-p)
                                                         (mapcar (lambda (arg)
                                                                   (traits-rewrite-expr arg context var-env
                                                                                        generic-info caller-effects
                                                                                        post-monomorph-p))
                                                                 call-args)))))
                                 (ast-node-span node))))))
         ;; Qualified trait call: (trait/method type arg ...) or (mod/trait/method type arg ...)
         ((and (stringp head) (find #\/ head))
          (traits-rewrite-qualified-call node context var-env generic-info caller-effects
                                         post-monomorph-p))
         ;; let / loop binding lists
         ((and (stringp head) (member head '("let" "loop") :test #'string=))
          (traits-rewrite-let-form node context var-env generic-info caller-effects
                                   post-monomorph-p))
         ;; match arms (do not rewrite pattern heads)
         ((and (stringp head) (string= head "match"))
          (traits-rewrite-match-form node context var-env generic-info caller-effects
                                     post-monomorph-p))
         ;; Generic instantiation site: (gen [t1 t2] arg ...)
         ((and (not post-monomorph-p)
               (stringp head)
               (not (member head *traits-special-expr-heads* :test #'string=))
               (traits-bracket-p (second kids)))
          (dolist (targ (node-children (second kids)))
            (when (traits-type-contains-dyn-p targ)
              (traits-validate-dyn-type targ context :forbidden-context "generic instantiation")))
          (traits-check-instantiation-bounds node context generic-info caller-effects)
          (make-ast-node (ast-node-kind node)
                         (cons head-node
                               (cons (second kids)
                                     (mapcar (lambda (arg)
                                               (traits-rewrite-expr arg context var-env
                                                                    generic-info caller-effects
                                                                    post-monomorph-p))
                                             (cddr kids))))
                         (ast-node-span node)))
         ;; Post-monomorph pass only rewrites qualified calls
         (post-monomorph-p
          (make-ast-node (ast-node-kind node)
                         (mapcar (lambda (child)
                                   (traits-rewrite-expr child context var-env
                                                        generic-info caller-effects
                                                        t))
                                 kids)
                         (ast-node-span node)))
         ;; Unqualified call inside a bounded generic body
         ((and (eq (ast-node-kind node) :list)
               generic-info
               (traits-generic-info-bounds generic-info))
          (traits-rewrite-unqualified-call node context var-env generic-info caller-effects))
         ;; All other lists: walk children
         (t
          (make-ast-node (ast-node-kind node)
                         (cons head-node
                               (mapcar (lambda (child)
                                         (traits-rewrite-expr child context var-env
                                                              generic-info caller-effects
                                                              post-monomorph-p))
                                       (rest kids)))
                         (ast-node-span node))))))))

;;; -------------------------------------------------------------------------------------
;;; Module rewriting and deterministic emission
;;; -------------------------------------------------------------------------------------

(defun traits-rewrite-def-fn (node context)
  "Rewrite a top-level def-fn node (generic or non-generic)."
  (let* ((kids (node-children node))
         (head (first kids))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (is-generic (traits-bracket-p (third kids))))
    (if is-generic
        (let* ((ginfo (and name (gethash name (traits-context-generic-decls context))))
               (bracket (third kids))
               (new-bracket (if (and ginfo (traits-generic-info-bounds ginfo))
                                (traits-strip-bounds-bracket
                                 bracket (traits-generic-info-params ginfo))
                                bracket))
               (params-node (fourth kids))
               (arrow-node (fifth kids))
               (ret-node (sixth kids))
               (bang-node (seventh kids))
               (effects-node (eighth kids))
               (body-forms (nthcdr 8 kids))
               (var-env (if ginfo
                            (mapcar (lambda (pair) (cons (first pair) (second pair)))
                                    (traits-generic-info-param-types ginfo))
                            '()))
               (caller-effects (and ginfo (traits-generic-info-effects ginfo)))
               (new-body (mapcar (lambda (expr)
                                   (traits-rewrite-expr expr context var-env ginfo
                                                        caller-effects nil))
                                 body-forms)))
          (when (and params-node (node-list-p params-node))
            (dolist (p (node-children params-node))
              (when (and (node-list-p p) (= (length (node-children p)) 2)
                         (traits-type-contains-dyn-p (second (node-children p))))
                (traits-validate-dyn-type (second (node-children p)) context))))
          (when (traits-type-contains-dyn-p ret-node)
            (traits-validate-dyn-type ret-node context))
          (make-ast-node :list
                         (append (list head name-node new-bracket params-node
                                       arrow-node ret-node bang-node effects-node)
                                 new-body)
                         (ast-node-span node)))
        ;; Non-generic def-fn
        (let* ((params-node (third kids))
               (arrow-node (fourth kids))
               (ret-node (fifth kids))
               (bang-node (sixth kids))
               (effects-node (seventh kids))
               (body-forms (nthcdr 7 kids)))
          (when (and params-node (node-list-p params-node))
            (dolist (p (node-children params-node))
              (when (and (node-list-p p) (= (length (node-children p)) 2)
                         (traits-type-contains-dyn-p (second (node-children p))))
                (traits-validate-dyn-type (second (node-children p)) context))))
          (when (traits-type-contains-dyn-p ret-node)
            (traits-validate-dyn-type ret-node context))
          (multiple-value-bind (ppairs pp-ok) (traits-parse-fn-params params-node)
            (let ((var-env (if pp-ok
                               (mapcar (lambda (pair) (cons (first pair) (second pair)))
                                       ppairs)
                               '()))
                  (caller-effects (nth-value 0 (traits-parse-effects-silent effects-node))))
              (make-ast-node :list
                             (append (list head name-node params-node
                                           arrow-node ret-node bang-node effects-node)
                                     (mapcar (lambda (expr)
                                               (traits-rewrite-expr expr context var-env nil
                                                                    caller-effects nil))
                                             body-forms))
                             (ast-node-span node))))))))

(defun traits-rewrite-def-struct (node context)
  "Strip trait bounds from a generic def-struct header if present and validate dyn fields."
  (let* ((kids (node-children node))
         (name (node-symbol-name (second kids)))
         (ginfo (and name (gethash name (traits-context-generic-decls context))))
         (field-nodes (if (traits-bracket-p (third kids)) (cdddr kids) (cddr kids))))
    (dolist (f field-nodes)
      (when (and (node-list-p f) (= (length (node-children f)) 2)
                 (traits-type-contains-dyn-p (second (node-children f))))
        (traits-validate-dyn-type (second (node-children f)) context)))
    (if (and ginfo (traits-generic-info-bounds ginfo))
        (make-ast-node :list
                       (append (list (first kids) (second kids)
                                     (traits-strip-bounds-bracket
                                      (third kids) (traits-generic-info-params ginfo)))
                               (cdddr kids))
                       (ast-node-span node))
        node)))

(defun traits-rewrite-def-enum (node context)
  "Strip trait bounds from a generic def-enum header if present and validate dyn payloads."
  (let* ((kids (node-children node))
         (name (node-symbol-name (second kids)))
         (ginfo (and name (gethash name (traits-context-generic-decls context))))
         (variants (if (traits-bracket-p (third kids)) (cdddr kids) (cddr kids))))
    (dolist (v variants)
      (when (and (node-list-p v) (>= (length (node-children v)) 2)
                 (traits-type-contains-dyn-p (second (node-children v))))
        (traits-validate-dyn-type (second (node-children v)) context)))
    (if (and ginfo (traits-generic-info-bounds ginfo))
        (make-ast-node :list
                       (append (list (first kids) (second kids)
                                     (traits-strip-bounds-bracket
                                      (third kids) (traits-generic-info-params ginfo)))
                               (cdddr kids))
                       (ast-node-span node))
        node)))

(defun traits-emitted-fn-names (context)
  "Return the sorted list of synthetic impl def-fn names emitted by CONTEXT."
  (when context
    (let ((names '()))
      (maphash (lambda (key rec)
                 (declare (ignore key))
                 (let ((prefix (traits-impl-record-mangled-prefix rec)))
                   (dolist (member (traits-impl-record-members rec))
                     (push (concatenate 'string prefix (traits-impl-member-name member))
                           names))))
               (traits-context-impls context))
      (sort names #'string<))))

(defun traits-validate-def-extern (node context)
  "Reject any (dyn ...) type inside a def-extern declaration (DRG-E3003)."
  (let* ((kids (node-children node))
         (params-node (third kids))
         (ret-node (fifth kids)))
    (when (and params-node (node-list-p params-node))
      (dolist (p (node-children params-node))
        (when (and (node-list-p p) (= (length (node-children p)) 2)
                   (traits-type-contains-dyn-p (second (node-children p))))
          (traits-validate-dyn-type (second (node-children p)) context
                                    :forbidden-context "def-extern"))))
    (when (and ret-node (traits-type-contains-dyn-p ret-node))
      (traits-validate-dyn-type ret-node context :forbidden-context "def-extern"))
    node))

(defun traits-validate-def-array (node context)
  "Validate element type of a def-array declaration for (dyn T)."
  (let* ((kids (node-children node))
         (elem-node (third kids)))
    (when (and elem-node (traits-type-contains-dyn-p elem-node))
      (traits-validate-dyn-type elem-node context))
    node))

(defun traits-rewrite-exports (node context)
  "Remove exported trait names from (exports ...) so IR checker sees only functions."
  (let ((trait-names (traits-context-exported-trait-names context)))
    (if (null trait-names)
        node
        (let ((kids (node-children node)))
          (make-ast-node :list
                         (cons (first kids)
                               (remove-if (lambda (entry)
                                            (let ((ename (node-symbol-name entry)))
                                              (and ename
                                                   (member ename trait-names
                                                           :test #'string=))))
                                          (rest kids)))
                         (ast-node-span node))))))

(defun traits-emitted-members (context)
  "Return all elaborated local impl def-fn nodes sorted lexicographically by mangled name."
  (let ((entries '()))
    (maphash (lambda (key rec)
               (declare (ignore key))
               (let ((prefix (traits-impl-record-mangled-prefix rec)))
                 (dolist (member (traits-impl-record-members rec))
                   (let* ((mangled (concatenate 'string
                                                prefix
                                                (traits-impl-member-name member)))
                          (orig (traits-impl-member-node member))
                          (kids (node-children orig))
                          (params-node (third kids))
                          (ppairs (nth-value 0 (traits-parse-fn-params params-node)))
                          (var-env (mapcar (lambda (p) (cons (first p) (second p))) ppairs))
                          (body-forms (nthcdr 7 kids))
                          (rewritten-body
                            (mapcar (lambda (expr)
                                      (traits-rewrite-expr expr context var-env nil
                                                           (traits-impl-member-effects member)
                                                           nil))
                                    body-forms))
                          (renamed (make-ast-node
                                    :list
                                    (append (list (first kids)
                                                  (make-ast-node :symbol mangled
                                                                 (ast-node-span (second kids)))
                                                  (third kids)
                                                  (fourth kids)
                                                  (fifth kids)
                                                  (sixth kids)
                                                  (seventh kids))
                                            rewritten-body)
                                    (ast-node-span orig))))
                     (push (cons mangled renamed) entries)))))
             (traits-context-impls context))
    (mapcar #'cdr (sort entries #'string< :key #'car))))

(defun traits-rebuild-module (module context)
  "Rebuild MODULE with def-trait/def-impl removed, bounds stripped, calls rewritten,
   and mangled impl def-fns emitted in deterministic lexicographic order."
  (let* ((kids (node-children module))
         (emitted nil)
         (members '())
         (emitted-members (traits-emitted-members context)))
    (dolist (member (cddr kids))
      (cond
        ((or (traits-trait-decl-p member)
             (traits-impl-decl-p member))
         (unless emitted
           (setf emitted t)
           (dolist (one emitted-members)
             (push one members))))
        ((traits-exports-member-p member)
         (push (traits-rewrite-exports member context) members))
        ((equal "def-fn" (traits-member-head member))
         (push (traits-rewrite-def-fn member context) members))
        ((equal "def-struct" (traits-member-head member))
         (push (traits-rewrite-def-struct member context) members))
        ((equal "def-array" (traits-member-head member))
         (push (traits-validate-def-array member context) members))
        ((equal "def-enum" (traits-member-head member))
         (push (traits-rewrite-def-enum member context) members))
        ((equal "def-extern" (traits-member-head member))
         (push (traits-validate-def-extern member context) members))
        (t
         (push (traits-rewrite-expr member context nil nil nil nil) members))))
    (unless emitted
      (dolist (one emitted-members)
        (push one members)))
    (make-ast-node :list
                   (append (list (first kids) (second kids))
                           (nreverse members))
                   (ast-node-span module))))

(defun traits-has-activity-p (context)
  "True when CONTEXT observed any trait, impl, bound, imported trait reference, or dyn form."
  (or (traits-context-traits-seen context)
      (traits-context-impl-seen context)
      (traits-context-bounds-seen context)
      (traits-context-import-trait-ref-seen context)
      (traits-context-dyn-seen context)))

(defun traits-context-has-dyn-p (context)
  "True when CONTEXT observed any dynamic trait object construct."
  (and context (traits-context-dyn-seen context) t))

(defun traits-context-lookup-trait (context name)
  "Resolve trait NAME in CONTEXT, returning traits-trait-def or nil."
  (when (and context name)
    (multiple-value-bind (tdef status) (traits-resolve-trait name context)
      (and (eq status :ok) tdef))))

(defun traits-context-lookup-impl (context trait-def type-name)
  "Find impl record for (TRAIT-DEF, TYPE-NAME) in CONTEXT, or nil."
  (when (and context trait-def type-name)
    (traits-lookup-impl context trait-def type-name)))

;;; -------------------------------------------------------------------------------------
;;; Cross-module summary helper for src/modules/loader.lisp
;;; -------------------------------------------------------------------------------------

(defun traits-collect-module-summary (form module-name exports)
  "Inspect a surface module FORM without mutating it.
   Returns (values trait-entries raw-impl-entries owned-types).
   TRAIT-ENTRIES is a list of traits-trait-def structs with exported-p populated.
   RAW-IMPL-ENTRIES is a list of plists (:trait-raw :target-types :members :node).
   OWNED-TYPES is a list of (type-name . module-name) pairs owned by MODULE-NAME."
  (let ((*traits-diagnostics* nil)
        (members (cddr (node-children form)))
        (trait-entries '())
        (raw-impls '())
        (owned-types '()))
    (dolist (member members)
      (let ((head (traits-member-head member))
            (kids (and (node-list-p member) (node-children member))))
        (cond
          ((traits-trait-decl-p member)
           (let* ((name (node-symbol-name (second kids)))
                  (has-bracket (traits-bracket-p (third kids)))
                  (bracket-node (and has-bracket (third kids)))
                  (body-nodes (if has-bracket (cdddr kids) (cddr kids)))
                  (type-params (when has-bracket
                                 (if (null (node-children bracket-node))
                                     nil
                                     (nth-value 0 (traits-bracket-names bracket-node)))))
                  (methods '())
                  (seen '()))
             (when name
               (dolist (sig-node body-nodes)
                 (let ((sig (traits-parse-method-sig name sig-node seen type-params)))
                   (when sig
                     (push (traits-method-sig-name sig) seen)
                     (push sig methods))))
               (push (make-traits-trait-def
                      :name name
                      :owner-module module-name
                      :type-params type-params
                      :methods (nreverse methods)
                      :exported-p (not (null (member name exports :test #'string=)))
                      :node member)
                     trait-entries))))
          ((traits-impl-decl-p member)
           (let* ((trait-raw (node-symbol-name (second kids)))
                  (type-node (third kids))
                  (target-types (cond
                                  ((traits-bracket-p type-node)
                                   (remove nil (mapcar #'node-symbol-name
                                                       (node-children type-node))))
                                  ((node-symbol-name type-node)
                                   (list (node-symbol-name type-node)))
                                  (t nil))))
             (when (and trait-raw target-types)
               (push (list :trait-raw trait-raw
                           :target-types target-types
                           :node member)
                     raw-impls))))
          ((and head (member head '("def-struct" "def-enum" "def-array" "def-type")
                             :test #'string=))
           (let ((tname (node-symbol-name (second kids))))
             (when tname
               (push (cons tname module-name) owned-types)))))))
    (values (nreverse trait-entries) (nreverse raw-impls) (nreverse owned-types))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun traits-elaborate-pre-monomorph (nodes &key import-fn-table import-traits
                                               private-traits import-impls
                                               import-types module-name)
  "Step 1 of trait & bounded generic elaboration (runs before monomorphize-module).
   Returns (values prepared-nodes traits-ctx diagnostics).
   When the module has no def-trait, no def-impl, no bounded generics, and no reference
   to any imported trait, returns (values nodes nil nil) so the module remains eq."
  (let ((*traits-diagnostics* nil))
    (if (not (traits-module-tail-p nodes))
        (values nodes nil nil)
        (let* ((module (find-if #'traits-module-p nodes))
               (members (cddr (node-children module)))
               (context (make-traits-context
                         :module-name (or module-name "")
                         :import-fn-table import-fn-table)))
          (traits-collect-module-info module members context
                                      import-traits private-traits
                                      import-impls import-types)
          (dolist (member members)
            (when (traits-trait-decl-p member)
              (traits-register-trait member context)))
          (dolist (member members)
            (when (traits-impl-decl-p member)
              (traits-register-impl member context)))
          (dolist (member members)
            (cond
              ((traits-generic-decl-head-p member "def-fn")
               (traits-register-generic-decl member :fn context))
              ((traits-generic-decl-head-p member "def-struct")
               (traits-register-generic-decl member :struct context))
              ((traits-generic-decl-head-p member "def-enum")
               (traits-register-generic-decl member :enum context))))
          (when (some #'traits-scan-node-for-dyn-p members)
            (setf (traits-context-dyn-seen context) t))
          (if (not (or (traits-has-activity-p context)
                       import-traits
                       private-traits
                       *traits-diagnostics*))
              (values nodes nil nil)
              (let ((rewritten (traits-rebuild-module module context)))
                (cond
                  (*traits-diagnostics*
                   (values nil nil (nreverse *traits-diagnostics*)))
                  ((not (traits-has-activity-p context))
                   (values nodes nil nil))
                  (t
                   (values (mapcar (lambda (node)
                                     (if (eq node module) rewritten node))
                                   nodes)
                           context
                           nil)))))))))

(defun traits-rewrite-post-monomorph (nodes traits-ctx)
  "Step 2 of trait & bounded generic elaboration (runs after monomorphize-module).
   Rewrites any remaining qualified trait calls produced by monomorphizing bounded
   generics to direct calls to concrete mangled impl def-fns.
   Returns (values rewritten-nodes diagnostics)."
  (if (null traits-ctx)
      (values nodes nil)
      (let ((*traits-diagnostics* nil))
        (if (not (traits-module-tail-p nodes))
            (values nodes nil)
            (let* ((module (find-if #'traits-module-p nodes))
                   (kids (node-children module))
                   (new-members (mapcar (lambda (m)
                                          (traits-rewrite-expr m traits-ctx nil nil nil t))
                                        (cddr kids)))
                   (rewritten (make-ast-node :list
                                             (append (list (first kids) (second kids))
                                                     new-members)
                                             (ast-node-span module))))
              (if *traits-diagnostics*
                  (values nil (nreverse *traits-diagnostics*))
                  (values (mapcar (lambda (node)
                                    (if (eq node module) rewritten node))
                                  nodes)
                          nil)))))))

(defun traits-fn-elaborate-module (nodes &key import-fn-table import-traits
                                           private-traits import-impls
                                           import-types module-name)
  "Elaborate traits and bounded generics in surface AST NODES.
   Returns (values new-nodes diagnostics). A module without def-trait, def-impl,
   bounded generics, or imported trait references returns the exact list NODES."
  (multiple-value-bind (prepared ctx diags)
      (traits-elaborate-pre-monomorph nodes
                                      :import-fn-table import-fn-table
                                      :import-traits import-traits
                                      :private-traits private-traits
                                      :import-impls import-impls
                                      :import-types import-types
                                      :module-name module-name)
    (if diags
        (values nil diags)
        (if (null ctx)
            (values nodes nil)
            (traits-rewrite-post-monomorph prepared ctx)))))

(defun traits-fn-elaborate-source (source &key (file "<input>") import-fn-table)
  "Read surface SOURCE text and elaborate its traits and bounded generics."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (traits-fn-elaborate-module nodes :import-fn-table import-fn-table))))
