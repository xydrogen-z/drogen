;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Explicit traits (Stage 1 of issue #173, docs/TRAITS.md).
;;;
;;; A trait declaration names a trait, an optional bracket list of type parameters,
;;; and a set of method signatures:
;;;
;;;   (def-trait eq [t]
;;;     (is-eq ((self t) (that t)) -> bool ! (pure))
;;;     (is-neq ((self t) (that t)) -> bool ! (pure)))
;;;
;;; Flat parameter lists like `(self t that t)` from docs/TRAITS.md section 2.1 are
;;; also accepted in method signatures.
;;;
;;; An implementation binds concrete def-fn definitions for one owned type:
;;;
;;;   (def-impl eq i64
;;;     (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64.eq self that))
;;;     (def-fn is-neq ((self i64) (that i64)) -> bool ! (pure)
;;;       (i64.ne self that)))
;;;
;;; This Stage-1 pass runs on the surface AST right after monomorphization and
;;; right before assoc-fn elaboration and lowering:
;;;
;;;   - every def-trait and def-impl is validated and removed from the output AST;
;;;   - every impl method is emitted as an ordinary top-level def-fn named
;;;     `<trait>__<type>__<method>`, sorted lexicographically by mangled name so
;;;     source order cannot affect emitted artifacts;
;;;   - every qualified trait call `(trait/method type arg ...)` for a trait declared
;;;     in this module is rewritten to `(trait__type__method arg ...)`;
;;;   - a module that declares no def-trait and no def-impl is returned node for node
;;;     so existing modules remain byte identical.
;;;
;;; Bounded generic parameters `[t: eq]` and cross-module trait coherence are Stage 2.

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
  '("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe")
  "Effect tags accepted in a surface effect set.")

(defparameter *traits-reserved-members*
  '("module" "version" "exports" "imports" "def-type" "def-const" "def-global" "def-fn"
    "def-test" "def-struct" "def-enum" "def-array" "def-extern" "def-macro" "def-trait"
    "def-impl" "let" "if" "match" "loop" "recur" "do" "try" "defer" "global-set"
    "pre" "post" "invariant"
    "fn" "tuple" "struct" "enum" "slice" "array" "opt" "res"
    "impl" "self"
    "unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes"
    "macro" "mac" "closure" "pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe")
  "Reserved surface symbols that trait and method names must not reuse.")

(defparameter *traits-top-level-decls*
  '("def-fn" "def-struct" "def-enum" "def-array" "def-type"
    "def-const" "def-global" "def-extern")
  "Module declaration heads checked for name collisions with def-trait.")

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
  (type-params '() :type list)
  (methods '() :type list)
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

(defstruct traits-context
  "State for one traits elaboration run."
  (types (make-hash-table :test #'equal) :type hash-table)
  (declared-types (make-hash-table :test #'equal) :type hash-table)
  (decl-names (make-hash-table :test #'equal) :type hash-table)
  (traits (make-hash-table :test #'equal) :type hash-table)
  (impls (make-hash-table :test #'equal) :type hash-table)
  (import-fn-table nil)
  (traits-seen nil)
  (impl-seen nil))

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

(defun traits-mangle (trait-name type-name method-name)
  "Core IR name of METHOD-NAME implementing TRAIT-NAME for TYPE-NAME."
  (format nil "~A__~A__~A" trait-name type-name method-name))

(defun traits-impl-key (trait-name type-name)
  "Hash key uniquely identifying an impl of TRAIT-NAME for TYPE-NAME."
  (format nil "~A::~A" trait-name type-name))

(defun traits-subst-type (type-name substitutions)
  "Replace TYPE-NAME using association list SUBSTITUTIONS, or return TYPE-NAME."
  (or (cdr (assoc type-name substitutions :test #'string=))
      type-name))

(defun traits-find-sig (trait-def method-name)
  "Find the traits-method-sig named METHOD-NAME in TRAIT-DEF, or nil."
  (find-if (lambda (sig) (string= method-name (traits-method-sig-name sig)))
           (traits-trait-def-methods trait-def)))

(defun traits-find-impl-member (context trait-name type-name method-name)
  "Find the registered traits-impl-member for (TRAIT-NAME, TYPE-NAME, METHOD-NAME), or nil."
  (let ((members (gethash (traits-impl-key trait-name type-name)
                          (traits-context-impls context))))
    (find-if (lambda (member) (string= method-name (traits-impl-member-name member)))
             members)))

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

(defun traits-module-tail-p (nodes)
  "True when NODES holds exactly one surface module form."
  (= 1 (length (remove-if-not #'traits-module-p nodes))))

;;; -------------------------------------------------------------------------------------
;;; Type and declaration collection
;;; -------------------------------------------------------------------------------------

(defun traits-collect-module-info (members context)
  "Record primitive and module-owned concrete types and top-level declaration names."
  (dolist (name *traits-primitive-types*)
    (unless (string= name "unit")
      (setf (gethash name (traits-context-types context)) t)))
  (dolist (member members)
    (let ((head (traits-member-head member))
          (kids (and (node-list-p member) (node-children member))))
      (when (and head (member head *traits-top-level-decls* :test #'string=))
        (let ((name (node-symbol-name (second kids))))
          (when name
            (setf (gethash name (traits-context-decl-names context)) t)
            (cond
              ((member head '("def-struct" "def-enum" "def-array") :test #'string=)
               (setf (gethash name (traits-context-declared-types context)) t)
               (unless (traits-bracket-p (third kids))
                 (setf (gethash name (traits-context-types context)) t)))
              ((equal head "def-type")
               (setf (gethash name (traits-context-declared-types context)) t)
               (let ((body-name (node-symbol-name (third kids))))
                 (when (and body-name
                            (member body-name *traits-primitive-types* :test #'string=))
                   (setf (gethash name (traits-context-types context)) t)))))))))))

;;; -------------------------------------------------------------------------------------
;;; Signature and effect parsing
;;; -------------------------------------------------------------------------------------

(defun traits-parse-param-pair (node)
  "Return (name type) for a two-symbol list NODE, or nil."
  (when (and (node-list-p node) (eq (ast-node-kind node) :list))
    (let ((kids (node-children node)))
      (when (= (length kids) 2)
        (let ((name (node-symbol-name (first kids)))
              (type (node-symbol-name (second kids))))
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

(defun traits-parse-method-sig (trait-name node seen-names)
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
          ((> (length kids) 6)
           (traits-diag node "DRG-E3003"
                        :expected "a method signature without a body"
                        :found (format nil "~D forms in method signature ~A" (length kids) name)
                        :message (format nil "Trait ~A method ~A must not contain a body." trait-name name)
                        :repair-hint "move the method body into a def-impl declaration"))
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
                     (make-traits-method-sig :name name
                                             :params params
                                             :return-type ret-name
                                             :effects effects
                                             :node node))))))))))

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
               (traits-bracket-names bracket-node)
               (values nil t))
         (cond
           ((and has-bracket (not params-ok))
            (traits-diag bracket-node "DRG-E3003"
                         :expected "a non-empty bracket list of type parameter symbols"
                         :found (traits-describe bracket-node)
                         :message (format nil "Trait ~A has a malformed type parameter list." name)
                         :repair-hint "write [t]"))
           ((and has-bracket (not (traits-distinct-p type-params)))
            (traits-diag bracket-node "DRG-E3003"
                         :expected "distinct type parameter names"
                         :found (format nil "~{~A~^ ~}" type-params)
                         :message (format nil "Trait ~A repeats a type parameter name." name)
                         :repair-hint "give each type parameter a distinct name"))
           (t
            (let ((methods '())
                  (seen-names '()))
              (dolist (sig-node body-nodes)
                (let ((sig (traits-parse-method-sig name sig-node seen-names)))
                  (when sig
                    (push (traits-method-sig-name sig) seen-names)
                    (push sig methods))))
              (setf (gethash name (traits-context-traits context))
                    (make-traits-trait-def :name name
                                           :type-params type-params
                                           :methods (nreverse methods)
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

(defun traits-effects-subset-p (impl-effects sig-effects)
  "True when every effect tag in IMPL-EFFECTS is declared in SIG-EFFECTS."
  (every (lambda (tag) (member tag sig-effects :test #'string=))
         impl-effects))

(defun traits-register-impl-member (trait-def target-type substitutions node seen-names)
  "Validate one (def-fn ...) member of a def-impl for TRAIT-DEF and TARGET-TYPE.
   Returns (values impl-member claimed-name), where CLAIMED-NAME is non-nil whenever
   the member names a declared trait method (even if signature/effects failed) so the
   caller does not emit a spurious missing-method diagnostic."
  (let ((trait-name (traits-trait-def-name trait-def)))
    (if (not (and (node-list-p node)
                  (eq (ast-node-kind node) :list)
                  (equal "def-fn" (traits-member-head node))))
        (progn
          (traits-diag node "DRG-E3003"
                       :expected "a (def-fn ...) member"
                       :found (traits-describe node)
                       :message (format nil "def-impl ~A ~A contains a member that is not a def-fn."
                                        trait-name target-type)
                       :repair-hint "write each impl member as (def-fn name ((self T)) -> R ! (eff) body)")
          (values nil nil))
        (let* ((kids (node-children node))
               (name-node (second kids))
               (name (node-symbol-name name-node))
               (params-node (third kids))
               (arrow-node (fourth kids))
               (ret-node (fifth kids))
               (ret-name (and ret-node (node-symbol-name ret-node)))
               (bang-node (sixth kids))
               (effects-node (seventh kids))
               (body-forms (nthcdr 7 kids)))
          (cond
            ((null name)
             (traits-diag name-node "DRG-E3003"
                          :expected "a method name symbol"
                          :found (traits-describe name-node)
                          :message (format nil "A method in def-impl ~A ~A must have a symbol name."
                                           trait-name target-type)
                          :repair-hint "write (def-fn name ...)")
             (values nil nil))
            ((member name *traits-reserved-members* :test #'string=)
             (traits-diag name-node "DRG-E3003"
                          :expected "a non-reserved method name"
                          :found name
                          :message (format nil "Method name ~A in def-impl ~A ~A is a reserved symbol."
                                           name trait-name target-type)
                          :repair-hint "rename the method")
             (values nil nil))
            ((member name seen-names :test #'string=)
             (traits-diag name-node "DRG-E3003"
                          :expected "a unique method name"
                          :found name
                          :message (format nil "def-impl ~A ~A defines method ~A more than once."
                                           trait-name target-type name)
                          :repair-hint "remove the duplicate method definition")
             (values nil name))
            ((null (traits-find-sig trait-def name))
             (traits-diag name-node "DRG-E3003"
                          :expected (format nil "a method declared by trait ~A" trait-name)
                          :found name
                          :message (format nil "def-impl ~A ~A defines unknown method ~A."
                                           trait-name target-type name)
                          :repair-hint "remove the extra method or declare it in def-trait")
             (values nil nil))
            ((not (equal "->" (node-symbol-name arrow-node)))
             (traits-diag arrow-node "DRG-E3003"
                          :expected "->"
                          :found (traits-describe arrow-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires -> before its return type."
                                           name trait-name target-type)
                          :repair-hint "write -> before the return type")
             (values nil name))
            ((null ret-name)
             (traits-diag ret-node "DRG-E3003"
                          :expected "a return type symbol"
                          :found (traits-describe ret-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires a return type symbol."
                                           name trait-name target-type)
                          :repair-hint "specify the concrete return type")
             (values nil name))
            ((not (equal "!" (node-symbol-name bang-node)))
             (traits-diag bang-node "DRG-E3003"
                          :expected "!"
                          :found (traits-describe bang-node)
                          :message (format nil "Method ~A in def-impl ~A ~A requires ! before its effect set."
                                           name trait-name target-type)
                          :repair-hint "write ! (pure)")
             (values nil name))
            ((null body-forms)
             (traits-diag node "DRG-E3003"
                          :expected "a method body expression"
                          :found "no body expression"
                          :message (format nil "Method ~A in def-impl ~A ~A requires a body expression."
                                           name trait-name target-type)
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
                                                     name trait-name target-type)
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
                                                              name trait-name target-type trait-name)
                                             :repair-hint "match the parameter arity and types of the trait signature")
                                (values nil name))
                               ((not (string= expected-ret ret-name))
                                (traits-diag ret-node "DRG-E3003"
                                             :expected expected-ret
                                             :found ret-name
                                             :message (format nil "Method ~A in def-impl ~A ~A returns ~A, expected ~A."
                                                              name trait-name target-type ret-name expected-ret)
                                             :repair-hint (format nil "change the return type to ~A" expected-ret))
                                (values nil name))
                               ((not (traits-effects-subset-p
                                      effects
                                      (traits-method-sig-effects sig)))
                                (traits-diag effects-node "DRG-E3004"
                                             :expected (traits-method-sig-effects sig)
                                             :found effects
                                             :message (format nil "Method ~A in def-impl ~A ~A declares effects exceeding trait ~A."
                                                              name trait-name target-type trait-name)
                                             :repair-hint "restrict the effect set to match the trait signature")
                                (values nil name))
                               (t
                                (values (make-traits-impl-member :trait-name trait-name
                                                                 :type-name target-type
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
         (trait-name (node-symbol-name trait-node))
         (type-node (third kids))
         (target-type (node-symbol-name type-node))
         (members (cdddr kids))
         (trait-def (and trait-name (gethash trait-name (traits-context-traits context)))))
    (cond
      ((null trait-name)
       (traits-diag trait-node "DRG-E3003"
                    :expected "a trait name symbol"
                    :found (traits-describe trait-node)
                    :message "A def-impl declaration must name a trait with a symbol."
                    :repair-hint "write (def-impl eq i64 (def-fn ...))"))
      ((null trait-def)
       (traits-diag trait-node "DRG-E3003"
                    :expected "a declared trait name"
                    :found trait-name
                    :message (format nil "def-impl names unknown trait ~A." trait-name)
                    :repair-hint "declare the trait with def-trait in this module"))
      ((null target-type)
       (traits-diag type-node "DRG-E3003"
                    :expected "a concrete type name"
                    :found (traits-describe type-node)
                    :message (format nil "def-impl ~A must name a concrete target type." trait-name)
                    :repair-hint "target a primitive type or a type declared in this module"))
      ((not (gethash target-type (traits-context-types context)))
       (traits-diag type-node "DRG-E3003"
                    :expected "a primitive type or a concrete type declared in this module"
                    :found target-type
                    :message (format nil "def-impl ~A targets unknown or unowned type ~A." trait-name target-type)
                    :repair-hint "target a primitive scalar type or a struct/enum/array/type declared in this module"))
      ((> (length (traits-trait-def-type-params trait-def)) 1)
       (traits-diag type-node "DRG-E3003"
                    :expected "a single-parameter trait for Stage-1 def-impl"
                    :found (format nil "trait ~A with ~D type parameters"
                                   trait-name
                                   (length (traits-trait-def-type-params trait-def)))
                    :message (format nil "Stage-1 def-impl supports single-parameter traits; ~A has ~D parameters."
                                     trait-name
                                     (length (traits-trait-def-type-params trait-def)))
                    :repair-hint "declare the trait with one type parameter [t]"))
      ((gethash (traits-impl-key trait-name target-type) (traits-context-impls context))
       (traits-diag node "DRG-E3003"
                    :expected "a unique (trait, type) implementation"
                    :found (format nil "def-impl ~A ~A" trait-name target-type)
                    :message (format nil "Duplicate impl of trait ~A for type ~A." trait-name target-type)
                    :repair-hint "remove the overlapping def-impl declaration"))
      (t
       (let* ((type-params (traits-trait-def-type-params trait-def))
              (substitutions (if type-params
                                 (list (cons (first type-params) target-type))
                                 '()))
              (registered '())
              (seen-names '()))
         (dolist (member-node members)
           (multiple-value-bind (member claimed-name)
               (traits-register-impl-member
                trait-def target-type substitutions member-node seen-names)
             (when (and claimed-name (not (member claimed-name seen-names :test #'string=)))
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
                                             trait-name target-type mname)
                            :repair-hint (format nil "add (def-fn ~A ...) to def-impl ~A ~A"
                                                 mname trait-name target-type)))))
         (setf (gethash (traits-impl-key trait-name target-type)
                        (traits-context-impls context))
               (nreverse registered)))))))

;;; -------------------------------------------------------------------------------------
;;; Qualified call rewriting and deterministic emission
;;; -------------------------------------------------------------------------------------

(defun traits-rewrite-call (node context)
  "Rewrite (trait/method type arg ...) when trait is declared in this module."
  (let* ((kids (node-children node))
         (head-node (first kids))
         (head (node-symbol-name head-node))
         (args (rest kids))
         (parts (traits-split head #\/)))
    (if (and (= (length parts) 2)
             (gethash (first parts) (traits-context-traits context)))
        (let* ((trait-name (first parts))
               (method-name (second parts))
               (trait-def (gethash trait-name (traits-context-traits context)))
               (sig (traits-find-sig trait-def method-name))
               (type-node (first args))
               (target-type (and type-node (node-symbol-name type-node))))
          (cond
            ((null sig)
             (traits-diag node "DRG-E3003"
                          :expected (format nil "a method declared by trait ~A" trait-name)
                          :found method-name
                          :message (format nil "Trait ~A has no method ~A." trait-name method-name)
                          :repair-hint (format nil "declare ~A in def-trait ~A" method-name trait-name))
             node)
            ((null target-type)
             (traits-diag node "DRG-E3003"
                          :expected "a concrete type name as the first argument"
                          :found (traits-describe type-node)
                          :message (format nil "Qualified trait call ~A requires a concrete type name." head)
                          :repair-hint (format nil "write (~A i64 ...)" head))
             node)
            ((null (traits-find-impl-member context trait-name target-type method-name))
             (traits-diag node "DRG-E3003"
                          :expected (format nil "def-impl ~A ~A implementing ~A"
                                            trait-name target-type method-name)
                          :found (format nil "no impl for (~A, ~A)" trait-name target-type)
                          :message (format nil "Trait ~A is not implemented for type ~A."
                                           trait-name target-type)
                          :repair-hint (format nil "add (def-impl ~A ~A ...)" trait-name target-type))
             node)
            (t
             (let ((mangled (traits-mangle trait-name target-type method-name)))
               (make-ast-node (ast-node-kind node)
                              (cons (make-ast-node :symbol mangled (ast-node-span head-node))
                                    (mapcar (lambda (arg) (traits-rewrite-node arg context))
                                            (rest args)))
                              (ast-node-span node))))))
        (make-ast-node (ast-node-kind node)
                       (cons head-node
                             (mapcar (lambda (arg) (traits-rewrite-node arg context))
                                     args))
                       (ast-node-span node)))))

(defun traits-rewrite-node (node context)
  "Recursively rewrite qualified trait calls inside NODE."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    (t
     (let ((head (node-symbol-name (first (node-children node)))))
       (if (and (stringp head) (find #\/ head))
           (traits-rewrite-call node context)
           (make-ast-node (ast-node-kind node)
                          (mapcar (lambda (child) (traits-rewrite-node child context))
                                  (node-children node))
                          (ast-node-span node)))))))

(defun traits-emitted-members (context)
  "Return all elaborated def-fn nodes sorted lexicographically by mangled name."
  (let ((entries '()))
    (maphash (lambda (key members)
               (declare (ignore key))
               (dolist (member members)
                 (let* ((mangled (traits-mangle (traits-impl-member-trait-name member)
                                                (traits-impl-member-type-name member)
                                                (traits-impl-member-name member)))
                        (orig (traits-impl-member-node member))
                        (kids (node-children orig))
                        (renamed (make-ast-node
                                  :list
                                  (cons (first kids)
                                        (cons (make-ast-node :symbol mangled
                                                             (ast-node-span (second kids)))
                                              (cddr kids)))
                                  (ast-node-span orig))))
                   (push (cons mangled (traits-rewrite-node renamed context)) entries))))
             (traits-context-impls context))
    (mapcar #'cdr (sort entries #'string< :key #'car))))

(defun traits-rebuild-module (module context)
  "Rebuild MODULE with def-trait/def-impl removed and mangled def-fn members emitted."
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
        (t
         (push (traits-rewrite-node member context) members))))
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

(defun traits-fn-elaborate-module (nodes &key import-fn-table)
  "Elaborate Stage-1 traits in surface AST NODES.
   Returns (values new-nodes diagnostics). A module without def-trait or def-impl
   returns the exact list NODES untouched so its artifact stays byte identical."
  (let ((*traits-diagnostics* nil))
    (if (not (traits-module-tail-p nodes))
        (values nodes nil)
        (let* ((module (find-if #'traits-module-p nodes))
               (members (cddr (node-children module)))
               (context (make-traits-context :import-fn-table import-fn-table)))
          (traits-collect-module-info members context)
          (dolist (member members)
            (when (traits-trait-decl-p member)
              (traits-register-trait member context)))
          (dolist (member members)
            (when (traits-impl-decl-p member)
              (traits-register-impl member context)))
          (if (not (or (traits-context-traits-seen context)
                       (traits-context-impl-seen context)))
              (values nodes nil)
              (let ((rewritten (traits-rebuild-module module context)))
                (if *traits-diagnostics*
                    (values nil (nreverse *traits-diagnostics*))
                    (values (mapcar (lambda (node)
                                      (if (eq node module) rewritten node))
                                    nodes)
                            nil))))))))

(defun traits-fn-elaborate-source (source &key (file "<input>") import-fn-table)
  "Read surface SOURCE text and elaborate its Stage-1 traits."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (traits-fn-elaborate-module nodes :import-fn-table import-fn-table))))
