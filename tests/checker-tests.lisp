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
  (expect-true "the arena table holds the three arena and the two growth primitives"
               (= 5 (length drogen::*ir-arena-builtins*)))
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

;; The dynamic linear memory primitives of issue #107 are checked from the same shared
;; table: mem-pages takes no argument, mem-grow takes one i32 delta, both return i32, and
;; both require the alloc effect on the caller.
(defun test-checker-mem-grow-primitives ()
  (dolist (name '("mem-pages" "mem-grow"))
    (let ((callee (drogen::ir-builtin-signature name)))
      (expect-true (format nil "growth built-in ~A is registered" name)
                   (not (null callee)))
      (expect-true (format nil "growth built-in ~A returns i32" name)
                   (string= "i32" (drogen::ir-signature-ret callee)))
      (expect-true (format nil "growth built-in ~A requires the alloc effect" name)
                   (and (member "alloc" (drogen::ir-signature-effects callee)
                                :test #'string=)
                        t))))
  (expect-true "mem-pages takes no argument"
               (null (drogen::ir-signature-param-types
                      (drogen::ir-builtin-signature "mem-pages"))))
  (expect-true "mem-grow takes one i32 delta"
               (equal '("i32")
                      (drogen::ir-signature-param-types
                       (drogen::ir-builtin-signature "mem-grow"))))
  ;; An alloc caller of both primitives is accepted.
  (expect-clean
   "alloc caller of mem-pages and mem-grow"
   '(ir-module example/alloc-mem-grow
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn grow-and-count
          (params (delta i32))
          (ret i32)
          (effects alloc)
          (locals (prev i32) (pages i32) (s i32))
          (body
            (let prev i32 (mem-grow delta))
            (let pages i32 (mem-pages))
            (let s i32 (i32.add prev pages))
            (return s))))
      (exports)))
  ;; A missing alloc effect is DRG-E3004.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-mem-pages
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn count
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (mem-pages))
                (return n))))
          (exports)))
    (expect-rejected "pure caller of mem-pages" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of mem-pages" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pure-mem-grow
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn grow
              (params (delta i32))
              (ret i32)
              (effects pure)
              (locals (prev i32))
              (body
                (let prev i32 (mem-grow delta))
                (return prev))))
          (exports)))
    (expect-rejected "pure caller of mem-grow" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of mem-grow" diagnostics))
  ;; A wrong argument count is DRG-E3002.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/mem-pages-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-count
              (params (extra i32))
              (ret i32)
              (effects alloc)
              (locals (n i32))
              (body
                (let n i32 (mem-pages extra))
                (return n))))
          (exports)))
    (expect-rejected "mem-pages with one argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "mem-pages with one argument" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/mem-grow-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-grow
              (params)
              (ret i32)
              (effects alloc)
              (locals (prev i32))
              (body
                (let prev i32 (mem-grow))
                (return prev))))
          (exports)))
    (expect-rejected "mem-grow with no argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "mem-grow with no argument" diagnostics))
  ;; A delta of the wrong type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/mem-grow-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad-grow
              (params (delta i64))
              (ret i32)
              (effects alloc)
              (locals (prev i32))
              (body
                (let prev i32 (mem-grow delta))
                (return prev))))
          (exports)))
    (expect-rejected "mem-grow with an i64 delta" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "mem-grow with an i64 delta" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Struct types, deterministic layout, and field access (issue #61)
;;; -------------------------------------------------------------------------------------
;;;
;;; The layout helper is the single source of truth of docs/ABI.md section 4.1, so the
;;; arithmetic is pinned here first and the diagnostics of the three instructions that use
;;; it are pinned after.

(defun test-checker-struct-layout ()
  ;; The scalar carrier sizes of docs/ABI.md section 2.
  (dolist (entry '(("i32" 4 4) ("u32" 4 4) ("f32" 4 4) ("bool" 4 4)
                   ("i64" 8 8) ("u64" 8 8) ("f64" 8 8) ("unit" 0 1)))
    (multiple-value-bind (size align) (drogen::ir-scalar-size-align (first entry))
      (expect-equal (format nil "scalar ~A size" (first entry)) (second entry) size)
      (expect-equal (format nil "scalar ~A align" (first entry)) (third entry) align)))
  (multiple-value-bind (size align) (drogen::ir-scalar-size-align "(struct (x i32))")
    (expect-true "a compound type has no scalar size" (null size))
    (expect-true "a compound type has no scalar alignment" (null align)))
  ;; point (x i32) (y i32): offsets 0 and 4, size 8, align 4.
  (multiple-value-bind (entries total align)
      (drogen::ir-struct-layout '(("x" . "i32") ("y" . "i32")))
    (expect-equal "point layout entries" '(("x" "i32" 0 4) ("y" "i32" 4 4)) entries)
    (expect-equal "point layout size" 8 total)
    (expect-equal "point layout align" 4 align))
  ;; The padding case: (a i32) (b i64) (c i32) has offsets 0, 8, 16 and size 24.
  (multiple-value-bind (entries total align)
      (drogen::ir-struct-layout '(("a" . "i32") ("b" . "i64") ("c" . "i32")))
    (expect-equal "mixed layout entries"
                  '(("a" "i32" 0 4) ("b" "i64" 8 8) ("c" "i32" 16 4)) entries)
    (expect-equal "mixed layout size" 24 total)
    (expect-equal "mixed layout align" 8 align))
  ;; The worked example of docs/ABI.md section 4.1: (a i8) (b i32) (c f64) (d bool)
  ;; would need the planned i8 lane, so the same shape is pinned with the four byte
  ;; carriers the v0.1 subset has: (a bool) (b i32) (c f64) (d bool).
  (multiple-value-bind (entries total align)
      (drogen::ir-struct-layout '(("a" . "bool") ("b" . "i32") ("c" . "f64") ("d" . "bool")))
    (expect-equal "abi shape layout entries"
                  '(("a" "bool" 0 4) ("b" "i32" 4 4) ("c" "f64" 8 8) ("d" "bool" 16 4))
                  entries)
    (expect-equal "abi shape layout size" 24 total)
    (expect-equal "abi shape layout align" 8 align))
  ;; A field type without a scalar layout rejects the whole layout rather than guessing.
  (multiple-value-bind (entries total align)
      (drogen::ir-struct-layout '(("a" . "i32") ("s" . "(struct (x i32))")))
    (expect-true "an unsized field yields no entries" (null entries))
    (expect-true "an unsized field yields no size" (null total))
    (expect-true "an unsized field yields no alignment" (null align)))
  ;; ir-align-up rounds up to the next multiple and never below the input.
  (expect-equal "align-up 0 to 8" 0 (drogen::ir-align-up 0 8))
  (expect-equal "align-up 1 to 8" 8 (drogen::ir-align-up 1 8))
  (expect-equal "align-up 8 to 8" 8 (drogen::ir-align-up 8 8))
  (expect-equal "align-up 20 to 8" 24 (drogen::ir-align-up 20 8))
  (expect-equal "align-up 5 to 4" 8 (drogen::ir-align-up 5 4)))

(defun test-checker-struct-access ()
  ;; A struct declaration with the deterministic layout, a field write, a field read,
  ;; and the pure struct-size constant are all accepted.
  (expect-clean
   "struct field-get, field-set, and struct-size"
   '(ir-module example/structs
      (version "0.1")
      (imports)
      (globals)
      (types
        (ir-type point
          (struct (x i32) (y i32))
          (layout (size 8) (align 4) (fields (x 0) (y 4)))))
      (fns
        (ir-fn round-trip
          (params (p i32) (v i32))
          (ret i32)
          (effects alloc)
          (locals (a i32) (b i32) (n i32))
          (body
            (field-set p point x v)
            (let a i32 (field-get p point x))
            (let b i32 (field-get p point y))
            (let n i32 (struct-size point))
            (return n)))
        (ir-fn size-only
          (params)
          (ret i32)
          (effects pure)
          (locals (n i32))
          (body
            (let n i32 (struct-size point))
            (return n))))
      (exports (round-trip) (size-only))))
  ;; The field helper reports the type, the offset, and the size of one named field.
  (multiple-value-bind (field-type offset size)
      (drogen::ir-struct-field-info "point" "y"
                                    '( ("point" ("x" . "i32") ("y" . "i32")) ))
    (expect-equal "field helper type of y" "i32" field-type)
    (expect-equal "field helper offset of y" 4 offset)
    (expect-equal "field helper size of y" 4 size))
  (multiple-value-bind (field-type offset size)
      (drogen::ir-struct-field-info "point" "z"
                                    '( ("point" ("x" . "i32") ("y" . "i32")) ))
    (expect-true "field helper yields no type for an unknown field" (null field-type))
    (expect-true "field helper yields no offset for an unknown field" (null offset))
    (expect-true "field helper yields no size for an unknown field" (null size)))
  ;; An unknown field label is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-unknown-field
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i32))
              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (field-get p point z))
                (return a))))
          (exports)))
    (expect-rejected "field-get of an undeclared field" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "field-get of an undeclared field" diagnostics))
  ;; A stored value of the wrong type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-wrong-value
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i64))
              (layout (size 16) (align 8) (fields (x 0) (y 8)))))
          (fns
            (ir-fn bad
              (params (p i32) (v i32))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (field-set p point y v)
                (let a i32 0)
                (return a))))
          (exports)))
    (expect-rejected "field-set of an i32 into an i64 field" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "field-set of an i32 into an i64 field" diagnostics))
  ;; A pointer of the wrong type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-wrong-pointer
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i32))
              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
          (fns
            (ir-fn bad
              (params (p i64))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (field-get p point x))
                (return a))))
          (exports)))
    (expect-rejected "field-get with an i64 pointer" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "field-get with an i64 pointer" diagnostics))
  ;; A field access reads or writes linear memory, so it requires the alloc effect.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-pure-field
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i32))
              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects pure)
              (locals (a i32))
              (body
                (let a i32 (field-get p point x))
                (return a))))
          (exports)))
    (expect-rejected "pure caller of field-get" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of field-get" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-pure-store
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i32))
              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
          (fns
            (ir-fn bad
              (params (p i32) (v i32))
              (ret unit)
              (effects pure)
              (locals)
              (body
                (field-set p point x v)
                (return (:unit)))))
          (exports)))
    (expect-rejected "pure caller of field-set" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of field-set" diagnostics))
  ;; struct-size reads no memory, so a pure function may report it, but a struct-size of
  ;; an undeclared type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-unknown-size
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (struct-size missing))
                (return n))))
          (exports)))
    (expect-rejected "struct-size of an undeclared type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "struct-size of an undeclared type" diagnostics))
  ;; A declared layout that disagrees with the deterministic one is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/structs-bad-layout
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i64))
              (layout (size 16) (align 8) (fields (x 0) (y 4)))))
          (fns
            (ir-fn f
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (struct-size point))
                (return n))))
          (exports)))
    (expect-rejected "a declared layout that disagrees" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a declared layout that disagrees" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Fixed-size array types and bounds-checked indexing (issue #62)
;;; -------------------------------------------------------------------------------------
;;;
;;; The layout helper is the single source of truth of docs/ABI.md section 4.2, so the
;;; stride and the total size are pinned here first and the diagnostics of the four
;;; instructions that use them are pinned after.

(defun test-checker-array-layout ()
  ;; (array i32 4): stride 4, size 16, align 4.
  (multiple-value-bind (stride align total) (drogen::ir-array-layout "i32" 4)
    (expect-equal "array i32 4 stride" 4 stride)
    (expect-equal "array i32 4 align" 4 align)
    (expect-equal "array i32 4 total" 16 total))
  ;; (array f64 2): stride 8, size 16, align 8.
  (multiple-value-bind (stride align total) (drogen::ir-array-layout "f64" 2)
    (expect-equal "array f64 2 stride" 8 stride)
    (expect-equal "array f64 2 align" 8 align)
    (expect-equal "array f64 2 total" 16 total))
  ;; (array bool 3): the bool carrier is the four byte i32 word, so stride 4, size 12.
  (multiple-value-bind (stride align total) (drogen::ir-array-layout "bool" 3)
    (expect-equal "array bool 3 stride" 4 stride)
    (expect-equal "array bool 3 align" 4 align)
    (expect-equal "array bool 3 total" 12 total))
  ;; An element type without a scalar layout, or a length that is not positive, yields
  ;; no layout rather than a guessed stride.
  (multiple-value-bind (stride align total) (drogen::ir-array-layout "(struct (x i32))" 2)
    (expect-true "a compound element yields no stride" (null stride))
    (expect-true "a compound element yields no alignment" (null align))
    (expect-true "a compound element yields no size" (null total)))
  (multiple-value-bind (stride align total) (drogen::ir-array-layout "i32" 0)
    (expect-true "a zero length yields no stride" (null stride))
    (expect-true "a zero length yields no size" (null total))))

(defun test-checker-array-access ()
  ;; An array declaration with the deterministic layout, a store, a load, and the two
  ;; pure constants are all accepted.
  (expect-clean
   "array-get, array-set, array-size, and array-len"
   '(ir-module example/arrays
      (version "0.1")
      (imports)
      (globals)
      (types
        (ir-type vec4
          (array i32 4)
          (layout (size 16) (align 4) (stride 4))))
      (fns
        (ir-fn round-trip
          (params (p i32) (i i32) (v i32))
          (ret i32)
          (effects alloc)
          (locals (a i32) (b i32) (n i32) (l i32))
          (body
            (array-set p vec4 i v)
            (let a i32 (array-get p vec4 i))
            (let b i32 (array-size vec4))
            (let n i32 (array-len vec4))
            (return a)))
        (ir-fn constants
          (params)
          (ret i32)
          (effects pure)
          (locals (n i32))
          (body
            (let n i32 (array-size vec4))
            (return n))))
      (exports (round-trip) (constants))))
  ;; The array helper reports the element type, the length, the stride, the alignment,
  ;; and the total size of one declared array.
  (multiple-value-bind (element length stride align total)
      (drogen::ir-array-info "vec4" '( ("vec4" "i32" . 4) ))
    (expect-equal "array helper element type" "i32" element)
    (expect-equal "array helper length" 4 length)
    (expect-equal "array helper stride" 4 stride)
    (expect-equal "array helper align" 4 align)
    (expect-equal "array helper total" 16 total))
  ;; An unknown array type name is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-unknown-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p i32) (i i32))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (array-get p missing i))
                (return a))))
          (exports)))
    (expect-rejected "array-get of an undeclared array type" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "array-get of an undeclared array type" diagnostics))
  ;; array-get with too few operands is DRG-E3002.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-arity
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (array-get p vec4))
                (return a))))
          (exports)))
    (expect-rejected "array-get with too few operands" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "array-get with too few operands" diagnostics))
  ;; A stored value of the wrong type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-wrong-value
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i32) (i i32) (v i64))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (array-set p vec4 i v)
                (let a i32 0)
                (return a))))
          (exports)))
    (expect-rejected "array-set of an i64 into an i32 array" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "array-set of an i64 into an i32 array" diagnostics))
  ;; A pointer of the wrong type is DRG-E3003, and so is an index of the wrong type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-wrong-pointer
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i64) (i i32))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (array-get p vec4 i))
                (return a))))
          (exports)))
    (expect-rejected "array-get with an i64 pointer" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "array-get with an i64 pointer" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-wrong-index
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i32) (i i64))
              (ret i32)
              (effects alloc)
              (locals (a i32))
              (body
                (let a i32 (array-get p vec4 i))
                (return a))))
          (exports)))
    (expect-rejected "array-get with an i64 index" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "array-get with an i64 index" diagnostics))
  ;; An array access reads or writes linear memory, so it requires the alloc effect.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-pure-get
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i32) (i i32))
              (ret i32)
              (effects pure)
              (locals (a i32))
              (body
                (let a i32 (array-get p vec4 i))
                (return a))))
          (exports)))
    (expect-rejected "pure caller of array-get" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of array-get" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-pure-set
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 4))))
          (fns
            (ir-fn bad
              (params (p i32) (i i32) (v i32))
              (ret unit)
              (effects pure)
              (locals)
              (body
                (array-set p vec4 i v)
                (return (:unit)))))
          (exports)))
    (expect-rejected "pure caller of array-set" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "pure caller of array-set" diagnostics))
  ;; array-size and array-len of an undeclared type is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-unknown-size
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (array-size missing))
                (return n))))
          (exports)))
    (expect-rejected "array-size of an undeclared type" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "array-size of an undeclared type" diagnostics))
  ;; A declared array layout that disagrees with the deterministic one is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/arrays-bad-layout
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type vec4
              (array i32 4)
              (layout (size 16) (align 4) (stride 8))))
          (fns
            (ir-fn f
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (array-size vec4))
                (return n))))
          (exports)))
    (expect-rejected "a declared array stride that disagrees" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a declared array stride that disagrees" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Tagged unions and the exhaustive match (issue #63)
;;; -------------------------------------------------------------------------------------

(defun test-checker-enum-layout ()
  ;; The shape example of docs/ABI.md section 4.3: (empty) has no payload, (square i32)
  ;; carries a four byte payload, and (rectwide i64) carries an eight byte payload. The
  ;; tag is the declaration index, the payload area starts at align-up(4, 8) = 8, and the
  ;; total size is align-up(8 + 8, 8) = 16 with alignment 8.
  (multiple-value-bind (entries offset total align)
      (drogen::ir-enum-layout '(("empty" . "unit") ("square" . "i32") ("rectwide" . "i64")))
    (expect-equal "shape enum entries"
                  '(("empty" 0 "unit" 0 1) ("square" 1 "i32" 4 4) ("rectwide" 2 "i64" 8 8))
                  entries)
    (expect-equal "shape enum payload offset" 8 offset)
    (expect-equal "shape enum size" 16 total)
    (expect-equal "shape enum align" 8 align))
  ;; The shape example of docs/CORE_IR.md section 3.3: two i32 payloads and one empty
  ;; variant. max_align stays 4, so the payload offset is 4 and the total size is 8.
  (multiple-value-bind (entries offset total align)
      (drogen::ir-enum-layout '(("small" . "i32") ("big" . "i32") ("none" . "unit")))
    (expect-equal "core ir enum entries"
                  '(("small" 0 "i32" 4 4) ("big" 1 "i32" 4 4) ("none" 2 "unit" 0 1))
                  entries)
    (expect-equal "core ir enum payload offset" 4 offset)
    (expect-equal "core ir enum size" 8 total)
    (expect-equal "core ir enum align" 4 align))
  ;; An enum whose variants all carry no payload is a four byte tag and nothing else.
  (multiple-value-bind (entries offset total align)
      (drogen::ir-enum-layout '(("a" . "unit") ("b" . "unit")))
    (expect-equal "unit enum entry count" 2 (length entries))
    (expect-equal "unit enum payload offset" 4 offset)
    (expect-equal "unit enum size" 4 total)
    (expect-equal "unit enum align" 4 align))
  ;; The eight byte payload alignment pads the tag: (a i64) and (b i32) put the payload
  ;; area at offset 8, not at offset 4.
  (multiple-value-bind (entries offset total align)
      (drogen::ir-enum-layout '(("a" . "i64") ("b" . "i32")))
    (declare (ignore entries))
    (expect-equal "padded enum payload offset" 8 offset)
    (expect-equal "padded enum size" 16 total)
    (expect-equal "padded enum align" 8 align))
  ;; A payload type without a scalar layout rejects the whole layout rather than guessing.
  (multiple-value-bind (entries offset total align)
      (drogen::ir-enum-layout '(("a" . "i32") ("b" . "(struct (x i32))")))
    (expect-true "an unsized enum payload yields no entries" (null entries))
    (expect-true "an unsized enum payload yields no offset" (null offset))
    (expect-true "an unsized enum payload yields no size" (null total))
    (expect-true "an unsized enum payload yields no alignment" (null align)))
  ;; The enum helpers report the tag, the payload offset, and the size of one declaration.
  (let ((enums '( ("shape" ("empty" . "unit") ("square" . "i32") ("rectwide" . "i64")) )))
    (expect-equal "enum helper tag of rectwide" 2
                  (drogen::ir-enum-tag-of "shape" "rectwide" enums))
    (expect-equal "enum helper payload offset" 8
                  (drogen::ir-enum-payload-offset "shape" enums))
    (expect-equal "enum helper size" 16
                  (drogen::ir-enum-size-of "shape" enums))
    (expect-true "enum helper yields no tag for an unknown variant"
                 (null (drogen::ir-enum-tag-of "shape" "triangle" enums)))
    (expect-true "enum helper yields no size for a name that is not an enum"
                 (null (drogen::ir-enum-size-of "point" enums)))))

(defun test-checker-enum-access ()
  ;; A declared enum with the deterministic layout, one write per variant, a tag read, a
  ;; variant test, a payload read, and an exhaustive match are all accepted.
  (expect-clean
   "enum declarations, enum-set, enum-is, enum-payload, and match"
   '(ir-module example/enums
      (version "0.1")
      (imports)
      (globals)
      (types
        (ir-type shape
          (enum (empty) (square i32) (rectwide i64))
          (layout (size 16) (align 8))))
      (fns
        (ir-fn constants
          (params)
          (ret i32)
          (effects pure)
          (locals (n i32))
          (body
            (let n i32 (enum-size shape))
            (let n i32 (enum-tag shape square))
            (return n)))
        (ir-fn round-trip
          (params (p i32) (v i32))
          (ret i32)
          (effects alloc)
          (locals (b bool) (w i32) (c i32))
          (body
            (enum-set p shape empty)
            (enum-set p shape square v)
            (let b bool (enum-is p shape square))
            (enum-set p shape square v)
            (let w i32 (enum-payload p shape square))
            (match p shape
              (empty _ (let c i32 (:int "i32" 0)))
              (square x (let c i32 x))
              (rectwide y (let c i32 (:int "i32" 0))))
            (return w))))
      (exports (constants) (round-trip))))
  ;; A wildcard arm covers every remaining variant, so a match with one arm and a
  ;; wildcard arm is exhaustive.
  (expect-clean
   "a wildcard match arm covers the remaining variants"
   '(ir-module example/enums-wildcard
      (version "0.1")
      (imports)
      (globals)
      (types
        (ir-type shape
          (enum (empty) (square i32))
          (layout (size 8) (align 4))))
      (fns
        (ir-fn fallback
          (params (p i32))
          (ret i32)
          (effects alloc)
          (locals (c i32))
          (body
            (match p shape
              (empty _ (let c i32 (:int "i32" 0)))
              (_ _ (let c i32 (:int "i32" 1))))
            (return c))))
      (exports (fallback))))
  ;; A match that misses a declared variant is DRG-E3005, and the diagnostic names the
  ;; missing variant in both its message and its repair hint.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-missing-variant
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32) (rectwide i64))
              (layout (size 16) (align 8))))
          (fns
            (ir-fn partial
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0)))
                  (square v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-rejected "a non-exhaustive match" diagnostics ok "DRG-E3005")
    (expect-diagnostic-fields "a non-exhaustive match" diagnostics)
    (let ((text (find-if (lambda (diag) (string= "DRG-E3005" (drogen:diagnostic-code diag)))
                         diagnostics)))
      (expect-true "the DRG-E3005 message names the missing variant"
                   (and text
                        (not (null (search "rectwide" (drogen:diagnostic-message text))))))
      (expect-true "the DRG-E3005 repair hint names the missing variant"
                   (and text
                        (not (null (search "rectwide" (drogen:diagnostic-repair-hint text))))))))
  ;; Two missing variants are named in declaration order.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-two-missing
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32) (rectwide i64))
              (layout (size 16) (align 8))))
          (fns
            (ir-fn partial
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0))))
                (return c))))
          (exports)))
    (expect-rejected "a match with two missing variants" diagnostics ok "DRG-E3005")
    (let ((text (find-if (lambda (diag) (string= "DRG-E3005" (drogen:diagnostic-code diag)))
                         diagnostics)))
      (expect-true "the DRG-E3005 message names both missing variants"
                   (and text
                        (not (null (search "square, rectwide"
                                           (drogen:diagnostic-message text))))))))
  ;; An arm that names a variant the enum does not declare is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-unknown-variant
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0)))
                  (square v (let c i32 v))
                  (triangle _ (let c i32 (:int "i32" 0))))
                (return c))))
          (exports)))
    (expect-rejected "a match arm of an undeclared variant" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "a match arm of an undeclared variant" diagnostics))
  ;; Two arms for the same variant are DRG-E3010, the unreachable arm of issue #178.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-duplicate-arm
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0)))
                  (empty _ (let c i32 (:int "i32" 1)))
                  (square v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-rejected "a duplicated match arm" diagnostics ok "DRG-E3010")
    (expect-diagnostic-fields "a duplicated match arm" diagnostics))
  ;; An arm that follows the wildcard arm of a match is unreachable, so it is DRG-E3010
  ;; and the diagnostic names the arm that no value reaches (issue #178).
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-unreachable-arm
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p shape
                  (_ _ (let c i32 (:int "i32" 0)))
                  (square v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-rejected "a match arm after the wildcard arm" diagnostics ok "DRG-E3010")
    (expect-diagnostic-fields "a match arm after the wildcard arm" diagnostics))
  ;; An (opt T) scrutinee is the two constructor type the opt patterns of #178 name, so a
  ;; match that misses none is the same DRG-E3005, and the witness names the missing one.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opt-partial-match
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (match p (opt i32)
                  (some v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-rejected "a match on an opt that misses none" diagnostics ok "DRG-E3005")
    (expect-diagnostic-fields "a match on an opt that misses none" diagnostics)
    (expect-true "a match on an opt names the missing constructor in its witness"
                 (some (lambda (diag)
                         (and (string= "DRG-E3005" (drogen:diagnostic-code diag))
                              (not (null (search "none" (drogen:diagnostic-message diag))))))
                       diagnostics)))
  ;; A match on a (res T E) that names both constructors is exhaustive, so it checks
  ;; cleanly, exactly like an enum that names every variant.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/res-total-match
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn good
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32) (e i32))
              (body
                (match p (res i32 i32)
                  (err e (let c i32 e))
                  (ok v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-equal "a match on a res that names both constructors is accepted"
                  0 (length diagnostics))
    (expect-true "a match on a res that names both constructors yields a module" ok))
  ;; Arms that disagree on their type are DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-arm-type
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (c i32) (d i64))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0)))
                  (square v (let d i64 (:int "i64" 1))))
                (return c))))
          (exports)))
    (expect-rejected "match arms of different types" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "match arms of different types" diagnostics))
  ;; A match reads linear memory, so a pure caller is DRG-E3004.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-pure-match
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects pure)
              (locals (c i32))
              (body
                (match p shape
                  (empty _ (let c i32 (:int "i32" 0)))
                  (square v (let c i32 v)))
                (return c))))
          (exports)))
    (expect-rejected "a pure caller of match" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a pure caller of match" diagnostics))
  ;; A pure caller of enum-is is DRG-E3004 as well.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-pure-is
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret bool)
              (effects pure)
              (locals (b bool))
              (body
                (let b bool (enum-is p shape square))
                (return b))))
          (exports)))
    (expect-rejected "a pure caller of enum-is" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a pure caller of enum-is" diagnostics))
  ;; A variant that carries no payload has nothing to read with enum-payload.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-unit-payload
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects alloc)
              (locals (v i32))
              (body
                (let v i32 (enum-payload p shape empty))
                (return v))))
          (exports)))
    (expect-rejected "enum-payload of a variant without a payload" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "enum-payload of a variant without a payload" diagnostics))
  ;; A stored payload of the wrong type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-wrong-payload
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32))
              (layout (size 8) (align 4))))
          (fns
            (ir-fn bad
              (params (p i32) (v i64))
              (ret i32)
              (effects alloc)
              (locals (c i32))
              (body
                (enum-set p shape square v)
                (return (:int "i32" 0)))))
          (exports)))
    (expect-rejected "enum-set of an i64 into an i32 payload" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "enum-set of an i64 into an i32 payload" diagnostics))
  ;; An enum name that is not declared is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-unknown-name
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (enum-size missing))
                (return n))))
          (exports)))
    (expect-rejected "enum-size of an undeclared type" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "enum-size of an undeclared type" diagnostics))
  ;; A declared enum layout that disagrees with the deterministic one is DRG-E3003, and
  ;; the eight byte payload alignment is what makes the size 16 rather than 12.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-bad-layout
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32) (rectwide i64))
              (layout (size 12) (align 8))))
          (fns
            (ir-fn f
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (enum-size shape))
                (return n))))
          (exports)))
    (expect-rejected "a declared enum size that disagrees" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a declared enum size that disagrees" diagnostics))
  ;; A declared enum alignment that disagrees is DRG-E3003 as well.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/enums-bad-align
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type shape
              (enum (empty) (square i32) (rectwide i64))
              (layout (size 16) (align 4))))
          (fns
            (ir-fn f
              (params)
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (enum-size shape))
                (return n))))
          (exports)))
    (expect-rejected "a declared enum alignment that disagrees" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a declared enum alignment that disagrees" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Optional, result, and try (issue #64)
;;; -------------------------------------------------------------------------------------

(defun test-checker-opt-res-constructors ()
  ;; An (opt T) value built with opt/none and opt/some and a (res T E) value built with
  ;; res/err and res/ok are accepted, and every constructor allocates so every function
  ;; that builds one declares alloc.
  (expect-clean
   "opt and res constructors"
   '(ir-module example/opt-res-constructors
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn build-opt
          (params (n i32))
          (ret i32)
          (effects alloc)
          (locals (p (opt i32)) (v i32))
          (body
            (let p (opt i32) (opt/none i32))
            (let p (opt i32) (opt/some i32 n))
            (let v i32 (enum-payload p (opt i32) some))
            (return v)))
        (ir-fn build-res
          (params (n i32))
          (ret i32)
          (effects alloc)
          (locals (p (res i32 i64)) (v i32))
          (body
            (let p (res i32 i64) (res/err i32 i64 (:int "i64" 3)))
            (let p (res i32 i64) (res/ok i32 i64 n))
            (let v i32 (enum-payload p (res i32 i64) ok))
            (return v))))
      (exports (build-opt) (build-res))))
  ;; The constructors of issue #64 allocate, so a function that does not declare alloc is
  ;; DRG-E3004.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opt-no-alloc
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret (opt i32))
              (effects pure)
              (locals)
              (body
                (return (opt/some i32 n)))))
          (exports)))
    (expect-rejected "opt/some without the alloc effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "opt/some without the alloc effect" diagnostics))
  ;; The payload value must have the payload type the constructor states.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opt-bad-payload
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i64))
              (ret (opt i32))
              (effects alloc)
              (locals)
              (body
                (return (opt/some i32 n)))))
          (exports)))
    (expect-rejected "opt/some with an i64 payload for i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "opt/some with an i64 payload for i32" diagnostics))
  ;; A payload type without a scalar layout is not a tagged union field.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opt-bad-payload-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params)
              (ret (opt i32))
              (effects alloc)
              (locals (p (opt i32)))
              (body
                (let p (opt i32) (opt/none (opt i32)))
                (return p))))
          (exports)))
    (expect-rejected "opt/none of a non scalar payload type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "opt/none of a non scalar payload type" diagnostics))
  ;; The discriminant of the opt and res variants is fixed by declaration order, so
  ;; enum-tag through an (opt T) or a (res T E) type node is the pure constant 0 or 1.
  (expect-clean
   "enum-tag and enum-size through an opt and a res type node"
   '(ir-module example/opt-res-constants
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn tags
          (params)
          (ret i32)
          (effects pure)
          (locals (n i32) (s i32) (e i32) (o i32) (z i32))
          (body
            (let n i32 (enum-tag (opt i32) none))
            (let s i32 (enum-tag (opt i32) some))
            (let e i32 (enum-tag (res i32 i32) err))
            (let o i32 (enum-tag (res i32 i32) ok))
            (let z i32 (enum-size (opt i32)))
            (return z))))
      (exports (tags)))))

(defun test-checker-opt-res-match ()
  ;; match over an (opt T) and over a (res T E) reuses the exhaustive match of issue #63.
  (expect-clean
   "match over an opt and a res value"
   '(ir-module example/opt-res-match
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn read-opt
          (params (p (opt i32)))
          (ret i32)
          (effects alloc)
          (locals (r i32) (v i32))
          (body
            (match p (opt i32)
              (none _ (let r i32 (:int "i32" 0)))
              (some v (let r i32 v)))
            (return r)))
        (ir-fn read-res
          (params (p (res i32 i32)))
          (ret i32)
          (effects alloc)
          (locals (r i32) (v i32) (e i32))
          (body
            (match p (res i32 i32)
              (err e (let r i32 e))
              (ok v (let r i32 v)))
            (return r))))
      (exports (read-opt) (read-res))))
  ;; A match over an (opt T) that misses the none arm is DRG-E3005.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/opt-match-missing-none
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p (opt i32)))
              (ret i32)
              (effects alloc)
              (locals (r i32) (v i32))
              (body
                (match p (opt i32)
                  (some v (let r i32 v)))
                (return r))))
          (exports)))
    (expect-rejected "a match over an opt that misses none" diagnostics ok "DRG-E3005")
    (expect-diagnostic-fields "a match over an opt that misses none" diagnostics))
  ;; A match over a (res T E) that misses the err arm is DRG-E3005.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/res-match-missing-err
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p (res i32 i64)))
              (ret i32)
              (effects alloc)
              (locals (r i32) (v i32))
              (body
                (match p (res i32 i64)
                  (ok v (let r i32 v)))
                (return r))))
          (exports)))
    (expect-rejected "a match over a res that misses err" diagnostics ok "DRG-E3005")
    (expect-diagnostic-fields "a match over a res that misses err" diagnostics)))

(defun test-checker-try ()
  ;; A try inside a function that returns the matching (res R E) and one inside a function
  ;; that returns the matching (opt R) are both accepted, and the type of the try is the
  ;; type of its body.
  (expect-clean
   "try inside a res function and inside an opt function"
   '(ir-module example/try-ok
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn take-opt
          (params (n i32))
          (ret (opt i32))
          (effects alloc)
          (locals (p (opt i32)))
          (body
            (let p (opt i32) (opt/some i32 n))
            (return p)))
        (ir-fn use-opt
          (params (n i32))
          (ret (opt i32))
          (effects alloc)
          (locals (p (opt i32)) (v i32) (h i32))
          (body
            (try (call take-opt n) (v i32) (er unit)
              (let h i32 v)
              (let p (opt i32) (opt/some i32 h))
              (return p))))
        (ir-fn take-res
          (params (n i32))
          (ret (res i32 i32))
          (effects alloc)
          (locals (r (res i32 i32)))
          (body
            (let r (res i32 i32) (res/ok i32 i32 n))
            (return r)))
        (ir-fn use-res
          (params (n i32))
          (ret (res i32 i32))
          (effects alloc)
          (locals (r (res i32 i32)) (v i32))
          (body
            (try (call take-res n) (v i32) (er i32)
              (let r (res i32 i32) (res/ok i32 i32 v))
              (return r)))))
      (exports (use-opt) (use-res))))
  ;; A try in a function that returns something other than an opt or a res is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-wrong-enclosing
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret i32)
              (effects alloc)
              (locals (p (opt i32)) (v i32))
              (body
                (let p (opt i32) (opt/some i32 n))
                (try p (v i32) (er unit)
                  (return v)))))
          (exports)))
    (expect-rejected "a try in an i32 function" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a try in an i32 function" diagnostics))
  ;; A try whose operand is not an opt or a res is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-non-opt-operand
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret (opt i32))
              (effects alloc)
              (locals (p (opt i32)) (v i32))
              (body
                (try n (v i32) (er unit)
                  (let p (opt i32) (opt/some i32 v))
                  (return p)))))
          (exports)))
    (expect-rejected "a try over an i32 operand" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a try over an i32 operand" diagnostics))
  ;; A try over a res whose error type differs from the error type of the enclosing
  ;; function is DRG-E3003: the error has nowhere sound to be propagated to.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-mismatched-error
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret (res i32 i64))
              (effects alloc)
              (locals (p (res i32 i32)) (v i32) (r (res i32 i64)))
              (body
                (let p (res i32 i32) (res/ok i32 i32 n))
                (try p (v i32) (er i32)
                  (let r (res i32 i64) (res/ok i32 i64 v))
                  (return r)))))
          (exports)))
    (expect-rejected "a try with a mismatched error type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a try with a mismatched error type" diagnostics))
  ;; A try over an opt inside a res function is DRG-E3003: the kinds differ.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-kind-mismatch
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret (res i32 i32))
              (effects alloc)
              (locals (p (opt i32)) (v i32) (r (res i32 i32)))
              (body
                (let p (opt i32) (opt/some i32 n))
                (try p (v i32) (er unit)
                  (let r (res i32 i32) (res/ok i32 i32 v))
                  (return r)))))
          (exports)))
    (expect-rejected "a try over an opt inside a res function" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a try over an opt inside a res function" diagnostics))
  ;; The error binding of an opt try is unit, and a different one is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-opt-error-binding
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (n i32))
              (ret (opt i32))
              (effects alloc)
              (locals (p (opt i32)) (v i32))
              (body
                (let p (opt i32) (opt/some i32 n))
                (try p (v i32) (er i32)
                  (return p)))))
          (exports)))
    (expect-rejected "a try over an opt with an i32 error binding" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a try over an opt with an i32 error binding" diagnostics))
  ;; A try needs the alloc effect, because it reads the tag out of linear memory.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/try-no-alloc
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p (opt i32)))
              (ret (opt i32))
              (effects pure)
              (locals (v i32))
              (body
                (try p (v i32) (er unit)
                  (return p)))))
          (exports)))
    (expect-rejected "a try without the alloc effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a try without the alloc effect" diagnostics)))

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
    (test-checker-globals)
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
    (test-checker-mem-grow-primitives)
    (test-checker-struct-layout)
    (test-checker-struct-access)
    (test-checker-array-layout)
    (test-checker-array-access)
    (test-checker-enum-layout)
    (test-checker-enum-access)
    (test-checker-opt-res-constructors)
    (test-checker-opt-res-match)
    (test-checker-try)
    (test-checker-view-primitives)
    (test-checker-io-primitives)
    (test-checker-function-references)
    (test-checker-closures)
    (test-checker-externs)
    (test-checker-host-shims)
    (test-checker-typed-pointers)
    (test-checker-pointer-arith)
    *check-count*))

;;; -------------------------------------------------------------------------------------
;;; View primitives (issue #67)
;;; -------------------------------------------------------------------------------------

(defun test-checker-view-primitives ()
  (expect-clean
   "str, bytes, and slice view primitives"
   '(ir-module example/views
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn lens
          (params (s str) (b bytes) (sl (slice i32)))
          (ret i32)
          (effects alloc)
          (locals (a i32) (c i32) (d i32) (e u32) (f i32))
          (body
            (let a i32 (str-len s))
            (let c i32 (bytes-len b))
            (let d i32 (slice-len sl))
            (let e u32 (bytes-get b a))
            (let f i32 (slice-get sl (:int "i32" 0)))
            (return f))))
      (exports (lens))))
  ;; An arity error is DRG-E3002.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/views-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (b bytes))
              (ret u32)
              (effects alloc)
              (locals (e u32))
              (body
                (let e u32 (bytes-get b))
                (return e))))
          (exports (bad))))
    (expect-rejected "view arity mismatch" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "view arity mismatch" diagnostics))
  ;; A wrong operand type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/views-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (b bytes))
              (ret i32)
              (effects alloc)
              (locals (n i32))
              (body
                (let n i32 (str-len b))
                (return n))))
          (exports (bad))))
    (expect-rejected "view type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "view type mismatch" diagnostics))
  ;; A missing alloc effect is DRG-E3004.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/views-effect
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (s str))
              (ret i32)
              (effects pure)
              (locals (n i32))
              (body
                (let n i32 (str-len s))
                (return n))))
          (exports (bad))))
    (expect-rejected "view undeclared alloc effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "view undeclared alloc effect" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; io primitives (issue #74)
;;; -------------------------------------------------------------------------------------

;; The four new io primitives of issue #74 join print-i32 in the io capability table. Each
;; one takes one argument of its own type, returns unit, and requires the io effect on the
;; caller. A pure caller is DRG-E3004, a wrong argument count is DRG-E3002, and an
;; argument of the wrong type is DRG-E3003.
(defun test-checker-io-primitives ()
  (expect-clean
   "io caller of the four new io primitives"
   '(ir-module example/io-all
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn shout
          (params (s str) (a i64) (b f64) (c i32))
          (ret unit)
          (effects io)
          (locals)
          (body
            (print-str s)
            (print-i64 a)
            (print-f64 b)
            (proc-exit c)
            (return (:unit)))))
      (exports (shout (capability io)))))
  (expect-clean
   "io caller through the call form"
   '(ir-module example/io-call-all
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn shout
          (params (s str) (a i64) (b f64) (c i32))
          (ret unit)
          (effects io)
          (locals)
          (body
            (call print-str s)
            (call print-i64 a)
            (call print-f64 b)
            (call proc-exit c)
            (return (:unit)))))
      (exports (shout (capability io)))))
  (dolist (primitive '(print-str print-i64 print-f64 proc-exit))
    (let ((argument (case primitive
                      (print-str "hi")
                      (print-i64 '(:int "i64" 1))
                      (print-f64 '(:float "f64" "1.5"))
                      (proc-exit '(:int "i32" 0)))))
      (multiple-value-bind (ok diagnostics)
          (check-module-form
           `(ir-module example/io-pure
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
                  (body (,primitive ,argument) (return (:unit)))))
              (exports)))
        (expect-rejected (format nil "pure caller of ~A" primitive)
                         diagnostics ok "DRG-E3004")
        (expect-diagnostic-fields (format nil "pure caller of ~A" primitive) diagnostics))
      (multiple-value-bind (ok diagnostics)
          (check-module-form
           `(ir-module example/io-arity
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
                  (body (,primitive) (return (:unit)))))
              (exports)))
        (expect-rejected (format nil "~A with no argument" primitive)
                         diagnostics ok "DRG-E3002"))
      (let ((wrong (case primitive
                     (print-str '(:int "i32" 1))
                     (print-i64 '(:int "i32" 1))
                     (print-f64 '(:int "i32" 1))
                     (proc-exit '(:float "f64" "1.5")))))
        (multiple-value-bind (ok diagnostics)
            (check-module-form
             `(ir-module example/io-type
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
                    (body (,primitive ,wrong) (return (:unit)))))
                (exports)))
          (expect-rejected (format nil "~A with the wrong argument type" primitive)
                           diagnostics ok "DRG-E3003")))))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/shadow-print-str
          (version "0.1")
          (fns
            (ir-fn print-str
              (params (n i32))
              (ret unit)
              (effects pure)
              (locals)
              (body (return (:unit)))))
          (exports)))
    (expect-rejected "a function may not shadow the print-str built-in" diagnostics ok
                     "DRG-E3001")))

;;; -------------------------------------------------------------------------------------
;;; Module level constants and globals (issue #89)
;;; -------------------------------------------------------------------------------------

(defun test-checker-globals ()
  ;; Every scalar global type is accepted, and a global-get reports no effect, so the
  ;; pure function reads all five of them.
  (expect-clean
   "global-get reads i32, i64, u32, f64, and bool globals in a pure function"
   '(ir-module example/globals
      (version "0.1")
      (imports)
      (globals
        (global limit i32 (init i32 42))
        (global big i64 (init i64 (:int "i64" 9000000000)))
        (global wide u32 (init u32 (:int "u32" 7)))
        (global ratio f64 (init f64 (:float "f64" "1.5")))
        (global flag bool (init bool (:bool t))))
      (types)
      (fns
        (ir-fn pick
          (params (n i32))
          (ret i32)
          (effects pure)
          (locals (t0 i32) (t1 i64) (t2 u32) (t3 f64) (t4 bool))
          (body
            (let t0 i32 (global-get limit))
            (let t1 i64 (global-get big))
            (let t2 u32 (global-get wide))
            (let t3 f64 (global-get ratio))
            (let t4 bool (global-get flag))
            (return t0))))
      (exports)))
  ;; A mutable global may be read and, with the alloc effect, written.
  (expect-clean
   "global-set writes a mutable global when the function declares alloc"
   '(ir-module example/globals
      (version "0.1")
      (imports)
      (globals (global counter i32 (init i32 0) (mut)))
      (types)
      (fns
        (ir-fn bump
          (params (n i32))
          (ret i32)
          (effects alloc)
          (locals (t0 i32) (t1 i32))
          (body
            (let t0 i32 (global-get counter))
            (let t1 i32 (binop i32.add t0 n))
            (global-set counter t1)
            (return t1))))
      (exports)))
  ;; Writing a global mutates module state, so it needs the alloc effect.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global counter i32 (init i32 0) (mut)))
          (types)
          (fns
            (ir-fn bump
              (params (n i32))
              (ret i32)
              (effects pure)
              (locals (t0 i32))
              (body
                (global-set counter n)
                (return n))))
          (exports)))
    (expect-rejected "global-set without the alloc effect" diagnostics ok "DRG-E3004"))
  ;; An immutable global is the def-const of docs/CORE_IR.md section 2.2 and stays read
  ;; only even when the writing function declares alloc.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global limit i32 (init i32 42)))
          (types)
          (fns
            (ir-fn bump
              (params (n i32))
              (ret i32)
              (effects alloc)
              (locals (t0 i32))
              (body
                (global-set limit n)
                (return n))))
          (exports)))
    (expect-rejected "global-set of an immutable global" diagnostics ok "DRG-E3003"))
  ;; The value written into a global must have the declared type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global counter i32 (init i32 0) (mut)))
          (types)
          (fns
            (ir-fn bump
              (params (n bool))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (global-set counter n)
                (return (:unit)))))
          (exports)))
    (expect-rejected "global-set of a value of the wrong type" diagnostics ok "DRG-E3003"))
  ;; A global-set takes exactly a name and a value.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global counter i32 (init i32 0) (mut)))
          (types)
          (fns
            (ir-fn bump
              (params (n i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (global-set counter)
                (return (:unit)))))
          (exports)))
    (expect-rejected "global-set with one operand" diagnostics ok "DRG-E3002"))
  ;; A global-set has to name a declared global.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bump
              (params (n i32))
              (ret unit)
              (effects alloc)
              (locals)
              (body
                (global-set missing n)
                (return (:unit)))))
          (exports)))
    (expect-rejected "global-set of an undeclared global" diagnostics ok "DRG-E3001"))
  ;; Two globals may not share a name.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals
            (global limit i32 (init i32 42))
            (global limit i32 (init i32 7)))
          (types)
          (fns)
          (exports)))
    (expect-rejected "a duplicate global name" diagnostics ok "DRG-E3003"))
  ;; The declared type of the initializer and the type of the initializer value must both
  ;; equal the declared global type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global limit i32 (init i64 42)))
          (types)
          (fns)
          (exports)))
    (expect-rejected "an initializer whose declared type differs" diagnostics ok "DRG-E3003"))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global limit i32 (init i32 (:bool t))))
          (types)
          (fns)
          (exports)))
    (expect-rejected "an initializer value of the wrong type" diagnostics ok "DRG-E3003"))
  ;; A global initializer is evaluated at module construction time, so it has to be a
  ;; literal and may not read another binding or call a function.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals
            (global base i32 (init i32 1))
            (global limit i32 (init i32 base)))
          (types)
          (fns)
          (exports)))
    (expect-rejected "a non-constant global initializer" diagnostics ok "DRG-E3003"))
  ;; A global declaration without an initializer is rejected the same way.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global limit i32))
          (types)
          (fns)
          (exports)))
    (expect-rejected "a global declaration without an initializer" diagnostics ok "DRG-E3003"))
  ;; The mutability marker is either absent or the exact form (mut).
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/globals
          (version "0.1")
          (imports)
          (globals (global counter i32 (init i32 0) (mutable)))
          (types)
          (fns)
          (exports)))
    (expect-rejected "a malformed mutability marker" diagnostics ok "DRG-E3003")))

;;; -------------------------------------------------------------------------------------
;;; First-class function references and call-indirect (issue #70)
;;; -------------------------------------------------------------------------------------

(defun checker-hof-source (&optional (callback-type "(fn (i32) i32 (effects pure))")
                                     (ref-name "inc"))
  "One Core IR module with an indirect call of a callback parameter, and a direct call of
   the canonical function type spelling of the same signature."
  (format nil "(ir-module demo/hof~%  (version \"0.1\")~%  (fns~%    (ir-fn inc~%      (params (x i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return (i32.add x 1i32))))~%    (ir-fn apply~%      (params (f ~A) (x i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return (call-indirect f x))))~%    (ir-fn direct~%      (params (x i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return (call-indirect (fn-ref ~A) x))))))~%"
          callback-type ref-name))

(defun test-checker-function-references ()
  ;; A pure callback parameter and a pure (fn-ref name) callee are accepted, and neither
  ;; form adds an effect the enclosing function did not declare.
  (expect-clean-source "fn-ref and call-indirect" (checker-hof-source))
  ;; The short (fn (T...) R) spelling of a function type is the same canonical type.
  (expect-clean-source "the short function type spelling"
                       (checker-hof-source "(fn (i32) i32)"))
  ;; A callback that declares an effect the caller does not declare is rejected.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-hof-source "(fn (i32) i32 (effects io))"))
    (expect-rejected "an effectful callback in a pure caller" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "an effectful callback in a pure caller" diagnostics))
  ;; The argument types of an indirect call must match the function type.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-hof-source "(fn (i64) i64 (effects pure))"))
    (expect-rejected "an indirect call argument type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "an indirect call argument type mismatch" diagnostics))
  ;; The argument count of an indirect call must match the function type.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-hof-source "(fn (i32 i32) i32 (effects pure))"))
    (expect-rejected "an indirect call arity mismatch" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "an indirect call arity mismatch" diagnostics))
  ;; A function reference has to name a declared function.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-hof-source "(fn (i32) i32 (effects pure))" "missing"))
    (expect-rejected "a function reference to an undeclared function" diagnostics ok "DRG-E3001")
    (expect-diagnostic-fields "a function reference to an undeclared function" diagnostics))
  ;; A callee that has no function type at all is rejected.
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil "(ir-module demo/hof-bad~%  (version \"0.1\")~%  (fns~%    (ir-fn apply~%      (params (f i32) (x i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return (call-indirect f x))))))~%"))
    (expect-rejected "a call-indirect of a non function binding" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a call-indirect of a non function binding" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Closure environment records (issue #88)
;;; -------------------------------------------------------------------------------------
;;;
;;; The fixtures below are built as test forms rather than read as source text: a closure
;;; environment record names its type and its fields with the internal percent names, and
;;; a layout member carries bare integers such as (size 8), which read-source would reject
;;; with DRG-E1004 and DRG-E1005 before the checker ever ran.

(defparameter cl-closure-slot-type
  (intern "(fn (i32 i32) i32 (effects alloc))" :keyword)
  "The function type of the trampoline slot field of the closure fixture record.")

(defparameter cl-closure-type
  (intern "(closure (i32) i32 (effects pure))" :keyword)
  "The closure type the closure fixture produces and calls.")

(defparameter cl-closure-io-type
  (intern "(closure (i32) i32 (effects io))" :keyword)
  "A closure type that declares an effect the pure fixtures do not declare.")

(defparameter cl-closure-i64-type
  (intern "(closure (i64) i32 (effects pure))" :keyword)
  "A closure type whose parameter type disagrees with the closure fixture call.")

(defparameter cl-fn-type
  (intern "(fn (i32) i32 (effects pure))" :keyword)
  "A function type, which is never interchangeable with a closure type.")

(defun checker-closure-form (&key (record-fields '((fn-slot (fn (i32 i32) i32 (effects alloc))) (k i32)))
                                  (record-layout '((size 8) (align 4) (fields (fn-slot 0) (k 4))))
                                  (slot-type cl-closure-slot-type)
                                  (closure-type cl-closure-type)
                                  (maker-ret nil)
                                  (maker-effects 'alloc)
                                  (maker-params '((k i32)))
                                  (caller-closure cl-closure-type)
                                  (caller-effects 'pure)
                                  (capture-operands '(k))
                                  (caller-call '(call-indirect f x)))
  "One Core IR module with a closure environment record, its lifted trampoline, the maker
   that builds the record, and the higher order caller that calls the closure."
  `(ir-module demo/clos
     (version "0.1")
     (types
       (ir-type |%clos-env-0|
         (struct ,@record-fields)
         (layout ,@record-layout)))
     (fns
       (ir-fn |%clos-fn-0|
         (params (|%env| i32) (x i32))
         (ret i32)
         (effects alloc)
         (locals (k i32))
         (body
           (let k i32 (field-get |%env| |%clos-env-0| k))
           (return (i32.add x k))))
       (ir-fn make
         (params ,@maker-params)
         (ret ,(or maker-ret closure-type))
         (effects ,maker-effects)
         (locals (t0 ,slot-type) (t1 ,closure-type))
         (body
           (let t0 ,slot-type (fn-ref |%clos-fn-0|))
           (let t1 ,closure-type
             (closure-make |%clos-env-0| ,closure-type t0 ,@capture-operands))
           (return t1)))
       (ir-fn apply
         (params (f ,caller-closure) (x i32))
         (ret i32)
         (effects ,caller-effects)
         (locals)
         (body (return ,caller-call))))
     (exports)))

(defun test-checker-closures ()
  ;; One capture, a lifted trampoline, and a pure higher order caller are accepted.
  (expect-clean "closure-make and a closure call" (checker-closure-form))
  ;; Two captures of different widths, an i32 and an i64, are laid out deterministically:
  ;; the slot at 0, the i32 at 4, and the i64 at 8, so the record is sixteen bytes with
  ;; an alignment of eight.
  (expect-clean
   "a closure with two captures of different widths"
   (checker-closure-form
    :record-fields '((fn-slot (fn (i32 i32) i32 (effects alloc))) (k i32) (n i64))
    :record-layout '((size 16) (align 8) (fields (fn-slot 0) (k 4) (n 8)))
    :maker-params '((k i32) (n i64))
    :capture-operands '(k n)))
  ;; The environment record is allocated out of the arena, so a pure maker is rejected.
  (multiple-value-bind (ok diagnostics)
      (check-module-form (checker-closure-form :maker-effects 'pure))
    (expect-rejected "a closure built by a pure function" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a closure built by a pure function" diagnostics))
  ;; A capture operand must have the declared field type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (checker-closure-form
        :record-fields '((fn-slot (fn (i32 i32) i32 (effects alloc))) (k i64))
        :record-layout '((size 16) (align 8) (fields (fn-slot 0) (k 8)))))
    (expect-rejected "a capture operand of the wrong type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a capture operand of the wrong type" diagnostics))
  ;; The declared layout of the record can never drift from the deterministic one.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (checker-closure-form
        :record-layout '((size 8) (align 4) (fields (fn-slot 0) (k 8)))))
    (expect-rejected "a closure record with a wrong declared offset" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a closure record with a wrong declared offset" diagnostics))
  ;; The record has to open with the function slot field.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (checker-closure-form
        :record-fields '((k i32))
        :record-layout '((size 4) (align 4) (fields (k 0)))))
    (expect-rejected "a closure record without a function slot field" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a closure record without a function slot field" diagnostics))
  ;; The closure type must be the signature of the trampoline without the environment
  ;; pointer, so a closure type of another arity is rejected.
  (multiple-value-bind (ok diagnostics)
      (check-module-form (checker-closure-form :closure-type cl-closure-i64-type))
    (expect-rejected "a closure type that disagrees with its trampoline" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a closure type that disagrees with its trampoline" diagnostics))
  ;; Calling a closure needs the effect set its type declares.
  (multiple-value-bind (ok diagnostics)
      (check-module-form (checker-closure-form :caller-closure cl-closure-io-type))
    (expect-rejected "a closure call whose effect the caller does not declare"
                     diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a closure call whose effect the caller does not declare"
                              diagnostics))
  ;; The argument count of a closure call is the arity of the closure type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form (checker-closure-form :caller-call '(call-indirect f x x)))
    (expect-rejected "a closure call with the wrong arity" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "a closure call with the wrong arity" diagnostics))
  ;; The argument types of a closure call are the parameter types of the closure type.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (checker-closure-form
        :caller-closure (intern "(closure (i64) i32 (effects pure))" :keyword)
        :caller-call '(call-indirect f x)))
    (expect-rejected "a closure call with the wrong argument type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a closure call with the wrong argument type" diagnostics))
  ;; A closure type and a function type are never interchangeable: a function declared to
  ;; return a function type cannot return the closure value of its own body.
  (multiple-value-bind (ok diagnostics)
      (check-module-form (checker-closure-form :maker-ret cl-fn-type))
    (expect-rejected "a closure value used where a function type is expected"
                     diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a closure value used where a function type is expected"
                              diagnostics))
  ;; The same holds the other way round: a parameter declared with a function type is not
  ;; a closure parameter, so a call of it is the plain indirect call of issue #70.
  (expect-clean "a function typed parameter is called with call-indirect"
                (checker-closure-form :caller-closure cl-fn-type)))

;;; -------------------------------------------------------------------------------------
;;; Deterministic FFI declarations (issue #76)
;;; -------------------------------------------------------------------------------------

(defun checker-ffi-source (&key (extern-effects "ffi") (caller-effects "ffi")
                                (extern-params "(a i32) (b i32)") (extern-ret "i32")
                                (caller-params "(a i32) (b i32)") (caller-ret "i32")
                                (call "(call ext-mix a b)") (extra-extern ""))
  "One Core IR module with an extern declaration and a function that calls it."
  (format nil "(ir-module demo/ffi~%  (version \"0.1\")~%  (imports)~%  (externs~%    (extern ext-mix (params ~A) (ret ~A) (effects ~A) (symbol \"c_mix\"))~A)~%  (fns~%    (ir-fn mix (params ~A) (ret ~A) (effects ~A) (locals) (body (return ~A)))))~%"
          extern-params extern-ret extern-effects extra-extern
          caller-params caller-ret caller-effects call))

(defun test-checker-externs ()
  ;; A well formed extern with the ffi effect and an ffi caller is accepted.
  (expect-clean-source "an extern and an ffi caller" (checker-ffi-source))
  ;; The extern itself must declare the ffi effect.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :extern-effects "io"))
    (expect-rejected "an extern without ffi" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "an extern without ffi" diagnostics))
  ;; A caller of an extern must declare ffi in its own effect set.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :caller-effects "pure"))
    (expect-rejected "a pure caller of an extern" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "a pure caller of an extern" diagnostics))
  ;; The arity of an extern call is checked exactly.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :call "(call ext-mix a)"))
    (expect-rejected "an extern call arity mismatch" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "an extern call arity mismatch" diagnostics))
  ;; The parameter types of an extern call are checked exactly.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :caller-params "(a f64) (b i32)"))
    (expect-rejected "an extern call argument type mismatch" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "an extern call argument type mismatch" diagnostics))
  ;; A non C ABI parameter type is rejected cleanly (view descriptor str is now allowed by #182).
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :extern-params "(r (res i32 i32))"
                                        :caller-params "(r (res i32 i32))"
                                        :call "(call ext-mix r)"))
    (expect-rejected "an extern with a res parameter" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "an extern with a res parameter" diagnostics))
  ;; A non C ABI return type is rejected cleanly.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-ffi-source :extern-ret "(opt i32)" :caller-ret "(opt i32)"))
    (expect-rejected "an extern with a non-pointer opt return type" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "an extern with a non-pointer opt return type" diagnostics))
  ;; Two extern declarations with one name are rejected.
  (multiple-value-bind (ok diagnostics)
      (check-source
       (checker-ffi-source
        :extra-extern
        (format nil "~%    (extern ext-mix (params (a i32)) (ret i32) (effects ffi) (symbol \"c_other\"))")))
    (expect-rejected "a duplicate extern name" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "a duplicate extern name" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Capability gated fs and env host shims (issue #75)
;;; -------------------------------------------------------------------------------------

(defun checker-shim-source (&key (capability "fs") (fn "fs-read-file")
                                 (params "(p i32) (l i32) (out i32) (cap i32)")
                                 (ret "i32")
                                 (call "(fs-read-file p l out cap)")
                                 (export "(shim (capability fs))"))
  "One Core IR module that calls one capability gated host shim of issue #75.
   CAPABILITY is the effect tag of the caller, CALL is the body expression, and EXPORT is
   the export entry of the caller."
  (format nil
          (concatenate 'string
                       "(ir-module example/shims~%"
                       "  (version \"0.1\")~%"
                       "  (imports)~%"
                       "  (globals)~%"
                       "  (types)~%"
                       "  (fns~%"
                       "    (ir-fn shim~%"
                       "      (params ~A)~%"
                       "      (ret ~A)~%"
                       "      (effects ~A)~%"
                       "      (locals (r i32))~%"
                       "      (body (let r i32 ~A) (return r))))~%"
                       "  (exports ~A))~%")
          params ret capability call export))

(defun test-checker-host-shims ()
  ;; Every fs and env shim checks clean with the effect its own capability carries.
  (expect-clean-source "fs-read-file with fs and alloc"
                       (checker-shim-source :capability "fs alloc"))
  (expect-clean-source "fs-write-file with fs and alloc"
                       (checker-shim-source :capability "fs alloc"
                                            :call "(fs-write-file p l out cap)"))
  (expect-clean-source "env-argc with env alone"
                       (checker-shim-source :capability "env" :params ""
                                            :call "(env-argc)"
                                            :export "(shim (capability env))"))
  (expect-clean-source "env-get-arg with env and alloc"
                       (checker-shim-source :capability "env alloc" :params "(i i32) (out i32) (cap i32)"
                                            :call "(env-get-arg i out cap)"
                                            :export "(shim (capability env))"))
  (expect-clean-source "env-get-var with env and alloc"
                       (checker-shim-source :capability "env alloc"
                                            :call "(env-get-var p l out cap)"
                                            :export "(shim (capability env))"))
  ;; The call spelling of every shim checks exactly like the bare one.
  (expect-clean-source "fs-read-file through a call form"
                       (checker-shim-source :capability "fs alloc"
                                            :call "(call fs-read-file p l out cap)"))
  ;; A caller without the fs effect is DRG-E3004, and the hint names the missing effect.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "alloc"))
    (expect-rejected "an alloc only caller of fs-read-file" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "an alloc only caller of fs-read-file" diagnostics)
    (expect-true "the fs repair hint names the fs effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint) (search "fs" hint))))
                       diagnostics)))
  ;; A caller without the env effect is DRG-E3004 as well, and the fs effect does not
  ;; stand in for it: the two capabilities are independent.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "fs alloc"
                                         :call "(env-get-var p l out cap)"
                                         :params "(p i32) (l i32) (out i32) (cap i32)"
                                         :export "(shim (capability fs))"))
    (expect-rejected "an fs only caller of env-get-var" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "an fs only caller of env-get-var" diagnostics)
    (expect-true "the env repair hint names the env effect"
                 (some (lambda (diag)
                         (let ((hint (drogen:diagnostic-repair-hint diag)))
                           (and (stringp hint) (search "env" hint))))
                       diagnostics)))
  ;; A wrong argument count is DRG-E3002 and a wrong argument type is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "fs alloc"
                                         :call "(fs-read-file p l out)"))
    (expect-rejected "fs-read-file with three arguments" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "fs-read-file with three arguments" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "env" :params ""
                                         :call "(env-argc 1i32)"
                                         :export "(shim (capability env))"))
    (expect-rejected "env-argc with one argument" diagnostics ok "DRG-E3002")
    (expect-diagnostic-fields "env-argc with one argument" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "fs alloc"
                                         :params "(p i64) (l i32) (out i32) (cap i32)"))
    (expect-rejected "fs-read-file with an i64 path pointer" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "fs-read-file with an i64 path pointer" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "env" :params ""
                                         :ret "i64"
                                         :call "(env-argc)"
                                         :export "(shim (capability env))"))
    (expect-rejected "env-argc bound to an i64 local" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "env-argc bound to an i64 local" diagnostics))
  ;; The export token of a shim caller follows the capability lattice of CAPABILITIES.md.
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "fs alloc" :export "(shim)"))
    (expect-rejected "an fs export without the capability token" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "an fs export without the capability token" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-source (checker-shim-source :capability "fs alloc"
                                         :export "(shim (capability io))"))
    (expect-rejected "an fs export with the io capability token" diagnostics ok "DRG-E3004"))
  ;; A module function may not shadow a host shim.
  (multiple-value-bind (ok diagnostics)
      (check-source
       (format nil
               "(ir-module example/shadow-shim~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn fs-read-file~%      (params (a i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return a))))~%  (exports))~%"))
    (expect-rejected "a function may not shadow the fs-read-file shim" diagnostics ok
                     "DRG-E3001")))

;;; -------------------------------------------------------------------------------------
;;; Typed pointers (issue #169)
;;; -------------------------------------------------------------------------------------

(defun test-checker-typed-pointers ()
  (expect-clean
   "typed pointer read and write through a mutable pointer"
   '(ir-module example/typed-pointers
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn round-trip
          (params (n i32))
          (ret i32)
          (effects alloc panic)
          (locals (slot i32) (p (mut-ptr i32)) (got i32))
          (body
            (let slot i32 n)
            (let p (mut-ptr i32) (addr-of slot))
            (ptr-write p (:int "i32" 7))
            (let got i32 (ptr-read p))
            (return got))))
      (exports)))
  (expect-clean
   "a pointer parameter read through an immutable pointer"
   '(ir-module example/read-only-pointer
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn peek
          (params (p (ptr i32)))
          (ret i32)
          (effects alloc panic)
          (locals)
          (body
            (return (ptr-read p)))))
      (exports)))
  ;; Dereferencing a nullable (opt (ptr T)) value without eliminating the opt first is
  ;; the DRG-E3003 of docs/SPEC.md section 3.4.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/nullable-pointer
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn peek
              (params (p (opt (ptr i32))))
              (ret i32)
              (effects alloc panic)
              (locals)
              (body
                (return (ptr-read p)))))
          (exports)))
    (expect-rejected "ptr-read of a nullable pointer" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-read of a nullable pointer" diagnostics))
  ;; Writing through an immutable (ptr T) is the DRG-E3003 of docs/SPEC.md section 3.4.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/immutable-pointer-write
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn poke
              (params (p (ptr i32)) (n i32))
              (ret i32)
              (effects alloc panic)
              (locals)
              (body
                (ptr-write p n)
                (return (ptr-read p)))))
          (exports)))
    (expect-rejected "ptr-write through an immutable pointer" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-write through an immutable pointer" diagnostics))
  ;; A value that is not a typed pointer is never dereferenced.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/plain-i32-deref
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn peek
              (params (n i32))
              (ret i32)
              (effects alloc panic)
              (locals)
              (body
                (return (ptr-read n)))))
          (exports)))
    (expect-rejected "ptr-read of a plain i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-read of a plain i32" diagnostics))
  ;; The pointer primitives carry the alloc and panic effects of docs/ABI.md section 5.1.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/pointer-without-panic
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn peek
              (params (p (ptr i32)))
              (ret i32)
              (effects alloc)
              (locals)
              (body
                (return (ptr-read p)))))
          (exports)))
    (expect-rejected "ptr-read without the panic effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "ptr-read without the panic effect" diagnostics))
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/addr-of-without-alloc
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn slot-address
              (params (n i32))
              (ret i32)
              (effects pure)
              (locals (slot i32) (p (mut-ptr i32)))
              (body
                (let slot i32 n)
                (let p (mut-ptr i32) (addr-of slot))
                (return n))))
          (exports)))
    (expect-rejected "addr-of without the alloc effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "addr-of without the alloc effect" diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Pointer arithmetic and slice sub-ranging (issue #172)
;;; -------------------------------------------------------------------------------------

(defun test-checker-pointer-arith ()
  (expect-clean
   "element scaled pointer offset and subtraction of one element type"
   '(ir-module example/ptr-arith
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn step
          (params (p (mut-ptr i32)) (n i32))
          (ret i32)
          (effects panic)
          (locals (q (mut-ptr i32)) (r (mut-ptr i32)))
          (body
            (let q (mut-ptr i32) (ptr-offset p n))
            (let r (mut-ptr i32) (ptr-sub q n))
            (return n))))
      (exports)))
  (expect-clean
   "the signed element distance of two pointers of one element type"
   '(ir-module example/ptr-diff
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn distance
          (params (a (ptr i32)) (b (ptr i32)))
          (ret i64)
          (effects panic)
          (locals (d i64))
          (body
            (let d i64 (ptr-diff a b))
            (return d))))
      (exports)))
  (expect-clean
   "a slice narrowed by a half open range"
   '(ir-module example/slice-sub
      (version "0.1")
      (imports)
      (globals)
      (types)
      (fns
        (ir-fn head-two
          (params (s (slice i32)))
          (ret (slice i32))
          (effects alloc panic)
          (locals (t (slice i32)))
          (body
            (let t (slice i32) (slice-sub s (:int "i32" 0) (:int "i32" 2)))
            (return t))))
      (exports)))
  ;; An element count is an i32 element count, not an i64 byte count.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/ptr-add-count-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn step
              (params (p (ptr i32)) (n i64))
              (ret i32)
              (effects panic)
              (locals (q (ptr i32)))
              (body
                (let q (ptr i32) (ptr-offset p n))
                (return n))))
          (exports)))
    (expect-rejected "ptr-offset with a count that is not i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-offset with a count that is not i32" diagnostics))
  ;; Arithmetic never acquires a mutability the operand did not have, and it never
  ;; accepts an operand that is not a typed pointer at all.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/ptr-sub-not-a-pointer
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn step
              (params (p i32) (n i32))
              (ret i32)
              (effects panic)
              (locals (q i32))
              (body
                (let q i32 (ptr-sub p n))
                (return q))))
          (exports)))
    (expect-rejected "ptr-sub of a plain i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-sub of a plain i32" diagnostics))
  ;; Both operands of ptr-diff carry the same element type T.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/ptr-diff-element-mismatch
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn distance
              (params (a (ptr i32)) (b (ptr i64)))
              (ret i64)
              (effects panic)
              (locals (d i64))
              (body
                (let d i64 (ptr-diff a b))
                (return d))))
          (exports)))
    (expect-rejected "ptr-diff of two different element types" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "ptr-diff of two different element types" diagnostics))
  ;; A slice bound is an i32 element index.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/slice-sub-bound-type
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn head-two
              (params (s (slice i32)) (k i64))
              (ret (slice i32))
              (effects alloc panic)
              (locals (t (slice i32)))
              (body
                (let t (slice i32) (slice-sub s k (:int "i32" 2)))
                (return t))))
          (exports)))
    (expect-rejected "slice-sub with a bound that is not i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "slice-sub with a bound that is not i32" diagnostics))
  ;; The view of slice-sub is a (slice T) and nothing else.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/slice-sub-not-a-slice
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn head-two
              (params (n i32))
              (ret i32)
              (effects alloc panic)
              (locals (t i32))
              (body
                (let t i32 (slice-sub n (:int "i32" 0) (:int "i32" 1)))
                (return t))))
          (exports)))
    (expect-rejected "slice-sub of a plain i32" diagnostics ok "DRG-E3003")
    (expect-diagnostic-fields "slice-sub of a plain i32" diagnostics))
  ;; The checked primitives trap, so a caller that does not declare panic is DRG-E3004.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/ptr-arith-without-panic
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn step
              (params (p (ptr i32)) (n i32))
              (ret i32)
              (effects pure)
              (locals (q (ptr i32)))
              (body
                (let q (ptr i32) (ptr-offset p n))
                (return n))))
          (exports)))
    (expect-rejected "ptr-offset without the panic effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "ptr-offset without the panic effect" diagnostics))
  ;; slice-sub traps on an out of range bound and so it carries alloc and panic.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/slice-sub-without-alloc
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn head-two
              (params (s (slice i32)))
              (ret (slice i32))
              (effects panic)
              (locals (t (slice i32)))
              (body
                (let t (slice i32) (slice-sub s (:int "i32" 0) (:int "i32" 2)))
                (return t))))
          (exports)))
    (expect-rejected "slice-sub without the alloc effect" diagnostics ok "DRG-E3004")
    (expect-diagnostic-fields "slice-sub without the alloc effect" diagnostics)))
