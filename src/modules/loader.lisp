;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic multi-module loader and linker (issue #69).
;;;
;;; The loader turns a program made of several surface .drg files into one flat Core IR
;;; module. It is a pure, deterministic function of the source files:
;;;
;;;   (imports (mod-name "relative/path.drg") ...)
;;;
;;; Each import names an alias and a path resolved against the directory of the importing
;;; file. The shorthand (imports "relative/path.drg" ...) is also accepted and uses the
;;; declared module name of the loaded file as its alias. An empty (imports) member means
;;; the file imports nothing, and a single module program never reaches this stage.
;;;
;;; Loading is a depth first walk with two tables: one keyed by the canonical path of a
;;; file and one keyed by the declared module name. A file that is already on the current
;;; walk stack is a cycle and is reported as DRG-E6002 with the cycle spelled out as
;;; `a -> b -> a`. The loaded modules are then ordered by Kahn's algorithm with every
;;; ready set sorted lexicographically by module name, so the topological order of one
;;; program is the same on every run and on every machine.
;;;
;;; Linking lowers every module in that order and merges the resulting Core IR modules
;;; into one flat (ir-module ...) node. The entry module keeps its declared names and its
;;; exports, so a single module program is emitted byte identically by the old path. Every
;;; imported module has its internal function and global names mangled to
;;; `<module>__<name>`, and every call to an imported function is pointed at the mangled
;;; name of that function in the module that declares it. Cross-module references go
;;; through the documented rules of docs/SPEC.md section 4.6:
;;;
;;;   - (module/name args ...) is a qualified reference. The module alias must be one of
;;;     the imported modules of the calling module and name must be exported by it.
;;;   - (name args ...) is an unqualified reference. It resolves when exactly one imported
;;;     module exports that name and is DRG-E6004 when several do.
;;;   - A reference to a function a module declares but does not export is DRG-E6003.
;;;
;;; Because linking happens before the checker, cross-module type and effect checking is
;;; the ordinary whole-module checking of the checker: calling an imported `! (io)`
;;; function from a `! (pure)` caller is rejected as DRG-E3004 with no extra machinery.
;;;
;;; Diagnostics of this stage carry stage "modules" and the DRG-E6xxx codes of
;;; docs/DIAGNOSTICS.md:
;;;
;;;   DRG-E6001  missing-import     an imported file does not exist or cannot be read
;;;   DRG-E6002  import-cycle       the import graph contains a cycle
;;;   DRG-E6003  unexported-call    a call names a function its module does not export
;;;   DRG-E6004  ambiguous-import   an unqualified call matches several imported modules
;;;   DRG-E6005  malformed-import   a file is not one module or an import entry is malformed
;;;   DRG-E6006  link-collision     two linked modules declare the same type or global

;;; -------------------------------------------------------------------------------------
;;; Records
;;; -------------------------------------------------------------------------------------

(defstruct (loaded-module (:constructor make-loaded-module (name file nodes form)))
  name
  file
  nodes
  form
  (exports nil)
  (imports nil)
  (deps nil)
  (fn-records nil)
  (traits nil)
  (raw-impls nil)
  (owned-types nil)
  (generics nil))

(defstruct (loaded-program (:constructor make-loaded-program (entry order)))
  entry
  order)

(defvar *module-loader-table* nil
  "The hash table of canonical file key to loaded-module of the current load.")

(defvar *module-loader-names* nil
  "The hash table of declared module name to canonical file key of the current load.")

(defvar *module-loader-diagnostics* nil
  "Diagnostics recorded by the current load, most recent first.")

(defun module-diagnostic (node code message &key expected found repair-hint)
  "Build one diagnostic of stage modules with CODE and the span of NODE."
  (make-diagnostic :severity :error
                   :code code
                   :stage "modules"
                   :span (and node (ast-node-p node) (ast-node-span node))
                   :expected expected
                   :found found
                   :message message
                   :repair-hint repair-hint))

;;; -------------------------------------------------------------------------------------
;;; Paths
;;; -------------------------------------------------------------------------------------

(defun module-path-key (pathname)
  "The canonical identity of PATHNAME. On Windows the key is lowercased, because the file
   system is case insensitive and two spellings of one path must load one module."
  (let ((name (namestring (or (probe-file pathname) pathname))))
    (if (uiop:os-windows-p) (string-downcase name) name)))

(defun module-resolve-path (base-file relative)
  "Resolve the import path RELATIVE against the directory of BASE-FILE."
  (let* ((base (pathname (namestring (or (probe-file base-file) base-file))))
         (directory (uiop:pathname-directory-pathname base)))
    (merge-pathnames (pathname relative) directory)))

;;; -------------------------------------------------------------------------------------
;;; Module form accessors
;;; -------------------------------------------------------------------------------------

(defun module-form-p (node)
  "True when NODE is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (node-symbol-name (first (node-children node))))))

(defun module-form-member (form head)
  "The first member of the module FORM whose head symbol is HEAD, or nil."
  (find-if (lambda (child)
             (and (node-list-p child)
                  (equal head (node-symbol-name (first (node-children child))))))
           (cddr (node-children form))))

(defun module-form-exports (form)
  "The exported name strings of the module FORM in source order."
  (let ((member (module-form-member form "exports")))
    (remove nil
            (mapcar #'node-symbol-name
                    (if member (rest (node-children member)) '())))))

(defun module-import-entry-parts (entry)
  "Parse one entry of the (imports ...) member.
   Returns (values alias path ok). ALIAS is nil for the shorthand form, which uses the
   declared module name of the loaded file."
  (cond
    ((and (ast-node-p entry) (eq :string (ast-node-kind entry)))
     (values nil (ast-node-value entry) t))
    ((and (node-list-p entry) (= (length (node-children entry)) 2))
     (let ((alias (node-symbol-name (first (node-children entry))))
           (path (second (node-children entry))))
       (if (and alias
                (ast-node-p path)
                (eq :string (ast-node-kind path)))
           (values alias (ast-node-value path) t)
           (values nil nil nil))))
    (t (values nil nil nil))))

(defun module-import-path-p (text)
  "True when TEXT looks like a Drogen source path ending in .drg."
  (and (stringp text)
       (> (length text) 4)
       (string-equal ".drg" (subseq text (- (length text) 4)))))

(defun module-parse-imports (form)
  "Return (values imports diagnostics) for the (imports ...) member of FORM.
   Each import is a (alias-or-nil . path-string) pair in source order."
  (let ((member (module-form-member form "imports"))
        (imports '())
        (diagnostics '())
        (aliases '()))
    (when member
      (dolist (entry (rest (node-children member)))
        (multiple-value-bind (alias path ok) (module-import-entry-parts entry)
          (cond
            ((or (not ok) (not (module-import-path-p path)))
             (push (module-diagnostic
                    entry "DRG-E6005"
                    "An import entry must name a Drogen source file ending in .drg."
                    :expected "an import (name \"relative/path.drg\")"
                    :found "a malformed import entry"
                    :repair-hint "write (imports (mod-name \"relative/path.drg\"))")
                   diagnostics))
            ((and alias (member alias aliases :test #'string=))
             (push (module-diagnostic
                    entry "DRG-E6005"
                    (format nil "The import alias ~A appears twice in one imports member."
                            alias)
                    :expected "distinct import aliases"
                    :found alias
                    :repair-hint "rename one of the two imported module aliases")
                   diagnostics))
            (t
             (when alias (push alias aliases))
             (push (cons alias path) imports))))))
    (values (nreverse imports) (nreverse diagnostics))))

(defun module-elaborated-form (form)
  "The module FORM with its associated functions of issue #175 elaborated.
   The elaboration of an impl declaration of a loaded module turns every member into one
   ordinary top-level def-fn whose name is Type::member and rewrites an exported Type/member
   entry to that same name, so the loader of issue #69 links an imported associated function
   exactly like any other declaration of an imported module. A module with no impl and no
   qualified type call is returned as the very same node."
  (let* ((nodes (list form))
         (elaborated (assoc-fn-elaborate-module nodes)))
    (or (and elaborated (first elaborated)) form)))

(defun module-collect-fn-records (form)
  "The parsed def-fn records of the module FORM in declaration order."
  (let ((*lower-diagnostics* nil)
        (records '()))
    (dolist (member (cddr (node-children form)))
      (when (and (node-list-p member)
                 (equal "def-fn" (node-symbol-name (first (node-children member)))))
        (let ((record (lower-parse-def-fn member)))
          (when record (push record records)))))
    (nreverse records)))

;;; -------------------------------------------------------------------------------------
;;; Loading
;;; -------------------------------------------------------------------------------------

(defun module-read-file (probe)
  "Read the source file PROBE and return (values loaded-module diagnostics)."
  (let ((text (handler-case (uiop:read-file-string probe)
                (error () nil))))
    (if (null text)
        (values nil (list (module-diagnostic
                           nil "DRG-E6001"
                           (format nil "The imported file ~A cannot be read." (namestring probe))
                           :expected "a readable Drogen source file"
                           :found (namestring probe)
                           :repair-hint "check the import path relative to the importing file")))
        (multiple-value-bind (nodes read-diagnostics)
            (read-source text :file (namestring probe))
          (if read-diagnostics
              (values nil read-diagnostics)
              (let ((forms (remove-if-not #'module-form-p nodes)))
                (cond
                  ((/= (length forms) 1)
                   (values
                    nil
                    (list (module-diagnostic
                           (first nodes) "DRG-E6005"
                           "An imported file must hold exactly one (module ...) form."
                           :expected "one (module ...) form"
                           :found (format nil "~D module forms" (length forms))
                           :repair-hint "wrap the declarations in one (module name ...) form"))))
                  (t
                   (let* ((form (first forms))
                          (name (node-symbol-name (second (node-children form)))))
                     (if (null name)
                         (values
                          nil
                          (list (module-diagnostic
                                 (second (node-children form)) "DRG-E6005"
                                 "A module must name itself with a symbol."
                                 :expected "a module name symbol"
                                 :found "no module name"
                                 :repair-hint "write (module name (version \"0.1\") ...)")))
                         (multiple-value-bind (imports import-diagnostics)
                             (module-parse-imports form)
                           (if import-diagnostics
                               (values nil import-diagnostics)
                               (let ((record (make-loaded-module name
                                                                (namestring probe)
                                                                nodes
                                                                form)))
                                 (let ((elaborated (module-elaborated-form form)))
                                   (setf (loaded-module-exports record)
                                         (module-form-exports elaborated))
                                   (setf (loaded-module-imports record) imports)
                                   (setf (loaded-module-fn-records record)
                                         (module-collect-fn-records elaborated))
                                   (multiple-value-bind (trait-entries raw-impls owned-types)
                                       (traits-collect-module-summary
                                        form name (loaded-module-exports record))
                                     (setf (loaded-module-traits record) trait-entries)
                                     (setf (loaded-module-raw-impls record) raw-impls)
                                     (setf (loaded-module-owned-types record) owned-types))
                                   (setf (loaded-module-generics record)
                                         (generics-collect-module-decls
                                          form (loaded-module-exports record))))
                                 (values record nil))))))))))))))

(defun module-cycle-diagnostic (stack position target key)
  "The DRG-E6002 diagnostic that names the cycle closed by TARGET at STACK POSITION."
  (let* ((keys (append (subseq stack position) (list key)))
         (names (mapcar (lambda (one)
                          (let ((record (gethash one *module-loader-table*)))
                            (if record (loaded-module-name record) one)))
                        keys))
         (spelled (format nil "~{~A~^ -> ~}" names)))
    (module-diagnostic
     (loaded-module-form target)
     "DRG-E6002"
     (format nil "The import graph contains a cycle: ~A." spelled)
     :expected "a deterministic acyclic import graph"
     :found spelled
     :repair-hint "remove one of the imports that closes the cycle")))

(defun module-load-file (path stack)
  "Load the module file PATH, recursively loading its imports.
   STACK is the list of canonical file keys from the entry file to PATH. Returns the
   loaded-module, or nil after a diagnostic was recorded."
  (let ((probe (probe-file path)))
    (cond
      ((null probe)
       (push (module-diagnostic
              nil "DRG-E6001"
              (format nil "The imported file ~A cannot be read." path)
              :expected "a readable Drogen source file"
              :found path
              :repair-hint "check the import path relative to the importing file")
             *module-loader-diagnostics*)
       nil)
      (t
       (let* ((key (module-path-key probe))
              (existing (gethash key *module-loader-table*))
              (position (position key stack :test #'string=)))
         (cond
           ((and position existing)
            (push (module-cycle-diagnostic stack position existing key)
                  *module-loader-diagnostics*)
            nil)
           (existing existing)
           (t
            (multiple-value-bind (record diagnostics) (module-read-file probe)
              (if diagnostics
                  (progn
                    (dolist (one diagnostics)
                      (push one *module-loader-diagnostics*))
                    nil)
                  (progn
                    (let ((previous (gethash (loaded-module-name record)
                                             *module-loader-names*)))
                      (when (and previous (not (string= previous key)))
                        (push (module-diagnostic
                               (loaded-module-form record) "DRG-E6006"
                               (format nil "Two files declare the module name ~A."
                                       (loaded-module-name record))
                               :expected "one module per declared name"
                               :found (loaded-module-name record)
                               :repair-hint "rename one of the two modules")
                              *module-loader-diagnostics*)
                        (setf record nil)))
                    (when record
                      (setf (gethash key *module-loader-table*) record)
                      (setf (gethash (loaded-module-name record)
                                     *module-loader-names*)
                            key)
                      (let ((bindings '())
                            (ok t)
                            (nested (append stack (list key))))
                        (dolist (import (loaded-module-imports record))
                          (let* ((resolved (module-resolve-path
                                           (loaded-module-file record)
                                           (cdr import)))
                                 (dep (module-load-file resolved nested)))
                            (if (null dep)
                                (setf ok nil)
                                (push (cons (or (car import)
                                                (loaded-module-name dep))
                                            dep)
                                      bindings))))
                        (if (not ok)
                            (progn (remhash key *module-loader-table*) nil)
                            (progn
                              (setf (loaded-module-deps record) (nreverse bindings))
                              record))))))))))))))

(defun module-sorted-insert (name names)
  "Insert NAME into NAMES, keeping the list sorted by string<."
  (cond
    ((null names) (list name))
    ((string< name (first names)) (cons name names))
    ((string= name (first names)) names)
    (t (cons (first names) (module-sorted-insert name (rest names))))))

(defun module-topological-order (table)
  "The deterministic topological order of every module in TABLE. Dependencies come first
   and every ready set is drained in lexicographic order of module name."
  (let ((records '())
        (by-name (make-hash-table :test #'equal))
        (indegree (make-hash-table :test #'equal))
        (dependents (make-hash-table :test #'equal))
        (ready '()))
    (maphash (lambda (key record)
               (declare (ignore key))
               (push record records)
               (setf (gethash (loaded-module-name record) by-name) record)
               (setf (gethash (loaded-module-name record) indegree) 0)
               (setf (gethash (loaded-module-name record) dependents) '()))
             table)
    (dolist (record records)
      (let ((name (loaded-module-name record))
            (seen '()))
        (dolist (binding (loaded-module-deps record))
          (let ((dep-name (loaded-module-name (cdr binding))))
            (unless (member dep-name seen :test #'string=)
              (push dep-name seen)
              (incf (gethash name indegree))
              (setf (gethash dep-name dependents)
                    (append (gethash dep-name dependents) (list name))))))))
    (maphash (lambda (name value)
               (when (zerop value)
                 (setf ready (module-sorted-insert name ready))))
             indegree)
    (let ((order '()))
      (loop while ready do
        (let* ((name (pop ready))
               (record (gethash name by-name)))
          (push record order)
          (dolist (dependent (gethash name dependents))
            (let ((left (decf (gethash dependent indegree))))
              (when (zerop left)
                (setf ready (module-sorted-insert dependent ready)))))))
      (nreverse order))))

(defun load-program-modules (path)
  "Load the entry file PATH together with every module it imports.
   Returns (values program diagnostics), where program is a loaded-program whose ORDER
   lists every reachable module once, dependencies first, with lexicographic tie breaks.
   diagnostics is nil when the whole graph loaded."
  (let ((*module-loader-table* (make-hash-table :test #'equal))
        (*module-loader-names* (make-hash-table :test #'equal))
        (*module-loader-diagnostics* nil))
    (let ((entry (module-load-file path nil)))
      (if *module-loader-diagnostics*
          (values nil (nreverse *module-loader-diagnostics*))
          (if (null entry)
              (values
               nil
               (list (module-diagnostic
                      nil "DRG-E6001"
                      (format nil "The entry file ~A cannot be loaded." path)
                      :expected "a readable Drogen source file"
                      :found path
                      :repair-hint "check the file path")))
              (let ((order (module-topological-order *module-loader-table*)))
                (if (/= (length order) (hash-table-count *module-loader-table*))
                    (values
                     nil
                     (list (module-diagnostic
                            (loaded-module-form entry) "DRG-E6002"
                            "The import graph contains a cycle."
                            :expected "a deterministic acyclic import graph"
                            :found "a cycle"
                            :repair-hint "remove one of the imports that closes the cycle")))
                    (values (make-loaded-program entry order) nil))))))))

;;; -------------------------------------------------------------------------------------
;;; Linking: cross-module name resolution
;;; -------------------------------------------------------------------------------------

(defun module-mangle (module-name name)
  "The deterministic internal symbol of NAME declared by module MODULE-NAME."
  (format nil "~A__~A" (substitute #\_ #\/ module-name) name))

(defun link-ir-extract-fn-records (ir)
  "Extract concrete (name params ret effects) function records from lowered Core IR node IR.
   PARAMS is a list of (param-name type-string) pairs matching lower-parse-def-fn."
  (let ((records '()))
    (dolist (fn-node (module-ir-member-entries ir "fns"))
      (when (and (node-list-p fn-node)
                 (equal "ir-fn" (node-symbol-name (first (node-children fn-node)))))
        (let* ((kids (node-children fn-node))
               (fn-name (node-symbol-name (second kids)))
               (params-node (third kids))
               (ret-node (fourth kids))
               (effects-node (fifth kids))
               (params (when (node-list-p params-node)
                         (loop for p in (rest (node-children params-node))
                               when (and (node-list-p p) (= (length (node-children p)) 2))
                                 collect (list (node-symbol-name (first (node-children p)))
                                               (node-symbol-name (second (node-children p)))))))
               (ret (and (node-list-p ret-node)
                         (node-symbol-name (second (node-children ret-node)))))
               (effects (when (node-list-p effects-node)
                          (remove nil (mapcar #'node-symbol-name
                                              (rest (node-children effects-node)))))))
          (when (and fn-name ret)
            (push (list fn-name params ret effects) records)))))
    (nreverse records)))

(defun link-ir-extract-exports (ir)
  "Extract exported function names from lowered Core IR node IR."
  (let ((names '()))
    (dolist (entry (module-ir-member-entries ir "exports"))
      (let ((name (and (node-list-p entry) (node-symbol-name (first (node-children entry))))))
        (when name (push name names))))
    (nreverse names)))

(defun link-import-fn-table (module &optional resolved-fns resolved-exports)
  "The lowering function table entries for the imports of MODULE.
   Returns (values entries import-aliases). Each entry has the shape
   (key params ret effects target status module-name) where status is :ok, :unexported,
   or :ambiguous."
  (let ((entries '())
        (aliases '())
        (unqualified (make-hash-table :test #'equal))
        (unqualified-order '()))
    (dolist (binding (loaded-module-deps module))
      (let* ((alias (car binding))
             (dep (cdr binding))
             (dep-name (loaded-module-name dep))
             (exports (or (and resolved-exports (gethash dep-name resolved-exports))
                          (loaded-module-exports dep)))
             (fn-records (or (and resolved-fns (gethash dep-name resolved-fns))
                             (loaded-module-fn-records dep))))
        (push alias aliases)
        (dolist (record fn-records)
          (let* ((fn-name (first record))
                 (params (second record))
                 (ret (third record))
                 (effects (fourth record))
                 (exported (not (null (member fn-name exports :test #'string=))))
                 (target (and exported (module-mangle dep-name fn-name))))
            (push (list (format nil "~A/~A" alias fn-name)
                        params ret effects target
                        (if exported :ok :unexported)
                        dep-name)
                  entries)
            (let ((existing (gethash fn-name unqualified)))
              (cond
                ((null existing)
                 (setf (gethash fn-name unqualified)
                       (if exported
                           (list :ok params ret effects target dep-name)
                           (list :unexported params ret effects nil dep-name)))
                 (push fn-name unqualified-order))
                ((eq (first existing) :ok)
                 (when exported
                   (setf (gethash fn-name unqualified)
                         (list :ambiguous nil nil nil nil "imports"))))
                ((eq (first existing) :unexported)
                 (when exported
                   (setf (gethash fn-name unqualified)
                         (list :ok params ret effects target dep-name))))
                (t nil)))))))
    (dolist (fn-name (nreverse unqualified-order))
      (destructuring-bind (status params ret effects target dep-name)
          (gethash fn-name unqualified)
        (push (list fn-name params ret effects target status dep-name) entries)))
    (values (nreverse entries) (nreverse aliases))))

(defun link-module-trait-inputs (module seen-modules resolved-impls)
  "Gather cross-module trait inputs for MODULE from its loaded dependencies.
   Returns (values import-traits private-traits import-impls import-types extra-fns)."
  (let ((import-traits '())
        (private-traits '())
        (import-impls '())
        (import-types '())
        (extra-fns '())
        (is-entry nil))
    (declare (ignore is-entry))
    ;; Direct dependencies contribute visible (exported) and private trait metadata.
    (dolist (binding (loaded-module-deps module))
      (let* ((alias (car binding))
             (dep (cdr binding))
             (dep-name (loaded-module-name dep)))
        (dolist (tdef (loaded-module-traits dep))
          (let ((tname (traits-trait-def-name tdef))
                (owner (traits-trait-def-owner-module tdef)))
            (if (traits-trait-def-exported-p tdef)
                (progn
                  (push (cons tname tdef) import-traits)
                  (push (cons (format nil "~A/~A" alias tname) tdef) import-traits)
                  (unless (string= alias owner)
                    (push (cons (format nil "~A/~A" owner tname) tdef) import-traits)))
                (progn
                  (push (cons tname dep-name) private-traits)
                  (push (cons (format nil "~A/~A" alias tname) dep-name) private-traits)))))))
    ;; All previously lowered modules in topological order contribute known foreign types
    ;; (for orphan checking) and mangled impl records (for resolution and coherence).
    (dolist (dep seen-modules)
      (dolist (tentry (loaded-module-owned-types dep))
        (push tentry import-types))
      (let ((dep-name (loaded-module-name dep)))
        (dolist (rec (gethash dep-name resolved-impls))
          (let* ((ext-prefix (concatenate 'string
                                          (substitute #\_ #\/ dep-name)
                                          "__"
                                          (traits-impl-record-mangled-prefix rec)))
                 (ext-rec (make-traits-impl-record
                           :owner-module (traits-impl-record-owner-module rec)
                           :trait-owner (traits-impl-record-trait-owner rec)
                           :trait-name (traits-impl-record-trait-name rec)
                           :target-types (traits-impl-record-target-types rec)
                           :target-key (traits-impl-record-target-key rec)
                           :mangled-prefix ext-prefix
                           :members (traits-impl-record-members rec)
                           :external-p t
                           :node (traits-impl-record-node rec))))
            (push ext-rec import-impls)
            (dolist (member (traits-impl-record-members rec))
              (let ((target (concatenate 'string
                                         ext-prefix
                                         (traits-impl-member-name member))))
                (push (list target
                            (traits-impl-member-params member)
                            (traits-impl-member-return-type member)
                            (traits-impl-member-effects member)
                            target
                            :ok
                            dep-name)
                      extra-fns)))))))
    (values (nreverse import-traits)
            (nreverse private-traits)
            (nreverse import-impls)
            (nreverse import-types)
            (nreverse extra-fns))))

(defun link-check-impl-coherence (module ctx coherence-table)
  "Register all local impls from CTX in COHERENCE-TABLE and return any DRG-E3003
   diagnostics for overlapping impls across linked modules."
  (let ((diags '())
        (mod-name (loaded-module-name module)))
    (maphash (lambda (key rec)
               (let ((prev (gethash key coherence-table)))
                 (if prev
                     (let* ((other-mod (car prev))
                            (mods (sort (list mod-name other-mod) #'string<))
                            (tname (traits-impl-record-trait-name rec))
                            (tkey (traits-impl-record-target-key rec)))
                       (push (make-diagnostic
                              :severity :error
                              :code "DRG-E3003"
                              :stage "traits"
                              :span (and (traits-impl-record-node rec)
                                         (ast-node-p (traits-impl-record-node rec))
                                         (ast-node-span (traits-impl-record-node rec)))
                              :expected "a single coherent implementation across all linked modules"
                              :found (format nil "conflicting impls of ~A for ~A in ~A and ~A"
                                             tname tkey (first mods) (second mods))
                              :message (format nil "Overlapping impl of trait ~A for type ~A between modules ~A and ~A."
                                               tname tkey (first mods) (second mods))
                              :repair-hint "keep only one def-impl for this (trait, type) pair")
                             diags))
                     (setf (gethash key coherence-table) (cons mod-name rec)))))
             (traits-context-impls ctx))
    (nreverse diags)))

;;; -------------------------------------------------------------------------------------
;;; Cross-module generic instantiation (issue #177, docs/GENERICS.md section 4.6)
;;; -------------------------------------------------------------------------------------

(defun link-program-has-generics-p (program)
  "True when any module in PROGRAM declares at least one generic declaration."
  (some (lambda (m) (not (null (loaded-module-generics m))))
        (loaded-program-order program)))

(defun link-module-generic-decl (module name)
  "Find the generic declaration plist named NAME in MODULE, or nil."
  (find-if (lambda (d) (string= name (getf d :name)))
           (loaded-module-generics module)))

(defun link-module-local-decl-p (module name)
  "True when MODULE declares any top-level declaration named NAME."
  (let ((form (loaded-module-form module)))
    (and form
         (some (lambda (member)
                 (and (node-list-p member)
                      (member (node-symbol-name (first (node-children member)))
                              '("def-fn" "def-struct" "def-enum" "def-array"
                                "def-const" "def-global" "def-extern")
                              :test #'string=)
                      (equal name (node-symbol-name (second (node-children member))))))
               (cddr (node-children form))))))

(defun link-module-dep-by-alias (module alias)
  "Find the loaded-module bound to ALIAS in MODULE's imports, or nil."
  (cdr (assoc alias (loaded-module-deps module) :test #'string=)))

(defun link-module-generic-domain (module)
  "List of concrete type names visible inside MODULE (scalars + local non-generic types)."
  (let ((types (copy-list *generics-scalar-types*)))
    (dolist (member (cddr (node-children (loaded-module-form module))))
      (when (and (node-list-p member)
                 (member (node-symbol-name (first (node-children member)))
                         '("def-struct" "def-enum" "def-array")
                         :test #'string=)
                 (not (generics-template-member-p member)))
        (let ((tname (node-symbol-name (second (node-children member)))))
          (when tname (push tname types)))))
    types))

(defun link-generic-request-key (owner-name decl-name type-names)
  "Canonical deduplication key for a cross-module generic instantiation."
  (format nil "~A::~A::~{~A~^_~}" owner-name decl-name type-names))

(defun link-resolve-generic-arg-nodes (arg-nodes module extra-map seen-requests
                                       pending-ref diags-ref depth chain
                                       rewrites-type-map)
  "Validate and resolve type argument nodes ARG-NODES in MODULE.
   Returns (values resolved-nodes ok)."
  (let ((domain (link-module-generic-domain module))
        (resolved '())
        (ok t))
    (dolist (arg arg-nodes)
      (cond
        ((and (ast-node-p arg) (node-symbol-name arg))
         (let ((sym (node-symbol-name arg)))
           (if (member sym domain :test #'string=)
               (push arg resolved)
               (progn
                 (push (module-diagnostic
                        arg "DRG-E3003"
                        (format nil "Type argument ~A is not a concrete type visible to module ~A."
                                sym (loaded-module-name module))
                        :expected "a scalar or declared concrete type name"
                        :found sym
                        :repair-hint "use a scalar type or a concrete type declared in this module")
                       (car diags-ref))
                 (setf ok nil)))))
        ((generics-ownership-type-arg-p arg)
         (push arg resolved))
        ((generics-compound-type-arg-p arg)
         (push arg resolved))
        ((generics-nested-instantiation-p arg)
         (multiple-value-bind (mangled sub-ok)
             (link-handle-generic-site arg module extra-map seen-requests
                                       pending-ref diags-ref depth chain
                                       rewrites-type-map)
           (if sub-ok
               (progn
                 (when mangled
                   (push (cons (loaded-module-name module) mangled) (car rewrites-type-map)))
                 (push (make-ast-node :symbol mangled (ast-node-span arg)) resolved))
               (setf ok nil))))
        (t
         (push (module-diagnostic
                arg "DRG-E3003"
                "Invalid type argument in cross-module generic instantiation."
                :expected "a concrete type name or generic instantiation"
                :found (generics-describe arg)
                :repair-hint "use a scalar type or a valid type instantiation")
               (car diags-ref))
         (setf ok nil))))
    (values (nreverse resolved) ok)))

(defun link-handle-generic-site (node module extra-map seen-requests
                                 pending-ref diags-ref depth chain
                                 rewrites-type-map)
  "Inspect one instantiation site NODE in MODULE and enqueue any cross-module or local
   generic request it requires. Returns (values mangled-or-nil ok-p)."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (bracket (second kids))
         (arg-nodes (and (generics-bracket-p bracket) (node-children bracket))))
    (when (or (null head)
              (member head *generics-reserved-heads* :test #'string=)
              (not (generics-bracket-p bracket)))
      (return-from link-handle-generic-site (values nil t)))
    (let ((slash (position #\/ head)))
      (if slash
          ;; Qualified: check if prefix is an import alias of MODULE
          (let* ((alias (subseq head 0 slash))
                 (name (subseq head (1+ slash)))
                 (dep (link-module-dep-by-alias module alias)))
            (when (null dep)
              ;; Not an import alias (e.g., assoc-fn Type/method or trait/method)
              (return-from link-handle-generic-site (values nil t)))
            (let ((decl (link-module-generic-decl dep name)))
              (cond
                ((null decl)
                 ;; Could be a non-generic function called with bogus type args
                 (when (link-module-local-decl-p dep name)
                   (push (module-diagnostic
                          node "DRG-E3003"
                          (format nil "~A in module ~A is not generic and takes no type arguments."
                                  name (loaded-module-name dep))
                          :expected "a generic declaration"
                          :found head
                          :repair-hint "remove the type argument list")
                         (car diags-ref)))
                 (values nil nil))
                ((not (getf decl :exported-p))
                 (push (module-diagnostic
                        node "DRG-E6003"
                        (format nil "Generic ~A in module ~A is not exported."
                                name (loaded-module-name dep))
                        :expected (format nil "~A in (exports ...) of ~A"
                                          name (loaded-module-name dep))
                        :found head
                        :repair-hint (format nil "add ~A to (exports ...) in ~A"
                                             name (loaded-module-name dep)))
                       (car diags-ref))
                 (values nil nil))
                ((null arg-nodes)
                 (push (module-diagnostic
                        bracket "DRG-E3003"
                        (format nil "Type argument list for ~A must not be empty." head)
                        :expected "a non-empty bracket list of types"
                        :found "[]"
                        :repair-hint "supply concrete type arguments")
                       (car diags-ref))
                 (values nil nil))
                ((/= (length arg-nodes) (length (getf decl :params)))
                 (push (module-diagnostic
                        node "DRG-E3015"
                        (format nil "Cross-module instantiation of ~A in module ~A expects ~D type arguments (~{~A~^ ~}), found ~D."
                                name (loaded-module-name dep)
                                (length (getf decl :params)) (getf decl :params)
                                (length arg-nodes))
                        :expected (format nil "~D type arguments (~{~A~^ ~})"
                                          (length (getf decl :params)) (getf decl :params))
                        :found (format nil "~D type arguments" (length arg-nodes))
                        :repair-hint "match the exported generic's type parameter count")
                       (car diags-ref))
                 (values nil nil))
                (t
                 (multiple-value-bind (resolved-args args-ok)
                     (link-resolve-generic-arg-nodes arg-nodes module extra-map
                                                     seen-requests pending-ref diags-ref
                                                     depth chain rewrites-type-map)
                   (if (not args-ok)
                       (values nil nil)
                       (let* ((type-names (mapcar #'generics-type-arg-mangle resolved-args))
                              (mangled (generics-mangle name type-names))
                              (dep-name (loaded-module-name dep))
                              (key (link-generic-request-key dep-name name type-names)))
                         (unless (gethash key seen-requests)
                           (cond
                             ((> (1+ depth) *generics-max-depth*)
                              (push (module-diagnostic
                                     node "DRG-E3011"
                                     (format nil "Generic instantiation depth limit (~D) exceeded along chain: ~{~A~^ -> ~} -> ~A."
                                             *generics-max-depth* chain head)
                                     :expected (format nil "depth at most ~D" *generics-max-depth*)
                                     :found (format nil "depth ~D" (1+ depth))
                                     :repair-hint "reduce the nesting depth of generic calls")
                                    (car diags-ref))
                              (return-from link-handle-generic-site (values nil nil)))
                             ((>= (hash-table-count seen-requests) *generics-max-specializations*)
                              (push (module-diagnostic
                                     node "DRG-E3012"
                                     (format nil "Generic instantiation budget (~D) exceeded."
                                             *generics-max-specializations*)
                                     :expected (format nil "at most ~D specializations"
                                                       *generics-max-specializations*)
                                     :found (format nil "~D specializations"
                                                    (1+ (hash-table-count seen-requests)))
                                     :repair-hint "reduce the number of distinct instantiations")
                                    (car diags-ref))
                              (return-from link-handle-generic-site (values nil nil)))
                             (t
                              (setf (gethash key seen-requests) t)
                              (push (list name resolved-args) (gethash dep-name extra-map))
                              (push (list dep name decl resolved-args (1+ depth)
                                          (append chain (list (format nil "~A/~A" dep-name name))))
                                    (car pending-ref)))))
                         (values mangled t))))))))
          ;; Unqualified: check local first, then imported modules
          (let ((local-decl (link-module-generic-decl module head)))
            (cond
              (local-decl
               (when (and arg-nodes (= (length arg-nodes) (length (getf local-decl :params))))
                 (multiple-value-bind (resolved-args args-ok)
                     (link-resolve-generic-arg-nodes arg-nodes module extra-map
                                                     seen-requests pending-ref diags-ref
                                                     depth chain rewrites-type-map)
                   (when args-ok
                     (let* ((type-names (mapcar #'generics-type-arg-mangle resolved-args))
                            (mangled (generics-mangle head type-names))
                            (mod-name (loaded-module-name module))
                            (key (link-generic-request-key mod-name head type-names)))
                       (unless (gethash key seen-requests)
                         (setf (gethash key seen-requests) t)
                         (push (list module head local-decl resolved-args (1+ depth)
                                     (append chain (list (format nil "~A/~A" mod-name head))))
                               (car pending-ref)))
                       (return-from link-handle-generic-site (values mangled t))))))
               (values nil t))
              ((link-module-local-decl-p module head)
               (values nil t))
              (t
               ;; Check imported dependencies for exported or private generics named HEAD
               (let ((exported-matches '())
                     (private-matches '()))
                 (dolist (binding (loaded-module-deps module))
                   (let* ((alias (car binding))
                          (dep (cdr binding))
                          (decl (link-module-generic-decl dep head)))
                     (when decl
                       (if (getf decl :exported-p)
                           (push (list alias dep decl) exported-matches)
                           (push (list alias dep decl) private-matches)))))
                 (cond
                   ((> (length exported-matches) 1)
                    (push (module-diagnostic
                           node "DRG-E6004"
                           (format nil "Unqualified generic instantiation ~A matches multiple imported modules: ~{~A~^, ~}."
                                   head (sort (mapcar #'first exported-matches) #'string<))
                           :expected "a qualified alias/name instantiation"
                           :found head
                           :repair-hint "qualify the instantiation with the module alias")
                          (car diags-ref))
                    (values nil nil))
                   ((and (null exported-matches) private-matches)
                    (let ((dep (second (first private-matches))))
                      (push (module-diagnostic
                             node "DRG-E6003"
                             (format nil "Generic ~A in module ~A is not exported."
                                     head (loaded-module-name dep))
                             :expected (format nil "~A in (exports ...) of ~A"
                                               head (loaded-module-name dep))
                             :found head
                             :repair-hint (format nil "add ~A to (exports ...) in ~A"
                                                  head (loaded-module-name dep)))
                            (car diags-ref))
                      (values nil nil)))
                   ((= (length exported-matches) 1)
                    (let* ((alias (first (first exported-matches)))
                           (qual-head (format nil "~A/~A" alias head))
                           (qual-node (make-ast-node :list
                                                     (cons (make-ast-node :symbol qual-head
                                                                          (ast-node-span (first kids)))
                                                           (rest kids))
                                                     (ast-node-span node))))
                      (link-handle-generic-site qual-node module extra-map seen-requests
                                                pending-ref diags-ref depth chain
                                                rewrites-type-map)))
                   (t (values nil t)))))))))))

(defun link-scan-node-generics (node module extra-map seen-requests pending-ref
                                 diags-ref depth chain rewrites-type-map)
  "Recursively walk NODE in MODULE discovering cross-module generic instantiation sites."
  (when (node-list-p node)
    (link-handle-generic-site node module extra-map seen-requests pending-ref
                              diags-ref depth chain rewrites-type-map)
    (dolist (child (node-children node))
      (link-scan-node-generics child module extra-map seen-requests pending-ref
                               diags-ref depth chain rewrites-type-map))))

(defun link-rewrite-unqualified-generics (node module)
  "Rewrite unambiguous unqualified imported generic instantiations (name [T ...] ...)
   in MODULE to their qualified form (alias/name [T ...] ...)."
  (cond
    ((null node) node)
    ((not (node-list-p node)) node)
    (t
     (let* ((kids (node-children node))
            (head (node-symbol-name (first kids)))
            (bracket (second kids)))
       (if (and head
                (not (find #\/ head))
                (not (member head *generics-reserved-heads* :test #'string=))
                (generics-bracket-p bracket)
                (not (link-module-generic-decl module head))
                (not (link-module-local-decl-p module head)))
           (let ((matches (remove-if-not
                           (lambda (binding)
                             (let ((d (link-module-generic-decl (cdr binding) head)))
                               (and d (getf d :exported-p))))
                           (loaded-module-deps module))))
             (if (= (length matches) 1)
                 (let* ((alias (car (first matches)))
                        (qual (format nil "~A/~A" alias head)))
                   (make-ast-node (ast-node-kind node)
                                  (cons (make-ast-node :symbol qual (ast-node-span (first kids)))
                                        (mapcar (lambda (c) (link-rewrite-unqualified-generics c module))
                                                (rest kids)))
                                  (ast-node-span node)))
                 (make-ast-node (ast-node-kind node)
                                (mapcar (lambda (c) (link-rewrite-unqualified-generics c module)) kids)
                                (ast-node-span node))))
           (make-ast-node (ast-node-kind node)
                          (mapcar (lambda (c) (link-rewrite-unqualified-generics c module)) kids)
                          (ast-node-span node)))))))

(defun link-collect-cross-module-generics (program)
  "Run deterministic whole-program cross-module generic discovery and validation.
   Returns (values extra-map external-generics-map external-types-map diagnostics)."
  (unless (link-program-has-generics-p program)
    (return-from link-collect-cross-module-generics (values nil nil nil nil)))
  (let ((extra-map (make-hash-table :test #'equal))
        (ext-generics-map (make-hash-table :test #'equal))
        (ext-types-map (make-hash-table :test #'equal))
        (seen-requests (make-hash-table :test #'equal))
        (pending-ref (list nil))
        (diags-ref (list nil))
        (rewrites-type-map (list nil)))
    ;; Build external-generics interface map for every module from its imports.
    (dolist (module (loaded-program-order program))
      (let ((entries '()))
        (dolist (binding (loaded-module-deps module))
          (let* ((alias (car binding))
                 (dep (cdr binding))
                 (dep-name (loaded-module-name dep)))
            (dolist (decl (loaded-module-generics dep))
              (when (getf decl :exported-p)
                (push (cons (format nil "~A/~A" alias (getf decl :name))
                            (list dep-name (getf decl :kind) (getf decl :params)))
                      entries)))))
        (when entries
          (setf (gethash (loaded-module-name module) ext-generics-map)
                (nreverse entries)))))
    ;; Seed from every non-template member of every module in topological order.
    (dolist (module (loaded-program-order program))
      (let ((form (loaded-module-form module)))
        (dolist (member (cddr (node-children form)))
          (unless (generics-template-member-p member)
            (link-scan-node-generics member module extra-map seen-requests
                                     pending-ref diags-ref 0 nil rewrites-type-map)))))
    ;; Expand pending requests to fixpoint (handles transitive cross-module generics).
    (loop while (and (car pending-ref) (null (car diags-ref))) do
      (let ((batch (sort (car pending-ref) #'string<
                         :key (lambda (req)
                                (format nil "~A::~A::~{~A~^_~}"
                                        (loaded-module-name (first req))
                                        (second req)
                                        (mapcar #'generics-type-arg-mangle (fourth req)))))))
        (setf (car pending-ref) nil)
        (dolist (req batch)
          (destructuring-bind (owner-mod decl-name decl-plist arg-nodes depth chain) req
            (declare (ignore decl-name))
            (let* ((params (getf decl-plist :params))
                   (tmpl-node (getf decl-plist :node))
                   (substs (mapcar #'cons params
                                   (mapcar (lambda (arg)
                                             (or (and (ast-node-p arg) (node-symbol-name arg))
                                                 (generics-type-arg-mangle arg)))
                                           arg-nodes)))
                   (body-nodes (cdddr (node-children tmpl-node))))
              (dolist (bnode body-nodes)
                (let ((substituted (generics-subst-node bnode substs)))
                  (link-scan-node-generics substituted owner-mod extra-map seen-requests
                                           pending-ref diags-ref depth chain
                                           rewrites-type-map))))))))
    ;; Sort extra-requests per module lexicographically by mangled name for determinism.
    (let ((sorted-extra (make-hash-table :test #'equal)))
      (maphash (lambda (mod-name reqs)
                 (setf (gethash mod-name sorted-extra)
                       (sort (copy-list reqs) #'string<
                             :key (lambda (r)
                                    (generics-mangle (first r)
                                                     (mapcar #'generics-type-arg-mangle (second r)))))))
               extra-map)
      ;; Collect external specialized type names visible to each importing module.
      (dolist (module (loaded-program-order program))
        (let ((types '()))
          (dolist (binding (loaded-module-deps module))
            (let* ((dep (cdr binding))
                   (dep-name (loaded-module-name dep)))
              (dolist (req (gethash dep-name sorted-extra))
                (let* ((dname (first req))
                       (tnodes (second req))
                       (decl (link-module-generic-decl dep dname)))
                  (when (and decl (member (getf decl :kind) '(:struct :enum)))
                    (let ((mangled (generics-mangle
                                    dname (mapcar #'generics-type-arg-mangle tnodes))))
                      (pushnew mangled types :test #'string=)))))))
          (when types
            (setf (gethash (loaded-module-name module) ext-types-map)
                  (sort types #'string<)))))
      (values sorted-extra ext-generics-map ext-types-map (nreverse (car diags-ref))))))

(defun link-program (program)
  "Lower and link every module of PROGRAM into one flat Core IR (ir-module ...) node.
   Returns (values ir-node diagnostics). ir-node is nil whenever a diagnostic was
   recorded by the loader, the lowerer, or the linker."
  (multiple-value-bind (extra-generics-map ext-generics-map ext-types-map gen-diags)
      (link-collect-cross-module-generics program)
    (when gen-diags
      (return-from link-program (values nil gen-diags)))
    (let ((diagnostics '())
          (lowered '())
          (seen-modules '())
          (resolved-impls (make-hash-table :test #'equal))
          (resolved-fns (make-hash-table :test #'equal))
          (resolved-exports (make-hash-table :test #'equal))
          (resolved-structs (make-hash-table :test #'equal))
          (resolved-enums (make-hash-table :test #'equal))
          (coherence-table (make-hash-table :test #'equal))
          (has-generics (not (null ext-generics-map))))
      (dolist (module (loaded-program-order program))
        (let* ((mod-name (loaded-module-name module))
               (ext-generics (and has-generics (gethash mod-name ext-generics-map)))
               (extra-requests (and extra-generics-map (gethash mod-name extra-generics-map)))
               (ext-types (and ext-types-map (gethash mod-name ext-types-map)))
               (ext-structs '())
               (ext-enums '()))
          (when has-generics
            (dolist (binding (loaded-module-deps module))
              (let ((dep-name (loaded-module-name (cdr binding))))
                (dolist (s (gethash dep-name resolved-structs))
                  (pushnew s ext-structs :test #'equal))
                (dolist (e (gethash dep-name resolved-enums))
                  (pushnew e ext-enums :test #'equal)))))
          (multiple-value-bind (import-fns import-aliases)
              (link-import-fn-table module resolved-fns resolved-exports)
            (multiple-value-bind (import-traits private-traits import-impls import-types extra-fns)
                (link-module-trait-inputs module seen-modules resolved-impls)
              (let ((captured-ctx nil)
                    (captured-structs nil)
                    (captured-enums nil)
                    (all-import-fns (if extra-fns
                                        (append import-fns extra-fns)
                                        import-fns))
                    (mod-nodes (if (and has-generics (loaded-module-deps module))
                                   (mapcar (lambda (n)
                                             (if (module-form-p n)
                                                 (link-rewrite-unqualified-generics n module)
                                                 n))
                                           (loaded-module-nodes module))
                                   (loaded-module-nodes module))))
                (multiple-value-bind (ir module-diagnostics)
                    (let ((*lower-traits-context-sink*
                            (lambda (ctx) (setf captured-ctx ctx)))
                          (*lower-tables-sink*
                            (lambda (st et)
                              (setf captured-structs st
                                    captured-enums et))))
                      (lower-module mod-nodes
                                    :import-fn-table all-import-fns
                                    :import-modules import-aliases
                                    :import-traits import-traits
                                    :private-traits private-traits
                                    :import-impls import-impls
                                    :import-types import-types
                                    :module-name mod-name
                                    :extra-generic-requests extra-requests
                                    :external-generic-types ext-types
                                    :external-generics ext-generics
                                    :external-structs ext-structs
                                    :external-enums ext-enums))
                  (when captured-ctx
                    (let ((local-recs '()))
                      (maphash (lambda (k rec)
                                 (declare (ignore k))
                                 (push rec local-recs))
                               (traits-context-impls captured-ctx))
                      (setf (gethash mod-name resolved-impls)
                            (nreverse local-recs)))
                    (let ((coh-diags (link-check-impl-coherence module captured-ctx
                                                                coherence-table)))
                      (when coh-diags
                        (setf diagnostics (append diagnostics coh-diags)))))
                  (when ir
                    (setf (gethash mod-name resolved-fns) (link-ir-extract-fn-records ir))
                    (setf (gethash mod-name resolved-exports) (link-ir-extract-exports ir))
                    (when captured-structs
                      (setf (gethash mod-name resolved-structs) captured-structs))
                    (when captured-enums
                      (setf (gethash mod-name resolved-enums) captured-enums)))
                  (if module-diagnostics
                      (setf diagnostics (append diagnostics module-diagnostics))
                      (push (cons module ir) lowered)))))))
        (push module seen-modules))
      (if diagnostics
          (values nil diagnostics)
          (module-link-ir program (nreverse lowered))))))

(defun load-linked-program (path)
  "Load and link the program whose entry file is PATH.
   Returns (values ir-node diagnostics)."
  (multiple-value-bind (program diagnostics) (load-program-modules path)
    (if diagnostics
        (values nil diagnostics)
        (link-program program))))

;;; -------------------------------------------------------------------------------------
;;; Linking: merging the lowered Core IR modules
;;; -------------------------------------------------------------------------------------

(defun module-ir-member (ir head)
  "The member of the Core IR module IR whose head symbol is HEAD, or nil."
  (find-if (lambda (child)
             (and (node-list-p child)
                  (equal head (node-symbol-name (first (node-children child))))))
           (rest (node-children ir))))

(defun module-ir-member-entries (ir head)
  "The entries of the member HEAD of the Core IR module IR."
  (let ((member (module-ir-member ir head)))
    (if member
        (rest (node-children member))
        '())))

(defun module-rename-node (node fn-map global-map)
  "Return NODE with the structured names of FN-MAP and GLOBAL-MAP renamed."
  (cond
    ((not (node-list-p node)) node)
    (t
     (let* ((kids (node-children node))
            (head (and kids (node-symbol-name (first kids)))))
       (cond
         ((and head (or (string= head "ir-fn") (string= head "call")))
          (module-rename-position node kids 1 fn-map fn-map global-map))
         ((and head (member head '("global" "global-get" "global-set") :test #'string=))
          (module-rename-position node kids 1 global-map fn-map global-map))
         (t
          (make-ast-node :list
                         (mapcar (lambda (kid) (module-rename-node kid fn-map global-map))
                                 kids)
                         (ast-node-span node))))))))

(defun module-rename-position (node kids index map fn-map global-map)
  "Return NODE with its child at INDEX renamed through MAP and every other child walked."
  (let* ((target (nth index kids))
         (name (and target (node-symbol-name target)))
         (mapped (and name (cdr (assoc name map :test #'string=))))
         (new-target (if mapped
                         (make-ast-node :symbol mapped (ast-node-span target))
                         target))
         (new-kids
           (append (subseq kids 0 index)
                   (list new-target)
                   (mapcar (lambda (kid)
                             (module-rename-node kid fn-map global-map))
                           (subseq kids (1+ index))))))
    (make-ast-node :list new-kids (ast-node-span node))))

(defun module-link-collision-diagnostic (kind names node)
  "The DRG-E6006 diagnostic for a duplicate declaration NAME of KIND."
  (module-diagnostic
   node "DRG-E6006"
   (format nil "Two linked modules declare the ~A name ~A." kind names)
   :expected (format nil "distinct ~A names across the linked program" kind)
   :found names
   :repair-hint "rename the declaration in one of the two modules"))

(defun module-duplicate-name (names)
  "Return the first name that appears more than once in NAMES, or nil."
  (let ((seen '()))
    (dolist (name names)
      (when (member name seen :test #'string=)
        (return-from module-duplicate-name name))
      (push name seen))
    nil))

(defun module-link-ir (program lowered)
  "Merge the lowered (module . ir) pairs of LOWERED into one flat Core IR module of
   PROGRAM. Returns (values ir-node diagnostics)."
  (let ((entry (loaded-program-entry program))
        (globals '())
        (types '())
        (fns '())
        (exports '()))
    (dolist (pair lowered)
      (let* ((module (car pair))
             (ir (cdr pair))
             (is-entry (eq module entry))
             (fn-names (mapcar (lambda (child)
                                 (node-symbol-name (second (node-children child))))
                               (module-ir-member-entries ir "fns")))
             (global-names (mapcar (lambda (child)
                                     (node-symbol-name (second (node-children child))))
                                   (module-ir-member-entries ir "globals")))
             (fn-map (unless is-entry
                       (mapcar (lambda (name)
                                 (cons name (module-mangle (loaded-module-name module)
                                                           name)))
                               fn-names)))
             (global-map (unless is-entry
                           (mapcar (lambda (name)
                                     (cons name (module-mangle (loaded-module-name module)
                                                               name)))
                                   global-names)))
             (renamed (module-rename-node ir fn-map global-map)))
        (setf globals (append globals (module-ir-member-entries renamed "globals")))
        (setf types (append types (module-ir-member-entries renamed "types")))
        (setf fns (append fns (module-ir-member-entries renamed "fns")))
        (when is-entry
          (setf exports (module-ir-member-entries renamed "exports")))))
    (let* ((type-names (mapcar (lambda (child) (node-symbol-name (second (node-children child))))
                               types))
           (fn-names (mapcar (lambda (child) (node-symbol-name (second (node-children child))))
                             fns))
           (global-names (mapcar (lambda (child)
                                   (node-symbol-name (second (node-children child))))
                                 globals))
           (source-node (loaded-module-form entry))
           (type-duplicate (module-duplicate-name type-names))
           (fn-duplicate (module-duplicate-name fn-names))
           (global-duplicate (module-duplicate-name global-names)))
      (cond
        (type-duplicate
         (values nil (list (module-link-collision-diagnostic "type" type-duplicate
                                                            source-node))))
        (fn-duplicate
         (values nil (list (module-link-collision-diagnostic "function" fn-duplicate
                                                            source-node))))
        (global-duplicate
         (values nil (list (module-link-collision-diagnostic "global" global-duplicate
                                                            source-node))))
        (t
         (let ((span (ast-node-span source-node)))
           (values
            (make-ast-node
             :list
             (list (make-ast-node :symbol "ir-module" span)
                   (make-ast-node :symbol (loaded-module-name entry) span)
                   (lower-form (list (lower-sym "version" source-node)
                                     (lower-string "0.1" source-node))
                               source-node)
                   (lower-form (list (lower-sym "imports" source-node)) source-node)
                   (lower-form (cons (lower-sym "globals" source-node) globals)
                               source-node)
                   (lower-form (cons (lower-sym "types" source-node) types)
                               source-node)
                   (lower-form (cons (lower-sym "fns" source-node) fns)
                               source-node)
                   (lower-form (cons (lower-sym "exports" source-node) exports)
                               source-node))
             span)
            nil)))))))
