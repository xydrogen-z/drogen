;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic Markdown documentation generator (#196, stage 2).
;;;
;;; The generator reads one surface source unit with the canonical reader and renders one
;;; Markdown file per (module ...) form. Every list it walks is a canonical AST in source
;;; order, every exported item is sorted alphabetically by name, and nothing depends on
;;; hash iteration order, time, locale, or the host file system layout, so two runs over
;;; the same input produce byte-identical files.
;;;
;;; A unit the reader rejects contributes nothing: the reader diagnostics are returned
;;; unchanged instead, so the driver can report them with exit code 1.

;;; -------------------------------------------------------------------------------------
;;; Node text
;;; -------------------------------------------------------------------------------------

(defun doc-head-name (node)
  "The head symbol name of the list form NODE, or NIL when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun doc-atom-text (node)
  "The deterministic text of one non symbol AST leaf NODE."
  (case (ast-node-kind node)
    (:string (ast-node-value node))
    (:int (format nil "~D" (getf (ast-node-value node) :value)))
    (:float (getf (ast-node-value node) :raw))
    (:bool (if (ast-node-value node) "#t" "#f"))
    (:keyword (format nil ":~A" (ast-node-value node)))
    (t "")))

(defun doc-node-text (node)
  "The deterministic text of one surface AST node NODE."
  (cond
    ((null node) "")
    ((node-list-p node)
     (let ((bracketed (eq (ast-node-kind node) :bracket-list)))
       (format nil "~A~{~A~^ ~}~A"
               (if bracketed "[" "(")
               (mapcar #'doc-node-text (node-children node))
               (if bracketed "]" ")"))))
    ((node-symbol-name node))
    (t (doc-atom-text node))))

(defun doc-type-text (node)
  "The deterministic text of the type annotation NODE."
  (doc-node-text node))

(defun doc-token-index (children name)
  "The index of the first child of CHILDREN that is the symbol NAME, or NIL."
  (loop for rest on children
        for index from 0
        when (equal name (node-symbol-name (first rest)))
          do (return index)))

;;; -------------------------------------------------------------------------------------
;;; Signatures
;;; -------------------------------------------------------------------------------------

(defun doc-param-texts (params-node)
  "The parameter text of every parameter of the list node PARAMS-NODE."
  (loop for param in (if (node-list-p params-node) (node-children params-node) '())
        collect (if (node-list-p param)
                    (format nil "~{~A~^ ~}"
                            (mapcar #'doc-node-text (node-children param)))
                    (doc-node-text param))))

(defun doc-signature-parts (member)
  "The (values name params ret effects) of the def-fn or def-extern MEMBER.
NAME, PARAMS, RET, and EFFECTS are deterministic strings; PARAMS already carries its
parentheses, and EFFECTS its effect list parentheses. A missing piece becomes an empty
string, so a malformed member still documents without signalling."
  (let* ((kids (cdr (node-children member)))
         (arrow (doc-token-index kids "->"))
         (bang (doc-token-index kids "!"))
         (name (doc-node-text (first kids)))
         (params-node (if (and arrow (> arrow 0)) (nth (1- arrow) kids) nil))
         (ret-node (if arrow (nth (1+ arrow) kids) nil))
         (effects-node (if (and bang (< (1+ bang) (length kids)))
                           (nth (1+ bang) kids)
                           nil)))
    (values name
            (format nil "(~{~A~^, ~})" (doc-param-texts params-node))
            (doc-type-text ret-node)
            (if effects-node (doc-node-text effects-node) "()"))))

(defun doc-fn-signature (member)
  "The Markdown signature of the def-fn or def-extern MEMBER."
  (multiple-value-bind (name params ret effects) (doc-signature-parts member)
    (format nil "~A~A -> ~A ! ~A" name params ret effects)))

(defun doc-c-symbol (member)
  "The C symbol of the def-extern MEMBER: its trailing string child, or the empty string."
  (let* ((children (node-children member))
         (last (car (last children))))
    (if (and last (eq (ast-node-kind last) :string))
        (ast-node-value last)
        "")))

;;; -------------------------------------------------------------------------------------
;;; Member renderings
;;; -------------------------------------------------------------------------------------

(defun doc-field-texts (member)
  "The field or variant texts of the def-struct or def-enum MEMBER."
  (loop for child in (cddr (node-children member))
        when (node-list-p child)
          collect (format nil "~{~A~^ ~}"
                          (mapcar #'doc-node-text (node-children child)))))

(defun doc-member-heading (kind member)
  "The Markdown bullet of the exported MEMBER of KIND."
  (let ((name (doc-node-text (second (node-children member)))))
    (cond
      ((member kind '("def-fn" "def-extern") :test #'string=)
       (if (string= kind "def-extern")
           (format nil "- `~A` (extern, C symbol `~A`)"
                   (doc-fn-signature member)
                   (doc-c-symbol member))
           (format nil "- `~A`" (doc-fn-signature member))))
      ((string= kind "def-struct")
       (format nil "- struct `~A`: ~{~A~^, ~}"
               name
               (doc-field-texts member)))
      ((string= kind "def-array")
       (let* ((kids (node-children member))
              (element (doc-type-text (third kids)))
              (length (doc-node-text (fourth kids))))
         (format nil "- array `~A`: `~A` elements of `~A`"
                 name length element)))
      ((string= kind "def-enum")
       (format nil "- enum `~A`: ~{~A~^, ~}"
               name
               (doc-field-texts member)))
      ((string= kind "def-const")
       (format nil "- const `~A`: `~A`"
               name
               (doc-type-text (third (node-children member)))))
      ((string= kind "def-global")
       (format nil "- global `~A`: `~A`"
               name
               (doc-type-text (third (node-children member)))))
      (t nil))))

;;; -------------------------------------------------------------------------------------
;;; Module rendering
;;; -------------------------------------------------------------------------------------

(defun doc-module-members (module)
  "The members of the surface (module ...) form MODULE."
  (cddr (node-children module)))

(defun doc-module-name (module)
  "The name of the surface (module ...) form MODULE."
  (or (node-symbol-name (second (node-children module))) "module"))

(defun doc-module-version (members)
  "The version member text of MEMBERS, or the empty string when there is none.
The version string of a (version \"...\") member keeps its quotes, so the Markdown line
reads exactly like the source form."
  (let* ((version-node (find-if (lambda (member) (equal "version" (doc-head-name member)))
                                members))
         (value-node (and version-node (second (node-children version-node)))))
    (cond
      ((null value-node) "")
      ((eq (ast-node-kind value-node) :string)
       (format nil "(version \"~A\")" (ast-node-value value-node)))
      (t (format nil "(version ~A)" (doc-node-text value-node))))))

(defun doc-export-names (members)
  "The sorted export names of the (exports ...) members of MEMBERS."
  (let ((names '()))
    (dolist (member members)
      (when (equal "exports" (doc-head-name member))
        (dolist (entry (cdr (node-children member)))
          (let* ((entry-node (if (node-list-p entry)
                                 (first (node-children entry))
                                 entry))
                 (name (node-symbol-name entry-node)))
            (when name
              (push name names))))))
    (sort (remove-duplicates names :test #'string=) #'string<)))

(defun doc-member-by-name (members name)
  "The first definition member of MEMBERS whose declared name is NAME."
  (find-if (lambda (member)
             (and (member (doc-head-name member)
                          '("def-fn" "def-extern" "def-struct" "def-array"
                            "def-enum" "def-const" "def-global")
                          :test #'string=)
                  (> (length (node-children member)) 1)
                  (equal name (node-symbol-name (second (node-children member))))))
           members))

(defun doc-module-markdown (module)
  "The deterministic Markdown text of the surface (module ...) form MODULE."
  (let* ((members (doc-module-members module))
         (name (doc-module-name module))
         (version (doc-module-version members))
         (exports (doc-export-names members))
         (lines '()))
    (push (format nil "# Module ~A" name) lines)
    (when (> (length version) 0)
      (push "" lines)
      (push version lines))
    (push "" lines)
    (push "## Exports" lines)
    (push "" lines)
    (let ((emitted nil))
      (dolist (export exports)
        (let* ((member (doc-member-by-name members export))
               (kind (and member (doc-head-name member)))
               (line (and member (doc-member-heading kind member))))
          (when line
            (push line lines)
            (setf emitted t))))
      (unless emitted
        (push "- (none)" lines)))
    (format nil "~{~A~%~}" (reverse lines))))

(defun doc-modules-markdown (modules)
  "The concatenated Markdown of every surface module of MODULES, in source order."
  (with-output-to-string (stream)
    (let ((first-p t))
      (dolist (module modules)
        (unless first-p (terpri stream))
        (setf first-p nil)
        (write-string (doc-module-markdown module) stream)))))

;;; -------------------------------------------------------------------------------------
;;; Entry points
;;; -------------------------------------------------------------------------------------

(defun doc-source-modules (source file)
  "The (values modules diagnostics) of the Drogen SOURCE text.
MODULES holds every surface (module ...) form in source order, or NIL when the reader
reported any diagnostic in DIAGNOSTICS."
  (multiple-value-bind (nodes diagnostics) (read-source source :file file)
    (if diagnostics
        (values nil diagnostics)
        (values (remove-if-not (lambda (node) (equal "module" (doc-head-name node)))
                               nodes)
                nil))))

(defun doc-source-markdown (source &key (file "<input>"))
  "The deterministic Markdown documentation of every module in SOURCE.
Returns (values markdown-string diagnostics): the concatenated Markdown of each
(module ...) form in source order, and NIL when the reader accepted the unit. When the
reader reported anything, the Markdown is NIL and the diagnostics are returned unchanged.
FILE names the unit in every span."
  (multiple-value-bind (modules diagnostics) (doc-source-modules source file)
    (if diagnostics
        (values nil diagnostics)
        (values (doc-modules-markdown modules) nil))))

(defun doc-file-name (module-name)
  "The output file name of the module named MODULE-NAME.
A module name may carry a slash or a colon, so every character that would escape the
output directory or name an unsupported file becomes a hyphen."
  (let ((sanitized (map 'string
                        (lambda (ch)
                          (if (find ch "/\\:.*?\"<>|")
                              #\- ch))
                        module-name)))
    (format nil "~A.md" sanitized)))

(defun doc-input-files (input-path)
  "The sorted .drg input files of INPUT-PATH: one file, or a recursive directory walk."
  (if (uiop:directory-exists-p input-path)
      (lint-directory-files input-path)
      (list input-path)))

(defun doc-write-file (path text)
  "Write TEXT to PATH as UTF-8 and return PATH."
  (ensure-directories-exist path)
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun doc-index-markdown (entries)
  "The index Markdown of ENTRIES, a sorted list of (module-name . file-name)."
  (with-output-to-string (stream)
    (write-string "# Drogen module documentation" stream)
    (terpri stream)
    (terpri stream)
    (dolist (entry entries)
      (format stream "- [~A](~A)~%" (car entry) (cdr entry)))))

(defun generate-docs (input-path output-dir)
  "Generate deterministic Markdown documentation for INPUT-PATH under OUTPUT-DIR.
INPUT-PATH is one .drg file or a directory that is walked recursively for .drg files. One
<module-name>.md is written per module, plus an index.md that links every generated
module file in sorted module name order. Returns (values written-files diagnostics): the
sorted path strings of every file written, and the reader diagnostics of every unit the
reader rejected."
  (let ((files (doc-input-files input-path))
        (directory (uiop:ensure-directory-pathname output-dir))
        (entries '())
        (written '())
        (diagnostics '()))
    (ensure-directories-exist directory)
    (dolist (file files)
      (let ((source (uiop:read-file-string file :external-format :utf-8)))
        (multiple-value-bind (modules file-diagnostics)
            (doc-source-modules source (namestring file))
          (if file-diagnostics
              (setf diagnostics (append diagnostics file-diagnostics))
              (dolist (module modules)
                (let* ((name (doc-module-name module))
                       (file-name (doc-file-name name))
                       (path (merge-pathnames file-name directory)))
                  (doc-write-file path (doc-module-markdown module))
                  (push (cons name file-name) entries)
                  (push (namestring path) written)))))))
    (let* ((sorted-entries (sort (remove-duplicates entries :key #'car :test #'string=)
                                 #'string< :key #'car))
           (index-path (merge-pathnames "index.md" directory)))
      (doc-write-file index-path (doc-index-markdown sorted-entries))
      (push (namestring index-path) written))
    (values (sort (remove-duplicates written :test #'string=) #'string<)
            (sort-diagnostics diagnostics))))
