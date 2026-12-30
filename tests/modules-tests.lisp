;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the deterministic multi-module loader and linker (#69).
;;;
;;; Every test writes a small module tree under the temporary directory and drives either
;;; drogen:load-program-modules, drogen:load-linked-program, or the CLI. The scratch tree
;;; is removed again when the test ends.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun modules-test-directory (name)
  "A fresh empty scratch directory called NAME under the temporary directory."
  (let ((directory (merge-pathnames (format nil "drogen-modules-test-~A/" name)
                                    (uiop:temporary-directory))))
    (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                        :if-does-not-exist :ignore))
    (ensure-directories-exist directory)
    directory))

(defun modules-test-remove (directory)
  "Delete the scratch DIRECTORY and everything below it, ignoring every error."
  (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                      :if-does-not-exist :ignore))
  nil)

(defun modules-test-write (directory relative text)
  "Write TEXT to the file RELATIVE inside DIRECTORY and return its namestring."
  (let ((path (merge-pathnames relative directory)))
    (ensure-directories-exist path)
    (with-open-file (stream path
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string text stream))
    (namestring path)))

(defun modules-test-codes (diagnostics)
  "The code of every diagnostic in DIAGNOSTICS."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun modules-test-lib-source (name exports body)
  "A small pure library module called NAME with EXPORTS and BODY text."
  (format nil
          "(module ~A~%(version \"0.1\")~%(exports ~A)~%(imports)~%~A)~%"
          name exports body))

;;; -------------------------------------------------------------------------------------
;;; Deterministic topological order for a diamond
;;; -------------------------------------------------------------------------------------

(defun modules-test-diamond-order ()
  (let ((directory (modules-test-directory "diamond")))
    (unwind-protect
         (progn
           (modules-test-write
            directory "d.drg"
            (modules-test-lib-source
             "mod-d" "d-val"
             "(def-fn d-val ((x i32)) -> i32 ! (pure) x)"))
           (modules-test-write
            directory "b.drg"
            (format nil
                    "(module mod-b~%(version \"0.1\")~%(exports b-val)~%(imports (mod-d \"d.drg\"))~%(def-fn b-val ((x i32)) -> i32 ! (pure) (mod-d/d-val x)))~%"))
           (modules-test-write
            directory "c.drg"
            (format nil
                    "(module mod-c~%(version \"0.1\")~%(exports c-val)~%(imports (mod-d \"d.drg\"))~%(def-fn c-val ((x i32)) -> i32 ! (pure) (mod-d/d-val x)))~%"))
           (let ((entry (modules-test-write
                         directory "a.drg"
                         (format nil
                                 "(module mod-a~%(version \"0.1\")~%(exports a-val)~%(imports (mod-b \"b.drg\") (mod-c \"c.drg\"))~%(def-fn a-val ((x i32)) -> i32 ! (pure) (i32.add (mod-b/b-val x) (mod-c/c-val x))))~%"))))
             (multiple-value-bind (program diagnostics)
                 (drogen:load-program-modules entry)
               (expect-equal "modules: diamond reports no diagnostics" 0 (length diagnostics))
               (expect-true "modules: diamond loads a program" (not (null program)))
               (let ((names (mapcar #'drogen:loaded-module-name
                                    (drogen:loaded-program-order program))))
                 (expect-equal "modules: diamond loads the shared dependency once"
                               4 (length names))
                 (expect-equal "modules: diamond topological order is lexicographic"
                               '("mod-d" "mod-b" "mod-c" "mod-a")
                               names))
               (multiple-value-bind (again again-diags)
                   (drogen:load-program-modules entry)
                 (expect-equal "modules: diamond reload reports no diagnostics"
                               0 (length again-diags))
                 (expect-equal "modules: diamond order is deterministic"
                               (mapcar #'drogen:loaded-module-name
                                       (drogen:loaded-program-order program))
                               (mapcar #'drogen:loaded-module-name
                                       (drogen:loaded-program-order again))))
               (multiple-value-bind (ir link-diags)
                   (drogen:load-linked-program entry)
                 (expect-equal "modules: diamond links without diagnostics"
                               0 (length link-diags))
                 (expect-true "modules: diamond links one Core IR module" (not (null ir)))
                 (multiple-value-bind (ok check-diags)
                     (drogen:check-ir-module ir)
                   (expect-true "modules: diamond linked module checks" ok)
                   (expect-equal "modules: diamond linked module has no diagnostics"
                                 0 (length check-diags)))))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Cycle detection
;;; -------------------------------------------------------------------------------------

(defun modules-test-cycle (label files entry-text cycle-text)
  "Write FILES into a scratch tree, then load the module text ENTRY-TEXT as a.drg."
  (let ((directory (modules-test-directory label)))
    (unwind-protect
         (progn
           (dolist (file files)
             (modules-test-write directory (first file) (second file)))
           (let ((entry (modules-test-write directory "a.drg" entry-text)))
             (multiple-value-bind (program diagnostics)
                 (drogen:load-program-modules entry)
               (expect-true (format nil "modules: ~A returns no program" label)
                            (null program))
               (expect-true (format nil "modules: ~A reports DRG-E6002" label)
                            (member "DRG-E6002" (modules-test-codes diagnostics)
                                    :test #'string=))
               (expect-true (format nil "modules: ~A names the cycle" label)
                            (some (lambda (diag)
                                    (search cycle-text
                                            (drogen:diagnostic-message diag)))
                                  diagnostics)))))
      (modules-test-remove directory))))

(defun modules-test-cycles ()
  (+ (modules-test-cycle
      "cycle2"
      (list (list "b.drg"
                  (format nil "(module mod-b~%(version \"0.1\")~%(exports b-val)~%(imports (mod-a \"a.drg\"))~%(def-fn b-val ((x i32)) -> i32 ! (pure) (mod-a/a-val x)))~%")))
      (format nil "(module mod-a~%(version \"0.1\")~%(exports a-val)~%(imports (mod-b \"b.drg\"))~%(def-fn a-val ((x i32)) -> i32 ! (pure) (mod-b/b-val x)))~%")
      "mod-a -> mod-b -> mod-a")
     (modules-test-cycle
      "cycle3"
      (list (list "b.drg"
                  (format nil "(module mod-b~%(version \"0.1\")~%(exports b-val)~%(imports (mod-c \"c.drg\"))~%(def-fn b-val ((x i32)) -> i32 ! (pure) (mod-c/c-val x)))~%"))
            (list "c.drg"
                  (format nil "(module mod-c~%(version \"0.1\")~%(exports c-val)~%(imports (mod-a \"a.drg\"))~%(def-fn c-val ((x i32)) -> i32 ! (pure) (mod-a/a-val x)))~%")))
      (format nil "(module mod-a~%(version \"0.1\")~%(exports a-val)~%(imports (mod-b \"b.drg\"))~%(def-fn a-val ((x i32)) -> i32 ! (pure) (mod-b/b-val x)))~%")
      "mod-a -> mod-b -> mod-c -> mod-a")))

;;; -------------------------------------------------------------------------------------
;;; Missing import and malformed import
;;; -------------------------------------------------------------------------------------

(defun modules-test-missing-import ()
  (let ((directory (modules-test-directory "missing")))
    (unwind-protect
         (let ((entry
                 (modules-test-write
                  directory "a.drg"
                  (format nil
                          "(module mod-a~%(version \"0.1\")~%(exports a-val)~%(imports (gone \"gone.drg\"))~%(def-fn a-val ((x i32)) -> i32 ! (pure) x))~%"))))
           (multiple-value-bind (program diagnostics)
               (drogen:load-program-modules entry)
             (expect-true "modules: missing import returns no program" (null program))
             (expect-true "modules: missing import reports DRG-E6001"
                          (member "DRG-E6001" (modules-test-codes diagnostics)
                                  :test #'string=))
             (expect-true "modules: missing import names the missing file"
                          (some (lambda (diag)
                                  (search "gone.drg" (drogen:diagnostic-message diag)))
                                diagnostics))))
      (modules-test-remove directory))))

(defun modules-test-malformed-import ()
  (let ((directory (modules-test-directory "malformed")))
    (unwind-protect
         (let ((entry
                 (modules-test-write
                  directory "a.drg"
                  (format nil
                          "(module mod-a~%(version \"0.1\")~%(exports a-val)~%(imports (mod-b \"0.1\"))~%(def-fn a-val ((x i32)) -> i32 ! (pure) x))~%"))))
           (multiple-value-bind (program diagnostics)
               (drogen:load-program-modules entry)
             (expect-true "modules: malformed import returns no program" (null program))
             (expect-true "modules: malformed import reports DRG-E6005"
                          (member "DRG-E6005" (modules-test-codes diagnostics)
                                  :test #'string=))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Cross-module resolution: unexported and ambiguous calls
;;; -------------------------------------------------------------------------------------

(defun modules-test-unexported-call ()
  (let ((directory (modules-test-directory "unexported")))
    (unwind-protect
         (progn
           (modules-test-write
            directory "lib.drg"
            (format nil
                    "(module mod-lib~%(version \"0.1\")~%(exports pub)~%(imports)~%(def-fn pub ((x i32)) -> i32 ! (pure) x)~%(def-fn priv ((x i32)) -> i32 ! (pure) x))~%"))
           (let ((entry
                   (modules-test-write
                    directory "app.drg"
                    (format nil
                            "(module mod-app~%(version \"0.1\")~%(exports use)~%(imports (mod-lib \"lib.drg\"))~%(def-fn use ((x i32)) -> i32 ! (pure) (mod-lib/priv x)))~%"))))
             (multiple-value-bind (ir diagnostics)
                 (drogen:load-linked-program entry)
               (expect-true "modules: unexported call returns no Core IR" (null ir))
               (expect-true "modules: unexported call reports DRG-E6003"
                            (member "DRG-E6003" (modules-test-codes diagnostics)
                                    :test #'string=))
               (expect-true "modules: unexported call names the private function"
                            (some (lambda (diag)
                                    (search "priv" (drogen:diagnostic-message diag)))
                                  diagnostics)))))
      (modules-test-remove directory))))

(defun modules-test-ambiguous-call ()
  (let ((directory (modules-test-directory "ambiguous")))
    (unwind-protect
         (progn
           (modules-test-write
            directory "one.drg"
            (modules-test-lib-source "mod-one" "twice"
                                     "(def-fn twice ((x i32)) -> i32 ! (pure) (i32.add x x))"))
           (modules-test-write
            directory "two.drg"
            (modules-test-lib-source "mod-two" "twice"
                                     "(def-fn twice ((x i32)) -> i32 ! (pure) (i32.mul x x))"))
           (let ((entry
                   (modules-test-write
                    directory "app.drg"
                    (format nil
                            "(module mod-app~%(version \"0.1\")~%(exports use)~%(imports (mod-one \"one.drg\") (mod-two \"two.drg\"))~%(def-fn use ((x i32)) -> i32 ! (pure) (twice x)))~%"))))
             (multiple-value-bind (ir diagnostics)
                 (drogen:load-linked-program entry)
               (expect-true "modules: ambiguous call returns no Core IR" (null ir))
               (expect-true "modules: ambiguous call reports DRG-E6004"
                            (member "DRG-E6004" (modules-test-codes diagnostics)
                                    :test #'string=)))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Cross-module effect leak is rejected by the checker
;;; -------------------------------------------------------------------------------------

(defun modules-test-effect-leak ()
  (let ((directory (modules-test-directory "effects")))
    (unwind-protect
         (progn
           (modules-test-write
            directory "io.drg"
            (format nil
                    "(module mod-io~%(version \"0.1\")~%(exports shout)~%(imports)~%(def-fn shout ((s str)) -> unit ! (io) (print-str s)))~%"))
           (let ((entry
                   (modules-test-write
                    directory "app.drg"
                    (format nil
                            "(module mod-app~%(version \"0.1\")~%(exports leak)~%(imports (mod-io \"io.drg\"))~%(def-fn leak ((s str)) -> unit ! (pure) (mod-io/shout s)))~%"))))
             (multiple-value-bind (ir link-diags)
                 (drogen:load-linked-program entry)
               (expect-equal "modules: effect leak links without diagnostics"
                             0 (length link-diags))
               (expect-true "modules: effect leak links a Core IR module"
                            (not (null ir)))
               (when ir
                 (multiple-value-bind (ok check-diags)
                     (drogen:check-ir-module ir)
                   (expect-true "modules: effect leak is rejected by the checker" (not ok))
                   (expect-true "modules: effect leak reports DRG-E3004"
                                (member "DRG-E3004" (modules-test-codes check-diags)
                                        :test #'string=)))))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; Link collision: two modules declare the same type name
;;; -------------------------------------------------------------------------------------

(defun modules-test-link-collision ()
  (let ((directory (modules-test-directory "collision")))
    (unwind-protect
         (progn
           (modules-test-write
            directory "one.drg"
            (modules-test-lib-source
             "mod-one" "one-val"
             (format nil "(def-struct point (x i32))~%(def-fn one-val ((p i32)) -> i32 ! (pure) p)")))
           (modules-test-write
            directory "two.drg"
            (modules-test-lib-source
             "mod-two" "two-val"
             (format nil "(def-struct point (x i32))~%(def-fn two-val ((p i32)) -> i32 ! (pure) p)")))
           (let ((entry
                   (modules-test-write
                    directory "app.drg"
                    (format nil
                            "(module mod-app~%(version \"0.1\")~%(exports use)~%(imports (mod-one \"one.drg\") (mod-two \"two.drg\"))~%(def-fn use ((x i32)) -> i32 ! (pure) x))~%"))))
             (multiple-value-bind (ir diagnostics)
                 (drogen:load-linked-program entry)
               (expect-true "modules: link collision returns no Core IR" (null ir))
               (expect-true "modules: link collision reports DRG-E6006"
                            (member "DRG-E6006" (modules-test-codes diagnostics)
                                    :test #'string=)))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; CLI integration on the multi-module conformance fixture
;;; -------------------------------------------------------------------------------------

(defun modules-test-fixture-file (name)
  "The pathname of the multi-module conformance fixture NAME."
  (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "multimod")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun modules-test-cli-check ()
  (let* ((file (namestring (modules-test-fixture-file "app")))
         (out (make-string-output-stream))
         (err (make-string-output-stream))
         (code (drogen:cli-run (list "check" file) :out out :err err))
         (text (get-output-stream-string out)))
    (+ (expect-equal "modules: cli check of the multimod fixture exits zero" 0 code)
       (expect-true "modules: cli check writes an ok envelope"
                    (not (null (search "\"status\": \"ok\"" text))))
       (expect-true "modules: cli check reports no diagnostics"
                    (not (null (search "\"diagnostics\": []" text)))))))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-modules-tests ()
  "Run every multi-module loader and linker test and return the number of checks."
  (+ (modules-test-diamond-order)
     (modules-test-cycles)
     (modules-test-missing-import)
     (modules-test-malformed-import)
     (modules-test-unexported-call)
     (modules-test-ambiguous-call)
     (modules-test-effect-leak)
     (modules-test-link-collision)
     (modules-test-cli-check)))
