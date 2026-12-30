;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the content addressed package manifest and lockfile (#102).
;;;
;;; Every test builds a small package tree under the temporary directory, writes a
;;; manifest and a lockfile into it, and drives either drogen:verify-package or the
;;; drogen pkg verify command line entry point. The scratch tree is removed again when
;;; the test ends.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun pkg-test-directory (name)
  "A fresh empty scratch directory called NAME under the temporary directory."
  (let ((directory (merge-pathnames (format nil "drogen-pkg-test-~A/" name)
                                    (uiop:temporary-directory))))
    (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                        :if-does-not-exist :ignore))
    (ensure-directories-exist directory)
    directory))

(defun pkg-test-remove (directory)
  "Delete the scratch DIRECTORY and everything below it, ignoring every error."
  (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                      :if-does-not-exist :ignore))
  nil)

(defun pkg-test-write (directory relative text)
  "Write TEXT to the file RELATIVE inside DIRECTORY and return its pathname."
  (let ((path (merge-pathnames relative directory)))
    (ensure-directories-exist path)
    (with-open-file (stream path
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string text stream))
    path))

(defun pkg-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun pkg-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "pkg test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun pkg-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "pkg test ~A failed: expected a true value" label))
  1)

(defun pkg-test-codes (diagnostics)
  "The codes of DIAGNOSTICS in the order they were reported."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun pkg-test-files (diagnostics)
  "The file label of the span of every record in DIAGNOSTICS, in order."
  (mapcar (lambda (diag)
            (let ((span (drogen:diagnostic-span diag)))
              (if span (drogen:source-span-file span) "")))
          diagnostics))

(defparameter *pkg-test-canonical-manifest*
  (concatenate 'string
               "(pkg" (string #\Newline)
               "  (name \"atlas\")" (string #\Newline)
               "  (version \"0.1.0\")" (string #\Newline)
               "  (entry \"src/main.drg\")" (string #\Newline)
               "  (dep (name \"util\") (path \"vendor/util\")))" (string #\Newline))
  "The manifest the package fixtures are built from.")

(defparameter *pkg-test-reversed-manifest*
  (concatenate 'string
               "(pkg" (string #\Newline)
               "  (dep (name \"util\") (path \"vendor/util\"))" (string #\Newline)
               "  (entry \"src/main.drg\")" (string #\Newline)
               "  (version \"0.1.0\")" (string #\Newline)
               "  (name \"atlas\"))" (string #\Newline))
  "The same manifest with its members written in the opposite order.")

(defparameter *pkg-test-placeholder-digest*
  (concatenate 'string "sha256:" (make-string 64 :initial-element #\0))
  "A syntactically valid digest used while the real package digest is still unknown.")

(defun pkg-test-package (name)
  "A scratch package directory NAME holding one entrypoint and one path dependency."
  (let ((directory (pkg-test-directory name)))
    (pkg-test-write directory "src/main.drg"
                    (concatenate 'string "(module main)" (string #\Newline)))
    (pkg-test-write directory "vendor/util/util.drg"
                    (concatenate 'string "(module util)" (string #\Newline)))
    directory))

(defun pkg-test-lock-source (directory packet-digest reverse-members)
  "The lockfile source of the package at DIRECTORY with the given PACKAGE-DIGEST.
The members are written in reverse order when REVERSE-MEMBERS is true."
  (let ((entry (drogen::pkg-file-digest (merge-pathnames "src/main.drg" directory)))
        (dep (drogen::pkg-directory-digest (merge-pathnames "vendor/util" directory))))
    (let ((members
           (list
            (format nil "(package (name \"atlas\") (version \"0.1.0\") (digest \"~A\"))"
                    packet-digest)
            (format nil "(file (path \"src/main.drg\") (digest \"~A\"))" entry)
            (format nil "(dep (name \"util\") (path \"vendor/util\") (digest \"~A\"))" dep))))
      (concatenate 'string
                   "(lock" (string #\Newline) "  "
                   (format nil "~{~A~^~%~}" (if reverse-members
                                               (reverse members)
                                               members))
                   ")" (string #\Newline)))))

(defun pkg-test-write-lock (directory reverse-members)
  "Write the lockfile of the package at DIRECTORY and return its pathname.
The package digest of the lockfile depends on the digests of the declared files, so the
lockfile is written once with a placeholder digest, the package digest is computed from
the manifest and the files, and the lockfile is then written again with the real one."
  (let ((path (merge-pathnames "drogen.lock" directory)))
    (pkg-test-write directory "drogen.lock"
                    (pkg-test-lock-source directory *pkg-test-placeholder-digest*
                                          reverse-members))
    (let ((digest (drogen:pkg-package-digest directory)))
      (pkg-test-write directory "drogen.lock"
                      (pkg-test-lock-source directory digest reverse-members)))
    path))

(defun pkg-test-package-with-lock (name &key reverse-members)
  "A scratch package NAME with the canonical manifest and a matching lockfile."
  (let ((directory (pkg-test-package name)))
    (pkg-test-write directory "drogen.pkg.drg"
                    (if reverse-members
                        *pkg-test-reversed-manifest*
                        *pkg-test-canonical-manifest*))
    (pkg-test-write-lock directory reverse-members)
    directory))

(defun pkg-test-json (diagnostics)
  "The canonical JSON envelope of DIAGNOSTICS."
  (drogen:format-diagnostics-json diagnostics))

;;; -------------------------------------------------------------------------------------
;;; Manifest and lockfile verification
;;; -------------------------------------------------------------------------------------

(defun pkg-test-verify-ok ()
  "A package whose files match its lockfile verifies clean."
  (let ((directory (pkg-test-package-with-lock "ok")))
    (unwind-protect
         (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
           (+ (pkg-test-expect "verify ok flag" t ok)
              (pkg-test-expect "verify ok diagnostics" 0 (length diagnostics))
              (pkg-test-expect-true
               "verify package digest"
               (let ((digest (drogen:pkg-package-digest directory)))
                 (and (stringp digest)
                      (= (length digest) 71)
                      (search "sha256:" digest))))))
      (pkg-test-remove directory))))

(defun pkg-test-digest-ignores-member-order ()
  "The same package content digests identically whatever order its members are written in."
  (let ((canonical (pkg-test-package-with-lock "order-a"))
        (reversed (pkg-test-package-with-lock "order-b" :reverse-members t)))
    (unwind-protect
         (let ((left (drogen:pkg-package-digest canonical))
               (right (drogen:pkg-package-digest reversed)))
           (+ (pkg-test-expect-true "digest of canonical package" left)
              (pkg-test-expect "digest ignores member order" left right)
              (multiple-value-bind (ok diagnostics) (drogen:verify-package reversed)
                (+ (pkg-test-expect "reversed package verifies" t ok)
                   (pkg-test-expect "reversed package diagnostics" 0
                                    (length diagnostics))))))
      (pkg-test-remove canonical)
      (pkg-test-remove reversed))))

(defun pkg-test-digest-ignores-lock-member-order ()
  "Rewriting the lockfile members in another order keeps the package digest identical."
  (let ((directory (pkg-test-package-with-lock "order-lock")))
    (unwind-protect
         (let ((before (drogen:pkg-package-digest directory)))
           (pkg-test-write-lock directory t)
           (let ((after (drogen:pkg-package-digest directory)))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
               (+ (pkg-test-expect "lock order digest" before after)
                  (pkg-test-expect-true "lock order verifies" ok)
                  (pkg-test-expect "lock order diagnostics" 0 (length diagnostics))))))
      (pkg-test-remove directory))))

(defun pkg-test-tampered-dependency ()
  "Editing a dependency file after locking it fails with a hash mismatch."
  (let ((directory (pkg-test-package-with-lock "tampered")))
    (unwind-protect
         (progn
           (pkg-test-write directory "vendor/util/util.drg"
                           (concatenate 'string "(module util)"
                                        (string #\Newline)
                                        "(def-fn extra () -> i32 (+ 1 1)))"
                                        (string #\Newline)))
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "tampered ok flag" nil ok)
                  (pkg-test-expect "tampered diagnostic codes"
                                   '("DRG-E5007" "DRG-E5007")
                                   (pkg-test-codes diagnostics))
                  (pkg-test-expect "tampered diagnostic files"
                                   '("drogen.lock" "vendor/util")
                                   (pkg-test-files diagnostics))
                  (pkg-test-expect "tampered diagnostics are stable"
                                   (pkg-test-json diagnostics)
                                   (multiple-value-bind (again more)
                                       (drogen:verify-package directory)
                                     (declare (ignore again))
                                     (pkg-test-json more))))))
      (pkg-test-remove directory))))

(defun pkg-test-tampered-entrypoint ()
  "Editing an entrypoint after locking it fails with a hash mismatch on that path."
  (let ((directory (pkg-test-package-with-lock "tampered-entry")))
    (unwind-protect
         (progn
           (pkg-test-write directory "src/main.drg" "(module main) (module two)\n")
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "tampered entry ok flag" nil ok)
                (pkg-test-expect-true "tampered entry code"
                                      (member "DRG-E5007" (pkg-test-codes diagnostics)
                                              :test #'string=))
                (pkg-test-expect-true "tampered entry path"
                                      (member "src/main.drg"
                                              (pkg-test-files diagnostics)
                                              :test #'string=)))))
      (pkg-test-remove directory))))

(defun pkg-test-missing-files ()
  "A missing manifest, a missing lockfile, and a missing dependency each fail cleanly."
  (let ((no-manifest (pkg-test-package-with-lock "no-manifest"))
        (no-lock (pkg-test-package-with-lock "no-lock"))
        (no-dep (pkg-test-package-with-lock "no-dep")))
    (unwind-protect
         (progn
           (delete-file (merge-pathnames "drogen.pkg.drg" no-manifest))
           (delete-file (merge-pathnames "drogen.lock" no-lock))
           (delete-file (merge-pathnames "vendor/util/util.drg" no-dep))
           (let ((count 0))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package no-manifest)
               (incf count (pkg-test-expect "no manifest ok flag" nil ok))
               (incf count (pkg-test-expect "no manifest codes" '("DRG-E5001")
                                            (sort (pkg-test-codes diagnostics) #'string<))))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package no-lock)
               (incf count (pkg-test-expect "no lock ok flag" nil ok))
               (incf count (pkg-test-expect "no lock codes" '("DRG-E5003")
                                            (sort (pkg-test-codes diagnostics) #'string<))))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package no-dep)
               (incf count (pkg-test-expect "no dep ok flag" nil ok))
               (incf count (pkg-test-expect-true "no dep hash mismatch"
                                                 (member "DRG-E5007"
                                                         (pkg-test-codes diagnostics)
                                                         :test #'string=))))
             count))
      (pkg-test-remove no-manifest)
      (pkg-test-remove no-lock)
      (pkg-test-remove no-dep))))

(defun pkg-test-malformed-manifest ()
  "A manifest that breaks the canonical shape is rejected with DRG-E5002."
  (let ((directory (pkg-test-package-with-lock "malformed")))
    (unwind-protect
         (progn
           (pkg-test-write directory "drogen.pkg.drg"
                           (concatenate 'string
                                        "(pkg" (string #\Newline)
                                        "  (name \"atlas\")" (string #\Newline)
                                        "  (entry \"src/main.drg\")" (string #\Newline)
                                        "  (bogus \"x\"))" (string #\Newline)))
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "malformed ok flag" nil ok)
                (pkg-test-expect "malformed codes" '("DRG-E5002" "DRG-E5002")
                                 (pkg-test-codes diagnostics))
                (pkg-test-expect "malformed diagnostics are stable"
                                 (pkg-test-json diagnostics)
                                 (multiple-value-bind (again more)
                                     (drogen:verify-package directory)
                                   (declare (ignore again))
                                   (pkg-test-json more))))))
      (pkg-test-remove directory))))

(defun pkg-test-stale-lockfile ()
  "A lockfile that describes another manifest fails with DRG-E5008."
  (let ((renamed (pkg-test-package-with-lock "stale-version"))
        (extra (pkg-test-package-with-lock "stale-entry")))
    (unwind-protect
         (progn
           (pkg-test-write renamed "drogen.pkg.drg"
                           (concatenate 'string
                                        "(pkg" (string #\Newline)
                                        "  (name \"atlas\")" (string #\Newline)
                                        "  (version \"0.2.0\")" (string #\Newline)
                                        "  (entry \"src/main.drg\")" (string #\Newline)
                                        "  (dep (name \"util\") (path \"vendor/util\")))"
                                        (string #\Newline)))
           (let ((text (drogen::pkg-read-text
                        (merge-pathnames "drogen.lock" extra))))
             ;; the lockfile text ends with the closing paren of the lock and a line feed,
             ;; so the extra file record is inserted before that paren
             (pkg-test-write extra "drogen.lock"
                             (concatenate 'string
                                          (subseq text 0 (- (length text) 2))
                                          "  (file (path \"src/ghost.drg\") (digest \""
                                          *pkg-test-placeholder-digest* "\"))"
                                          (string #\Newline)
                                          ")" (string #\Newline))))
           (let ((count 0))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package renamed)
               (incf count (pkg-test-expect "stale version ok flag" nil ok))
               (incf count (pkg-test-expect "stale version code" '("DRG-E5008")
                                            (pkg-test-codes diagnostics))))
             (multiple-value-bind (ok diagnostics) (drogen:verify-package extra)
               (incf count (pkg-test-expect "stale entry ok flag" nil ok))
               (incf count (pkg-test-expect "stale entry code" '("DRG-E5008")
                                            (pkg-test-codes diagnostics))))
             count))
      (pkg-test-remove renamed)
      (pkg-test-remove extra))))

(defun pkg-test-malformed-lock ()
  "A lockfile with a bad digest or a broken shape is rejected with DRG-E5004."
  (let ((directory (pkg-test-package-with-lock "bad-lock")))
    (unwind-protect
         (progn
           (pkg-test-write directory "drogen.lock"
                           (concatenate 'string
                                        "(lock" (string #\Newline)
                                        "  (package (name \"atlas\") (version \"0.1.0\")"
                                        " (digest \"sha256:beef\")))" (string #\Newline)))
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "bad lock ok flag" nil ok)
                (pkg-test-expect-true "bad lock code"
                                      (every (lambda (code) (string= code "DRG-E5004"))
                                             (pkg-test-codes diagnostics)))
                (pkg-test-expect-true "bad lock diagnostics"
                                      (> (length diagnostics) 0)))))
      (pkg-test-remove directory))))

(defun pkg-test-unreadable-source ()
  "An unterminated manifest form is reported by the reader rather than the parser."
  (let ((directory (pkg-test-package-with-lock "reader")))
    (unwind-protect
         (progn
           (pkg-test-write directory "drogen.pkg.drg" "(pkg (name \"atlas\")\n")
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "reader ok flag" nil ok)
                (pkg-test-expect-true "reader diagnostic code"
                                      (every (lambda (code)
                                               (and (stringp code)
                                                    (> (length code) 0)
                                                    (string= "DRG-E1"
                                                             (subseq code 0 6))))
                                             (pkg-test-codes diagnostics))))))
      (pkg-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Path traversal
;;; -------------------------------------------------------------------------------------

(defun pkg-test-path-traversal ()
  "A declared path that escapes the package root is rejected with DRG-E5005."
  (let ((directory (pkg-test-package-with-lock "traversal")))
    (unwind-protect
         (progn
           (pkg-test-write directory "drogen.pkg.drg"
                           (concatenate 'string
                                        "(pkg" (string #\Newline)
                                        "  (name \"atlas\")" (string #\Newline)
                                        "  (version \"0.1.0\")" (string #\Newline)
                                        "  (entry \"src/main.drg\")" (string #\Newline)
                                        "  (entry \"../escape.drg\")" (string #\Newline)
                                        "  (dep (name \"util\") (path \"vendor/util\"))"
                                        (string #\Newline)
                                        "  (dep (name \"away\") (path \"/etc\")))"
                                        (string #\Newline)))
           (multiple-value-bind (ok diagnostics) (drogen:verify-package directory)
             (+ (pkg-test-expect "traversal ok flag" nil ok)
                (pkg-test-expect "traversal codes" '("DRG-E5005" "DRG-E5005")
                                 (sort (pkg-test-codes diagnostics) #'string<))
                (pkg-test-expect "traversal diagnostics are stable"
                                 (pkg-test-json diagnostics)
                                 (multiple-value-bind (again more)
                                     (drogen:verify-package directory)
                                   (declare (ignore again))
                                   (pkg-test-json more))))))
      (pkg-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Command line entry point
;;; -------------------------------------------------------------------------------------

(defun pkg-test-cli-verify ()
  "drogen pkg verify reports 0 for a clean package, 1 for a broken one, and 2 on misuse."
  (let ((good (pkg-test-package-with-lock "cli-good"))
        (bad (pkg-test-package-with-lock "cli-bad")))
    (unwind-protect
         (progn
           (pkg-test-write bad "src/main.drg" "(module main) (module two)\n")
           (let ((count 0))
             (multiple-value-bind (code out err)
                 (pkg-test-invoke (list "pkg" "verify" (namestring good)))
               (declare (ignore err))
               (incf count (pkg-test-expect "cli verify ok code" 0 code))
               (incf count (pkg-test-expect-true "cli verify ok status"
                                                 (search "\"status\": \"ok\"" out))))
             (multiple-value-bind (code out err)
                 (pkg-test-invoke (list "pkg" "verify" (namestring bad)))
               (declare (ignore err))
               (incf count (pkg-test-expect "cli verify bad code" 1 code))
               (incf count (pkg-test-expect-true "cli verify bad status"
                                                 (search "\"status\": \"error\"" out)))
               (incf count (pkg-test-expect-true "cli verify reports the code"
                                                 (search "DRG-E5007" out))))
             (multiple-value-bind (code out err)
                 (pkg-test-invoke (list "pkg" "verify" (namestring bad) "--format" "sexp"))
               (declare (ignore err))
               (incf count (pkg-test-expect "cli verify sexp code" 1 code))
               (incf count (pkg-test-expect-true "cli verify sexp output"
                                                 (search "DRG-E5007" out))))
             (incf count (pkg-test-expect "cli pkg without subcommand"
                                          2 (pkg-test-invoke (list "pkg"))))
             (incf count (pkg-test-expect "cli pkg unknown subcommand"
                                          2 (pkg-test-invoke (list "pkg" "nope"))))
             (incf count (pkg-test-expect "cli pkg verify bad format"
                                          2 (pkg-test-invoke
                                             (list "pkg" "verify" (namestring good)
                                                   "--format" "yaml"))))
             (incf count (pkg-test-expect "cli pkg verify missing directory"
                                          2 (pkg-test-invoke
                                             (list "pkg" "verify"
                                                   "drogen-pkg-test-no-such-directory"))))
             (incf count (pkg-test-expect-true
                          "cli usage names pkg verify"
                          (multiple-value-bind (code out err)
                              (pkg-test-invoke (list "pkg"))
                            (declare (ignore code out))
                            (search "pkg verify [<dir>]" err))))
             count))
      (pkg-test-remove good)
      (pkg-test-remove bad))))

(defun pkg-test-cli-verify-default-directory ()
  "drogen pkg verify without a directory verifies the current directory."
  (let ((directory (pkg-test-package-with-lock "cli-default")))
    (unwind-protect
         (let ((*default-pathname-defaults*
                 (uiop:ensure-directory-pathname (truename directory))))
           (multiple-value-bind (code out err)
               (pkg-test-invoke (list "pkg" "verify"))
             (declare (ignore err))
             (+ (pkg-test-expect "cli default directory code" 0 code)
                (pkg-test-expect-true "cli default directory status"
                                      (search "\"status\": \"ok\"" out)))))
      (pkg-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-pkg-tests ()
  "Run every package manifest and lockfile test and return the number of checks."
  (+ (pkg-test-verify-ok)
     (pkg-test-digest-ignores-member-order)
     (pkg-test-digest-ignores-lock-member-order)
     (pkg-test-tampered-dependency)
     (pkg-test-tampered-entrypoint)
     (pkg-test-missing-files)
     (pkg-test-malformed-manifest)
     (pkg-test-stale-lockfile)
     (pkg-test-malformed-lock)
     (pkg-test-unreadable-source)
     (pkg-test-path-traversal)
     (pkg-test-cli-verify)
     (pkg-test-cli-verify-default-directory)))
