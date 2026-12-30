;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Content addressed package manifest and lockfile verification (#102).
;;;
;;; This module reads the two package documents specified by docs/PACKAGES.md:
;;;
;;;   drogen.pkg.drg  the package manifest: name, version, entrypoints, dependencies
;;;   drogen.lock     the lockfile: the digest of every entrypoint and dependency
;;;
;;; Both documents are canonical S-expressions read by the same reader as Drogen source,
;;; so a manifest never needs a second grammar. Every digest is the SHA-256 of the raw
;;; bytes of a file, or of the canonical listing of a directory, computed by the SHA-256
;;; implementation of src/query.lisp. Nothing here depends on hash table order, locale,
;;; time, or the order the host file system reports directory entries in: listings are
;;; sorted by relative path before they are hashed, so the digest of one tree is
;;; byte-identical on every host.
;;;
;;; Public entry points:
;;;
;;;   verify-package      verify a package directory against its manifest and lockfile
;;;   pkg-package-digest  the canonical digest of the declared entrypoints and deps
;;;
;;; Diagnostics carry stage "pkg" and the DRG-E5xxx codes registered in
;;; docs/DIAGNOSTICS.md section 4.5:
;;;
;;;   DRG-E5001  missing-manifest       drogen.pkg.drg is absent or unreadable
;;;   DRG-E5002  malformed-manifest     the manifest is not the canonical (pkg ...) form
;;;   DRG-E5003  missing-lockfile       drogen.lock is absent or unreadable
;;;   DRG-E5004  malformed-lockfile     the lockfile is not the canonical (lock ...) form
;;;   DRG-E5005  unsafe-package-path    a declared path is absolute or escapes the root
;;;   DRG-E5006  missing-package-file   a declared entrypoint or dependency is absent
;;;   DRG-E5007  hash-mismatch          a digest differs from the recorded digest
;;;   DRG-E5008  stale-lockfile         the lockfile does not describe this manifest

;;; -------------------------------------------------------------------------------------
;;; Document names and diagnostic helpers
;;; -------------------------------------------------------------------------------------

(defparameter *pkg-manifest-file* "drogen.pkg.drg"
  "The fixed file name of a package manifest inside a package root.")

(defparameter *pkg-lock-file* "drogen.lock"
  "The fixed file name of a lockfile inside a package root.")

(defparameter *pkg-digest-prefix* "sha256:"
  "The algorithm prefix every recorded digest carries.")

(defparameter *pkg-hex-digits* "0123456789abcdef"
  "The lower case hexadecimal alphabet a recorded digest uses.")

(defparameter *pkg-dep-key-prefix* "dep/"
  "The key prefix a dependency digest carries inside the package digest listing, so a
dependency name never collides with a relative file path.")

(defun pkg-diagnostic (code file span expected found message repair-hint)
  "One packaging diagnostic. FILE names the document the record points at: the manifest,
the lockfile, or a package relative path."
  (make-diagnostic :severity :error
                   :code code
                   :stage "pkg"
                   :span (or span (make-span file 0 0 1 1 1 1))
                   :expected expected
                   :found found
                   :message message
                   :repair-hint repair-hint))

(defun pkg-shape-error (code file node expected message)
  "The record with CODE reporting NODE as a malformed member of the form EXPECTED.
The repair hint always points at the canonical shape documented in docs/PACKAGES.md."
  (pkg-diagnostic code file
                  (and node (ast-node-span node))
                  expected
                  (if node (print-node node) "")
                  message
                  "rewrite the form in the canonical shape of docs/PACKAGES.md"))

;;; -------------------------------------------------------------------------------------
;;; Digests
;;; -------------------------------------------------------------------------------------

(defun pkg-digest-string-p (text)
  "True when TEXT is a canonical recorded digest: the prefix sha256: followed by sixty
four lower case hexadecimal digits."
  (and (stringp text)
       (let ((prefix (length *pkg-digest-prefix*)))
         (and (> (length text) prefix)
              (string= *pkg-digest-prefix* (subseq text 0 prefix))
              (let ((hex (subseq text prefix)))
                (and (= (length hex) 64)
                     (every (lambda (ch) (not (null (find ch *pkg-hex-digits*)))) hex)))))))

(defun pkg-file-octets (path)
  "The raw octets of the file PATH as a list, or NIL when PATH cannot be read.
The bytes are taken exactly as they are stored: no newline normalization and no encoding
conversion happens before the digest is computed, and the digest of one file is
therefore the same on every host."
  (handler-case
      (with-open-file (stream path
                              :direction :input
                              :element-type '(unsigned-byte 8)
                              :if-does-not-exist nil)
        (when stream
          (let ((bytes (make-array (file-length stream)
                                   :element-type '(unsigned-byte 8))))
            (read-sequence bytes stream)
            (coerce bytes 'list))))
    (error () nil)))

(defun pkg-file-digest (path)
  "The canonical digest of the file PATH, or NIL when PATH cannot be read."
  (let ((octets (pkg-file-octets path)))
    (when octets
      (concatenate 'string *pkg-digest-prefix* (query-sha256-octets-hex octets)))))

(defun pkg-slash-text (text)
  "TEXT with every backslash replaced by a forward slash, so a relative path spelling is
identical on every host."
  (map 'string (lambda (ch) (if (char= ch #\\) #\/ ch)) text))

(defun pkg-relative-path (base file)
  "The path of FILE relative to the directory namestring BASE, with / separators."
  (let ((base (pkg-slash-text base))
        (name (pkg-slash-text file)))
    (if (and (>= (length name) (length base))
             (string= base (subseq name 0 (length base))))
        (subseq name (length base))
        name)))

(defun pkg-directory-p (path)
  "True when PATH names an existing directory."
  (let ((truename (ignore-errors (probe-file path))))
    (and truename
         (null (pathname-name truename))
         (null (pathname-type truename)))))

(defun pkg-directory-entries (directory)
  "Every regular file below DIRECTORY as a list of (relative-path . truename) sorted by
relative path in ascending byte order, so the result never depends on the order the host
file system reports."
  (let* ((root (pkg-root-pathname directory))
         (base (namestring root))
         (entries '()))
    (labels ((walk (directory)
               (dolist (file (uiop:directory-files directory))
                 (push (cons (pkg-relative-path base (namestring file)) file) entries))
               (dolist (sub (uiop:subdirectories directory))
                 (walk sub))))
      (walk root))
    (sort entries (lambda (a b) (string< (car a) (car b))))))

(defun pkg-digest-listing (entries)
  "The canonical digest of the (key . digest) ENTRIES.
The entries are sorted by key in ascending byte order and joined into one line per entry
holding the key, one space, the digest, and a line feed; the digest is the SHA-256 of
that text. Sorting happens here, so the insertion order of the caller never reaches the
digest."
  (let ((lines (sort (copy-list entries)
                     (lambda (a b) (string< (car a) (car b))))))
    (concatenate 'string
                 *pkg-digest-prefix*
                 (query-sha256-hex
                  (with-output-to-string (out)
                    (dolist (entry lines)
                      (write-string (car entry) out)
                      (write-char #\Space out)
                      (write-string (cdr entry) out)
                      (terpri out)))))))

(defun pkg-directory-digest (directory)
  "The canonical digest of the whole directory DIRECTORY, or NIL when DIRECTORY does not
exist. Every file below it contributes its relative path and its own digest to the
listing digest, so renaming, adding, removing, or editing any file changes the digest."
  (when (pkg-directory-p directory)
    (let ((pairs '())
          (missing nil))
      (dolist (entry (pkg-directory-entries directory))
        (let ((digest (pkg-file-digest (cdr entry))))
          (if digest
              (push (cons (car entry) digest) pairs)
              (setf missing t))))
      (unless missing
        (pkg-digest-listing pairs)))))

;;; -------------------------------------------------------------------------------------
;;; Package paths
;;; -------------------------------------------------------------------------------------

(defun pkg-root-pathname (directory)
  "The absolute directory pathname of DIRECTORY, with a trailing separator so that a
relative package path merged onto it lands inside the package root."
  (let* ((raw (if (pathnamep directory) directory (pathname directory)))
         (truename (ignore-errors (probe-file raw))))
    (uiop:ensure-directory-pathname (or truename raw))))

(defun pkg-path-segments (text)
  "The segments of TEXT split at every forward slash, in order."
  (let ((segments '())
        (start 0))
    (loop for index from 0 below (length text)
          when (char= (char text index) #\/)
            do (push (subseq text start index) segments)
               (setf start (1+ index)))
    (push (subseq text start) segments)
    (nreverse segments)))

(defun pkg-safe-relative-path-p (text)
  "True when TEXT is a relative package path that cannot escape the package root: it is a
non-empty string holding no backslash, no colon, no leading or trailing slash, and no
empty, dot, or dot-dot segment."
  (and (stringp text)
       (> (length text) 0)
       (null (find #\\ text))
       (null (find #\: text))
       (not (char= (char text 0) #\/))
       (not (char= (char text (1- (length text))) #\/))
       (every (lambda (segment)
                (and (> (length segment) 0)
                     (not (string= segment "."))
                     (not (string= segment ".."))))
              (pkg-path-segments text))))

(defun pkg-ascii-character-p (ch)
  "True when CH is an ASCII letter or digit."
  (or (char<= #\a ch #\z) (char<= #\A ch #\Z) (char<= #\0 ch #\9)))

(defun pkg-name-p (text)
  "True when TEXT is a valid package or dependency name: one or more ASCII letters,
digits, dots, underscores, or hyphens."
  (and (stringp text)
       (> (length text) 0)
       (every (lambda (ch) (or (pkg-ascii-character-p ch)
                               (find ch "._-")))
              text)))

(defun pkg-version-p (text)
  "True when TEXT is a valid version: one or more ASCII letters, digits, dots, plus
signs, or hyphens."
  (and (stringp text)
       (> (length text) 0)
       (every (lambda (ch) (or (pkg-ascii-character-p ch)
                               (find ch ".+-")))
              text)))

;;; -------------------------------------------------------------------------------------
;;; Canonical records
;;; -------------------------------------------------------------------------------------

(defstruct (pkg-dep (:constructor make-pkg-dep (&key name kind path git rev digest)))
  "One dependency declaration. KIND is :path for a local path dependency and :git for a
git dependency; DIGEST is filled by a lockfile entry only."
  name
  (kind :path)
  path
  git
  rev
  digest)

(defstruct (pkg-manifest (:constructor make-pkg-manifest (&key name version entries deps)))
  "The validated manifest of one package. ENTRIES holds the sorted entrypoint paths and
DEPS the dependency declarations sorted by name."
  name
  version
  entries
  deps)

(defstruct (pkg-lock (:constructor make-pkg-lock (&key name version digest files deps)))
  "The validated lockfile of one package. FILES is an alist of (path . digest) sorted by
path, DEPS the dependency records sorted by name."
  name
  version
  digest
  files
  deps)

;;; -------------------------------------------------------------------------------------
;;; AST helpers
;;; -------------------------------------------------------------------------------------

(defun pkg-head (node)
  "The head symbol name of the list NODE, or NIL when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun pkg-string-value (node)
  "The text of NODE when NODE is a string literal, or NIL."
  (and node
       (eq (ast-node-kind node) :string)
       (stringp (ast-node-value node))
       (ast-node-value node)))

(defun pkg-member-string (code file member expected)
  "The single string value of the member MEMBER, or NIL when MEMBER does not hold
exactly one string literal. Returns (values value diagnostics)."
  (let ((values (rest (node-children member))))
    (if (and (= (length values) 1) (pkg-string-value (first values)))
        (values (pkg-string-value (first values)) nil)
        (values nil
                (list (pkg-shape-error
                       code file member expected
                       (format nil "The member ~A must hold exactly one string literal."
                               (pkg-head member))))))))

(defun pkg-member-pairs (code file form allowed)
  "The (key . string) alist of the members of FORM, whose heads must all be in the list
ALLOWED, appear at most once, and hold exactly one string literal.
Returns (values pairs diagnostics), where diagnostics holds one record of CODE for every
member that was rejected."
  (let ((pairs '())
        (diagnostics '()))
    (dolist (child (rest (node-children form)))
      (let ((head (pkg-head child)))
        (cond
          ((null head)
           (push (pkg-shape-error
                  code file child
                  (format nil "a member headed by one of ~{~A~^, ~}" allowed)
                  "Every member of this form must be a list headed by a symbol.")
                 diagnostics))
          ((not (member head allowed :test #'string=))
           (push (pkg-diagnostic
                  code file (ast-node-span child)
                  (format nil "a member headed by one of ~{~A~^, ~}" allowed)
                  head
                  (format nil "The member ~A is not part of this form." head)
                  "keep only the documented members")
                 diagnostics))
          ((assoc head pairs :test #'string=)
           (push (pkg-diagnostic
                  code file (ast-node-span child)
                  "one member per key"
                  head
                  (format nil "The member ~A appears more than once." head)
                  "keep exactly one of them")
                 diagnostics))
          (t
           (multiple-value-bind (value more)
               (pkg-member-string code file child (format nil "(~A \"<text>\")" head))
             (setf diagnostics (append more diagnostics))
             (when value (push (cons head value) pairs)))))))
    (values pairs diagnostics)))

(defun pkg-revision-p (text)
  "True when TEXT is a git revision spelled as forty or sixty four lower case hexadecimal
digits, the SHA-1 and SHA-256 object name lengths."
  (and (stringp text)
       (or (= (length text) 40) (= (length text) 64))
       (every (lambda (ch) (not (null (find ch *pkg-hex-digits*)))) text)))

(defun pkg-require-string (code file span value valid-p expected what)
  "VALUE when it satisfies the predicate VALID-P, or NIL with a record of CODE.
EXPECTED names the canonical shape of the value and WHAT names the member in prose.
Returns (values value diagnostics)."
  (cond
    ((null value)
     (values nil
             (list (pkg-diagnostic code file span expected
                                   (format nil "no ~A member" what)
                                   (format nil "The record declares no ~A." what)
                                   "add the missing member"))))
    ((not (funcall valid-p value))
     (values nil
             (list (pkg-diagnostic code file span expected value
                                   (format nil "The ~A is not in the canonical shape." what)
                                   "rewrite it in the canonical shape of docs/PACKAGES.md"))))
    (t (values value nil))))

;;; -------------------------------------------------------------------------------------
;;; Dependencies
;;; -------------------------------------------------------------------------------------

(defun pkg-parse-dep-form (form code file require-digest)
  "The dependency record of the (dep ...) FORM together with the diagnostics of every
rejected member. Returns (values dep diagnostics), where dep is NIL when FORM is invalid.

A dependency is either a local path dependency (dep (name \"x\") (path \"p\")) or a git
dependency (dep (name \"x\") (git \"url\") (rev \"<revision>\")). When REQUIRE-DIGEST is
true, as it is inside a lockfile, a canonical (digest \"sha256:...\") member is required
as well."
  (let* ((allowed (if require-digest
                      '("name" "path" "git" "rev" "digest")
                      '("name" "path" "git" "rev")))
         (span (ast-node-span form)))
    (multiple-value-bind (pairs diagnostics) (pkg-member-pairs code file form allowed)
      (let ((name (cdr (assoc "name" pairs :test #'string=)))
            (path (cdr (assoc "path" pairs :test #'string=)))
            (git (cdr (assoc "git" pairs :test #'string=)))
            (rev (cdr (assoc "rev" pairs :test #'string=)))
            (digest (cdr (assoc "digest" pairs :test #'string=))))
        (flet ((fail (diag-code expected found message)
                 (push (pkg-diagnostic
                        diag-code file span expected found message
                        "rewrite the dependency in the canonical shape of docs/PACKAGES.md")
                       diagnostics)))
          (cond
            ((null name)
             (fail code "a (name \"<text>\") member" (print-node form)
                   "A dependency declaration must name the dependency")
             (values nil diagnostics))
            ((not (pkg-name-p name))
             (fail code "a name of ASCII letters, digits, dots, underscores, or hyphens" name
                   "The dependency name is not a valid package name")
             (values nil diagnostics))
            ((and path (or git rev))
             (fail code "either a (path ...) member or a (git ...) member" (print-node form)
                   "A dependency is either a local path or a git dependency, never both")
             (values nil diagnostics))
            ((and (null path) (or (null git) (null rev)))
             (fail code "a (path ...) member, or a (git ...) and a (rev ...) pair"
                   (print-node form)
                   "A dependency declares one local path, or a git url with a revision")
             (values nil diagnostics))
            ((and path (not (pkg-safe-relative-path-p path)))
             (fail "DRG-E5005" "a relative path inside the package root" path
                   "A dependency path must stay inside the package root")
             (values nil diagnostics))
            ((and rev (not (pkg-revision-p rev)))
             (fail code "a revision of 40 or 64 lower case hexadecimal digits" rev
                   "The git revision is not a full object name")
             (values nil diagnostics))
            ((and require-digest (null digest))
             (fail code "a (digest \"sha256:...\") member" (print-node form)
                   "Every lockfile dependency records the digest of its content")
             (values nil diagnostics))
            ((and digest (not (pkg-digest-string-p digest)))
             (fail code "a digest of the form sha256:<64 lower case hex digits>" digest
                   "The recorded dependency digest is not a canonical SHA-256 digest")
             (values nil diagnostics))
            (t
             (values (make-pkg-dep :name name
                                   :kind (if path :path :git)
                                   :path path
                                   :git git
                                   :rev rev
                                   :digest digest)
                     diagnostics))))))))

;;; -------------------------------------------------------------------------------------
;;; Manifest
;;; -------------------------------------------------------------------------------------

(defun pkg-parse-manifest-members (form file)
  "Parse the members of the manifest form FORM read from FILE.
Returns (values manifest diagnostics)."
  (let ((diagnostics '())
        (name nil)
        (version nil)
        (entries '())
        (deps '()))
    (dolist (member (rest (node-children form)))
      (let ((head (pkg-head member)))
        (cond
          ((null head)
           (push (pkg-shape-error "DRG-E5002" file member
                                  "a member headed by name, version, entry, or dep"
                                  "Every manifest member must be a list headed by a manifest keyword.")
                 diagnostics))
          ((equal head "name")
           (multiple-value-bind (value more)
               (pkg-member-string "DRG-E5002" file member "(name \"<text>\")")
             (setf diagnostics (append more diagnostics))
             (when value
               (cond
                 ((not (pkg-name-p value))
                  (push (pkg-shape-error
                         "DRG-E5002" file member
                         "a name of ASCII letters, digits, dots, underscores, or hyphens"
                         "The package name is not a valid package name.")
                        diagnostics))
                 (name
                  (push (pkg-shape-error "DRG-E5002" file member "one name member"
                                         "The manifest declares the package name more than once.")
                        diagnostics))
                 (t (setf name value))))))
          ((equal head "version")
           (multiple-value-bind (value more)
               (pkg-member-string "DRG-E5002" file member "(version \"<text>\")")
             (setf diagnostics (append more diagnostics))
             (when value
               (cond
                 ((not (pkg-version-p value))
                  (push (pkg-shape-error
                         "DRG-E5002" file member
                         "a version of ASCII letters, digits, dots, plus signs, or hyphens"
                         "The package version is not a valid version string.")
                        diagnostics))
                 (version
                  (push (pkg-shape-error "DRG-E5002" file member "one version member"
                                         "The manifest declares the version more than once.")
                        diagnostics))
                 (t (setf version value))))))
          ((equal head "entry")
           (multiple-value-bind (value more)
               (pkg-member-string "DRG-E5002" file member "(entry \"<path>\")")
             (setf diagnostics (append more diagnostics))
             (when value
               (cond
                 ((not (pkg-safe-relative-path-p value))
                  (push (pkg-diagnostic "DRG-E5005" file (ast-node-span member)
                                        "a relative path inside the package root"
                                        value
                                        "An entrypoint path must stay inside the package root."
                                        "use a relative path without dot segments")
                        diagnostics))
                 ((member value entries :test #'string=)
                  (push (pkg-shape-error "DRG-E5002" file member "one entry member per path"
                                         "The manifest declares this entrypoint more than once.")
                        diagnostics))
                 (t (push value entries))))))
          ((equal head "dep")
           (multiple-value-bind (dep more)
               (pkg-parse-dep-form member "DRG-E5002" file nil)
             (setf diagnostics (append more diagnostics))
             (when dep
               (if (find (pkg-dep-name dep) deps :key #'pkg-dep-name :test #'string=)
                   (push (pkg-shape-error "DRG-E5002" file member "one dep member per name"
                                          "The manifest declares this dependency name more than once.")
                         diagnostics)
                   (push dep deps)))))
          (t
           (push (pkg-shape-error "DRG-E5002" file member
                                  "a member headed by name, version, entry, or dep"
                                  "The manifest holds a member that is not part of the format.")
                 diagnostics)))))
    (let ((span (ast-node-span form)))
      (unless name
        (push (pkg-diagnostic "DRG-E5002" file span "a (name \"<text>\") member"
                              "no name member"
                              "The manifest does not declare the package name."
                              "add one (name \"...\") member")
              diagnostics))
      (unless version
        (push (pkg-diagnostic "DRG-E5002" file span "a (version \"<text>\") member"
                              "no version member"
                              "The manifest does not declare the package version."
                              "add one (version \"...\") member")
              diagnostics))
      (unless entries
        (push (pkg-diagnostic "DRG-E5002" file span "at least one (entry \"<path>\") member"
                              "no entry member"
                              "The manifest does not declare an entrypoint."
                              "add one (entry \"...\") member")
              diagnostics)))
    (if diagnostics
        (values nil (sort-diagnostics diagnostics))
        (values (make-pkg-manifest
                 :name name
                 :version version
                 :entries (sort entries #'string<)
                 :deps (sort deps (lambda (a b) (string< (pkg-dep-name a) (pkg-dep-name b)))))
                nil))))

(defun pkg-parse-manifest (source file)
  "Parse and validate the manifest SOURCE text read from FILE.
Returns (values manifest diagnostics), where manifest is NIL whenever diagnostics holds
at least one record."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (if read-diagnostics
        (values nil (sort-diagnostics read-diagnostics))
        (cond
          ((/= (length nodes) 1)
           (values nil
                   (list (pkg-diagnostic "DRG-E5002" file nil
                                         "exactly one (pkg ...) form"
                                         (format nil "~D top level forms" (length nodes))
                                         "The package manifest holds exactly one (pkg ...) form."
                                         "write one (pkg ...) form and remove the rest"))))
          ((not (equal (pkg-head (first nodes)) "pkg"))
           (values nil
                   (list (pkg-shape-error "DRG-E5002" file (first nodes) "(pkg ...)"
                                          "The package manifest must be a single (pkg ...) form."))))
          (t (pkg-parse-manifest-members (first nodes) file))))))

;;; -------------------------------------------------------------------------------------
;;; Lockfile
;;; -------------------------------------------------------------------------------------

(defun pkg-parse-lock-package (form file)
  "Parse the (package ...) member FORM of a lockfile.
Returns (values name version digest diagnostics)."
  (let* ((pairs nil)
         (diagnostics nil)
         (span (ast-node-span form)))
    (multiple-value-setq (pairs diagnostics)
      (pkg-member-pairs "DRG-E5004" file form '("name" "version" "digest")))
    (multiple-value-bind (name more)
        (pkg-require-string "DRG-E5004" file span
                            (cdr (assoc "name" pairs :test #'string=))
                            #'pkg-name-p "(name \"<text>\")" "name")
      (setf diagnostics (append more diagnostics))
      (multiple-value-bind (version more)
          (pkg-require-string "DRG-E5004" file span
                              (cdr (assoc "version" pairs :test #'string=))
                              #'pkg-version-p "(version \"<text>\")" "version")
        (setf diagnostics (append more diagnostics))
        (multiple-value-bind (digest more)
            (pkg-require-string "DRG-E5004" file span
                                (cdr (assoc "digest" pairs :test #'string=))
                                #'pkg-digest-string-p
                                "(digest \"sha256:<64 hex>\")" "digest")
          (setf diagnostics (append more diagnostics))
          (values name version digest diagnostics))))))

(defun pkg-parse-lock-file-form (form file)
  "Parse one (file (path ...) (digest ...)) member FORM of a lockfile.
Returns (values (path . digest) diagnostics)."
  (let* ((pairs nil)
         (diagnostics nil)
         (span (ast-node-span form)))
    (multiple-value-setq (pairs diagnostics)
      (pkg-member-pairs "DRG-E5004" file form '("path" "digest")))
    (multiple-value-bind (path more)
        (pkg-require-string "DRG-E5004" file span
                            (cdr (assoc "path" pairs :test #'string=))
                            #'pkg-safe-relative-path-p "(path \"<relative path>\")" "path")
      (setf diagnostics (append more diagnostics))
      (multiple-value-bind (digest more)
          (pkg-require-string "DRG-E5004" file span
                              (cdr (assoc "digest" pairs :test #'string=))
                              #'pkg-digest-string-p
                              "(digest \"sha256:<64 hex>\")" "digest")
        (setf diagnostics (append more diagnostics))
        (values (and path digest (cons path digest)) diagnostics)))))

(defun pkg-parse-lock-members (form file)
  "Parse the members of the lockfile form FORM read from FILE.
Returns (values lock diagnostics)."
  (let ((diagnostics '())
        (package-form nil)
        (file-forms '())
        (dep-forms '()))
    (dolist (member (rest (node-children form)))
      (let ((head (pkg-head member)))
        (cond
          ((null head)
           (push (pkg-shape-error "DRG-E5004" file member
                                  "a member headed by package, file, or dep"
                                  "Every lockfile member must be a list headed by a lockfile keyword.")
                 diagnostics))
          ((equal head "package")
           (if package-form
               (push (pkg-shape-error "DRG-E5004" file member "one package member"
                                      "The lockfile holds more than one (package ...) member.")
                     diagnostics)
               (setf package-form member)))
          ((equal head "file") (push member file-forms))
          ((equal head "dep") (push member dep-forms))
          (t
           (push (pkg-shape-error "DRG-E5004" file member
                                  "a member headed by package, file, or dep"
                                  "The lockfile holds a member that is not part of the format.")
                 diagnostics)))))
    (let ((name nil)
          (version nil)
          (digest nil)
          (files '())
          (deps '()))
      (if (null package-form)
          (push (pkg-shape-error "DRG-E5004" file form
                                 "(package (name ...) (version ...) (digest ...))"
                                 "The lockfile does not record the package it locks.")
                diagnostics)
          (multiple-value-bind (n v d more) (pkg-parse-lock-package package-form file)
            (setf name n version v digest d)
            (setf diagnostics (append more diagnostics))))
      (dolist (file-form file-forms)
        (multiple-value-bind (entry more) (pkg-parse-lock-file-form file-form file)
          (setf diagnostics (append more diagnostics))
          (when entry
            (if (assoc (car entry) files :test #'string=)
                (push (pkg-shape-error "DRG-E5004" file file-form "one file member per path"
                                       "The lockfile records the same path more than once.")
                      diagnostics)
                (push entry files)))))
      (dolist (dep-form dep-forms)
        (multiple-value-bind (dep more) (pkg-parse-dep-form dep-form "DRG-E5004" file t)
          (setf diagnostics (append more diagnostics))
          (when dep
            (if (find (pkg-dep-name dep) deps :key #'pkg-dep-name :test #'string=)
                (push (pkg-shape-error "DRG-E5004" file dep-form "one dep member per name"
                                       "The lockfile records the same dependency name more than once.")
                      diagnostics)
                (push dep deps)))))
      (if diagnostics
          (values nil (sort-diagnostics diagnostics))
          (values (make-pkg-lock
                   :name name
                   :version version
                   :digest digest
                   :files (sort files (lambda (a b) (string< (car a) (car b))))
                   :deps (sort deps (lambda (a b) (string< (pkg-dep-name a) (pkg-dep-name b)))))
                  nil)))))

(defun pkg-parse-lock (source file)
  "Parse and validate the lockfile SOURCE text read from FILE.
Returns (values lock diagnostics), where lock is NIL whenever diagnostics holds at least
one record."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (if read-diagnostics
        (values nil (sort-diagnostics read-diagnostics))
        (cond
          ((/= (length nodes) 1)
           (values nil
                   (list (pkg-diagnostic "DRG-E5004" file nil
                                         "exactly one (lock ...) form"
                                         (format nil "~D top level forms" (length nodes))
                                         "The lockfile holds exactly one (lock ...) form."
                                         "write one (lock ...) form and remove the rest"))))
          ((not (equal (pkg-head (first nodes)) "lock"))
           (values nil
                   (list (pkg-shape-error "DRG-E5004" file (first nodes) "(lock ...)"
                                          "The lockfile must be a single (lock ...) form."))))
          (t (pkg-parse-lock-members (first nodes) file))))))

;;; -------------------------------------------------------------------------------------
;;; Reading the documents of a package root
;;; -------------------------------------------------------------------------------------

(defun pkg-read-text (path)
  "The UTF-8 text of PATH, or NIL when PATH is missing or unreadable."
  (let ((truename (ignore-errors (probe-file path))))
    (when truename
      (handler-case (uiop:read-file-string truename)
        (error () nil)))))

(defun pkg-load-manifest (root)
  "The manifest of the package at ROOT. Returns (values manifest diagnostics)."
  (let ((source (pkg-read-text (merge-pathnames *pkg-manifest-file* root))))
    (if (null source)
        (values nil
                (list (pkg-diagnostic "DRG-E5001" *pkg-manifest-file* nil
                                      "a readable drogen.pkg.drg file"
                                      "no manifest file"
                                      "The package root holds no readable manifest."
                                      "add a drogen.pkg.drg manifest to the package root")))
        (pkg-parse-manifest source *pkg-manifest-file*))))

(defun pkg-load-lock (root)
  "The lockfile of the package at ROOT. Returns (values lock diagnostics)."
  (let ((source (pkg-read-text (merge-pathnames *pkg-lock-file* root))))
    (if (null source)
        (values nil
                (list (pkg-diagnostic "DRG-E5003" *pkg-lock-file* nil
                                      "a readable drogen.lock file"
                                      "no lockfile"
                                      "The package root holds no readable lockfile."
                                      "add a drogen.lock lockfile to the package root")))
        (pkg-parse-lock source *pkg-lock-file*))))

;;; -------------------------------------------------------------------------------------
;;; Verification
;;; -------------------------------------------------------------------------------------

(defun pkg-dep-kind-name (kind)
  "The manifest spelling of the dependency kind KIND."
  (if (eq kind :git) "git" "path"))

(defun pkg-digest-entries (root manifest lock)
  "The canonical package digest of MANIFEST and LOCK over the package at ROOT, or NIL when
a declared entrypoint or dependency cannot be read.
The listing holds one (path . file digest) pair per entrypoint and one
(dep/<name> . digest) pair per dependency. The digest of a path dependency is computed
from the directory on disk; the digest of a git dependency is the one the lockfile
records, because a git dependency is not resident in the package root."
  (let ((entries '())
        (complete t))
    (dolist (entry (pkg-manifest-entries manifest))
      (let ((digest (pkg-file-digest (merge-pathnames entry root))))
        (if digest
            (push (cons entry digest) entries)
            (setf complete nil))))
    (dolist (dep (pkg-manifest-deps manifest))
      (let ((digest (if (eq (pkg-dep-kind dep) :path)
                        (pkg-directory-digest (merge-pathnames (pkg-dep-path dep) root))
                        (let ((locked (find (pkg-dep-name dep) (pkg-lock-deps lock)
                                            :key #'pkg-dep-name :test #'string=)))
                          (and locked (pkg-dep-digest locked))))))
        (if digest
            (push (cons (concatenate 'string *pkg-dep-key-prefix* (pkg-dep-name dep)) digest)
                  entries)
            (setf complete nil))))
    (when complete
      (pkg-digest-listing entries))))

(defun pkg-verify-documents (root manifest lock)
  "The diagnostics of comparing LOCK against MANIFEST for the package rooted at ROOT.
Every declared entrypoint and path dependency is digested again and compared with the
digest the lockfile records, so a single changed byte produces DRG-E5007."
  (let ((diagnostics '()))
    (flet ((fail (code file expected found message repair)
             (push (pkg-diagnostic code file nil expected found message repair) diagnostics)))
      (unless (and (equal (pkg-manifest-name manifest) (pkg-lock-name lock))
                   (equal (pkg-manifest-version manifest) (pkg-lock-version lock)))
        (fail "DRG-E5008" *pkg-lock-file*
              (format nil "~A ~A" (pkg-manifest-name manifest) (pkg-manifest-version manifest))
              (format nil "~A ~A" (pkg-lock-name lock) (pkg-lock-version lock))
              "The lockfile records another package name or version than the manifest."
              "regenerate the lockfile from the manifest"))
      (dolist (entry (pkg-manifest-entries manifest))
        (let ((actual (pkg-file-digest (merge-pathnames entry root)))
              (recorded (cdr (assoc entry (pkg-lock-files lock) :test #'string=))))
          (cond
            ((null actual)
             (fail "DRG-E5006" entry "an existing entrypoint file" "no such file"
                   "An entrypoint declared by the manifest is missing from the package."
                   "restore the file or remove the entry member"))
            ((null recorded)
             (fail "DRG-E5008" entry "a (file (path ...) (digest ...)) lockfile entry"
                   "no lockfile entry"
                   "The lockfile records no digest for this entrypoint."
                   "regenerate the lockfile from the manifest"))
            ((not (equal recorded actual))
             (fail "DRG-E5007" entry recorded actual
                   "The content digest of the entrypoint differs from the lockfile digest."
                   "restore the file or regenerate the lockfile")))))
      (dolist (dep (pkg-manifest-deps manifest))
        (let ((locked (find (pkg-dep-name dep) (pkg-lock-deps lock)
                            :key #'pkg-dep-name :test #'string=)))
          (cond
            ((null locked)
             (fail "DRG-E5008" *pkg-lock-file*
                   (format nil "a lockfile dep entry for ~A" (pkg-dep-name dep))
                   "no lockfile entry"
                   "The lockfile records no digest for this dependency."
                   "regenerate the lockfile from the manifest"))
            ((not (eq (pkg-dep-kind dep) (pkg-dep-kind locked)))
             (fail "DRG-E5008" (pkg-dep-name dep)
                   (pkg-dep-kind-name (pkg-dep-kind dep))
                   (pkg-dep-kind-name (pkg-dep-kind locked))
                   "The lockfile records a dependency of another kind than the manifest."
                   "regenerate the lockfile from the manifest"))
            ((eq (pkg-dep-kind dep) :path)
             (let ((actual (pkg-directory-digest (merge-pathnames (pkg-dep-path dep) root))))
               (cond
                 ((null actual)
                  (fail "DRG-E5006" (pkg-dep-path dep) "an existing dependency directory"
                        "no such directory"
                        "A path dependency declared by the manifest is missing."
                        "restore the directory or remove the dep member"))
                 ((not (equal (pkg-dep-digest locked) actual))
                  (fail "DRG-E5007" (pkg-dep-path dep) (pkg-dep-digest locked) actual
                        "The content digest of the dependency differs from the lockfile digest."
                        "restore the dependency or regenerate the lockfile")))))
            (t
             (unless (and (equal (pkg-dep-git dep) (pkg-dep-git locked))
                          (equal (pkg-dep-rev dep) (pkg-dep-rev locked)))
               (fail "DRG-E5008" (pkg-dep-name dep)
                     (format nil "~A at ~A" (pkg-dep-git dep) (pkg-dep-rev dep))
                     (format nil "~A at ~A" (pkg-dep-git locked) (pkg-dep-rev locked))
                     "The lockfile records another git url or revision than the manifest."
                     "regenerate the lockfile from the manifest"))))))
      (dolist (entry (pkg-lock-files lock))
        (unless (member (car entry) (pkg-manifest-entries manifest) :test #'string=)
          (fail "DRG-E5008" (car entry) "an entrypoint declared by the manifest"
                "no manifest entry"
                "The lockfile records a file that the manifest does not declare."
                "regenerate the lockfile from the manifest")))
      (dolist (dep (pkg-lock-deps lock))
        (unless (find (pkg-dep-name dep) (pkg-manifest-deps manifest)
                      :key #'pkg-dep-name :test #'string=)
          (fail "DRG-E5008" (pkg-dep-name dep) "a dependency declared by the manifest"
                "no manifest dep"
                "The lockfile records a dependency that the manifest does not declare."
                "regenerate the lockfile from the manifest")))
      (let ((actual (pkg-digest-entries root manifest lock)))
        (when (and actual (not (equal actual (pkg-lock-digest lock))))
          (fail "DRG-E5007" *pkg-lock-file* (pkg-lock-digest lock) actual
                "The package digest does not match the digests of the entrypoints and dependencies."
                "regenerate the lockfile from the manifest"))))
    (nreverse diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Public entry points
;;; -------------------------------------------------------------------------------------

(defun verify-package (directory)
  "Verify the package rooted at DIRECTORY against its manifest and lockfile.
Returns (values ok diagnostics). ok is true when the manifest and the lockfile are both
well formed and every entrypoint and dependency matches the digest the lockfile records;
diagnostics then holds no record. Otherwise ok is NIL and diagnostics holds the
structured DRG-E5xxx records sorted by (file, byte-start, byte-end, code)."
  (let ((root (pkg-root-pathname directory)))
    (multiple-value-bind (manifest manifest-diagnostics) (pkg-load-manifest root)
      (multiple-value-bind (lock lock-diagnostics) (pkg-load-lock root)
        (let ((diagnostics (append manifest-diagnostics lock-diagnostics)))
          (when (and manifest lock)
            (setf diagnostics (append (pkg-verify-documents root manifest lock) diagnostics)))
          (let ((sorted (sort-diagnostics diagnostics)))
            (values (null sorted) sorted)))))))

(defun pkg-package-digest (directory)
  "The canonical content digest of the package rooted at DIRECTORY, or NIL when the
manifest or the lockfile cannot be read or a declared file is missing.
The digest is the SHA-256 of the sorted listing of the entrypoint digests and the
dependency digests, so it is identical whatever order the manifest lists its members in."
  (let ((root (pkg-root-pathname directory)))
    (multiple-value-bind (manifest diagnostics) (pkg-load-manifest root)
      (declare (ignore diagnostics))
      (when manifest
        (multiple-value-bind (lock lock-diagnostics) (pkg-load-lock root)
          (declare (ignore lock-diagnostics))
          (when lock
            (pkg-digest-entries root manifest lock)))))))
