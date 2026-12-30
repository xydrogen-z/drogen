;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for executable contract annotations (issue #77).
;;;
;;; A contract clause is written in the source, parses to a record of the lowerer, and
;;; lowers to a deterministic trap check in :check mode or is removed in :strip mode.
;;; The strip mode is checked for byte identity against the contract free function on
;;; all three emitted forms, and the checked traps are executed on Wasm and on C99 when
;;; the matching tool is available.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun ct-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun ct-with-contracts ()
  "A module carrying pre, post, and invariant clauses."
  (ct-source
   "(module ct/contracts"
   "  (version \"0.1\")"
   "  (exports safe-sub sum-upto)"
   "  (imports)"
   "  (def-fn safe-sub ((a i32) (b i32)) -> i32 ! (panic)"
   "    (pre (i32.ge a b))"
   "    (post (i32.ge result 0i32))"
   "    (i32.sub a b))"
   "  (def-fn sum-upto ((n i32)) -> i32 ! (panic)"
   "    (loop [(i i32 0i32) (acc i32 0i32)]"
   "      (invariant (i32.ge acc 0i32))"
   "      (if (i32.lt i n)"
   "          (recur (i32.add i 1i32) (i32.add acc i))"
   "          acc))))"))

(defun ct-without-contracts ()
  "The same module without any contract clause."
  (ct-source
   "(module ct/contracts"
   "  (version \"0.1\")"
   "  (exports safe-sub sum-upto)"
   "  (imports)"
   "  (def-fn safe-sub ((a i32) (b i32)) -> i32 ! (panic)"
   "    (i32.sub a b))"
   "  (def-fn sum-upto ((n i32)) -> i32 ! (panic)"
   "    (loop [(i i32 0i32) (acc i32 0i32)]"
   "      (if (i32.lt i n)"
   "          (recur (i32.add i 1i32) (i32.add acc i))"
   "          acc))))"))

(defun ct-violating-source ()
  "A module whose three exported functions can each violate their contract."
  (ct-source
   "(module ct/violations"
   "  (version \"0.1\")"
   "  (exports bad-pre bad-post bad-inv)"
   "  (imports)"
   "  (def-fn bad-pre ((a i32) (b i32)) -> i32 ! (panic)"
   "    (pre (i32.ge a b))"
   "    (i32.sub a b))"
   "  (def-fn bad-post ((x i32)) -> i32 ! (panic)"
   "    (post (i32.ge result 0i32))"
   "    x)"
   "  (def-fn bad-inv ((n i32)) -> i32 ! (panic)"
   "    (loop [(i i32 0i32) (acc i32 0i32)]"
   "      (invariant (i32.le acc 5i32))"
   "      (if (i32.lt i n)"
   "          (recur (i32.add i 1i32) (i32.add acc i))"
   "          acc))))"))

(defun ct-with-temp-file (name text function)
  "Write TEXT into a temporary file NAME and call FUNCTION with its pathname string."
  (let ((path (merge-pathnames name (uiop:temporary-directory))))
    (with-open-file (stream path
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-string text stream))
    (unwind-protect
         (funcall function (namestring path))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun ct-run-node-trap-p (wasm-path entry-name args-text)
  "Run ENTRY-NAME on ARGS-TEXT of the module WASM-PATH with node and return the captured
   output and error text. A deterministic WebAssembly trap names the runtime error there."
  (let* ((directory (uiop:temporary-directory))
         (script (merge-pathnames "drogen-contracts-driver.mjs" directory))
         (stdout (merge-pathnames "drogen-contracts-stdout.txt" directory))
         (stderr (merge-pathnames "drogen-contracts-stderr.txt" directory)))
    (with-open-file (stream script
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (format stream "import fs from \"node:fs\";~%")
      (format stream "const bytes = fs.readFileSync(~S);~%" wasm-path)
      (format stream "const { instance } = await WebAssembly.instantiate(bytes, {});~%")
      (format stream "console.log(instance.exports[~S]~A);~%" entry-name args-text))
    (unwind-protect
         (progn
           (dolist (file (list stdout stderr))
             (when (probe-file file)
               (ignore-errors (delete-file file))))
           (uiop:run-program (list "node" (namestring script))
                             :output (namestring stdout)
                             :error-output (namestring stderr)
                             :ignore-error-status t)
           (concatenate 'string
                        (if (probe-file stdout) (uiop:read-file-string stdout) "")
                        (if (probe-file stderr) (uiop:read-file-string stderr) "")))
      (dolist (file (list script stdout stderr))
        (when (probe-file file)
          (ignore-errors (delete-file file)))))))

(defun ct-c-compiler ()
  "The first available C compiler name, or nil when there is none."
  (find-if #'cli-test-program-on-path-p '("cc" "gcc" "clang")))

(defun ct-run-c-trap-p (c-path entry-name args-text)
  "Compile C-PATH with a tiny driver that calls ENTRY-NAME on ARGS-TEXT and return the
   trap text the driver captured from the C runtime."
  (let* ((compiler (ct-c-compiler))
         (directory (uiop:temporary-directory))
         (driver (merge-pathnames "drogen-contracts-driver.c" directory))
         (exe (merge-pathnames (if (uiop:os-windows-p)
                                   "drogen-contracts-driver.exe"
                                   "drogen-contracts-driver")
                               directory))
         (capture (merge-pathnames "drogen-contracts-c-capture.txt" directory))
         (stdout (merge-pathnames "drogen-contracts-c-stdout.txt" directory))
         (include (merge-pathnames
                   (make-pathname :directory '(:relative "include"))
                   (asdf:system-source-directory "drogen"))))
    (with-open-file (stream driver
                            :direction :output
                            :external-format :utf-8
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (format stream "#include ~S~%" c-path)
      (format stream "#include <stdio.h>~%")
      (format stream "int main(void) {~%")
      (format stream "  freopen(~S, \"w\", stderr);~%" (namestring capture))
      (format stream "  setvbuf(stderr, NULL, _IONBF, 0);~%")
      (format stream "  printf(\"%lld\n\", (long long)drg_fn_~A(~A));~%"
              entry-name args-text)
      (format stream "  return 0;~%")
      (format stream "}~%"))
    (unwind-protect
         (progn
           (dolist (file (list stdout capture))
             (when (probe-file file)
               (ignore-errors (delete-file file))))
           (uiop:run-program (list compiler "-std=c99" "-O0" "-I" (namestring include)
                                   "-o" (namestring exe) (namestring driver))
                             :output (namestring stdout)
                             :error-output (namestring stdout)
                             :ignore-error-status t)
           (uiop:run-program (list (namestring exe))
                             :output (namestring stdout)
                             :error-output (namestring stdout)
                             :ignore-error-status t)
           (if (probe-file capture) (uiop:read-file-string capture) ""))
      (dolist (file (list driver exe stdout capture))
        (when (probe-file file)
          (ignore-errors (delete-file file)))))))

;;; -------------------------------------------------------------------------------------
;;; Lowering checks
;;; -------------------------------------------------------------------------------------

(defun ct-check-lowering ()
  (multiple-value-bind (ir diags)
      (drogen:lower-source (ct-with-contracts) :file "contracts-test.drg" :contracts :check)
    (expect-equal "contracts: checked lowering reports no diagnostics" 0 (length diags))
    (expect-true "contracts: checked lowering produces Core IR" (not (null ir)))
    (when ir
      (let ((text (drogen:print-node ir)))
        (expect-true "contracts: the pre check lowers to a div-s trap"
                     (and (search "i32.div-s 1i32 0i32" text) t))
        (expect-true "contracts: the post clause binds result"
                     (and (search "(let result i32" text) t))
        (expect-true "contracts: the invariant lowers inside the loop body"
                     (and (search "(loop ((i i32 0i32) (acc i32 0i32))" text) t))
        (expect-true "contracts: the checked module is valid Core IR"
                     (drogen:check-ir-module ir))))))

(defun ct-check-rejections ()
  (multiple-value-bind (ir diags)
      (drogen:lower-source
       (ct-source
        "(module ct/bad-pred"
        "  (version \"0.1\")"
        "  (exports f)"
        "  (imports)"
        "  (def-fn f ((a i32)) -> i32 ! (panic)"
        "    (pre a)"
        "    a))")
       :file "contracts-bad-pred.drg")
    (declare (ignore ir))
    (expect-true "contracts: a non-bool pre predicate reports DRG-E3003"
                 (has-code-p diags "DRG-E3003")))
  (multiple-value-bind (ir diags)
      (drogen:lower-source
       (ct-source
        "(module ct/bad-clause"
        "  (version \"0.1\")"
        "  (exports f)"
        "  (imports)"
        "  (def-fn f ((a i32)) -> i32 ! (panic)"
        "    (pre)"
        "    a))")
       :file "contracts-bad-clause.drg")
    (declare (ignore ir))
    (expect-true "contracts: a malformed pre clause reports DRG-E3003"
                 (has-code-p diags "DRG-E3003")))
  (multiple-value-bind (ir diags)
      (drogen:lower-source
       (ct-source
        "(module ct/bad-invariant"
        "  (version \"0.1\")"
        "  (exports f)"
        "  (imports)"
        "  (def-fn f ((n i32)) -> i32 ! (panic)"
        "    (loop [(i i32 0i32)]"
        "      (invariant i)"
        "      (if (i32.lt i n) (recur (i32.add i 1i32)) i))))")
       :file "contracts-bad-invariant.drg")
    (declare (ignore ir))
    (expect-true "contracts: a non-bool invariant reports DRG-E3003"
                 (has-code-p diags "DRG-E3003")))
  (multiple-value-bind (ir diags)
      (drogen:lower-source
       (ct-source
        "(module ct/invariant-outside"
        "  (version \"0.1\")"
        "  (exports f)"
        "  (imports)"
        "  (def-fn f ((a i32)) -> i32 ! (panic)"
        "    (invariant (i32.eq a a))"
        "    a))")
       :file "contracts-invariant-outside.drg")
    (declare (ignore ir))
    (expect-true "contracts: an invariant in a def-fn reports DRG-E3003"
                 (has-code-p diags "DRG-E3003"))))

(defun ct-check-strip-identity ()
  (multiple-value-bind (stripped strip-diags)
      (drogen:lower-source (ct-with-contracts) :file "contracts-strip.drg" :contracts :strip)
    (multiple-value-bind (plain plain-diags)
        (drogen:lower-source (ct-without-contracts) :file "contracts-plain.drg")
      (expect-equal "contracts: strip reports no diagnostics" 0 (length strip-diags))
      (expect-equal "contracts: contract free lowering reports no diagnostics"
                    0 (length plain-diags))
      (expect-equal "contracts: strip keeps the Core IR byte identical"
                    (drogen:print-node plain) (drogen:print-node stripped))
      (expect-equal "contracts: strip keeps the WAT output byte identical"
                    (drogen:emit-wat-module plain) (drogen:emit-wat-module stripped))
      (expect-true "contracts: strip keeps the wasm output byte identical"
                   (equalp (drogen:emit-wasm-module plain)
                           (drogen:emit-wasm-module stripped)))
      (expect-equal "contracts: strip keeps the C99 output byte identical"
                    (drogen:emit-c99-module plain) (drogen:emit-c99-module stripped)))))

;;; -------------------------------------------------------------------------------------
;;; CLI checks
;;; -------------------------------------------------------------------------------------

(defun ct-check-cli-usage ()
  (let ((example (namestring (cli-test-example "math_utils"))))
    (dolist (command '("build" "run" "test"))
      (multiple-value-bind (code out err)
          (cli-test-invoke
           (if (string= command "build")
               (list "build" example "--target" "wat" "-o" "ct-out.wat"
                     "--contracts" "invalid")
               (list command example "--contracts" "invalid")))
        (declare (ignore out))
        (expect-equal (format nil "contracts: ~A rejects an invalid --contracts value" command)
                      2 code)
        (expect-true (format nil "contracts: ~A names --contracts in its message" command)
                     (search "--contracts" err))))))

(defun ct-check-cli-run-values ()
  (let ((path (cli-test-write-temp "drogen-contracts-values.drg" (ct-with-contracts))))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "run" path "--fn" "safe-sub" "--args" "10,3"))
             (expect-equal "contracts: wasm run reports no error" "" err)
             (when (cli-test-program-on-path-p "node")
               (expect-equal "contracts: wasm safe-sub passes its contracts" 0 code)
               (expect-equal "contracts: wasm safe-sub returns 7" "7"
                             (string-trim '(#\Newline #\Return #\Space) out))))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "run" path "--target" "c"
                                      "--fn" "sum-upto" "--args" "5"))
             (expect-equal "contracts: c run reports no error" "" err)
             (when (ct-c-compiler)
               (expect-equal "contracts: c sum-upto passes its invariant" 0 code)
               (expect-equal "contracts: c sum-upto returns 10" "10"
                             (string-trim '(#\Newline #\Return #\Space) out)))))
      (when (probe-file path)
        (ignore-errors (delete-file path))))))

(defun ct-check-wasm-traps ()
  (if (not (cli-test-program-on-path-p "node"))
      (expect-true "contracts: wasm trap tests skipped without node" t)
      (let ((source (cli-test-write-temp "drogen-contracts-violations.drg"
                                         (ct-violating-source)))
            (wasm (merge-pathnames "drogen-contracts-violations.wasm"
                                   (uiop:temporary-directory))))
        (unwind-protect
             (progn
               (multiple-value-bind (ir diags)
                   (drogen:lower-source (ct-violating-source)
                                        :file source :contracts :check)
                 (declare (ignore diags))
                 (multiple-value-bind (bytes emit-diags) (drogen:emit-wasm-module ir)
                   (declare (ignore emit-diags))
                   (drogen:write-wasm-file bytes wasm))
                 (expect-true "contracts: violation module builds"
                              (probe-file wasm)))
               (dolist (entry '(("bad-pre" "(3, 10)" "pre")
                                ("bad-post" "(-1)" "post")
                                ("bad-inv" "(10)" "invariant")))
                 (let ((error-text (ct-run-node-trap-p (namestring wasm)
                                                       (first entry) (second entry))))
                   (expect-true
                    (format nil "contracts: violated ~A traps on wasm" (third entry))
                    (search "RuntimeError" error-text)))))
          (dolist (file (list source wasm))
            (when (probe-file file)
              (ignore-errors (delete-file file))))))))

(defun ct-check-c-traps ()
  (if (not (ct-c-compiler))
      (expect-true "contracts: c trap tests skipped without a C compiler" t)
      (let ((source (cli-test-write-temp "drogen-contracts-violations.drg"
                                         (ct-violating-source)))
            (c-file (merge-pathnames "drogen-contracts-violations.c"
                                     (uiop:temporary-directory))))
        (unwind-protect
             (progn
               (multiple-value-bind (ir diags)
                   (drogen:lower-source (ct-violating-source)
                                        :file source :contracts :check)
                 (declare (ignore diags))
                 (multiple-value-bind (text emit-diags) (drogen:emit-c99-module ir)
                   (declare (ignore emit-diags))
                   (drogen:write-c99-file text c-file))
                 (expect-true "contracts: violation C module builds"
                              (probe-file c-file)))
               (dolist (entry '(("bad_x002dpre" "3, 10" "pre")
                                ("bad_x002dpost" "-1" "post")
                                ("bad_x002dinv" "10" "invariant")))
                 (let ((error-text (ct-run-c-trap-p (namestring c-file)
                                                    (first entry)
                                                    (second entry))))
                   (expect-true
                    (format nil "contracts: violated ~A traps on C99" (third entry))
                    (search "drogen trap" error-text)))))
          (dolist (file (list source c-file))
            (when (probe-file file)
              (ignore-errors (delete-file file))))))))

(defun run-contracts-tests ()
  "Run every contract annotation check and return the number of checks that passed."
  (let ((*check-count* 0))
    (ct-check-lowering)
    (ct-check-rejections)
    (ct-check-strip-identity)
    (ct-check-cli-usage)
    (ct-check-cli-run-values)
    (ct-check-wasm-traps)
    (ct-check-c-traps)
    (when (zerop *check-count*)
      (error "contracts checks produced no checks"))
    *check-count*))
