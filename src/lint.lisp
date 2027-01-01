;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic source lint checks (#196, stage 1).
;;;
;;; The linter reads one surface source unit with the canonical reader and reports two
;;; warning classes on every (module ...) form:
;;;
;;;   DRG-W5001  an unused let binding whose name is not prefixed with an underscore
;;;   DRG-W5002  a private def-fn that no other definition references
;;;
;;; Nothing here depends on hash iteration order, time, locale, or the host file system:
;;; every check walks the canonical AST in source order, the naming convention reserves
;;; the leading underscore, and the result is passed through sort-diagnostics so two runs
;;; over the same input produce byte-identical output. A Core IR (ir-module ...) unit is
;;; never an error: it simply has no surface module form to check.

;;; -------------------------------------------------------------------------------------
;;; AST helpers
;;; -------------------------------------------------------------------------------------

(defun lint-head-name (node)
  "The head symbol name of the list NODE, or NIL when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun lint-underscore-prefixed-p (name)
  "True when NAME begins with an underscore, the unused binding convention."
  (and (stringp name)
       (> (length name) 0)
       (char= (char name 0) #\_)))

;;; -------------------------------------------------------------------------------------
;;; Symbol reference collection
;;; -------------------------------------------------------------------------------------

(defun lint-clause-init-exprs (clause)
  "The init expression nodes of the binding CLAUSE.
A binding clause is (name type init), so its name and its type annotation are skipped.
The shorter (name init) spelling accepted by the lowerer keeps its second element."
  (if (not (node-list-p clause))
      '()
      (let ((kids (node-children clause)))
        (if (= (length kids) 2) (cdr kids) (cddr kids)))))

(defun lint-walk-names (node names)
  "NAMES plus every symbol name the subtree of NODE references.
The binding names and type annotations of a nested surface let are skipped, because a
binding introduces a name instead of using one; its init expressions and its body are
still walked."
  (labels ((walk-clauses (clauses acc)
             (let ((result acc))
               (dolist (clause clauses result)
                 (dolist (expr (lint-clause-init-exprs clause))
                   (setf result (walk expr result))))))
           (walk (node acc)
             (cond
               ((null node) acc)
               ((not (node-list-p node))
                (let ((name (node-symbol-name node)))
                  (if name (adjoin name acc :test #'string=) acc)))
               ((and (equal "let" (lint-head-name node))
                     (node-list-p (second (node-children node))))
                (let ((result (walk-clauses
                               (node-children (second (node-children node)))
                               acc)))
                  (dolist (body (cddr (node-children node)) result)
                    (setf result (walk body result)))))
               (t
                (let ((result acc))
                  (dolist (kid (node-children node) result)
                    (setf result (walk kid result))))))))
    (walk node names)))

(defun lint-clause-init-names (clause names)
  "NAMES plus every symbol name the init expression of binding CLAUSE references."
  (let ((acc names))
    (dolist (expr (lint-clause-init-exprs clause) acc)
      (setf acc (lint-walk-names expr acc)))))

;;; -------------------------------------------------------------------------------------
;;; Diagnostic constructors
;;; -------------------------------------------------------------------------------------

(defun lint-warning (code span expected found message repair-hint)
  "One warning diagnostic of the lint stage."
  (make-diagnostic :severity :warning
                   :code code
                   :stage "lint"
                   :span span
                   :expected expected
                   :found found
                   :message message
                   :repair-hint repair-hint))

(defun lint-unused-binding-diagnostic (name-node name)
  "The DRG-W5001 record for the unused let binding NAME under NAME-NODE."
  (lint-warning "DRG-W5001"
                (and name-node (ast-node-span name-node))
                "a binding referenced by the body"
                name
                (format nil "The let binding ~A is never used." name)
                (format nil "remove the binding or rename it _~A" name)))

(defun lint-unused-function-diagnostic (name-node name)
  "The DRG-W5002 record for the unused private function NAME under NAME-NODE."
  (lint-warning "DRG-W5002"
                (and name-node (ast-node-span name-node))
                "a function that is exported or referenced"
                name
                (format nil "The private function ~A is never referenced." name)
                (format nil "export ~A, call it, or rename it _~A" name name)))

;;; -------------------------------------------------------------------------------------
;;; Unused let bindings, DRG-W5001
;;; -------------------------------------------------------------------------------------

(defun lint-let-diagnostics (node)
  "The DRG-W5001 records of one surface let form NODE.
A binding is reported when its name carries no leading underscore and no reference to it
appears in the body of the let or in the init expression of a later binding of the same
let. The clauses are scanned from last to first, so the later init expressions known at
each step are exactly the ones that may still read the binding."
  (let* ((kids (node-children node))
         (clauses-node (second kids))
         (clauses (if (node-list-p clauses-node) (node-children clauses-node) '()))
         (later (let ((acc '()))
                  (dolist (body (cddr kids) acc)
                    (setf acc (lint-walk-names body acc)))))
         (found '()))
    (dolist (clause (reverse clauses))
      (let* ((parts (if (node-list-p clause) (node-children clause) '()))
             (name-node (first parts))
             (name (node-symbol-name name-node)))
        (when (and name
                   (not (lint-underscore-prefixed-p name))
                   (not (member name later :test #'string=)))
          (push (lint-unused-binding-diagnostic name-node name) found)))
      (setf later (lint-clause-init-names clause later)))
    (nreverse found)))

(defun lint-let-diagnostics-in (node)
  "Every DRG-W5001 record in the subtree of NODE."
  (if (not (node-list-p node))
      '()
      (append (when (and (equal "let" (lint-head-name node))
                         (node-list-p (second (node-children node))))
                (lint-let-diagnostics node))
              (loop for kid in (node-children node)
                    append (lint-let-diagnostics-in kid)))))

;;; -------------------------------------------------------------------------------------
;;; Unused private functions, DRG-W5002
;;; -------------------------------------------------------------------------------------

(defun lint-module-members (module)
  "The members of the surface (module ...) form MODULE."
  (cddr (node-children module)))

(defun lint-exported-names (members)
  "The names the (exports ...) member of MEMBERS exports."
  (let ((names '()))
    (dolist (member members names)
      (when (equal "exports" (lint-head-name member))
        (dolist (entry (cdr (node-children member)))
          (let* ((entry-node (if (node-list-p entry)
                                 (first (node-children entry))
                                 entry))
                 (name (node-symbol-name entry-node)))
            (when name (setf names (adjoin name names :test #'string=)))))))))

(defun lint-def-fn-members (members)
  "The (def-fn ...) members of MEMBERS, in source order."
  (remove-if-not (lambda (member) (equal "def-fn" (lint-head-name member))) members))

(defun lint-reference-member-p (member)
  "True when MEMBER is a definition whose body may reference a private function."
  (not (null (member (lint-head-name member)
                     '("def-fn" "def-test" "def-global")
                     :test #'string=))))

(defun lint-member-reference-names (member)
  "The symbol names the body of MEMBER references.
The declared name of a def-fn, def-test, or def-global member is skipped, so a function
that only calls itself is not counted as referenced."
  (let ((acc '()))
    (dolist (kid (if (lint-reference-member-p member)
                     (cddr (node-children member))
                     (cdr (node-children member)))
               acc)
      (setf acc (lint-walk-names kid acc)))))

(defun lint-referenced-elsewhere-p (name body-members own)
  "True when NAME is referenced by a member of BODY-MEMBERS other than OWN."
  (not (null (some (lambda (other)
                     (and (not (eq other own))
                          (member name (lint-member-reference-names other) :test #'string=)))
                   body-members))))

(defun lint-unused-def-fn-diagnostics (module)
  "The DRG-W5002 records of the surface module MODULE."
  (let* ((members (lint-module-members module))
         (exports (lint-exported-names members))
         (body-members (remove-if-not #'lint-reference-member-p members))
         (found '()))
    (dolist (member (lint-def-fn-members members) (nreverse found))
      (let* ((name-node (second (node-children member)))
             (name (node-symbol-name name-node)))
        (when (and name
                   (not (lint-underscore-prefixed-p name))
                   (not (member name exports :test #'string=))
                   (not (lint-referenced-elsewhere-p name body-members member)))
          (push (lint-unused-function-diagnostic name-node name) found))))))

;;; -------------------------------------------------------------------------------------
;;; Entry points
;;; -------------------------------------------------------------------------------------

(defun lint-module-diagnostics (node)
  "Every lint record of one top level form NODE, or NIL when it is not a module."
  (if (equal "module" (lint-head-name node))
      (append (lint-let-diagnostics-in node)
              (lint-unused-def-fn-diagnostics node))
      '()))

(defun lint-source (source &key (file "<input>"))
  "The sorted lint diagnostics of the Drogen SOURCE text.
The reader is the only part allowed to reject a unit: when it reported anything, those
diagnostics are returned unchanged. Otherwise every (module ...) form is checked for
unused let bindings (DRG-W5001) and unused private functions (DRG-W5002). A Core IR
(ir-module ...) form carries nothing to check and is never an error. FILE names the unit
in every span."
  (multiple-value-bind (nodes diagnostics) (read-source source :file file)
    (if diagnostics
        diagnostics
        (sort-diagnostics
         (loop for node in nodes append (lint-module-diagnostics node))))))

(defun lint-clean-p (diagnostics)
  "True when DIAGNOSTICS holds no record of severity error."
  (null (some (lambda (diag) (eq (diagnostic-severity diag) :error)) diagnostics)))

(defun lint-file (path)
  "Lint the source file PATH. Returns (values diagnostics ok-p).
OK-P is true when no record of severity error was reported, so a unit that only carries
warnings is still a successful lint."
  (let ((diagnostics (lint-source (uiop:read-file-string path :external-format :utf-8)
                                  :file (namestring path))))
    (values diagnostics (lint-clean-p diagnostics))))

(defun lint-directory-files (directory)
  "Every .drg file under DIRECTORY, recursively, as path strings sorted byte-wise."
  (let ((files '()))
    (labels ((walk (dir)
               (dolist (file (uiop:directory-files dir))
                 (when (equal "drg" (pathname-type file))
                   (push file files)))
               (dolist (sub (uiop:subdirectories dir))
                 (walk sub))))
      (walk directory))
    (sort (mapcar #'namestring files) #'string<)))

(defun lint-path (path)
  "Lint one source file, or every .drg file under one directory.
Returns (values diagnostics ok-p): the diagnostics of every linted file, concatenated and
sorted, and a flag that is true when no file reported a record of severity error."
  (let ((files (if (uiop:directory-exists-p path)
                   (lint-directory-files path)
                   (list path)))
        (diagnostics '())
        (ok t))
    (dolist (file files)
      (multiple-value-bind (file-diagnostics file-ok) (lint-file file)
        (setf diagnostics (append diagnostics file-diagnostics))
        (unless file-ok (setf ok nil))))
    (values (sort-diagnostics diagnostics) ok)))
