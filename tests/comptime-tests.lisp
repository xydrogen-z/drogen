;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for compile-time evaluation of issue #176: const-fn, comptime, static-assert.
;;;
;;; Every fixture is a surface module written as source text and lowered through the
;;; public entry points, so the tests exercise the same path as the driver: read-source,
;;; lower-module (which runs the comptime phase between monomorphization and lowering),
;;; and both backends. The folded artifact of a comptime value must be byte-identical to
;;; the artifact of the same module written with the literal by hand.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun cte-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun ct-lower-text (text)
  "Read and lower TEXT, returning (values ir diagnostics)."
  (multiple-value-bind (nodes read-diags) (drogen:read-source text :file "comptime-test.drg")
    (if read-diags
        (values nil read-diags)
        (drogen:lower-module nodes))))

(defun ct-codes (diagnostics)
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun ct-wasm-bytes (ir)
  (multiple-value-bind (bytes diags) (drogen:emit-wasm-module ir)
    (declare (ignore diags))
    bytes))

(defun ct-c99-text (ir)
  (multiple-value-bind (text diags) (drogen:emit-c99-module ir)
    (declare (ignore diags))
    text))

(defun ct-expect-clean (label text)
  "Lower TEXT and expect no diagnostics and a Core IR node."
  (multiple-value-bind (ir diags) (ct-lower-text text)
    (expect-equal (format nil "~A: no diagnostics~@[ (~{~A~^, ~})~]" label (ct-codes diags))
                  0 (length diags))
    (expect-true (format nil "~A: produces Core IR" label) (not (null ir)))
    ir))

;;; -------------------------------------------------------------------------------------
;;; const-fn folding and comptime expressions
;;; -------------------------------------------------------------------------------------

(defun ct-check-const-fn-folding ()
  (let* ((folded (cte-source
                  "(module ct/fold"
                  "  (version \"0.1\")"
                  "  (exports f)"
                  "  (imports)"
                  "  (const-fn add2 ((x i32)) -> i32 ! (pure) (i32.add x 2i32))"
                  "  (def-fn f ((a i32)) -> i32 ! (pure)"
                  "    (i32.add (comptime (add2 5i32)) a)))"))
         (literal (cte-source
                   "(module ct/fold"
                   "  (version \"0.1\")"
                   "  (exports f)"
                   "  (imports)"
                   "  (def-fn f ((a i32)) -> i32 ! (pure)"
                   "    (i32.add 7i32 a)))"))
         (ir (ct-expect-clean "comptime: const-fn folding" folded))
         (literal-ir (ct-expect-clean "comptime: hand literal" literal)))
    (expect-equal "comptime: const-fn folds to the same Core IR as the literal"
                  (drogen:print-node literal-ir)
                  (drogen:print-node ir))
    (expect-true "comptime: folded wasm bytes equal the literal bytes"
                 (equalp (ct-wasm-bytes literal-ir) (ct-wasm-bytes ir)))
    (expect-equal "comptime: folded C99 text equals the literal text"
                  (ct-c99-text literal-ir)
                  (ct-c99-text ir))))

(defun ct-check-comptime-loop ()
  (let* ((folded (cte-source
                  "(module ct/sum"
                  "  (version \"0.1\")"
                  "  (exports g)"
                  "  (imports)"
                  "  (const-fn sum ((n i32)) -> i32 ! (pure)"
                  "    (loop [(acc i32 0i32) (i i32 0i32)]"
                  "      (if (i32.lt i n)"
                  "          (recur (i32.add acc i) (i32.add i 1i32))"
                  "          acc)))"
                  "  (def-fn g ((x i32)) -> i32 ! (pure)"
                  "    (i32.add (comptime (sum 10i32)) x)))"))
         (literal (cte-source
                   "(module ct/sum"
                   "  (version \"0.1\")"
                   "  (exports g)"
                   "  (imports)"
                   "  (def-fn g ((x i32)) -> i32 ! (pure)"
                   "    (i32.add 45i32 x)))"))
         (ir (ct-expect-clean "comptime: loop over const-fn" folded))
         (literal-ir (ct-expect-clean "comptime: loop literal" literal)))
    (expect-equal "comptime: a bounded loop folds to the closed form"
                  (drogen:print-node literal-ir)
                  (drogen:print-node ir))))

(defun ct-check-comptime-let-if ()
  (let* ((folded (cte-source
                  "(module ct/let"
                  "  (version \"0.1\")"
                  "  (exports h)"
                  "  (imports)"
                  "  (def-fn h ((x i32)) -> i32 ! (pure)"
                  "    (let [(k i32 3i32)]"
                  "      (i32.add (comptime (if (i32.gt k 2i32) (i32.mul k 4i32) 0i32)) x))))"))
         (literal (cte-source
                   "(module ct/let"
                   "  (version \"0.1\")"
                   "  (exports h)"
                   "  (imports)"
                   "  (def-fn h ((x i32)) -> i32 ! (pure)"
                   "    (let [(k i32 3i32)]"
                   "      (i32.add 12i32 x))))"))
         (ir (ct-expect-clean "comptime: let and if" folded))
         (literal-ir (ct-expect-clean "comptime: let and if literal" literal)))
    (expect-equal "comptime: let-bound constant folds through if"
                  (drogen:print-node literal-ir)
                  (drogen:print-node ir))))

(defun ct-check-comptime-match ()
  (let* ((folded (cte-source
                  "(module ct/match"
                  "  (version \"0.1\")"
                  "  (exports m)"
                  "  (imports)"
                  "  (def-fn m ((x i32)) -> i32 ! (pure)"
                  "    (i32.add (comptime (match 2i32 (0i32 10i32) (_ 20i32))) x)))"))
         (literal (cte-source
                   "(module ct/match"
                   "  (version \"0.1\")"
                   "  (exports m)"
                   "  (imports)"
                   "  (def-fn m ((x i32)) -> i32 ! (pure)"
                   "    (i32.add 20i32 x)))"))
         (ir (ct-expect-clean "comptime: literal match" folded))
         (literal-ir (ct-expect-clean "comptime: literal match literal" literal)))
    (expect-equal "comptime: match arm folds to a literal"
                  (drogen:print-node literal-ir)
                  (drogen:print-node ir))))

(defun ct-check-comptime-module-const ()
  (let* ((folded (cte-source
                  "(module ct/const"
                  "  (version \"0.1\")"
                  "  (exports c)"
                  "  (imports)"
                  "  (def-const base i32 5i32)"
                  "  (def-const folded i32 (comptime (i32.add base 3i32)))"
                  "  (def-fn c ((x i32)) -> i32 ! (pure) (i32.add folded x)))"))
         (literal (cte-source
                   "(module ct/const"
                   "  (version \"0.1\")"
                   "  (exports c)"
                   "  (imports)"
                   "  (def-const base i32 5i32)"
                   "  (def-const folded i32 8i32)"
                   "  (def-fn c ((x i32)) -> i32 ! (pure) (i32.add folded x)))"))
         (ir (ct-expect-clean "comptime: module constant initializer" folded))
         (literal-ir (ct-expect-clean "comptime: module constant literal" literal)))
    (expect-equal "comptime: a folded def-const equals the literal initializer"
                  (drogen:print-node literal-ir)
                  (drogen:print-node ir))))

;;; -------------------------------------------------------------------------------------
;;; static-assert
;;; -------------------------------------------------------------------------------------

(defun ct-check-static-assert-pass ()
  (let* ((with-assert (cte-source
                       "(module ct/assert-ok"
                       "  (version \"0.1\")"
                       "  (exports f)"
                       "  (imports)"
                       "  (static-assert (i32.eq (i32.add 1i32 2i32) 3i32) \"one plus two is three\")"
                       "  (def-fn f ((x i32)) -> i32 ! (pure) x))"))
         (without (cte-source
                   "(module ct/assert-ok"
                   "  (version \"0.1\")"
                   "  (exports f)"
                   "  (imports)"
                   "  (def-fn f ((x i32)) -> i32 ! (pure) x))"))
         (ir (ct-expect-clean "comptime: passing static-assert" with-assert))
         (plain-ir (ct-expect-clean "comptime: module without assertion" without)))
    (expect-equal "comptime: a passing static-assert emits the same Core IR"
                  (drogen:print-node plain-ir)
                  (drogen:print-node ir))
    (expect-true "comptime: a passing static-assert emits the same wasm bytes"
                 (equalp (ct-wasm-bytes plain-ir) (ct-wasm-bytes ir)))))

(defun ct-check-static-assert-fail ()
  (let ((text (cte-source
               "(module ct/assert-fail"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (static-assert (i32.eq 1i32 2i32) \"one is not two\")"
               "  (def-fn f ((x i32)) -> i32 ! (pure) x))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: a failing static-assert returns no Core IR" (null ir))
      (expect-equal "comptime: a failing static-assert reports one diagnostic" 1 (length diags))
      (expect-true "comptime: a failing static-assert reports DRG-E7002"
                   (member "DRG-E7002" (ct-codes diags) :test #'string=))
      (expect-true "comptime: the diagnostic stage is comptime"
                   (every (lambda (diag) (equal "comptime" (drogen:diagnostic-stage diag))) diags))
      (expect-true "comptime: the diagnostic message carries the author string verbatim"
                   (not (null (search "one is not two"
                                      (drogen:diagnostic-message (first diags))))))
      (expect-true "comptime: the diagnostic carries a span"
                   (not (null (drogen:diagnostic-span (first diags)))))
      (expect-true "comptime: the diagnostic carries a repair hint"
                   (not (null (drogen:diagnostic-repair-hint (first diags))))))))

;;; -------------------------------------------------------------------------------------
;;; Rejection of effectful, non-constant, and over-budget evaluation
;;; -------------------------------------------------------------------------------------

(defun ct-check-effectful-rejection ()
  (let ((text (cte-source
               "(module ct/effect"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (def-fn f ((x i32)) -> i32 ! (pure)"
               "    (i32.add (comptime (print-i64 1i64)) x)))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: an effectful operand returns no Core IR" (null ir))
      (expect-true "comptime: an effectful operand reports DRG-E7001"
                   (member "DRG-E7001" (ct-codes diags) :test #'string=))))
  ;; A const-fn whose declared effect set is not pure is also DRG-E7001.
  (let ((text (cte-source
               "(module ct/effect-decl"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (const-fn impure ((x i32)) -> i32 ! (io) x)"
               "  (def-fn f ((x i32)) -> i32 ! (pure) x))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: an impure const-fn returns no Core IR" (null ir))
      (expect-true "comptime: an impure const-fn reports DRG-E7001"
                   (member "DRG-E7001" (ct-codes diags) :test #'string=))))
  ;; A runtime call to a const-fn has no lowering and is DRG-E7001.
  (let ((text (cte-source
               "(module ct/runtime-call"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (const-fn add1 ((x i32)) -> i32 ! (pure) (i32.add x 1i32))"
               "  (def-fn f ((x i32)) -> i32 ! (pure) (add1 x)))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: a runtime const-fn call returns no Core IR" (null ir))
      (expect-true "comptime: a runtime const-fn call reports DRG-E7001"
                   (member "DRG-E7001" (ct-codes diags) :test #'string=)))))

(defun ct-check-non-constant-rejection ()
  ;; A comptime expression that depends on a runtime parameter is DRG-E7004.
  (let ((text (cte-source
               "(module ct/nonconst"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (def-fn f ((x i32)) -> i32 ! (pure) (comptime x)))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: a runtime parameter returns no Core IR" (null ir))
      (expect-true "comptime: a runtime parameter reports DRG-E7004"
                   (member "DRG-E7004" (ct-codes diags) :test #'string=))))
  ;; Division by zero is rejected at compile time, never folded and never deferred.
  (let ((text (cte-source
               "(module ct/div-zero"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (def-fn f ((x i32)) -> i32 ! (pure)"
               "    (i32.add (comptime (i32.div-s 1i32 0i32)) x)))")))
    (multiple-value-bind (ir diags) (ct-lower-text text)
      (expect-true "comptime: division by zero returns no Core IR" (null ir))
      (expect-true "comptime: division by zero reports DRG-E7004"
                   (member "DRG-E7004" (ct-codes diags) :test #'string=)))))

(defun ct-check-fuel-bound ()
  ;; A long const-fn loop exhausts the deterministic fuel budget with DRG-E7003.
  (let ((long-text (cte-source
                    "(module ct/fuel"
                    "  (version \"0.1\")"
                    "  (exports f)"
                    "  (imports)"
                    "  (const-fn spin ((n i32)) -> i32 ! (pure)"
                    "    (loop [(i i32 0i32)]"
                    "      (if (i32.lt i 1000i32) (recur (i32.add i 1i32)) i)))"
                    "  (def-fn f ((x i32)) -> i32 ! (pure)"
                    "    (i32.add (comptime (spin 1i32)) x)))"))
        (finite-text (cte-source
                      "(module ct/fuel-finite"
                      "  (version \"0.1\")"
                      "  (exports f)"
                      "  (imports)"
                      "  (const-fn spin ((n i32)) -> i32 ! (pure)"
                      "    (loop [(i i32 0i32)]"
                      "      (if (i32.lt i 5i32) (recur (i32.add i 1i32)) i)))"
                      "  (def-fn f ((x i32)) -> i32 ! (pure)"
                      "    (i32.add (comptime (spin 1i32)) x)))")))
    (let ((drogen::*comptime-default-fuel* 10))
      (multiple-value-bind (ir diags) (ct-lower-text long-text)
        (expect-true "comptime: an over-budget loop returns no Core IR" (null ir))
        (expect-true "comptime: an over-budget loop reports DRG-E7003"
                     (member "DRG-E7003" (ct-codes diags) :test #'string=))
        (expect-true "comptime: the fuel diagnostic carries a repair hint"
                     (every (lambda (diag) (not (null (drogen:diagnostic-repair-hint diag)))) diags))
        ;; two runs over the same input produce byte-identical diagnostics
        (multiple-value-bind (ir-2 diags-2) (ct-lower-text long-text)
          (declare (ignore ir-2))
          (expect-equal "comptime: fuel diagnostics are deterministic"
                        (mapcar #'drogen:diagnostic-message diags)
                        (mapcar #'drogen:diagnostic-message diags-2)))))
    ;; A finite loop inside a larger budget still compiles.
    (let ((drogen::*comptime-default-fuel* 500))
      (ct-expect-clean "comptime: a finite loop within budget" finite-text))))

;;; -------------------------------------------------------------------------------------
;;; Determinism
;;; -------------------------------------------------------------------------------------

(defun ct-check-determinism ()
  (let ((text (cte-source
               "(module ct/det"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (const-fn triple ((x i32)) -> i32 ! (pure) (i32.mul x 3i32))"
               "  (def-fn f ((a i32)) -> i32 ! (pure)"
               "    (i32.add (comptime (triple 4i32)) a)))")))
    (multiple-value-bind (ir-1) (ct-lower-text text)
      (multiple-value-bind (ir-2) (ct-lower-text text)
        (expect-equal "comptime: two lowerings produce identical Core IR"
                      (drogen:print-node ir-1)
                      (drogen:print-node ir-2))
        (expect-true "comptime: two lowerings produce identical wasm bytes"
                     (equalp (ct-wasm-bytes ir-1) (ct-wasm-bytes ir-2)))
        (expect-equal "comptime: two lowerings produce identical C99 text"
                      (ct-c99-text ir-1)
                      (ct-c99-text ir-2))))))

(defun ct-check-module-without-feature-unchanged ()
  (let ((text (cte-source
               "(module ct/plain"
               "  (version \"0.1\")"
               "  (exports f)"
               "  (imports)"
               "  (def-fn f ((x i32)) -> i32 ! (pure) (i32.add x 1i32)))")))
    (multiple-value-bind (nodes read-diags) (drogen:read-source text :file "comptime-test.drg")
      (declare (ignore read-diags))
      (multiple-value-bind (rewritten ct-diags) (drogen:comptime-eval-module nodes)
        (expect-equal "comptime: a module without the three forms reports no diagnostics"
                      0 (length ct-diags))
        (expect-equal "comptime: a module without the three forms is node-for-node unchanged"
                      (mapcar #'drogen:print-node nodes)
                      (mapcar #'drogen:print-node rewritten))))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-comptime-tests ()
  "Run the compile-time evaluation tests and return the check count."
  (let ((*check-count* 0))
    (ct-check-const-fn-folding)
    (ct-check-comptime-loop)
    (ct-check-comptime-let-if)
    (ct-check-comptime-match)
    (ct-check-comptime-module-const)
    (ct-check-static-assert-pass)
    (ct-check-static-assert-fail)
    (ct-check-effectful-rejection)
    (ct-check-non-constant-rejection)
    (ct-check-fuel-bound)
    (ct-check-determinism)
    (ct-check-module-without-feature-unchanged)
    (when (zerop *check-count*)
      (error "comptime tests produced no checks"))
    *check-count*))
