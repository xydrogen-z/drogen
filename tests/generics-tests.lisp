;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for parametric generics and deterministic monomorphization (issue #87).
;;;
;;; A generic declaration names its type parameters in square brackets right after the
;;; declared name, and an instantiation names its type arguments the same way. The pass of
;;; src/generics.lisp runs on the surface AST before lowering, so every check below either
;;; reads the monomorphized program it returns or drives the whole pipeline past it.
;;;
;;; The three properties the pass promises are checked directly: one specialization per
;;; mangled name, lexicographic emission order independent of the order of the call sites,
;;; and a program without generics coming back untouched.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun gt-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun gt-monomorphized (source)
  "The monomorphization of SOURCE as (values program-text diagnostics)."
  (multiple-value-bind (nodes diagnostics)
      (drogen:monomorphize-source source :file "generics-test.drg")
    (values (and nodes (drogen:print-program nodes)) diagnostics)))

(defun gt-count (needle text)
  "The number of times NEEDLE appears in TEXT."
  (let ((count 0)
        (start 0))
    (loop
      (let ((found (search needle text :start2 start)))
        (when (null found) (return count))
        (setf count (1+ count)
              start (+ found 1))))))

(defun gt-tokens (text)
  "The whitespace and delimiter separated words of TEXT, in order."
  (let ((tokens '())
        (current '()))
    (flet ((flush ()
             (when current
               (push (coerce (nreverse current) 'string) tokens)
               (setf current '()))))
      (loop for character across text
            do (if (member character '(#\( #\) #\[ #\] #\Space #\Newline #\Tab) :test #'char=)
                   (flush)
                   (push character current)))
      (flush))
    (nreverse tokens)))

(defun gt-declaration-order (text)
  "The mangled declaration names of TEXT in the order they appear."
  (let ((tokens (gt-tokens text))
        (names '()))
    (loop for (keyword name) on tokens
          when (and (member keyword '("def-fn" "def-struct") :test #'string=)
                    name
                    (search "__" name))
            do (push name names))
    (nreverse names)))

(defun gt-codes (diagnostics)
  "The diagnostic codes of DIAGNOSTICS in order."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun gt-generic-library (&rest member-lines)
  "A module that declares the generic library the checks instantiate.
   MEMBER-LINES are appended after the generic declarations."
  (gt-source
   "(module gt/generics"
   "  (version \"0.1\")"
   "  (exports identity)"
   "  (imports)"
   "  (def-fn identity [t] ((x t)) -> t ! (pure)"
   "    x)"
   "  (def-fn double-id [t] ((x t)) -> t ! (pure)"
   "    (identity [t] x))"
   "  (def-fn pick-first [a b] ((x a) (y b)) -> a ! (pure)"
   "    x)"
   "  (def-struct pair [a b]"
   "    (first a)"
   "    (second b))"
   (format nil "  ~{~A~^~%~}" member-lines)
   ")"))

;;; -------------------------------------------------------------------------------------
;;; Specialization of the four scalar instantiations
;;; -------------------------------------------------------------------------------------

(defun gt-check-identity ()
  "identity, double-id, and pick-first instantiated at i32, i64, f64, and bool."
  (let ((source
         (gt-source
          "(module gt/generics"
          "  (version \"0.1\")"
          "  (exports use-all)"
          "  (imports)"
          "  (def-fn identity [t] ((x t)) -> t ! (pure)"
          "    x)"
          "  (def-fn double-id [t] ((x t)) -> t ! (pure)"
          "    (identity [t] x))"
          "  (def-fn pick-first [a b] ((x a) (y b)) -> a ! (pure)"
          "    x)"
          "  (def-fn use-all ((n i32) (m i64) (f f64) (b bool)) -> f64 ! (pure)"
          "    (f64.add (identity [f64] f)"
          "             (f64.add (f64.from-i64 (i64.add (double-id [i64] m)"
          "                                             (i64.from-i32 (i32.add (identity [i32] n)"
          "                                                                    (pick-first [i32 i64] n m)))))"
          "                      (if (identity [bool] b) 1.5f64 0.5f64)))))")))
    (multiple-value-bind (text diagnostics) (gt-monomorphized source)
      (expect-equal "generics: four scalar instantiations report no diagnostic"
                    0 (length diagnostics))
      (expect-true "generics: the program is produced" (not (null text)))
      (dolist (name '("identity__i32" "identity__i64" "identity__f64" "identity__bool"))
        (expect-equal (format nil "generics: ~A is emitted exactly once" name)
                      1 (gt-count (format nil "(def-fn ~A " name) text)))
      (expect-equal "generics: double-id__i64 is emitted"
                    1 (gt-count "(def-fn double-id__i64 " text))
      (expect-equal "generics: pick-first__i32_i64 is emitted"
                    1 (gt-count "(def-fn pick-first__i32_i64 " text))
      ;; the transitive call inside the specialization reaches the mangled callee
      (expect-true "generics: double-id__i64 calls identity__i64"
                   (not (null (search "(def-fn double-id__i64 ((x i64)) -> i64 ! (pure) (identity__i64 x))"
                                      text))))
      ;; no generic declaration and no type argument list is left behind
      (expect-true "generics: the generic identity template is stripped"
                   (null (search "(def-fn identity (" text)))
      (expect-true "generics: no type argument list survives"
                   (null (search "[" text))))))

(defun gt-check-dedup ()
  "Two call sites of the same instantiation share one specialization."
  (let ((source
         (gt-generic-library
          "(def-fn twice ((n i32)) -> i32 ! (pure)"
          "    (i32.add (identity [i32] n) (identity [i32] n)))")))
    (multiple-value-bind (text diagnostics) (gt-monomorphized source)
      (expect-equal "generics: the deduplicated module reports no diagnostic"
                    0 (length diagnostics))
      (expect-equal "generics: one identity__i32 declaration for two call sites"
                    1 (gt-count "(def-fn identity__i32 " text))
      (expect-equal "generics: both call sites are rewritten"
                    2 (gt-count "(identity__i32 n)" text))
      ;; double-id is never instantiated, so it emits nothing
      (expect-equal "generics: an uninstantiated generic emits nothing"
                    0 (gt-count "double-id__" text)))))

(defun gt-check-order ()
  "The emission order does not depend on the order of the call sites."
  (let ((forward
         (gt-generic-library
          "(def-fn both ((f f64) (n i32)) -> i32 ! (pure)"
          "    (i32.add (identity [i32] n) (identity [i32] (identity [i32] n))))"
          "(def-fn uses-float ((f f64)) -> f64 ! (pure)"
          "    (identity [f64] f))"))
        (backward
         (gt-source
          "(module gt/generics"
          "  (version \"0.1\")"
          "  (exports identity)"
          "  (imports)"
          "  (def-fn identity [t] ((x t)) -> t ! (pure)"
          "    x)"
          "  (def-fn uses-float ((f f64)) -> f64 ! (pure)"
          "    (identity [f64] f))"
          "  (def-fn both ((f f64) (n i32)) -> i32 ! (pure)"
          "    (i32.add (identity [i32] n) (identity [i32] (identity [i32] n))))"
          ")")))
    (multiple-value-bind (forward-text forward-diags) (gt-monomorphized forward)
      (multiple-value-bind (backward-text backward-diags) (gt-monomorphized backward)
        (expect-equal "generics: the forward module reports no diagnostic"
                      0 (length forward-diags))
        (expect-equal "generics: the backward module reports no diagnostic"
                      0 (length backward-diags))
        (expect-equal "generics: the specialization order is lexicographic"
                      '("identity__f64" "identity__i32")
                      (gt-declaration-order forward-text))
        (expect-equal "generics: the reversed call site order emits the same order"
                      (gt-declaration-order forward-text)
                      (gt-declaration-order backward-text))
        (expect-equal "generics: the three i32 call sites share one specialization"
                      1 (gt-count "(def-fn identity__i32 " forward-text))
        (dolist (text (list forward-text backward-text))
          (expect-true "generics: the exported generic expands in sorted order"
                       (not (null (search "(exports identity__f64 identity__i32)" text)))))))))

(defun gt-check-structs ()
  "A generic struct instantiation at a type position."
  (let ((source
         (gt-generic-library
          "(def-fn pair-total ((a i32) (b i64)) -> i32 ! (alloc)"
          "    (let [(size i32 (struct-size (pair [i32 i64])))"
          "          (p i32 (alloc-bytes size))"
          "          (wrote-a unit (field-set p (pair [i32 i64]) first a))"
          "          (wrote-b unit (field-set p (pair [i32 i64]) second b))"
          "          (back-a i32 (field-get p (pair [i32 i64]) first))"
          "          (back-b i64 (field-get p (pair [i32 i64]) second))]"
          "      (i32.add back-a (i64.to-i32-wrap back-b))))")))
    (multiple-value-bind (text diagnostics) (gt-monomorphized source)
      (expect-equal "generics: the generic struct module reports no diagnostic"
                    0 (length diagnostics))
      (expect-equal "generics: the struct specialization carries the substituted fields"
                    1 (gt-count "(def-struct pair__i32_i64 (first i32) (second i64))" text))
      (expect-true "generics: the struct template is stripped"
                   (null (search "(def-struct pair " text)))
      (expect-equal "generics: every type position names the mangled struct"
                    6 (gt-count "pair__i32_i64" text))
      (multiple-value-bind (ir lower-diags) (drogen:lower-source source)
        (expect-equal "generics: the struct specialization lowers cleanly"
                      0 (length lower-diags))
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (expect-true "generics: the struct specialization checks"
                       (and ok (null check-diags))))))))

;;; -------------------------------------------------------------------------------------
;;; Rejections
;;; -------------------------------------------------------------------------------------

(defun gt-check-rejections ()
  "The four malformed generic forms each carry their stable code."
  (flet ((first-code (source)
           (multiple-value-bind (text diagnostics) (gt-monomorphized source)
             (declare (ignore text))
             (first (gt-codes diagnostics)))))
    (expect-equal "generics: a wrong type argument count is DRG-E3002"
                  "DRG-E3002"
                  (first-code
                   (gt-generic-library
                    "(def-fn use ((n i32)) -> i32 ! (pure)"
                    "    (identity [i32 i64] n))")))
    (expect-equal "generics: a duplicate type parameter is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module gt/generics"
                    "  (version \"0.1\")"
                    "  (exports)"
                    "  (imports)"
                    "  (def-fn twice [t t] ((x t)) -> t ! (pure)"
                    "    x))")))
    (expect-equal "generics: a non generic callee with type arguments is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module gt/generics"
                    "  (version \"0.1\")"
                    "  (exports square)"
                    "  (imports)"
                    "  (def-fn square ((x i32)) -> i32 ! (pure)"
                    "    (i32.mul x x))"
                    "  (def-fn use ((n i32)) -> i32 ! (pure)"
                    "    (square [i32] n)))")))
    (expect-equal "generics: an unknown type argument is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-generic-library
                    "(def-fn use ((n i32)) -> i32 ! (pure)"
                    "    (identity [imaginary] n))")))
    (expect-equal "generics: an empty type argument list is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-generic-library
                    "(def-fn use ((n i32)) -> i32 ! (pure)"
                    "    (identity [] n))")))
    (expect-equal "generics: two generic declarations of one name are DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-source
                    "(module gt/generics"
                    "  (version \"0.1\")"
                    "  (exports)"
                    "  (imports)"
                    "  (def-fn identity [t] ((x t)) -> t ! (pure)"
                    "    x)"
                    "  (def-struct identity [t]"
                    "    (only t)))")))
    (expect-equal "generics: a generic struct instantiated with value arguments is DRG-E3003"
                  "DRG-E3003"
                  (first-code
                   (gt-generic-library
                    "(def-fn use ((n i32)) -> i32 ! (pure)"
                    "    (pair [i32 i64] n))"))))
  ;; a rejected program never yields a partial tree
  (multiple-value-bind (nodes diagnostics)
      (drogen:monomorphize-source
       (gt-generic-library
        "(def-fn use ((n i32)) -> i32 ! (pure)"
        "    (identity [i32 i64] n))"))
    (expect-true "generics: a rejected program yields no tree" (null nodes))
    (expect-true "generics: the diagnostic carries a source span"
                 (not (null (drogen:diagnostic-span (first diagnostics)))))
    (expect-equal "generics: the diagnostic names the generics stage"
                  "generics" (drogen:diagnostic-stage (first diagnostics)))))

(defun gt-check-type-mismatch ()
  "An instantiation whose argument does not fit the substitution is DRG-E3003."
  (let ((source
         (gt-generic-library
          "(def-fn use ((n i32)) -> bool ! (pure)"
          "    (identity [bool] n))")))
    (multiple-value-bind (text diagnostics) (gt-monomorphized source)
      (expect-true "generics: the mismatched instantiation monomorphizes"
                   (and (not (null text)) (null diagnostics)))
      (expect-equal "generics: the specialization takes a bool"
                    1 (gt-count "(def-fn identity__bool ((x bool)) -> bool ! (pure) x)" text)))
    (multiple-value-bind (ir lower-diags) (drogen:lower-source source)
      (expect-equal "generics: the mismatched instantiation lowers" 0 (length lower-diags))
      (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
        (declare (ignore ok))
        (expect-true "generics: the checker rejects the i32 argument for a bool parameter"
                     (not (null (member "DRG-E3003" (gt-codes check-diags) :test #'string=))))))))

;;; -------------------------------------------------------------------------------------
;;; A module without generics is untouched
;;; -------------------------------------------------------------------------------------

(defun gt-check-untouched ()
  "The pass returns a non generic module node for node, and its output is byte identical."
  (dolist (name '("math_utils" "loops"))
    (let* ((path (cli-test-example name))
           (source (uiop:read-file-string path :external-format :utf-8)))
      (multiple-value-bind (nodes reader-diags) (drogen:read-source source :file name)
        (expect-equal (format nil "generics: ~A reads cleanly" name)
                      0 (length reader-diags))
        (multiple-value-bind (monomorphic diagnostics)
            (drogen:monomorphize-module nodes)
          (expect-equal (format nil "generics: ~A reports no diagnostic" name)
                        0 (length diagnostics))
          (expect-true (format nil "generics: ~A comes back as the very same list" name)
                       (eq nodes monomorphic))
          (expect-equal (format nil "generics: ~A prints identically" name)
                        (drogen:print-program nodes)
                        (drogen:print-program monomorphic)))))
    (let ((source (uiop:read-file-string (cli-test-example name) :external-format :utf-8)))
      (multiple-value-bind (first-ir first-diags) (drogen:lower-source source :file name)
        (expect-equal (format nil "generics: ~A still lowers without diagnostics" name)
                      0 (length first-diags))
        (multiple-value-bind (first-bytes first-emit-diags)
            (drogen:emit-wasm-module first-ir)
          (expect-equal (format nil "generics: ~A still emits without diagnostics" name)
                        0 (length first-emit-diags))
          (multiple-value-bind (second-ir second-diags)
              (drogen:lower-source source :file name)
            (declare (ignore second-diags))
            (multiple-value-bind (second-bytes second-emit-diags)
                (drogen:emit-wasm-module second-ir)
              (declare (ignore second-emit-diags))
              (expect-true (format nil "generics: ~A is byte identical across runs" name)
                           (equalp first-bytes second-bytes)))))))))

;;; -------------------------------------------------------------------------------------
;;; End to end execution of the demo on Wasm and on C99
;;; -------------------------------------------------------------------------------------

(defun gt-write-driver (directory files)
  "Write each (name . text) of FILES into DIRECTORY and return their namestrings."
  (let ((paths '()))
    (dolist (entry files)
      (let ((path (merge-pathnames (car entry) directory)))
        (with-open-file (stream path
                                :direction :output
                                :external-format :utf-8
                                :if-exists :supersede
                                :if-does-not-exist :create)
          (write-string (cdr entry) stream))
        (push path paths)))
    (nreverse paths)))

(defun gt-normalize-newlines (text)
  "TEXT without carriage returns, so the CR of a Windows C driver prints like node."
  (remove #\Return text))

(defun gt-wasm-values (wasm-path)
  "The newline separated report of the demo entry points run on WASM-PATH, or nil.
   The whole report is one node invocation, so the six values cost one process."
  (let* ((directory (uiop:temporary-directory))
         (paths (gt-write-driver
                 directory
                 (list
                  (cons "drogen-generics-driver.mjs"
                        (format nil
                                "import fs from \"node:fs\";~%~
                                 const bytes = fs.readFileSync(~S);~%~
                                 const { instance } = await WebAssembly.instantiate(bytes, {});~%~
                                 const e = instance.exports;~%~
                                 console.log(e.identity__i32(42));~%~
                                 console.log(String(e.identity__i64(5000000000n)));~%~
                                 console.log(String(e.doubled(5000000000n)));~%~
                                 console.log(e[\"pick-i32\"](9));~%~
                                 console.log(e[\"pair-size\"]());~%~
                                 console.log(e[\"pair-sum\"](3, 5000000000n));~%"
                                wasm-path)))))
         (script (first paths)))
    (unwind-protect
         (gt-normalize-newlines
          (uiop:run-program (list "node" (namestring script))
                            :output :string
                            :error-output :string
                            :ignore-error-status t))
      (when (probe-file script)
        (ignore-errors (delete-file script))))))

(defun gt-c99-values (c-path)
  "The newline separated report of the demo entry points run on the C module C-PATH,
   or nil when no C compiler is installed."
  (let* ((compiler (find-if #'cli-test-program-on-path-p '("clang" "gcc" "cc")))
         (directory (uiop:temporary-directory))
         (driver (merge-pathnames "drogen-generics-driver.c" directory))
         (exe (merge-pathnames (if (uiop:os-windows-p)
                                   "drogen-generics-driver.exe"
                                   "drogen-generics-driver")
                               directory))
         (include (merge-pathnames (make-pathname :directory '(:relative "include"))
                                   (asdf:system-source-directory "drogen"))))
    (when compiler
      (unwind-protect
           (progn
             (with-open-file (stream driver
                                     :direction :output
                                     :external-format :utf-8
                                     :if-exists :supersede
                                     :if-does-not-exist :create)
               (format stream "#include ~S~%" c-path)
               (format stream "#include <stdio.h>~%")
               (format stream "int main(void) {~%")
               (format stream "  printf(\"%d\\n\", drg_fn_identity_x005f_x005fi32(42));~%")
               (format stream "  printf(\"%lld\\n\", (long long)drg_fn_identity_x005f_x005fi64(5000000000LL));~%")
               (format stream "  printf(\"%lld\\n\", (long long)drg_fn_doubled(5000000000LL));~%")
               (format stream "  printf(\"%d\\n\", drg_fn_pick_x002di32(9));~%")
               (format stream "  printf(\"%d\\n\", drg_fn_pair_x002dsize());~%")
               (format stream "  printf(\"%d\\n\", drg_fn_pair_x002dsum(3, 5000000000LL));~%")
               (format stream "  return 0;~%")
               (format stream "}~%"))
             (uiop:run-program (list compiler "-std=c99" "-Wall" "-Wextra" "-Werror"
                                     "-I" (namestring include)
                                     "-o" (namestring exe) (namestring driver))
                               :output :string
                               :error-output :string
                               :ignore-error-status t)
             (when (probe-file exe)
               (gt-normalize-newlines
                (uiop:run-program (list (namestring exe))
                                  :output :string
                                  :error-output :string
                                  :ignore-error-status t))))
        (dolist (file (list driver exe))
          (when (probe-file file)
            (ignore-errors (delete-file file))))))))

(defun gt-check-demo ()
  "examples/generics_demo.drg builds and runs with the same values on both backends."
  (let* ((source-path (cli-test-example "generics_demo"))
         (directory (uiop:temporary-directory))
         (wasm (merge-pathnames "drogen-generics-demo.wasm" directory))
         (c-file (merge-pathnames "drogen-generics-demo.c" directory))
         (expected (format nil "42~%5000000000~%10000000000~%9~%16~%705032707~%")))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "check" (namestring source-path)))
             (declare (ignore out))
             (expect-equal "generics: the demo checks cleanly" 0 code)
             (expect-equal "generics: the demo reports no diagnostic" "" err))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "build" (namestring source-path)
                                      "--target" "wasm" "-o" (namestring wasm)))
             (declare (ignore out))
             (expect-equal "generics: the demo builds for wasm" 0 code)
             (expect-equal "generics: the wasm build reports no diagnostic" "" err))
           (expect-true "generics: the wasm artifact exists" (probe-file wasm))
           (if (not (cli-test-program-on-path-p "node"))
               (expect-true "generics: wasm execution skipped without node" t)
               (let ((text (gt-wasm-values (namestring wasm))))
                 (expect-equal "generics: the wasm values match" expected text)))
           (multiple-value-bind (code out err)
               (cli-test-invoke (list "build" (namestring source-path)
                                      "--target" "c" "-o" (namestring c-file)))
             (declare (ignore out))
             (expect-equal "generics: the demo builds for c" 0 code)
             (expect-equal "generics: the c build reports no diagnostic" "" err))
           (expect-true "generics: the c artifact exists" (probe-file c-file))
           (if (not (find-if #'cli-test-program-on-path-p '("clang" "gcc" "cc")))
               (expect-true "generics: c execution skipped without a C compiler" t)
               (let ((text (gt-c99-values (namestring c-file))))
                 (expect-equal "generics: the c values match the wasm values" expected text))))
      (dolist (file (list wasm c-file))
        (when (probe-file file)
          (ignore-errors (delete-file file)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-generics-tests ()
  "Run every generic monomorphization check and return the number of checks that passed."
  (let ((*check-count* 0))
    (gt-check-identity)
    (gt-check-dedup)
    (gt-check-order)
    (gt-check-structs)
    (gt-check-rejections)
    (gt-check-type-mismatch)
    (gt-check-untouched)
    (gt-check-demo)
    (when (zerop *check-count*)
      (error "generics checks produced no checks"))
    *check-count*))
