;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the Core IR validator and static type and effect checker (#8).
;;;
;;; The checker consumes canonical AST nodes. Source text reaches it through read-source,
;;; which only accepts lowercase symbols without dots, so the fixtures that need typed
;;; opcodes such as i32.add or temporaries such as %t0 build their nodes directly with the
;;; ast helper below. Both paths exercise the same check-ir-module entry point.

;;; -------------------------------------------------------------------------------------
;;; Fixture helpers
;;; -------------------------------------------------------------------------------------

(defvar *test-offset* 0)

(defun checker-span ()
  (let ((start *test-offset*))
    (incf *test-offset*)
    (drogen::make-span "checker-test.drg" start (+ start 1) 1 1 1 1)))

(defun node-of (kind value)
  (drogen::make-ast-node kind value (checker-span)))

(defun literal-node (form)
  (let ((tag (first form)))
    (cond
      ((eq tag :int) (node-of :int (list :type (second form) :value (third form))))
      ((eq tag :float) (node-of :float (list :type (second form) :raw (third form))))
      ((eq tag :bool) (node-of :bool (second form)))
      ((eq tag :unit) (node-of :unit :unit))
      ((eq tag :bytes) (node-of :bytes (rest form)))
      (t (error "unknown literal form ~S" form)))))

(defun ast (form)
  "Convert a test form into one canonical AST node."
  (cond
    ((stringp form) (node-of :string form))
    ((integerp form) (node-of :int (list :type "i32" :value form)))
    ((symbolp form) (node-of :symbol (string-downcase (symbol-name form))))
    ((consp form)
     (if (keywordp (first form))
         (literal-node form)
         (node-of :list (mapcar #'ast form))))
    (t (error "unsupported test form ~S" form))))

(defun check-module-form (form)
  "Check one module written as a test form. Returns (values ok-p diagnostics)."
  (let ((*test-offset* 0))
    (drogen:check-ir-module (ast form))))

(defun check-source (text)
  "Check one module written as Core IR source text."
  (drogen:check-ir-source text :file "checker-test.drg"))

(defun checker-codes (diagnostics)
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun expect-clean (label form)
  (multiple-value-bind (ok diagnostics) (check-module-form form)
    (expect-equal (format nil "~A: no diagnostics" label) 0 (length diagnostics))
    (expect-true (format nil "~A: accepted" label) ok)))

(defun expect-clean-source (label text)
  (multiple-value-bind (ok diagnostics) (check-source text)
    (expect-equal (format nil "~A: no diagnostics" label) 0 (length diagnostics))
    (expect-true (format nil "~A: accepted" label) ok)))

(defun expect-rejected (label diagnostics ok code)
  (expect-true (format nil "~A: rejected" label) (not ok))
  (expect-true (format nil "~A: reports ~A" label code)
               (member code (checker-codes diagnostics) :test #'string=)))

(defun expect-diagnostic-fields (label diagnostics)
  (expect-true (format nil "~A: every diagnostic carries a span" label)
               (every (lambda (diag) (not (null (drogen:diagnostic-span diag)))) diagnostics))
  (expect-true (format nil "~A: every diagnostic carries a repair hint" label)
               (every (lambda (diag)
                        (and (stringp (drogen:diagnostic-repair-hint diag))
                             (> (length (drogen:diagnostic-repair-hint diag)) 0)))
                      diagnostics))
  (expect-true (format nil "~A: every diagnostic comes from the checker" label)
               (every (lambda (diag) (string= "checker" (drogen:diagnostic-stage diag)))
                      diagnostics)))

(defun diagnostic-starts (diagnostics)
  (mapcar (lambda (diag) (drogen:source-span-byte-start (drogen:diagnostic-span diag)))
          diagnostics))

;;; -------------------------------------------------------------------------------------
;;; Positive fixtures
;;; -------------------------------------------------------------------------------------

(defun test-checker-pure-arithmetic ()
  (expect-clean
   "pure arithmetic and comparison"
   '(ir-module example/arith
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn choose
          (params (c bool) (n i32))
          (ret i32)
          (effects pure)
          (locals (t0 i32) (t1 i32) (t2 bool))
          (body
            (let t0 i32 (binop i32.add n 1))
            (let t1 i32 (binop i32.mul t0 n))
            (let t2 bool (binop i32.lt t0 t1))
            (if t2
              (then (return t0))
              (else (return t1))))))
      (exports))))

(defun test-checker-typed-let-and-f64 ()
  (expect-clean
   "typed let list and f64 arithmetic"
   '(ir-module example/typed
      (version "0.1")
      (fns
        (ir-fn scale
          (params (x f64))
          (ret f64)
          (effects pure)
          (locals (t0 f64))
          (body
            (let ((t0 f64 (binop f64.mul x (:float "f64" "2.0"))))
              (return t0)))))
      (exports))))

(defun test-checker-io-call ()
  (expect-clean
   "io caller calls an io callee"
   '(ir-module example/io
      (version "0.1")
      (fns
        (ir-fn reader
          (params (x i32))
          (ret i32)
          (effects io)
          (locals)
          (body (return x)))
        (ir-fn main
          (params)
          (ret i32)
          (effects io)
          (locals)
          (body (return (call reader 1)))))
      (exports))))

(defun test-checker-forward-reference ()
  (expect-clean
   "main calls a helper declared later"
   '(ir-module example/fwd
      (version "0.1")
      (fns
        (ir-fn main
          (params)
          (ret i32)
          (effects pure)
          (locals)
          (body (return (call helper 2))))
        (ir-fn helper
          (params (n i32))
          (ret i32)
          (effects pure)
          (locals)
          (body (return n))))
      (exports))))

(defun test-checker-alloc-effect ()
  (expect-clean
   "alloc effect with a declared type"
   '(ir-module example/alloc
      (version "0.1")
      (types
        (ir-type cell
          (struct (value i32))
          (layout (size 4) (align 4) (fields (value 0)))))
      (fns
        (ir-fn bump
          (params (n i32))
          (ret i32)
          (effects alloc)
          (locals (p i32))
          (body
            (let p i32 (alloc cell (align 4)))
            (return n))))
      (exports))))

(defun test-checker-global-get ()
  (expect-clean
   "global-get reads a declared global"
   '(ir-module example/globals
      (version "0.1")
      (globals (global limit i32 (init i32 42)))
      (fns
        (ir-fn pick
          (params (n i32))
          (ret i32)
          (effects pure)
          (locals (t0 i32))
          (body
            (let t0 i32 (global-get limit))
            (return t0))))
      (exports))))

(defun test-checker-source-module ()
  (expect-clean-source
   "reader path accepts a pure unit function"
   (format nil
           "(ir-module demo/core~%  (version \"0.1\")~%  (fns~%    (ir-fn main~%      (params)~%      (ret unit)~%      (effects pure)~%      (locals)~%      (body (return #unit)))))~%")))

(defun test-checker-source-block ()
  (expect-clean-source
   "reader path accepts a block with branch labels"
   (format nil
           "(ir-module demo/block~%  (version \"0.1\")~%  (fns~%    (ir-fn spin~%      (params (c bool))~%      (ret unit)~%      (effects pure)~%      (locals)~%      (body~%        (block b0 (br-if b0 c) (br b0))~%        (return #unit)))))~%")))

;;; -------------------------------------------------------------------------------------
;;; Negative fixtures
;;; -------------------------------------------------------------------------------------

(defun test-checker-unbound-symbol ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/unbound~%  (version \"0.1\")~%  (fns~%    (ir-fn main~%      (params)~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return missing)))))~%"))
    (expect-rejected "unbound symbol" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "unbound symbol" diagnostics)))

(defun test-checker-arity-mismatch ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/arity~%  (version \"0.1\")~%  (fns~%    (ir-fn helper~%      (params (n i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return n)))~%    (ir-fn main~%      (params)~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return (call helper))))))~%"))
    (expect-rejected "call arity mismatch" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "call arity mismatch" diagnostics)))

(defun test-checker-argument-type-mismatch ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/argtype~%  (version \"0.1\")~%  (fns~%    (ir-fn helper~%      (params (n i64))~%      (ret i64)~%      (effects pure)~%      (locals)~%      (body (return n)))~%    (ir-fn main~%      (params)~%      (ret i64)~%      (effects pure)~%      (locals)~%      (body (return (call helper 1i32))))))~%"))
    (expect-rejected "argument type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "argument type mismatch" diagnostics)))

(defun test-checker-return-type-mismatch ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/rettype~%  (version \"0.1\")~%  (fns~%    (ir-fn main~%      (params)~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return 1i64)))))~%"))
    (expect-rejected "return type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "return type mismatch" diagnostics)))

(defun test-checker-operator-type-mismatch ()
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opcode
          (version "0.1")
          (fns
            (ir-fn sum
              (params (x i32))
              (ret i32)
              (effects pure)
              (locals (t i32))
              (body
                (let t i32 (binop i32.add x (:int "i64" 1)))
                (return t))))
          (exports)))
    (expect-rejected "operator operand type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "operator operand type mismatch" diagnostics)))

(defun test-checker-undeclared-io-effect ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/effects~%  (version \"0.1\")~%  (fns~%    (ir-fn drain~%      (params)~%      (ret unit)~%      (effects io)~%      (locals)~%      (body (return #unit)))~%    (ir-fn main~%      (params)~%      (ret unit)~%      (effects pure)~%      (locals)~%      (body (call drain) (return #unit)))))~%"))
    (expect-rejected "pure caller of an io callee" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of an io callee" diagnostics)
    (expect-true "io repair hint names the missing effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint)
                                (search "io" hint))))
                       diagnostics))))

;; The built-in print-i32 shim is the only capability gated hook of v0.1 Core IR. It takes
;; exactly one i32 argument, returns unit, and requires the io effect on the caller.
(defun test-checker-print-i32-effect ()
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-print
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn shout
              (params)
              (ret unit)
              (effects pure)
              (locals)
              (body
                (print-i32 (:int "i32" 42))
                (return (:unit)))))
          (exports)))
    (expect-rejected "pure caller of print-i32" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of print-i32" diagnostics)
    (expect-true "print-i32 repair hint names the io effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint) (search "io" hint))))
                       diagnostics)))
  (expect-clean
   "io caller of print-i32"
   '(ir-module example/io-print
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn shout
          (params (n i32))
          (ret unit)
          (effects io)
          (locals)
          (body
            (print-i32 n)
            (return (:unit)))))
      (exports (shout (capability io)))))
  (expect-clean
   "io caller of print-i32 through a call form"
   '(ir-module example/io-call-print
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn shout
          (params (n i32))
          (ret unit)
          (effects io)
          (locals)
          (body
            (call print-i32 n)
            (return (:unit)))))
      (exports (shout (capability io)))))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/print-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn shout
              (params)
              (ret unit)
              (effects io)
              (locals)
              (body
                (print-i32)
                (return (:unit)))))
          (exports (shout (capability io)))))
    (expect-rejected "print-i32 with no argument" diagnostics ok "DRG-E3002"))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/print-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn shout
              (params)
              (ret unit)
              (effects io)
              (locals)
              (body
                (print-i32 (:int "i64" 1))
                (return (:unit)))))
          (exports (shout (capability io)))))
    (expect-rejected "print-i32 with an i64 argument" diagnostics ok "DRG-E3003"))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/shadow-print
          (version "0.1")
          (fns
            (ir-fn print-i32
              (params (n i32))
              (ret unit)
              (effects pure)
              (locals)
              (body (return (:unit)))))
          (exports)))
    (expect-rejected "a function may not shadow the print-i32 built-in" diagnostics ok
                     "DRG-E3001")))

;; The linear memory primitives of issue #54 read and write four bytes at an i32 byte
;; offset and require the alloc effect on the caller, exactly as alloc does.
(defun test-checker-memory-primitives ()
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-memory
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn peek
              (params (addr i32))
              (ret i32)
              (effects pure)
              (locals (v i32))
              (body
                (mem-store-i32 addr v)
                (let v i32 (mem-load-i32 addr))
                (return v))))
          (exports)))
    (expect-rejected "pure caller of the memory primitives" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of the memory primitives" diagnostics)
    (expect-true "memory primitive repair hint names the alloc effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint) (search "alloc" hint))))
                       diagnostics)))
  (expect-clean
   "alloc caller of the memory primitives"
   '(ir-module example/alloc-memory
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn round-trip
          (params (addr i32) (n i32))
          (ret i32)
          (effects alloc)
          (locals (v i32))
          (body
            (mem-store-i32 addr n)
            (let v i32 (mem-load-i32 addr))
            (return v))))
      (exports)))
  (expect-clean
   "alloc caller of the memory primitives through the call form"
   '(ir-module example/call-memory
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn round-trip
          (params (addr i32) (n i32))
          (ret i32)
          (effects alloc)
          (locals (v i32))
          (body
            (call mem-store-i32 addr n)
            (let v i32 (call mem-load-i32 addr))
            (return v))))
      (exports)))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/store-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (mem-store-i32 addr)
                (return (:unit)))))
          (exports)))
    (expect-rejected "mem-store-i32 with one argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "mem-store-i32 with one argument" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/load-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32) (n i32))
              (ret i32)
              (effects alloc)
              (locals)
              (body
                (return (mem-load-i32 addr n)))))
          (exports)))
    (expect-rejected "mem-load-i32 with two arguments" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "mem-load-i32 with two arguments" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/store-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (mem-store-i32 addr (:int "i64" 1))
                (return (:unit)))))
          (exports)))
    (expect-rejected "mem-store-i32 with an i64 value" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-store-i32 with an i64 value" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/load-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i64))
              (ret i32)
              (effects alloc)
              (locals)
              (body
                (return (mem-load-i32 addr)))))
          (exports)))
    (expect-rejected "mem-load-i32 with an i64 address" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-load-i32 with an i64 address" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/load-result-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret i64)
              (effects alloc)
              (locals)
              (body
                (return (mem-load-i32 addr)))))
          (exports)))
    (expect-rejected "mem-load-i32 returned as an i64" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-load-i32 returned as an i64" diagnostics)))

;; The alloc fixture is built as nodes rather than read as text: a layout member carries
;; bare sizes such as (size 4), and read-source requires a width suffix on every integer
;; literal, so the reader would reject the fixture with DRG-E1005 before the checker ran.
(defun test-checker-undeclared-alloc-effect ()
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/alloc-bad
          (version "0.1")
          (types
            (ir-type cell
              (struct (v i32))
              (layout (size 4) (align 4))))
          (fns
            (ir-fn bump
              (params)
              (ret i32)
              (effects pure)
              (locals (p i32))
              (body
                (let p i32 (alloc cell (align 4)))
                (return p))))
          (exports)))
    (expect-rejected "pure function with an alloc" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure function with an alloc" diagnostics)
    (expect-true "alloc repair hint names the missing effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint)
                                (search "alloc" hint))))
                       diagnostics))))

(defun test-checker-invalid-branch-label ()
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module demo/branch~%  (version \"0.1\")~%  (fns~%    (ir-fn spin~%      (params (c bool))~%      (ret unit)~%      (effects pure)~%      (locals)~%      (body (br missing) (return #unit)))))~%"))
    (expect-rejected "branch to an unknown label" diagnostics ok "DRG-E3006")
    (expect-diagnostic-fields "branch to an unknown label" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Determinism
;;; -------------------------------------------------------------------------------------

(defun order-fixture ()
  (format nil
          "(ir-module demo/order~%  (version \"0.1\")~%  (fns~%    (ir-fn main~%      (params)~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return missing) (return 1i64)))))~%"))

(defun test-checker-diagnostic-order ()
  (multiple-value-bind (ok diagnostics) (check-source (order-fixture))
    (declare (ignore ok))
    (expect-equal "two errors reported" 2 (length diagnostics))
    (expect-equal "diagnostics sorted by byte offset"
                  '("DRG-E3001" "DRG-E3003")
                  (checker-codes diagnostics))
    (expect-true "byte offsets are ascending"
                 (let ((starts (diagnostic-starts diagnostics)))
                   (and (= (length starts) 2) (< (first starts) (second starts)))))
    (multiple-value-bind (ok-2 diagnostics-2) (check-source (order-fixture))
      (declare (ignore ok-2))
      (expect-equal "a second run reports the same codes"
                    (checker-codes diagnostics)
                    (checker-codes diagnostics-2))
      (expect-equal "a second run reports the same offsets"
                    (diagnostic-starts diagnostics)
                    (diagnostic-starts diagnostics-2))))
  (let* ((form '(ir-module example/tie
                  (version "0.1")
                  (fns
                    (ir-fn helper
                      (params (n i32))
                      (ret i32)
                      (effects pure)
                      (locals)
                      (body (return n)))
                    (ir-fn main
                      (params)
                      (ret i32)
                      (effects pure)
                      (locals)
                      (body (call helper) (return missing))))
                  (exports)))
         (first-run (multiple-value-list (check-module-form form)))
         (second-run (multiple-value-list (check-module-form form))))
    (expect-equal "two errors from one module" 2 (length (second first-run)))
    (expect-equal "a repeated check is byte identical"
                  (checker-codes (second first-run))
                  (checker-codes (second second-run)))
    (expect-true "the repeated error set is stable"
                 (and (member "DRG-E3002" (checker-codes (second first-run)) :test #'string=)
                      (member "DRG-E3001" (checker-codes (second first-run)) :test #'string=)))))

;;; -------------------------------------------------------------------------------------
;;; loop and recur
;;; -------------------------------------------------------------------------------------

(defun checker-loop-module (body-spec)
  "A one function module whose loop header is BODY-SPEC: a list of loop body forms."
  `(ir-module example/sum
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn sum-to
         (params (n i32))
         (ret i32)
         (effects pure)
         (locals (acc i32) (i i32) (t0 bool) (t1 i32) (t2 i32))
         (body
           (loop ((acc i32 (:int "i32" 0)) (i i32 n))
             ,@body-spec)
           (return acc))))
     (exports)))

(defun test-checker-loop-recur ()
  (expect-clean
   "a loop with a recur in a conditional arm"
   (checker-loop-module
    '((let t0 bool (binop i32.lt (:int "i32" 0) i))
      (if t0
        (then
          (let t1 i32 (binop i32.add acc i))
          (let t2 i32 (binop i32.sub i (:int "i32" 1)))
          (recur t1 t2))
        (else (return acc))))))
  (let ((*test-offset* 0))
    (multiple-value-bind (ok diagnostics)
        (drogen:check-ir-module
         (ast '(ir-module example/stray
                (version "0.1")
                (imports)
                (globals)
                (types)
                (fns
                  (ir-fn stray
                    (params (n i32))
                    (ret i32)
                    (effects pure)
                    (locals)
                    (body (recur n) (return n))))
                (exports))))
      (expect-rejected "a recur outside any loop" diagnostics ok "DRG-E3006")
      (expect-diagnostic-fields "a recur outside any loop" diagnostics)))
  (let ((*test-offset* 0))
    (multiple-value-bind (ok diagnostics)
        (drogen:check-ir-module
         (ast (checker-loop-module '((recur acc)))))
      (expect-rejected "a recur with too few arguments" diagnostics ok "DRG-E3002")
      (expect-diagnostic-fields "a recur with too few arguments" diagnostics)))
  (let ((*test-offset* 0))
    (multiple-value-bind (ok diagnostics)
        (drogen:check-ir-module
         (ast (checker-loop-module '((recur acc (:bool t))))))
      (expect-rejected "a recur argument of the wrong type" diagnostics ok "DRG-E3003")
      (expect-diagnostic-fields "a recur argument of the wrong type" diagnostics)))
  (let ((*test-offset* 0))
    (multiple-value-bind (ok diagnostics)
        (drogen:check-ir-module
         (ast '(ir-module example/bind
                (version "0.1")
                (imports)
                (globals)
                (types)
                (fns
                  (ir-fn bad
                    (params (n i32))
                    (ret i32)
                    (effects pure)
                    (locals (acc i32))
                    (body
                      (loop ((acc i32 (:bool t)))
                        (return n)))))
                (exports))))
      (expect-rejected "a loop variable initialized with the wrong type"
                       diagnostics ok "DRG-E3003")
      (expect-diagnostic-fields "a loop variable initialized with the wrong type"
                                diagnostics))))

;;; -------------------------------------------------------------------------------------
;;; Explicit numeric conversions (issue #86)
;;; -------------------------------------------------------------------------------------

(defun test-checker-numeric-conversions ()
  ;; The conversion table is the single source of truth for source type, result type,
  ;; and whether the conversion traps.
  (expect-equal "conversion table: source type of f64.to-i32-trunc-s"
                "f64" (nth-value 0 (drogen::ir-conversion-spec "f64.to-i32-trunc-s")))
  (expect-equal "conversion table: result type of f64.to-i32-trunc-s"
                "i32" (nth-value 1 (drogen::ir-conversion-spec "f64.to-i32-trunc-s")))
  (expect-true "conversion table: f64.to-i32-trunc-s traps"
               (nth-value 2 (drogen::ir-conversion-spec "f64.to-i32-trunc-s")))
  (expect-true "conversion table: i32.to-i64-s does not trap"
               (not (nth-value 2 (drogen::ir-conversion-spec "i32.to-i64-s"))))
  (expect-equal "conversion table: an unknown opcode has no spec"
                nil (drogen::ir-conversion-spec "i32.to-f16"))
  ;; A total conversion needs only the pure effect, a truncation needs panic.
  (expect-clean
   "explicit numeric conversions"
   '(ir-module example/casts
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn widen
          (params (x i32))
          (ret i64)
          (effects pure)
          (locals (t i64))
          (body
            (let t i64 (i32.to-i64-s x))
            (return t)))
        (ir-fn trunc
          (params (x f64))
          (ret i32)
          (effects panic)
          (locals (t i32))
          (body
            (let t i32 (f64.to-i32-trunc-s x))
            (return t))))
      (exports)))
  ;; A conversion takes one operand of its source type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/cast-operand
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (x i64))
              (ret i64)
              (effects pure)
              (locals (t i64))
              (body
                (let t i64 (i32.to-i64-s x))
                (return t))))
          (exports)))
    (expect-rejected "a conversion with an operand of the wrong type"
                     diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a conversion with an operand of the wrong type" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/cast-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (x i32) (y i32))
              (ret i64)
              (effects pure)
              (locals (t i64))
              (body
                (let t i64 (i32.to-i64-s x y))
                (return t))))
          (exports)))
    (expect-rejected "a conversion with two operands" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "a conversion with two operands" diagnostics))
  ;; A truncation carries the panic effect, so a pure function cannot use it.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/cast-panic
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (x f64))
              (ret i32)
              (effects pure)
              (locals (t i32))
              (body
                (let t i32 (f64.to-i32-trunc-s x))
                (return t))))
          (exports)))
    (expect-rejected "a truncating conversion in a pure function"
                     diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a truncating conversion in a pure function" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Linear memory widths (issue #65)
;;; -------------------------------------------------------------------------------------

(defun test-checker-memory-widths ()
  ;; Every width of the shared *ir-memory-ops* table checks under the alloc effect: one
  ;; store followed by one load of the same width, at the same address.
  (expect-clean
   "alloc caller of every memory width"
   '(ir-module example/alloc-memory-widths
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn width-i32
          (params (addr i32) (n i32))
          (ret i32)
          (effects alloc)
          (locals)
          (body
            (mem-store-i32 addr n)
            (return (mem-load-i32 addr))))
        (ir-fn width-u32
          (params (addr i32) (n u32))
          (ret u32)
          (effects alloc)
          (locals)
          (body
            (mem-store-u32 addr n)
            (return (mem-load-u32 addr))))
        (ir-fn width-i64
          (params (addr i32) (n i64))
          (ret i64)
          (effects alloc)
          (locals)
          (body
            (mem-store-i64 addr n)
            (return (mem-load-i64 addr))))
        (ir-fn width-u64
          (params (addr i32) (n u64))
          (ret u64)
          (effects alloc)
          (locals)
          (body
            (mem-store-u64 addr n)
            (return (mem-load-u64 addr))))
        (ir-fn width-f32
          (params (addr i32) (n f32))
          (ret f32)
          (effects alloc)
          (locals)
          (body
            (mem-store-f32 addr n)
            (return (mem-load-f32 addr))))
        (ir-fn width-f64
          (params (addr i32) (n f64))
          (ret f64)
          (effects alloc)
          (locals)
          (body
            (mem-store-f64 addr n)
            (return (mem-load-f64 addr))))
        (ir-fn width-u8
          (params (addr i32) (n u32))
          (ret u32)
          (effects alloc)
          (locals)
          (body
            (mem-store-u8 addr n)
            (return (mem-load-u8 addr)))))
      (exports)))
  ;; The call form of a wider primitive checks identically to the bare form.
  (expect-clean
   "alloc caller of a wider memory width through the call form"
   '(ir-module example/call-memory-width
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn round-trip
          (params (addr i32) (n f64))
          (ret f64)
          (effects alloc)
          (locals)
          (body
            (call mem-store-f64 addr n)
            (return (call mem-load-f64 addr)))))
      (exports)))
  ;; Every width requires the alloc effect on the caller.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-memory-width
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn peek
              (params (addr i32))
              (ret f64)
              (effects pure)
              (locals)
              (body (return (mem-load-f64 addr)))))
          (exports)))
    (expect-rejected "pure caller of mem-load-f64" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of mem-load-f64" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-store-width
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn poke
              (params (addr i32) (n u64))
              (ret unit)
              (effects pure)
              (locals)
              (body
                (mem-store-u64 addr n)
                (return (:unit)))))
          (exports)))
    (expect-rejected "pure caller of mem-store-u64" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of mem-store-u64" diagnostics))
  ;; A store of a wider width still requires a value of the declared width.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/store-width-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (mem-store-f64 addr (:int "i32" 1))
                (return (:unit)))))
          (exports)))
    (expect-rejected "mem-store-f64 with an i32 value" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-store-f64 with an i32 value" diagnostics))
  ;; The single byte pair carries u32 at the v0.1 surface, so a u8 load is not an i32.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/u8-carrier
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret i32)
              (effects alloc)
              (locals)
              (body (return (mem-load-u8 addr)))))
          (exports)))
    (expect-rejected "mem-load-u8 returned as an i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-load-u8 returned as an i32" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/u8-store-carrier
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (mem-store-u8 addr (:int "i64" 1))
                (return (:unit)))))
          (exports)))
    (expect-rejected "mem-store-u8 with an i64 value" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-store-u8 with an i64 value" diagnostics))
  ;; A wider load takes exactly one address argument.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/wide-load-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (addr i32) (n i64))
              (ret i64)
              (effects alloc)
              (locals)
              (body (return (mem-load-i64 addr n)))))
          (exports)))
    (expect-rejected "mem-load-i64 with two arguments" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "mem-load-i64 with two arguments" diagnostics))
  ;; The shared table is the single source of truth for the fourteen primitives.
  (expect-equal "the memory table holds fourteen primitives" 14
                (length drogen::*ir-memory-ops*))
  (expect-true "the memory table pairs every load with one store"
               (every (lambda (spec)
                        (let ((kind (drogen::ir-memory-op-kind spec))
                              (name (first spec)))
                          (and (member kind '(:load :store))
                               (drogen::ir-memory-op-spec
                                (if (eq kind :load)
                                    (format nil "mem-store-~A" (subseq name 9))
                                    (format nil "mem-load-~A" (subseq name 10)))))))
                      drogen::*ir-memory-ops*)))

;; The arena primitives of issue #66 are the deterministic bump allocator of the 64 KiB
;; linear memory page. All three require the alloc effect on the caller, they take the
;; exact number and type of arguments of their built-in signature, and a call that breaks
;; one of those rules reports the same structured code a call of any other built-in does.
(defun test-checker-arena-primitives ()
  ;; The shared table registers the three names with the alloc effect, so the checker and
  ;; both backends read one signature.
  (dolist (name '("alloc-bytes" "arena-mark" "arena-reset"))
    (let ((callee (drogen::ir-builtin-signature name)))
      (expect-true (format nil "arena built-in ~A is registered" name)
                   (not (null callee)))
      (expect-true (format nil "arena built-in ~A requires the alloc effect" name)
                   (and (member "alloc" (drogen::ir-signature-effects callee) :test #'string=) t))))
  (expect-true "the arena table holds three primitives"
               (= 3 (length drogen::*ir-arena-builtins*)))
  ;; A pure caller of any of them is rejected with the missing alloc effect.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-arena
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bump
              (params (n i32))
              (ret i32)
              (effects pure)
              (locals (p i32))
              (body
                (let p i32 (alloc-bytes n))
                (return p))))
          (exports)))
    (expect-rejected "pure caller of alloc-bytes" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of alloc-bytes" diagnostics))
  ;; A mark below the null sentinel and an allocation that does not fit are reported by
  ;; the run time, not by the checker, so an alloc caller is accepted.
  (expect-clean
   "alloc caller of every arena primitive"
   '(ir-module example/alloc-arena
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn round-trip
          (params (n i32))
          (ret i32)
          (effects alloc)
          (locals (m i32) (p1 i32) (p2 i32) (d i32))
          (body
            (let m i32 (arena-mark))
            (let p1 i32 (alloc-bytes n))
            (let p2 i32 (alloc-bytes 1))
            (arena-reset m)
            (let d i32 (i32.sub p2 p1))
            (return d))))
      (exports)))
  ;; The same calls through the call form check identically.
  (expect-clean
   "alloc caller of the arena primitives through the call form"
   '(ir-module example/call-arena
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn mark-only
          (params)
          (ret i32)
          (effects alloc)
          (locals (m i32))
          (body
            (let m i32 (call arena-mark))
            (return m))))
      (exports)))
  ;; The argument count of each primitive is its built-in signature, so a wrong count is
  ;; reported with DRG-E3002 exactly like a wrong count on a memory primitive.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arena-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-mark
              (params (extra i32))
              (ret i32)
              (effects alloc)
              (locals (m i32))
              (body
                (let m i32 (arena-mark extra))
                (return m))))
          (exports)))
    (expect-rejected "arena-mark with one argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "arena-mark with one argument" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arena-reset-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-reset
              (params)
              (ret i32)
              (effects alloc)
              (locals (m i32))
              (body
                (arena-reset)
                (let m i32 0)
                (return m))))
          (exports)))
    (expect-rejected "arena-reset with no argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "arena-reset with no argument" diagnostics))
  ;; A size of the wrong type is reported with DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arena-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-size
              (params (n i64))
              (ret i32)
              (effects alloc)
              (locals (p i32))
              (body
                (let p i32 (alloc-bytes n))
                (return p))))
          (exports)))
    (expect-rejected "alloc-bytes with an i64 size" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "alloc-bytes with an i64 size" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arena-reset-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-mark
              (params (mark i64))
              (ret i32)
              (effects alloc)
              (locals (m i32))
              (body
                (arena-reset mark)
                (let m i32 0)
                (return m))))
          (exports)))
    (expect-rejected "arena-reset with an i64 mark" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "arena-reset with an i64 mark" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-checker-tests ()
  (let ((*check-count* 0))
    (test-checker-pure-arithmetic)
    (test-checker-typed-let-and-f64)
    (test-checker-io-call)
    (test-checker-forward-reference)
    (test-checker-alloc-effect)
    (test-checker-global-get)
    (test-checker-source-module)
    (test-checker-source-block)
    (test-checker-unbound-symbol)
    (test-checker-arity-mismatch)
    (test-checker-argument-type-mismatch)
    (test-checker-return-type-mismatch)
    (test-checker-operator-type-mismatch)
    (test-checker-undeclared-io-effect)
    (test-checker-print-i32-effect)
    (test-checker-memory-primitives)
    (test-checker-undeclared-alloc-effect)
    (test-checker-invalid-branch-label)
    (test-checker-loop-recur)
    (test-checker-diagnostic-order)
    (test-checker-numeric-conversions)
    (test-checker-memory-widths)
    (test-checker-arena-primitives)
    *check-count*))
