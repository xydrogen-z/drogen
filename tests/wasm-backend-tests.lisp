;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the cleanroom WebAssembly MVP backend emitter (#9).
;;;
;;; The fixtures reuse the ast helper of tests/checker-tests.lisp, so every module below is
;;; written as the same test form the checker tests use. The fixtures are checked twice: by
;;; the emitter (which re-validates with check-ir-module) and, for the binary output, by the
;;; small section walker defined here.

;;; -------------------------------------------------------------------------------------
;;; Binary helpers
;;; -------------------------------------------------------------------------------------

(defun wasm-emit (form)
  "Emit a Core IR module test form and return (values bytes diagnostics)."
  (drogen:emit-wasm-module (ast form)))

(defun wasm-magic-p (bytes)
  "True when bytes starts with the wasm magic and version 1."
  (and (>= (length bytes) 8)
       (every (lambda (i) (= (aref bytes i) (aref #(0 97 115 109) i)))
              '(0 1 2 3))
       (every (lambda (i) (= (aref bytes i) (aref #(1 0 0 0) (- i 4))))
              '(4 5 6 7))))

(defun wasm-read-u32 (bytes index)
  "Decode an unsigned LEB128 at index. Returns (values value next-index)."
  (let ((result 0)
        (shift 0)
        (i index))
    (loop
      (let ((byte (aref bytes i)))
        (setf result (+ result (ash (logand byte #x7F) shift)))
        (setf i (1+ i))
        (setf shift (+ shift 7))
        (when (or (zerop (logand byte #x80)) (>= shift 36))
          (return (values result i)))))))

(defun wasm-sections (bytes)
  "Walk the section framing of a wasm binary. Returns (values sections ok-p)."
  (let ((total (length bytes))
        (index 8)
        (sections '())
        (ok t))
    (loop while (< index total)
          do (let* ((id (aref bytes index))
                    (start index))
               (multiple-value-bind (size next) (wasm-read-u32 bytes (1+ index))
                 (let ((end (+ next size)))
                   (if (or (> end total) (< end next))
                       (progn
                         (setf ok nil)
                         (setf index total))
                       (progn
                         (push (list id start end) sections)
                         (setf index end)))))))
    (values (nreverse sections) (and ok (= index total)))))

(defun wasm-section-ids (sections)
  "The section ids of a walked section list, in file order."
  (mapcar #'first sections))

(defun wasm-diagnostic-codes (diagnostics)
  "The diagnostic codes of diagnostics."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun wasm-section-payload (bytes section)
  "The payload bytes of one walked section record."
  (multiple-value-bind (size next) (wasm-read-u32 bytes (1+ (second section)))
    (declare (ignore size))
    (subseq bytes next (third section))))

(defun wasm-find-bytes (bytes pattern start end)
  "The first index of pattern inside bytes between start and end, or nil."
  (let ((n (length pattern)))
    (loop for i from start to (- end n)
          when (loop for j from 0 below n
                     always (= (aref bytes (+ i j)) (aref pattern j)))
            do (return i))))

;;; -------------------------------------------------------------------------------------
;;; Fixtures
;;; -------------------------------------------------------------------------------------

(defun wasm-add-module ()
  "A pure add(a: i32, b: i32) -> i32 module."
  '(ir-module example/add
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn add
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32))
         (body
           (let %t0 (binop i32.add a b))
           (return %t0))))
     (exports (add))))

(defun wasm-branch-module ()
  "A module with a comparison, an if with two arms, a call, and a global read."
  '(ir-module example/choose
     (version "0.1")
     (imports)
     (globals (global Limit i32 (init i32 42)))
     (types)
     (fns
       (ir-fn add
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals)
         (body
           (return (binop i32.add a b))))
       (ir-fn choose
         (params (c bool) (n i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 bool) (%t2 i32) (%t3 i32))
         (body
           (let %t0 (binop i32.add n 1))
           (let %t1 bool (binop i32.lt n %t0))
           (if %t1
             (then
               (let %t2 (call add %t0 n))
               (return %t2))
             (else
               (let %t3 (global-get Limit))
               (return %t3))))))
     (exports (add choose))))

;;; -------------------------------------------------------------------------------------
;;; Positive tests
;;; -------------------------------------------------------------------------------------

(defun test-wasm-pure-add ()
  (let ((form (wasm-add-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm add: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm add: emits a simple byte vector"
                   (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
                        (> (length bytes) 8)))
      (expect-true "wasm add: starts with the wasm magic and version 1" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm add: section lengths sum to the module length" ok)
        (expect-equal "wasm add: canonical section order" (list 1 3 7 10)
                      (wasm-section-ids sections))
        (expect-true "wasm add: every section is non empty"
                     (every (lambda (section) (> (- (third section) (second section)) 2))
                            sections)))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm add: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm add: byte identical across runs" (equalp bytes again))))))

(defun test-wasm-branch-and-call ()
  (let ((form (wasm-branch-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm branch: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm branch: starts with the wasm magic and version 1" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm branch: section lengths sum to the module length" ok)
        ;; The module declares the global Limit, so the Global section 6 of issue #89 sits
        ;; between the Function and Export sections.
        (expect-equal "wasm branch: canonical section order" (list 1 3 6 7 10)
                      (wasm-section-ids sections)))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm branch: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm branch: byte identical across runs" (equalp bytes again))))))

(defun test-wasm-branch-fallthrough-guard ()
  "The if arms of the branch module both return, so the body would fall off its end with
   an empty stack. The emitter must close the reachable tail with an unreachable guard so
   the module validates."
  (multiple-value-bind (text text-diagnostics)
      (drogen:emit-wat-module (ast (wasm-branch-module)))
    (expect-equal "wasm branch guard: wat has no diagnostics" 0 (length text-diagnostics))
    (expect-true "wasm branch guard: emits the fallthrough guard"
                 (and (search "unreachable" text) t))))

(defun test-wasm-memory-section ()
  (multiple-value-bind (bytes diagnostics)
      (drogen:emit-wasm-module (ast (wasm-add-module)) :memory t)
    (expect-equal "wasm memory: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm memory: starts with the wasm magic and version 1" (wasm-magic-p bytes))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm memory: section lengths sum to the module length" ok)
      (expect-equal "wasm memory: memory section sits between function and export"
                    (list 1 3 5 7 10)
                    (wasm-section-ids sections)))))

(defun test-wasm-wat ()
  (let ((form (wasm-add-module)))
    (multiple-value-bind (text diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wat: no diagnostics" 0 (length diagnostics))
      (expect-true "wat: emits text" (and (stringp text) (> (length text) 0)))
      (expect-true "wat: opens with a module form"
                   (and (>= (length text) 7) (string= "(module" (subseq text 0 7))))
      (expect-true "wat: carries the add function" (search "(func $add" text))
      (expect-true "wat: carries the export" (search "(export \"add\"" text))
      (expect-true "wat: carries the i32.add instruction" (search "i32.add" text))
      (multiple-value-bind (again again-diagnostics) (drogen:emit-wat-module (ast form))
        (expect-equal "wat: second run diagnostics" 0 (length again-diagnostics))
        (expect-equal "wat: deterministic text" text again)))))

(defun test-wasm-source-api ()
  (multiple-value-bind (bytes diagnostics)
      (drogen:emit-wasm-source
       "(ir-module example/add (version \"0.1\") (imports) (globals) (types) (fns (ir-fn add (params (a i32) (b i32)) (ret i32) (effects pure) (locals) (body (return a)))) (exports (add)))"
       :file "wasm-source-test.drg")
    (expect-equal "wasm source: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm source: emits a simple byte vector"
                 (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
                      (wasm-magic-p bytes)))))

;;; -------------------------------------------------------------------------------------
;;; Rejection tests
;;; -------------------------------------------------------------------------------------

(defun wasm-io-module ()
  "An io module that prints its parameter through the capability gated print-i32 shim."
  '(ir-module example/io-print
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn main
         (params (n i32))
         (ret unit)
         (effects io)
         (locals)
         (body
           (print-i32 n)
           (return (:unit)))))
     (exports (main (capability io)))))

(defun test-wasm-io-print-i32 ()
  (let ((form (wasm-io-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm io: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm io: starts with the wasm magic and version 1" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm io: section lengths sum to the module length" ok)
        (expect-equal "wasm io: the import section sits between type and function"
                      (list 1 2 3 7 10)
                      (wasm-section-ids sections))
        (let ((import-section (find 2 sections :key #'first))
              (export-section (find 7 sections :key #'first))
              (code-section (find 10 sections :key #'first)))
          (expect-true "wasm io: an import section is present" (not (null import-section)))
          (expect-true "wasm io: the import declares env.print_i32 of type (i32) -> ()"
                       (equalp (wasm-section-payload bytes import-section)
                               (vector 1
                                       3 101 110 118
                                       9 112 114 105 110 116 95 105 51 50
                                       0
                                       0)))
          (expect-true "wasm io: the export index is shifted past the import"
                       (equalp (wasm-section-payload bytes export-section)
                               (vector 1 4 109 97 105 110 0 1)))
          (let ((body (wasm-section-payload bytes code-section)))
            (expect-true "wasm io: the body calls import index 0"
                         (and (wasm-find-bytes body (vector #x10 #x00) 0 (length body))
                              t)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm io: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm io: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm io: wat has no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm io: wat declares the env.print_i32 import"
                   (and (search "(import \"env\" \"print_i32\" (func $print_i32 (param i32)))"
                                text)
                        t))
      (expect-true "wasm io: wat calls the imported shim"
                   (and (search "call $print_i32" text) t)))))

(defun test-wasm-pure-module-has-no-import ()
  "A module that never calls print-i32 writes no Import section and keeps function
   index zero, so every pure module stays byte identical."
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm pure no import: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm pure no import: framing holds" ok)
      (expect-true "wasm pure no import: no Import section is written"
                   (not (member 2 (wasm-section-ids sections))))
      (expect-equal "wasm pure no import: canonical section order"
                    (list 1 3 7 10)
                    (wasm-section-ids sections))
      (let ((export-section (find 7 sections :key #'first)))
        (expect-true "wasm pure no import: the exported function keeps index 0"
                     (equalp (wasm-section-payload bytes export-section)
                             (vector 1 3 97 100 100 0 0)))))))

(defun test-wasm-rejects-invalid-ir ()
  (let ((type-mismatch
         '(ir-module example/bad
            (version "0.1")
            (imports)
            (globals)
            (types)
            (fns
              (ir-fn bad
                (params (a i32))
                (ret i64)
                (effects pure)
                (locals)
                (body (return a))))
            (exports (bad)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit type-mismatch)
      (expect-true "wasm type mismatch: no bytes emitted" (null bytes))
      (expect-true "wasm type mismatch: diagnostics reported" (> (length diagnostics) 0))
      (expect-true "wasm type mismatch: reports DRG-E3003"
                   (member "DRG-E3003" (wasm-diagnostic-codes diagnostics) :test #'string=))
      (expect-true "wasm type mismatch: diagnostics come from the checker"
                   (every (lambda (diag) (string= "checker" (drogen:diagnostic-stage diag)))
                          diagnostics))))
  (let ((pure-calls-io
         '(ir-module example/pure-io
            (version "0.1")
            (imports
              (import drogen/read-port
                (params (x i32))
                (ret i32)
                (effects io)
                (capability io)))
            (globals)
            (types)
            (fns
              (ir-fn poll-port
                (params (enabled bool))
                (ret i32)
                (effects pure)
                (locals (%t0 i32))
                (body
                  (let %t0 (call drogen/read-port 1))
                  (return %t0))))
            (exports (poll-port)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit pure-calls-io)
      (expect-true "wasm io violation: no bytes emitted" (null bytes))
      (expect-true "wasm io violation: diagnostics reported" (> (length diagnostics) 0))
      (expect-true "wasm io violation: reports DRG-E3004"
                   (member "DRG-E3004" (wasm-diagnostic-codes diagnostics) :test #'string=))
      (expect-true "wasm io violation: diagnostics come from the checker"
                   (every (lambda (diag) (string= "checker" (drogen:diagnostic-stage diag)))
                          diagnostics))))
  (let ((unsupported-type
         '(ir-module example/text
            (version "0.1")
            (imports)
            (globals)
            (types)
            (fns
              (ir-fn echo
                (params (s (tuple i32)))
                (ret (tuple i32))
                (effects pure)
                (locals)
                (body (return s))))
            (exports (echo)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit unsupported-type)
      (expect-true "wasm unsupported type: no bytes emitted" (null bytes))
      (expect-true "wasm unsupported type: reports DRG-E4001"
                   (member "DRG-E4001" (wasm-diagnostic-codes diagnostics) :test #'string=))
      (expect-true "wasm unsupported type: diagnostics come from the backend"
                   (every (lambda (diag) (string= "backend-wasm" (drogen:diagnostic-stage diag)))
                          diagnostics))
      (expect-true "wasm unsupported type: every diagnostic carries a message"
                   (every (lambda (diag) (> (length (drogen:diagnostic-message diag)) 0))
                          diagnostics)))))

;;; -------------------------------------------------------------------------------------
;;; loop and recur (issue #46)
;;; -------------------------------------------------------------------------------------

(defun wasm-loop-module ()
  "A module whose only function counts down with the Core IR loop and recur of #46."
  '(ir-module example/sum
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn sum-to
         (params (n i32))
         (ret i32)
         (effects pure)
         (locals (acc i32) (i i32) (%t0 bool) (%t1 i32) (%t2 i32))
         (body
           (loop ((acc i32 (:int "i32" 0)) (i i32 n))
             (let %t0 bool (binop i32.lt (:int "i32" 0) i))
             (if %t0
               (then
                 (let %t1 i32 (binop i32.add acc i))
                 (let %t2 i32 (binop i32.sub i (:int "i32" 1)))
                 (recur %t1 %t2))
               (else (return acc)))))))
     (exports (sum-to))))

(defun test-wasm-loop-recur ()
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-loop-module))
    (expect-equal "wasm loop: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm loop: emits a wasm binary"
                 (and (vectorp bytes) (> (length bytes) 8) (wasm-magic-p bytes))))
  (multiple-value-bind (text diagnostics)
      (drogen:emit-wat-module (ast (wasm-loop-module)))
    (expect-equal "wasm loop wat: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm loop wat: renders a structured loop"
                 (not (null (search "loop" text))))
    (expect-true "wasm loop wat: branches back to the loop header at depth 1"
                 (not (null (search "br 1" text))))
    (expect-true "wasm loop wat: stores every loop variable before branching"
                 (and (not (null (search "local.set $acc" text)))
                      (not (null (search "local.set $i" text)))))))

;;; -------------------------------------------------------------------------------------
;;; linear memory (issue #54)
;;; -------------------------------------------------------------------------------------

(defun wasm-memory-primitive-module ()
  "A module that stores a value into linear memory and loads it back."
  '(ir-module example/mem-round-trip
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn round-trip
         (params (addr i32) (n i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32))
         (body
           (mem-store-i32 addr n)
           (let %t0 i32 (mem-load-i32 addr))
           (return %t0))))
     (exports (round-trip))))

(defun test-wasm-memory-primitives ()
  (let ((form (wasm-memory-primitive-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm mem: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm mem: starts with the wasm magic and version 1" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm mem: section lengths sum to the module length" ok)
        (expect-equal "wasm mem: the memory section sits between function and export"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((memory-section (find 5 sections :key #'first))
              (code-section (find 10 sections :key #'first)))
          (expect-true "wasm mem: a memory section is present" (not (null memory-section)))
          (expect-true "wasm mem: the memory declares one page and a ceiling of 16"
                       (equalp (wasm-section-payload bytes memory-section)
                               (vector 1 1 1 16)))
          (let ((body (wasm-section-payload bytes code-section)))
            (expect-true "wasm mem: the body carries i32.store with align 2 and offset 0"
                         (and (wasm-find-bytes body (vector #x36 #x02 #x00) 0 (length body))
                              t))
            (expect-true "wasm mem: the body carries i32.load with align 2 and offset 0"
                         (and (wasm-find-bytes body (vector #x28 #x02 #x00) 0 (length body))
                              t)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm mem: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm mem: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm mem wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm mem wat: declares one page of linear memory"
                   (and (search "  (memory 1 16)" text) t))
      (expect-true "wasm mem wat: renders the store" (and (search "i32.store" text) t))
      (expect-true "wasm mem wat: renders the load" (and (search "i32.load" text) t)))))

(defun test-wasm-pure-module-has-no-memory ()
  "A module that never touches linear memory writes no Memory section, so every emitted
   byte of a pure or io module stays the same."
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm pure no memory: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm pure no memory: framing holds" ok)
      (expect-true "wasm pure no memory: no Memory section is written"
                   (not (member 5 (wasm-section-ids sections))))
      (expect-equal "wasm pure no memory: canonical section order"
                    (list 1 3 7 10)
                    (wasm-section-ids sections))))
  (multiple-value-bind (text diagnostics) (drogen:emit-wat-module (ast (wasm-add-module)))
    (expect-equal "wasm pure no memory wat: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm pure no memory wat: declares no memory"
                 (not (search "(memory" text)))))

;;; -------------------------------------------------------------------------------------
;;; Encoder tests
;;; -------------------------------------------------------------------------------------

(defun test-wasm-leb128-encoders ()
  (expect-true "u32 leb128 of 0" (equalp (drogen::encode-u32-leb128 0) (vector 0)))
  (expect-true "u32 leb128 of 127" (equalp (drogen::encode-u32-leb128 127) (vector 127)))
  (expect-true "u32 leb128 of 128" (equalp (drogen::encode-u32-leb128 128) (vector 128 1)))
  (expect-true "u32 leb128 of 624485"
               (equalp (drogen::encode-u32-leb128 624485) (vector 229 142 38)))
  (expect-true "s32 leb128 of 0" (equalp (drogen::encode-s32-leb128 0) (vector 0)))
  (expect-true "s32 leb128 of 127" (equalp (drogen::encode-s32-leb128 127) (vector 255 0)))
  (expect-true "s32 leb128 of -1" (equalp (drogen::encode-s32-leb128 -1) (vector 127)))
  (expect-true "s32 leb128 of -128" (equalp (drogen::encode-s32-leb128 -128) (vector 128 127)))
  (expect-true "s64 leb128 of -1" (equalp (drogen::encode-s64-leb128 -1) (vector 127)))
  (expect-true "s64 leb128 of -624485"
               (equalp (drogen::encode-s64-leb128 -624485) (vector 155 241 89)))
  (expect-true "name encoding of ab"
               (equalp (drogen::encode-name "ab") (vector 2 97 98)))
  (expect-true "f32 little endian bytes of 1.0"
               (equalp (drogen::encode-f32-le 1.0) (vector 0 0 128 63)))
  (expect-true "f64 little endian bytes of 1.0"
               (equalp (drogen::encode-f64-le 1.0d0) (vector 0 0 0 0 0 0 240 63))))

;;; -------------------------------------------------------------------------------------
;;; Explicit numeric conversions (issue #86)
;;; -------------------------------------------------------------------------------------

(defun wasm-contains-byte-p (bytes value)
  "True when the byte vector bytes contains the byte value."
  (loop for byte across bytes thereis (= byte value)))

(defun wasm-cast-module ()
  "A module with one function per conversion shape of the conversion table."
  '(ir-module example/casts-wasm
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn widen-s
         (params (x i32))
         (ret i64)
         (effects pure)
         (locals)
         (body (return (i32.to-i64-s x))))
       (ir-fn widen-u
         (params (x u32))
         (ret u64)
         (effects pure)
         (locals)
         (body (return (u32.to-u64 x))))
       (ir-fn wrap
         (params (x i64))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i64.to-i32-wrap x))))
       (ir-fn to-f64
         (params (x i64))
         (ret f64)
         (effects pure)
         (locals)
         (body (return (i64.to-f64-s x))))
       (ir-fn trunc
         (params (x f64))
         (ret i32)
         (effects panic)
         (locals)
         (body (return (f64.to-i32-trunc-s x))))
       (ir-fn promote
         (params (x f32))
         (ret f64)
         (effects pure)
         (locals)
         (body (return (f32.to-f64 x))))
       (ir-fn demote
         (params (x f64))
         (ret f32)
         (effects pure)
         (locals)
         (body (return (f64.to-f32 x)))))
     (exports)))

(defun wasm-identity-module ()
  "The identity on a u32, used as the reference for a same width reinterpretation."
  '(ir-module example/noop-cast
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn same
         (params (x u32))
         (ret u32)
         (effects pure)
         (locals)
         (body (return x))))
     (exports)))

(defun wasm-noop-cast-module ()
  "The same function written with an explicit i32 to u32 reinterpretation."
  '(ir-module example/noop-cast
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn same
         (params (x i32))
         (ret u32)
         (effects pure)
         (locals)
         (body (return (i32.to-u32 x)))))
     (exports)))

(defun test-wasm-numeric-conversions ()
  (let ((form (wasm-cast-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm casts: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm casts: starts with the wasm magic and version 1" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm casts: section lengths sum to the module length" ok))
      (expect-true "wasm casts: emits i64.extend_i32_s"
                   (wasm-contains-byte-p bytes #xAC))
      (expect-true "wasm casts: emits i64.extend_i32_u"
                   (wasm-contains-byte-p bytes #xAD))
      (expect-true "wasm casts: emits i32.wrap_i64"
                   (wasm-contains-byte-p bytes #xA7))
      (expect-true "wasm casts: emits f64.convert_i64_s"
                   (wasm-contains-byte-p bytes #xB9))
      (expect-true "wasm casts: emits i32.trunc_f64_s"
                   (wasm-contains-byte-p bytes #xAA))
      (expect-true "wasm casts: emits f64.promote_f32"
                   (wasm-contains-byte-p bytes #xBB))
      (expect-true "wasm casts: emits f32.demote_f64"
                   (wasm-contains-byte-p bytes #xB6))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm casts: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm casts: byte identical across runs" (equalp bytes again)))))
  (multiple-value-bind (text diagnostics) (drogen:emit-wat-module (ast (wasm-cast-module)))
    (expect-equal "wasm casts wat: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm casts wat: names i64.extend_i32_s"
                 (and (search "i64.extend_i32_s" text) t))
    (expect-true "wasm casts wat: names i32.trunc_f64_s"
                 (and (search "i32.trunc_f64_s" text) t))
    (expect-true "wasm casts wat: names f64.promote_f32"
                 (and (search "f64.promote_f32" text) t))
    (expect-true "wasm casts wat: names f32.demote_f64"
                 (and (search "f32.demote_f64" text) t)))
  ;; A same width reinterpretation is the identity in WebAssembly, so a module that
  ;; spells it out and one that does not are byte for byte the same module.
  (multiple-value-bind (cast-bytes cast-diagnostics) (wasm-emit (wasm-noop-cast-module))
    (expect-equal "wasm noop cast: no diagnostics" 0 (length cast-diagnostics))
    (multiple-value-bind (plain-bytes plain-diagnostics) (wasm-emit (wasm-identity-module))
      (expect-equal "wasm noop cast: identity module diagnostics" 0 (length plain-diagnostics))
      (expect-true "wasm noop cast: same width reinterpretation emits no byte"
                   (equalp cast-bytes plain-bytes)))))

;;; -------------------------------------------------------------------------------------
;;; Linear memory widths (issue #65)
;;; -------------------------------------------------------------------------------------

(defun wasm-memory-widths-module ()
  "A module that round trips one value at each width of the shared memory table."
  '(ir-module example/memory-widths
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn rt-i64
         (params (addr i32) (n i64))
         (ret i64)
         (effects alloc)
         (locals (%t0 i64))
         (body
           (mem-store-i64 addr n)
           (let %t0 i64 (mem-load-i64 addr))
           (return %t0)))
       (ir-fn rt-f32
         (params (addr i32) (n f32))
         (ret f32)
         (effects alloc)
         (locals (%t0 f32))
         (body
           (mem-store-f32 addr n)
           (let %t0 f32 (mem-load-f32 addr))
           (return %t0)))
       (ir-fn rt-f64
         (params (addr i32) (n f64))
         (ret f64)
         (effects alloc)
         (locals (%t0 f64))
         (body
           (mem-store-f64 addr n)
           (let %t0 f64 (mem-load-f64 addr))
           (return %t0)))
       (ir-fn rt-u8
         (params (addr i32) (n u32))
         (ret u32)
         (effects alloc)
         (locals (%t0 u32))
         (body
           (mem-store-u8 addr n)
           (let %t0 u32 (mem-load-u8 addr))
           (return %t0))))
     (exports (rt-i64) (rt-f32) (rt-f64) (rt-u8))))

(defun test-wasm-memory-widths ()
  (let ((form (wasm-memory-widths-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm memory widths: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm memory widths: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm memory widths: section lengths sum to the module length" ok)
        (expect-equal "wasm memory widths: one memory section sits between function and export"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((code-section (find 10 sections :key #'first))
              (body nil))
          (setf body (wasm-section-payload bytes code-section))
          ;; Every access emits its exact opcode byte followed by its alignment exponent
          ;; and the static offset zero, both unsigned LEB128.
          (expect-true "wasm memory widths: i64.store carries align 3 and offset 0"
                       (and (wasm-find-bytes body (vector #x37 #x03 #x00) 0 (length body)) t))
          (expect-true "wasm memory widths: i64.load carries align 3 and offset 0"
                       (and (wasm-find-bytes body (vector #x29 #x03 #x00) 0 (length body)) t))
          (expect-true "wasm memory widths: f32.store carries align 2 and offset 0"
                       (and (wasm-find-bytes body (vector #x38 #x02 #x00) 0 (length body)) t))
          (expect-true "wasm memory widths: f64.load carries align 3 and offset 0"
                       (and (wasm-find-bytes body (vector #x2B #x03 #x00) 0 (length body)) t))
          (expect-true "wasm memory widths: i32.store8 carries align 0 and offset 0"
                       (and (wasm-find-bytes body (vector #x3A #x00 #x00) 0 (length body)) t))
          (expect-true "wasm memory widths: i32.load8_u carries align 0 and offset 0"
                       (and (wasm-find-bytes body (vector #x2D #x00 #x00) 0 (length body)) t))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm memory widths: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm memory widths: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm memory widths wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm memory widths wat: declares one page of linear memory"
                   (and (search "  (memory 1 16)" text) t))
      (expect-true "wasm memory widths wat: renders the wide store"
                   (and (search "i64.store" text) t))
      (expect-true "wasm memory widths wat: renders the single byte store"
                   (and (search "i32.store8" text) t))))
  ;; A module that never touches linear memory still writes no Memory section.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm memory widths: pure module diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm memory widths: pure module framing holds" ok)
      (expect-true "wasm memory widths: a pure module writes no Memory section"
                   (not (member 5 (wasm-section-ids sections))))))
  ;; The shared table is what both backends read.
  (expect-true "wasm memory widths: every table entry names a memory opcode"
               (every (lambda (spec)
                        (and (drogen::wasm-memory-opcode-p
                              (drogen::ir-memory-op-wasm-mnemonic spec))
                             (member (drogen::ir-memory-op-wasm-align spec) '(0 2 3))))
                      drogen::*ir-memory-ops*)))

;;; -------------------------------------------------------------------------------------
;;; Deterministic arena bump allocator (issue #66)
;;; -------------------------------------------------------------------------------------

(defun wasm-arena-module ()
  "A module that calls all three arena primitives of issue #66."
  '(ir-module example/wasm-arena
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn bump
         (params (n i32))
         (ret i32)
         (effects alloc)
         (locals (%m i32) (%p i32))
         (body
           (let %m i32 (arena-mark))
           (let %p i32 (alloc-bytes n))
           (arena-reset %m)
           (return %p))))
     (exports (bump))))

(defun wasm-mark-only-module ()
  "A module that only reads the arena mark, so it needs no helper function."
  '(ir-module example/wasm-arena-mark
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn cur
         (params)
         (ret i32)
         (effects alloc)
         (locals (%m i32))
         (body
           (let %m i32 (arena-mark))
           (return %m))))
     (exports (cur))))

(defun test-wasm-arena-primitives ()
  (let ((form (wasm-arena-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm arena: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm arena: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm arena: section lengths sum to the module length" ok)
        ;; The Global section of the bump pointer sits between the Memory section and the
        ;; Export section, so the section order stays Type, Function, Memory, Global,
        ;; Export, Code.
        (expect-equal "wasm arena: Memory and Global sit between function and export"
                      (list 1 3 5 6 7 10)
                      (wasm-section-ids sections))
        (let ((global-section (find 6 sections :key #'first)))
          (expect-true "wasm arena: the Global section is written"
                       (not (null global-section)))
          ;; One i32 global, mutable, initialized by i32.const 8.
          (expect-true "wasm arena: one mutable i32 global initialized to the heap base 8"
                       (equalp (vector #x01 #x7F #x01 #x41 #x08 #x0B)
                               (wasm-section-payload bytes global-section)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm arena: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm arena: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm arena wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm arena wat: declares the bump pointer global"
                   (and (search "(global $__drg_heap_ptr (mut i32) (i32.const 8))" text) t))
      (expect-true "wasm arena wat: declares the alloc helper"
                   (and (search "(func $__drg_alloc_bytes" text) t))
      (expect-true "wasm arena wat: declares the reset helper"
                   (and (search "(func $__drg_arena_reset" text) t))
      (expect-true "wasm arena wat: reads the bump pointer"
                   (and (search "global.get $__drg_heap_ptr" text) t))))
  ;; A module that only calls arena-mark needs the sections but neither helper.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-mark-only-module))
    (expect-equal "wasm arena mark: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm arena mark: section framing holds" ok)
      (expect-equal "wasm arena mark: only the Memory and Global sections are added"
                    (list 1 3 5 6 7 10)
                    (wasm-section-ids sections))))
  ;; A memory only module keeps its bytes unchanged: no Global section.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-memory-widths-module))
    (expect-equal "wasm arena: memory widths diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm arena: memory widths framing holds" ok)
      (expect-true "wasm arena: a memory only module writes no Global section"
                   (not (member 6 (wasm-section-ids sections))))))
  ;; A pure module stays byte identical: no Memory section and no Global section.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm arena: pure module diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm arena: pure module framing holds" ok)
      (expect-true "wasm arena: a pure module writes no Memory section"
                   (not (member 5 (wasm-section-ids sections))))
      (expect-true "wasm arena: a pure module writes no Global section"
                   (not (member 6 (wasm-section-ids sections))))))
  ;; The two new opcodes are in the shared opcode table.
  (expect-true "wasm arena: global.get is in the opcode table"
               (= #x23 (cdr (assoc "global.get" drogen::*wasm-opcodes* :test #'string=))))
  (expect-true "wasm arena: global.set is in the opcode table"
               (= #x24 (cdr (assoc "global.set" drogen::*wasm-opcodes* :test #'string=)))))

;;; -------------------------------------------------------------------------------------
;;; Dynamic linear memory growth (issue #107)
;;; -------------------------------------------------------------------------------------

(defun wasm-mem-grow-module ()
  "A module that reads the page count and grows the linear memory."
  '(ir-module example/wasm-mem-grow
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn pages
         (params)
         (ret i32)
         (effects alloc)
         (locals (%n i32))
         (body
           (let %n i32 (mem-pages))
           (return %n)))
       (ir-fn grow
         (params (delta i32))
         (ret i32)
         (effects alloc)
         (locals (%prev i32))
         (body
           (let %prev i32 (mem-grow delta))
           (return %prev))))
     (exports (pages) (grow))))

(defun wasm-mem-grow-alloc-module ()
  "A module that calls alloc-bytes, so the internal helper with its memory.grow is
   written."
  '(ir-module example/wasm-mem-grow-alloc
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn bump
         (params (n i32))
         (ret i32)
         (effects alloc)
         (locals (%p i32))
         (body
           (let %p i32 (alloc-bytes n))
           (return %p))))
     (exports (bump))))

(defun test-wasm-mem-grow ()
  ;; The two growth opcodes are in the shared opcode table with their MVP bytes.
  (expect-true "wasm growth: memory.size is in the opcode table"
               (= #x3F (cdr (assoc "memory.size" drogen::*wasm-opcodes* :test #'string=))))
  (expect-true "wasm growth: memory.grow is in the opcode table"
               (= #x40 (cdr (assoc "memory.grow" drogen::*wasm-opcodes* :test #'string=))))
  (let ((form (wasm-mem-grow-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm growth: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm growth: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm growth: section lengths sum to the module length" ok)
        ;; A module that only reads and grows the memory writes no Global section, because
        ;; neither primitive needs the bump pointer.
        (expect-equal "wasm growth: the memory section is written and no Global section"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((memory-section (find 5 sections :key #'first))
              (code-section (find 10 sections :key #'first)))
          (expect-true "wasm growth: the memory declares one page and a ceiling of 16"
                       (equalp (wasm-section-payload bytes memory-section)
                               (vector 1 1 1 16)))
          (let ((body (wasm-section-payload bytes code-section)))
            (expect-true "wasm growth: the body carries memory.size with its zero immediate"
                         (and (wasm-find-bytes body (vector #x3F #x00) 0 (length body))
                              t))
            (expect-true "wasm growth: the body carries memory.grow with its zero immediate"
                         (and (wasm-find-bytes body (vector #x40 #x00) 0 (length body))
                              t)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm growth: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm growth: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm growth wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm growth wat: declares a bounded memory"
                   (and (search "  (memory 1 16)" text) t))
      (expect-true "wasm growth wat: reads the page count"
                   (and (search "memory.size" text) t))
      (expect-true "wasm growth wat: grows the memory"
                   (and (search "memory.grow" text) t))))
  ;; --max-mem lowers the ceiling the Memory section declares.
  (multiple-value-bind (bytes diagnostics)
      (drogen:emit-wasm-module (ast (wasm-mem-grow-module)) :max-mem-pages 4)
    (expect-equal "wasm growth: max-mem diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm growth: max-mem framing holds" ok)
      (let ((memory-section (find 5 sections :key #'first)))
        (expect-true "wasm growth: max-mem 4 declares a ceiling of 4"
                     (equalp (wasm-section-payload bytes memory-section)
                             (vector 1 1 1 4))))))
  ;; The internal alloc-bytes helper grows the memory: its body carries memory.size and a
  ;; memory.grow whose -1 result is an unreachable trap.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-mem-grow-alloc-module))
    (expect-equal "wasm growth: alloc helper diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm growth: alloc helper framing holds" ok)
      (let ((body (wasm-section-payload bytes (find 10 sections :key #'first))))
        (expect-true "wasm growth: the alloc helper calls memory.size"
                     (and (wasm-find-bytes body (vector #x3F #x00) 0 (length body)) t))
        (expect-true "wasm growth: the alloc helper calls memory.grow"
                     (and (wasm-find-bytes body (vector #x40 #x00) 0 (length body)) t))
        (expect-true "wasm growth: the alloc helper compares the memory.grow result"
                     (and (wasm-find-bytes body (vector #x41 #x7F) 0 (length body)) t))))))

;;; -------------------------------------------------------------------------------------
;;; Struct layout and field access (issue #61)
;;; -------------------------------------------------------------------------------------

(defun wasm-structs-module ()
  "A module that declares one struct and reads and writes its fields."
  '(ir-module example/wasm-structs
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type point
         (struct (x i32) (y i32))
         (layout (size 8) (align 4) (fields (x 0) (y 4)))))
     (fns
       (ir-fn read-y
         (params (p i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32) (%t1 i32))
         (body
           (field-set p point y 7)
           (let %t0 i32 (field-get p point y))
           (let %t1 i32 (struct-size point))
           (return %t0))))
     (exports (read-y))))

(defun test-wasm-struct-field-access ()
  (let ((form (wasm-structs-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm structs: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm structs: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm structs: section lengths sum to the module length" ok)
        ;; A field access reads linear memory, so the module gains a Memory section
        ;; exactly like a module that calls a mem-load or a mem-store primitive.
        (expect-equal "wasm structs: the module gains a Memory section"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((body (wasm-section-payload bytes (find 10 sections :key #'first))))
          ;; The offset of the y field is added with i32.const 4 (0x41 0x04) and i32.add
          ;; (0x6A), exactly the arithmetic docs/ABI.md section 4.1 fixes.
          (expect-true "wasm structs: the y field offset is added with i32.const 4 and i32.add"
                       (and (wasm-find-bytes body (vector #x41 #x04 #x6A) 0 (length body)) t))
          ;; The store emits the exact i32.store of the field type with alignment exponent
          ;; 2 and static offset 0, and the store itself follows the address arithmetic.
          (expect-true "wasm structs: the field store emits i32.store with align 2 and offset 0"
                       (and (wasm-find-bytes body (vector #x36 #x02 #x00) 0 (length body)) t))
          ;; The field read of y is the mirror image: i32.const 4, i32.add, i32.load.
          (expect-true "wasm structs: the field load emits i32.load at offset 4"
                       (and (wasm-find-bytes body (vector #x41 #x04 #x6A #x28 #x02 #x00)
                                             0 (length body))
                            t))))
      ;; The output is deterministic.
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm structs: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm structs: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm structs wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm structs wat: declares one page of linear memory"
                   (and (search "  (memory 1 16)" text) t))
      (expect-true "wasm structs wat: renders the field offset constant"
                   (and (search "i32.const 4" text) t))
      (expect-true "wasm structs wat: renders the address addition"
                   (and (search "i32.add" text) t))
      (expect-true "wasm structs wat: renders the field load"
                   (and (search "i32.load" text) t))
      (expect-true "wasm structs wat: renders the field store"
                   (and (search "i32.store" text) t))
      ;; struct-size is a pure constant, so no opcode of its own is emitted: the size 8
      ;; of the point type appears as a literal.
      (expect-true "wasm structs wat: struct-size folds to the byte size"
                   (and (search "i32.const 8" text) t))))
  ;; A module that declares a struct but never accesses a field writes no Memory section.
  (let ((form '(ir-module example/wasm-struct-size-only
                 (version "0.1")
                 (imports)
                 (globals)
                 (types
                   (ir-type point
                     (struct (x i32) (y i32))
                     (layout (size 8) (align 4) (fields (x 0) (y 4)))))
                 (fns
                   (ir-fn size-of-point
                     (params)
                     (ret i32)
                     (effects pure)
                     (locals (%t0 i32))
                     (body
                       (let %t0 i32 (struct-size point))
                       (return %t0))))
                 (exports (size-of-point)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm struct size: no diagnostics" 0 (length diagnostics))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm struct size: framing holds" ok)
        (expect-true "wasm struct size: a pure struct-size module writes no Memory section"
                     (not (member 5 (wasm-section-ids sections))))))))

;;; -------------------------------------------------------------------------------------
;;; Fixed-size array types and bounds-checked indexing (issue #62)
;;; -------------------------------------------------------------------------------------

(defun wasm-arrays-module ()
  "A module that declares one array and reads and writes its elements."
  '(ir-module example/wasm-arrays
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type vec4
         (array i32 4)
         (layout (size 16) (align 4) (stride 4))))
     (fns
       (ir-fn read-slot
         (params (p i32) (i i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32) (%t1 i32) (%t2 i32))
         (body
           (array-set p vec4 i 7)
           (let %t0 i32 (array-get p vec4 i))
           (let %t1 i32 (array-size vec4))
           (let %t2 i32 (array-len vec4))
           (return %t0))))
     (exports (read-slot))))

(defun test-wasm-array-access ()
  (let ((form (wasm-arrays-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm arrays: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm arrays: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm arrays: section lengths sum to the module length" ok)
        ;; An array access reads linear memory, so the module gains a Memory section
        ;; exactly like a module that calls a mem-load or a mem-store primitive.
        (expect-equal "wasm arrays: the module gains a Memory section"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((body (wasm-section-payload bytes (find 10 sections :key #'first))))
          ;; The bound check is one unsigned comparison: i32.const 4 (0x41 0x04), i32.ge_u
          ;; (0x4F), then a void if (0x04 0x40) that traps through unreachable (0x00) and
          ;; closes with end (0x0B). Unsigned ge_u catches both a negative index and an
          ;; index past the end in a single instruction.
          (expect-true "wasm arrays: the bound check is one unsigned i32.ge_u guard"
                       (and (wasm-find-bytes body (vector #x41 #x04 #x4F #x04 #x40 #x00 #x0B)
                                             0 (length body))
                            t))
          ;; The element address is ptr + idx * stride: i32.const 4 (0x41 0x04), i32.mul
          ;; (0x6C), i32.add (0x6A), then the exact i32.load (0x28 0x02 0x00) of the type.
          (expect-true "wasm arrays: the element address multiplies the index by the stride"
                       (and (wasm-find-bytes body
                                             (vector #x41 #x04 #x6C #x6A #x28 #x02 #x00)
                                             0 (length body))
                            t))
          ;; The store is the mirror image and reaches i32.store with align 2 and offset 0.
          (expect-true "wasm arrays: the array store emits i32.store with align 2 and offset 0"
                       (and (wasm-find-bytes body (vector #x36 #x02 #x00) 0 (length body)) t))))
      ;; The output is deterministic.
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm arrays: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm arrays: byte identical across runs" (equalp bytes again))))
    ;; The two pure constants fold to their i32 literals.
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm arrays wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm arrays wat: declares one page of linear memory"
                   (and (search "  (memory 1 16)" text) t))
      (expect-true "wasm arrays wat: renders the unsigned bound check"
                   (and (search "i32.ge_u" text) t))
      (expect-true "wasm arrays wat: renders the unreachable trap"
                   (and (search "unreachable" text) t))
      (expect-true "wasm arrays wat: renders the element load"
                   (and (search "i32.load" text) t))
      (expect-true "wasm arrays wat: renders the element store"
                   (and (search "i32.store" text) t))
      ;; array-size folds to 16 and array-len folds to 4.
      (expect-true "wasm arrays wat: array-size folds to the byte size"
                   (and (search "i32.const 16" text) t))))
  ;; A module that declares an array but never accesses it writes no Memory section.
  (let ((form '(ir-module example/wasm-array-size-only
                 (version "0.1")
                 (imports)
                 (globals)
                 (types
                   (ir-type vec4
                     (array i32 4)
                     (layout (size 16) (align 4) (stride 4))))
                 (fns
                   (ir-fn size-of-vec4
                     (params)
                     (ret i32)
                     (effects pure)
                     (locals (%t0 i32))
                     (body
                       (let %t0 i32 (array-size vec4))
                       (return %t0))))
                 (exports (size-of-vec4)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm array size: no diagnostics" 0 (length diagnostics))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm array size: framing holds" ok)
        (expect-true "wasm array size: a pure array-size module writes no Memory section"
                     (not (member 5 (wasm-section-ids sections))))))))

;;; -------------------------------------------------------------------------------------
;;; Unit typed let bindings (issue #121)
;;; -------------------------------------------------------------------------------------

(defparameter *wasm-unit-let-source*
  (concatenate 'string
               "(module example/unit-let" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports store-and-ret)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn store-and-ret ((x i32)) -> i32 ! (alloc)" (string #\Newline)
               "    (let [(u unit (mem-store-i32 8i32 x))]" (string #\Newline)
               "      (mem-load-i32 8i32))))")
  "A surface module whose let binding has type unit.
   Lowering declares the unit binding as a local, and unit carries no WebAssembly value
   type byte and no C99 variable type, so both backends have to skip it.")

(defun test-wasm-unit-let-binding ()
  (multiple-value-bind (ir lower-diagnostics)
      (drogen:lower-source *wasm-unit-let-source* :file "unit-let-test.drg")
    (expect-equal "wasm unit let: lowering reports no diagnostics"
                  0 (length lower-diagnostics))
    (expect-true "wasm unit let: lowering produces Core IR" (and ir t))
    (expect-true "wasm unit let: the lowered module declares a unit local"
                 (and (search "(u unit)" (drogen:print-node ir)) t))
    (multiple-value-bind (bytes diagnostics) (drogen:emit-wasm-module ir :memory t)
      (expect-equal "wasm unit let: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm unit let: emits a wasm binary" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm unit let: section framing holds" ok)
        (expect-equal "wasm unit let: the module gains a Memory section"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections)))
      (multiple-value-bind (again again-diagnostics) (drogen:emit-wasm-module ir :memory t)
        (expect-equal "wasm unit let: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm unit let: byte identical across runs" (equalp bytes again))))
    ;; The unit local owns no slot, so the text form declares only the i32 temporary.
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module ir)
      (expect-equal "wasm unit let wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm unit let wat: renders the text module" (and (stringp text) t))
      (expect-true "wasm unit let wat: declares no local for the unit binding"
                   (not (search "(local $u " text)))
      (expect-true "wasm unit let wat: declares the i32 temporary"
                   (and (search "(local $_t0 i32)" text) t))
      (expect-true "wasm unit let wat: stores the loaded value once"
                   (and (search "local.set $_t0" text) t)))
    ;; C99 has no variable that can hold a unit, so the binding declares no variable.
    (multiple-value-bind (code c99-diagnostics) (drogen:emit-c99-module ir)
      (expect-equal "c99 unit let: no diagnostics" 0 (length c99-diagnostics))
      (expect-true "c99 unit let: emits C source" (and (stringp code) t))
      (expect-true "c99 unit let: declares no void variable"
                   (not (search "void drg_v_" code)))
      (expect-true "c99 unit let: names no variable for the unit binding"
                   (not (search "drg_v_u" code)))
      (expect-true "c99 unit let: keeps the store instruction"
                   (and (search "drg_mem_store_i32" code) t))))
  ;; A unit parameter has no value either, so both backends report it instead of
  ;; writing a parameter or a local with no type byte.
  (let ((form '(ir-module example/unit-param
                 (version "0.1")
                 (imports)
                 (globals)
                 (types)
                 (fns
                   (ir-fn f
                     (params (x unit))
                     (ret i32)
                     (effects pure)
                     (locals)
                     (body (return (:int "i32" 1)))))
                 (exports (f)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-true "wasm unit param: emits no binary" (null bytes))
      (expect-equal "wasm unit param: reports DRG-E4001"
                    (list "DRG-E4001")
                    (wasm-diagnostic-codes diagnostics)))
    (multiple-value-bind (code diagnostics) (drogen:emit-c99-module (ast form))
      (expect-true "c99 unit param: emits no source" (null code))
      (expect-equal "c99 unit param: reports DRG-E4001"
                    (list "DRG-E4001")
                    (wasm-diagnostic-codes diagnostics)))))

;;; -------------------------------------------------------------------------------------
;;; Tagged unions and the exhaustive match (issue #63)
;;; -------------------------------------------------------------------------------------

(defun wasm-enums-module ()
  "A module that declares one enum, writes a variant, and matches it exhaustively."
  '(ir-module example/wasm-enums
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type shape
         (enum (empty) (square i32) (rectwide i64))
         (layout (size 16) (align 8))))
     (fns
       (ir-fn read-variant
         (params (p i32) (v i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (c i32) (b bool) (x i32) (y i64))
         (body
           (enum-set p shape square v)
           (let b bool (enum-is p shape square))
           (let %t0 i32 (enum-size shape))
           (let %t1 i32 (enum-tag shape rectwide))
           (let %t2 i32 (enum-payload p shape square))
           (match p shape
             (empty _ (let c i32 0))
             (square x (let c i32 x))
             (rectwide y (let c i32 0)))
           (return c))))
     (exports (read-variant))))

(defun test-wasm-enum-access ()
  (let ((form (wasm-enums-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm enums: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm enums: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm enums: section lengths sum to the module length" ok)
        ;; An enum access reads linear memory, so the module gains a Memory section
        ;; exactly like a module that calls a mem-load or a mem-store primitive.
        (expect-equal "wasm enums: the module gains a Memory section"
                      (list 1 3 5 7 10)
                      (wasm-section-ids sections))
        (let ((body (wasm-section-payload bytes (find 10 sections :key #'first))))
          ;; The tag is written at offset 0: local.get, i32.const 0 (0x41 0x00), i32.add
          ;; (0x6A), i32.const 1 (0x41 0x01), then i32.store (0x36) with align 2 and
          ;; offset 0.
          (expect-true "wasm enums: the tag is stored at offset 0"
                       (and (wasm-find-bytes body (vector #x41 #x00 #x6A #x41 #x01 #x36 #x02 #x00)
                                             0 (length body))
                            t))
          ;; The eight byte payload alignment puts the payload area at offset 8, so the
          ;; payload store addresses i32.const 8 (0x41 0x08) plus i32.add (0x6A), and the
          ;; tag comparison is one i32.eq (0x46) against the discriminant.
          (expect-true "wasm enums: the payload is stored at the payload offset 8"
                       (and (wasm-find-bytes body (vector #x41 #x08 #x6A) 0 (length body))
                            t))
          (expect-true "wasm enums: the payload store is one i32.store"
                       (and (wasm-find-bytes body (vector #x36 #x02 #x00) 0 (length body)) t))
          (expect-true "wasm enums: the variant test is one i32.eq against the tag"
                       (and (wasm-find-bytes body (vector #x28 #x02 #x00 #x41 #x01 #x46)
                                             0 (length body))
                            t))
          ;; The match arms are one if/else chain, closed by an unreachable trap for a
          ;; tag no arm covers: the trap is the unreachable (0x00) byte before the ends.
          (expect-true "wasm enums: the match ends in an unreachable trap"
                       (and (wasm-find-bytes body (vector #x00 #x0B) 0 (length body)) t))))
      ;; The output is deterministic.
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm enums: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm enums: byte identical across runs" (equalp bytes again))))
    ;; The two pure constants fold to their i32 literals 16 and 2.
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm enums wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm enums wat: enum-size folds to 16"
                   (and (search "i32.const 16" text) t))
      (expect-true "wasm enums wat: enum-tag folds to 2"
                   (and (search "i32.const 2" text) t))
      (expect-true "wasm enums wat: the payload read is an i64.load at offset 8"
                   (and (search "i64.load" text) t))
      (expect-true "wasm enums wat: the forbid tag trap is an unreachable"
                   (and (search "unreachable" text) t))))
  ;; An enum type that is not declared is reported by the backend rather than emitted as
  ;; a guessed tag.
  (let ((form '(ir-module example/wasm-enum-missing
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
                 (exports (bad)))))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-true "wasm enums: an undeclared enum emits no binary" (null bytes))
      (expect-true "wasm enums: an undeclared enum reports a diagnostic"
                   (not (null diagnostics))))))

;;; -------------------------------------------------------------------------------------
;;; Optional, result, and try (issue #64)
;;; -------------------------------------------------------------------------------------

(defun wasm-opt-res-module ()
  "A module that builds an opt and a res value and propagates a failure with try."
  '(ir-module example/wasm-opt-res
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn maybe
         (params (n i32))
         (ret (opt i32))
         (effects alloc)
         (locals (p (opt i32)))
         (body
           (let p (opt i32) (opt/some i32 n))
           (return p)))
       (ir-fn use
         (params (n i32))
         (ret (opt i32))
         (effects alloc)
         (locals (q i32) (p (opt i32)) (r i32))
         (body
           (try (call maybe n) (q i32) (er unit)
             (let r i32 (i32.add q (:int "i32" 1)))
             (let p (opt i32) (opt/some i32 r))
             (return p)))))
     (exports (use))))

(defun test-wasm-opt-res-try ()
  (let ((form (wasm-opt-res-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm opt/res: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm opt/res: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm opt/res: section lengths sum to the module length" ok)
        ;; A constructor allocates one tagged union out of the bump arena and reads the
        ;; tag of the value a try propagates, so the module gains a Memory section and a
        ;; Global section exactly like a module that uses the arena directly.
        (expect-equal "wasm opt/res: the module gains the arena sections"
                      (list 1 3 5 6 7 10)
                      (wasm-section-ids sections))
        (let ((body (wasm-section-payload bytes (find 10 sections :key #'first))))
          ;; An (opt i32) is 8 bytes, so the alloc-bytes helper is called with 8: i32.const
          ;; 8 (0x41 0x08) followed by a call (0x10).
          (expect-true "wasm opt/res: the constructor allocates the 8 byte opt value"
                       (and (wasm-find-bytes body (vector #x41 #x08 #x10) 0 (length body))
                            t))
          ;; The some variant has discriminant 1, so its tag is one i32.const 1 (0x41
          ;; 0x01) before the tag store, and the payload sits at the payload offset 4.
          (expect-true "wasm opt/res: the some tag is 1"
                       (and (wasm-find-bytes body (vector #x41 #x01 #x36 #x02 #x00)
                                             0 (length body))
                            t))
          (expect-true "wasm opt/res: the payload is stored at offset 4"
                       (and (wasm-find-bytes body (vector #x41 #x04 #x6A) 0 (length body))
                            t))
          ;; The try compares the tag with the none discriminant 0 (i32.eq 0x46) and opens
          ;; one void if (0x04 0x40) whose block returns (0x0F) the value it was handed.
          (expect-true "wasm opt/res: the propagated none is an early return"
                       (and (wasm-find-bytes body (vector #x46 #x04 #x40) 0 (length body))
                            (wasm-find-bytes body (vector #x0F) 0 (length body))
                            t))))
      ;; The output is deterministic.
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm opt/res: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm opt/res: byte identical across runs" (equalp bytes again))))
    ;; The WebAssembly text names the same instructions.
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm opt/res wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm opt/res wat: the constructor allocates 8 bytes"
                   (and (search "i32.const 8" text) t))
      (expect-true "wasm opt/res wat: the try returns early"
                   (and (search "return" text) t)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-wasm-backend-tests ()
  (let ((*check-count* 0))
    (test-wasm-pure-add)
    (test-wasm-branch-and-call)
    (test-wasm-branch-fallthrough-guard)
    (test-wasm-memory-section)
    (test-wasm-wat)
    (test-wasm-source-api)
    (test-wasm-io-print-i32)
    (test-wasm-io-primitives)
    (test-wasm-pure-module-has-no-import)
    (test-wasm-rejects-invalid-ir)
    (test-wasm-loop-recur)
    (test-wasm-memory-primitives)
    (test-wasm-pure-module-has-no-memory)
    (test-wasm-leb128-encoders)
    (test-wasm-numeric-conversions)
    (test-wasm-memory-widths)
    (test-wasm-arena-primitives)
    (test-wasm-mem-grow)
    (test-wasm-globals)
    (test-wasm-unit-let-binding)
    (test-wasm-struct-field-access)
    (test-wasm-array-access)
    (test-wasm-enum-access)
    (test-wasm-opt-res-try)
    (test-wasm-view-primitives)
    (test-wasm-function-references)
    (test-wasm-closures)
    (test-wasm-externs)
    (test-wasm-host-shims)
    *check-count*))

;;; -------------------------------------------------------------------------------------
;;; View primitives and the static data section (issue #67)
;;; -------------------------------------------------------------------------------------

(defun wasm-view-module ()
  "A module with a string literal, a bytes literal, and the view length primitives."
  '(ir-module example/views
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn strl
         (params (x i32))
         (ret i32)
         (effects alloc)
         (locals (n i32))
         (body
           (let n i32 (str-len "hi"))
           (return n)))
       (ir-fn bg
         (params (i i32))
         (ret u32)
         (effects alloc)
         (locals (b u32))
         (body
           (let b u32 (bytes-get (:bytes 1 2 3) i))
           (return b))))
     (exports (strl) (bg))))

(defun test-wasm-view-primitives ()
  (let ((form (wasm-view-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm views: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm views: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm views: section lengths sum to the module length" ok)
        ;; The Data section (id 11) follows the Code section and the Memory section (id
        ;; 5) is written because the view reads linear memory.
        (expect-equal "wasm views: section ids include the Data section"
                      (list 1 3 5 7 10 11)
                      (wasm-section-ids sections))
        (let ((data-section (find 11 sections :key #'first)))
          (expect-true "wasm views: the Data section is written"
                       (not (null data-section)))
          ;; One active segment at byte offset 8: count 1, flags 0, i32.const (0x41) 8
          ;; (0x08), end (0x0b), then the 24 byte blob length (0x18).
          (let ((payload (wasm-section-payload bytes data-section)))
            (expect-true "wasm views: the data segment header is count 1 flags 0 i32.const 8"
                         (equalp (vector 1 0 #x41 #x08 #x0b 24)
                                 (subseq payload 0 6)))
            ;; The first literal payload "hi" is 104 105 at blob offset 0, and its
            ;; descriptor at blob offset 4 holds ptr 8 and len 2.
            (expect-true "wasm views: the string payload bytes are at offset 8"
                         (equalp (vector 104 105)
                                 (subseq payload 6 8)))
            (expect-true "wasm views: the string descriptor holds ptr 8 and len 2"
                         (equalp (vector 8 0 0 0 2 0 0 0)
                                 (subseq payload 10 18))))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm views: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm views: byte identical across runs" (equalp bytes again))))
    ;; The WebAssembly text names the data segment too.
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm views wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm views wat: the data segment is rendered"
                   (and (search "(data (i32.const 8)" text) t)))))

;;; -------------------------------------------------------------------------------------
;;; io primitives (issue #74)
;;; -------------------------------------------------------------------------------------

(defun wasm-io-all-module ()
  "An io module using print-str, print-i64, print-f64, and proc-exit."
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

(defun wasm-io-i64-module ()
  "An io module that only uses print-i64, so the Import section holds one entry."
  '(ir-module example/io-i64
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn shout
         (params (a i64))
         (ret unit)
         (effects io)
         (locals)
         (body
           (call print-i64 a)
           (return (:unit)))))
     (exports (shout (capability io)))))

(defun test-wasm-io-primitives ()
  ;; The full io module emits the four used imports in canonical table order and exports
  ;; its memory under the name memory, because print-str hands the host a byte range.
  (let ((form (wasm-io-all-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm io primitives: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm io primitives: magic and version" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm io primitives: framing holds" ok)
        (expect-equal "wasm io primitives: section order"
                      (list 1 2 3 5 7 10)
                      (wasm-section-ids sections))
        (let* ((import-section (find 2 sections :key #'first))
               (export-section (find 7 sections :key #'first))
               (import-payload (wasm-section-payload bytes import-section))
               (export-payload (wasm-section-payload bytes export-section)))
          ;; Four imports in the canonical order print-str, print-i64, print-f64, proc-exit.
          (expect-equal "wasm io primitives: four imports" 4 (aref import-payload 0))
          (expect-true "wasm io primitives: env.print_str import name"
                       (and (search "print_str" (map 'string #'code-char import-payload))
                            t))
          (expect-true "wasm io primitives: env.print_i64 import name"
                       (and (search "print_i64" (map 'string #'code-char import-payload))
                            t))
          (expect-true "wasm io primitives: env.print_f64 import name"
                       (and (search "print_f64" (map 'string #'code-char import-payload))
                            t))
          (expect-true "wasm io primitives: env.proc_exit import name"
                       (and (search "proc_exit" (map 'string #'code-char import-payload))
                            t))
          (expect-true "wasm io primitives: no unused print_i32 import"
                       (not (search "print_i32" (map 'string #'code-char import-payload))))
          ;; The memory export named memory is the last export entry: name, kind 2, index 0.
          (expect-true "wasm io primitives: exports its memory for print-str"
                       (wasm-find-bytes export-payload
                                        (vector 6 109 101 109 111 114 121 2 0)
                                        0 (length export-payload))))
        ;; The defined function index shifts past the four imports: the shout export
        ;; entry is the name shout, kind 0, function index 4.
        (let ((shout-export (wasm-section-payload bytes (find 7 sections :key #'first))))
          (expect-true "wasm io primitives: export index shifts past four imports"
                       (wasm-find-bytes shout-export
                                        (vector 5 115 104 111 117 116 0 4)
                                        0 (length shout-export)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm io primitives: second run diagnostics" 0
                      (length again-diagnostics))
        (expect-true "wasm io primitives: byte identical across runs"
                     (equalp bytes again))))
    (multiple-value-bind (text diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm io primitives wat: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm io primitives wat: import print_str"
                   (and (search "(import \"env\" \"print_str\" (func $print_str (param i32 i32)))"
                                text)
                        t))
      (expect-true "wasm io primitives wat: import print_i64"
                   (and (search "(import \"env\" \"print_i64\" (func $print_i64 (param i64)))"
                                text)
                        t))
      (expect-true "wasm io primitives wat: import print_f64"
                   (and (search "(import \"env\" \"print_f64\" (func $print_f64 (param f64)))"
                                text)
                        t))
      (expect-true "wasm io primitives wat: import proc_exit"
                   (and (search "(import \"env\" \"proc_exit\" (func $proc_exit (param i32)))"
                                text)
                        t))
      (expect-true "wasm io primitives wat: export memory"
                   (and (search "(export \"memory\" (memory 0))" text) t))))
  ;; A module that uses only print-i64 emits exactly one import and no memory export.
  (let ((form (wasm-io-i64-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm io one import: no diagnostics" 0 (length diagnostics))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm io one import: framing holds" ok)
        (expect-equal "wasm io one import: section order"
                      (list 1 2 3 7 10)
                      (wasm-section-ids sections))
        (let* ((import-payload (wasm-section-payload bytes (find 2 sections :key #'first)))
               (export-payload (wasm-section-payload bytes (find 7 sections :key #'first))))
          (expect-equal "wasm io one import: count is one" 1 (aref import-payload 0))
          (expect-true "wasm io one import: no memory export"
                       (not (search "memory" (map 'string #'code-char export-payload))))))))
  ;; The print-i32 only module is unchanged: one import, no memory export, whole bytes stay
  ;; identical to the pre issue #74 expectation of test-wasm-io-print-i32.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-io-module))
    (expect-equal "wasm io legacy print-i32: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm io legacy print-i32: framing holds" ok)
      (expect-equal "wasm io legacy print-i32: section order"
                    (list 1 2 3 7 10)
                    (wasm-section-ids sections))
      (let ((export-payload (wasm-section-payload bytes (find 7 sections :key #'first))))
        (expect-true "wasm io legacy print-i32: no memory export appears"
                     (not (search "memory" (map 'string #'code-char export-payload))))))))

;;; -------------------------------------------------------------------------------------
;;; Module level constants and globals (issue #89)
;;; -------------------------------------------------------------------------------------

(defun wasm-globals-module ()
  "A module with one immutable constant, one mutable global, and an arena read, so the
   Global section holds the arena bump pointer at index 0 followed by the two module
   globals."
  '(ir-module example/wasm-globals
     (version "0.1")
     (imports)
     (globals
       (global limit i32 (init i32 42))
       (global counter i32 (init i32 0) (mut)))
     (types)
     (fns
       (ir-fn bump
         (params (n i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32) (%t1 i32) (%m i32) (%c i32))
         (body
           (let %m i32 (arena-mark))
           (let %c i32 (global-get limit))
           (let %t0 i32 (global-get counter))
           (let %t1 i32 (binop i32.add %t0 %c))
           (global-set counter %t1)
           (return %t1))))
     (exports (bump))))

(defun wasm-globals-only-module ()
  "A module with two immutable globals and no arena, so the module globals take the first
   two global indices."
  '(ir-module example/wasm-globals-only
     (version "0.1")
     (imports)
     (globals
       (global limit i32 (init i32 42))
       (global big i64 (init i64 (:int "i64" 1))))
     (types)
     (fns
       (ir-fn pick
         (params (n i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i64))
         (body
           (let %t0 i32 (global-get limit))
           (let %t1 i64 (global-get big))
           (return %t0))))
     (exports (pick))))

(defun test-wasm-globals ()
  ;; The Global section carries the arena bump pointer first and the module globals after
  ;; it, so every arena instruction keeps naming global index zero.
  (let ((form (wasm-globals-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm globals: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm globals: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm globals: section lengths sum to the module length" ok)
        (expect-equal "wasm globals: Global section sits between memory and export"
                      (list 1 3 5 6 7 10)
                      (wasm-section-ids sections))
        (let ((global-section (find 6 sections :key #'first)))
          (expect-true "wasm globals: the Global section is written"
                       (not (null global-section)))
          ;; Three globals: the mutable i32 bump pointer initialized to 8, the immutable
          ;; i32 constant 42, and the mutable i32 global initialized to 0.
          (expect-true "wasm globals: the Global section lists the arena global then both module globals"
                       (equalp (vector #x03
                                       #x7F #x01 #x41 #x08 #x0B
                                       #x7F #x00 #x41 #x2A #x0B
                                       #x7F #x01 #x41 #x00 #x0B)
                               (wasm-section-payload bytes global-section)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm globals: second run diagnostics" 0 (length again-diagnostics))
        (expect-true "wasm globals: byte identical across runs" (equalp bytes again))))
    (multiple-value-bind (text text-diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm globals wat: no diagnostics" 0 (length text-diagnostics))
      (expect-true "wasm globals wat: declares the immutable constant global"
                   (and (search "(global $limit (i32) (i32.const 42))" text) t))
      (expect-true "wasm globals wat: declares the mutable global"
                   (and (search "(global $counter (mut i32) (i32.const 0))" text) t))
      (expect-true "wasm globals wat: reads the constant by name"
                   (and (search "global.get $limit" text) t))
      (expect-true "wasm globals wat: writes the mutable global by name"
                   (and (search "global.set $counter" text) t))
      (expect-true "wasm globals wat: still names the arena bump pointer"
                   (and (search "global.get $__drg_heap_ptr" text) t))))
  ;; A module without an arena starts its module globals at global index zero: the i32
  ;; constant is mut=0, the i64 one is mut=0 with an i64.const initializer.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-globals-only-module))
    (expect-equal "wasm globals only: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm globals only: framing holds" ok)
      (expect-equal "wasm globals only: no Memory section, one Global section"
                    (list 1 3 6 7 10)
                    (wasm-section-ids sections))
      (let ((global-section (find 6 sections :key #'first)))
        (expect-true "wasm globals only: both immutable constants are listed"
                     (equalp (vector #x02
                                     #x7F #x00 #x41 #x2A #x0B
                                     #x7E #x00 #x42 #x01 #x0B)
                             (wasm-section-payload bytes global-section))))))
  ;; A module that declares no global and never touches the arena keeps its exact bytes:
  ;; neither a Memory nor a Global section is written.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm globals: a global free module diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm globals: global free module framing holds" ok)
      (expect-equal "wasm globals: a global free module writes no Global section"
                    (list 1 3 7 10)
                    (wasm-section-ids sections)))))

;;; -------------------------------------------------------------------------------------
;;; First-class function references and call-indirect (issue #70)
;;; -------------------------------------------------------------------------------------

(defun wasm-hof-module ()
  "One module that references inc and calls it through a callback parameter."
  '(ir-module example/hof
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn inc
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.add x (:int "i32" 1)))))
       (ir-fn apply-twice
         (params (f (fn (i32) i32 (effects pure))) (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (call-indirect f x))))
       (ir-fn main
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (call-indirect (fn-ref inc) x)))))
     (exports)))

(defun test-wasm-function-references ()
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-hof-module))
    (expect-equal "wasm fn-ref: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm fn-ref: the module is a wasm binary" (and (vectorp bytes) (wasm-magic-p bytes)))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm fn-ref: framing holds" ok)
      (expect-equal "wasm fn-ref: Table section 4 and Element section 9 are written"
                    (list 1 3 4 9 10)
                    (wasm-section-ids sections)))
    (multiple-value-bind (again again-diagnostics) (wasm-emit (wasm-hof-module))
      (expect-equal "wasm fn-ref: second run diagnostics" 0 (length again-diagnostics))
      (expect-true "wasm fn-ref: byte identical across runs" (equalp bytes again)))
    (multiple-value-bind (text wat-diagnostics) (drogen:emit-wat-module (ast (wasm-hof-module)))
      (expect-equal "wasm fn-ref wat: no diagnostics" 0 (length wat-diagnostics))
      (expect-true "wasm fn-ref wat: the table is declared"
                   (and (search "(table 1 funcref)" text) t))
      (expect-true "wasm fn-ref wat: the element segment names the referenced function"
                   (and (search "(elem (i32.const 0) $inc)" text) t))
      (expect-true "wasm fn-ref wat: the indirect call names its type index"
                   (and (search "call_indirect (type $t" text) t))))
  ;; A module that never mentions fn-ref or call-indirect keeps its bytes: no Table
  ;; section 4 and no Element section 9 are written.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm fn-ref: a reference free module diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm fn-ref: reference free framing holds" ok)
      (expect-equal "wasm fn-ref: a reference free module writes no table or element section"
                    (list 1 3 7 10)
                    (wasm-section-ids sections)))))

;;; -------------------------------------------------------------------------------------
;;; Closure environment records (issue #88)
;;; -------------------------------------------------------------------------------------

(defun wasm-closure-module ()
  "One module with a closure environment record, its lifted trampoline, the maker that
   allocates the record, and the higher order caller that calls the closure."
  `(ir-module example/closures
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type |%clos-env-0|
         (struct (fn-slot ,(intern "(fn (i32 i32) i32 (effects alloc))" :keyword)) (k i32))
         (layout (size 8) (align 4) (fields (fn-slot 0) (k 4)))))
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
         (params (k i32))
         (ret ,(intern "(closure (i32) i32 (effects pure))" :keyword))
         (effects alloc)
         (locals (t0 ,(intern "(fn (i32 i32) i32 (effects alloc))" :keyword))
                  (t1 ,(intern "(closure (i32) i32 (effects pure))" :keyword)))
         (body
           (let t0 ,(intern "(fn (i32 i32) i32 (effects alloc))" :keyword)
             (fn-ref |%clos-fn-0|))
           (let t1 ,(intern "(closure (i32) i32 (effects pure))" :keyword)
             (closure-make |%clos-env-0|
                           ,(intern "(closure (i32) i32 (effects pure))" :keyword)
                           t0 k))
           (return t1)))
       (ir-fn apply
         (params (f ,(intern "(closure (i32) i32 (effects pure))" :keyword)) (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (call-indirect f x)))))
     (exports)))

(defun test-wasm-closures ()
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-closure-module))
    (expect-equal "wasm closure: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm closure: the module is a wasm binary"
                 (and (vectorp bytes) (wasm-magic-p bytes)))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm closure: framing holds" ok)
      ;; The record is allocated out of the arena, so the module writes its Memory
      ;; section 5, its Global section 6, its Table section 4, and its Element section 9.
      (expect-equal "wasm closure: the table, memory, and element sections are written"
                    (list 1 3 4 5 6 9 10)
                    (wasm-section-ids sections)))
    (multiple-value-bind (again again-diagnostics) (wasm-emit (wasm-closure-module))
      (expect-equal "wasm closure: second run diagnostics" 0 (length again-diagnostics))
      (expect-true "wasm closure: byte identical across runs" (equalp bytes again)))
    (multiple-value-bind (text wat-diagnostics)
        (drogen:emit-wat-module (ast (wasm-closure-module)))
      (expect-equal "wasm closure wat: no diagnostics" 0 (length wat-diagnostics))
      (expect-true "wasm closure wat: the trampoline is declared with the environment pointer"
                   (and (search "(func $_clos-fn-0 (type $t0) (param $_env i32)" text) t))
      (expect-true "wasm closure wat: the trampoline is in the function table"
                   (and (search "(elem (i32.const 0) $_clos-fn-0)" text) t))
      (expect-true "wasm closure wat: the creation site allocates the record"
                   (and (search "call $__drg_alloc_bytes" text) t))
      (expect-true "wasm closure wat: the creation site stores the trampoline slot"
                   (and (search "i32.store" text) t))
      (expect-true "wasm closure wat: the closure call reads the slot out of the record"
                   (and (search "i32.load" text) t))))
  ;; A module that never mentions closure-make keeps its bytes and writes no arena helper.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-add-module))
    (expect-equal "wasm closure: a closure free module diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm closure: closure free framing holds" ok)
      (expect-equal "wasm closure: a closure free module writes no memory or table section"
                    (list 1 3 7 10)
                    (wasm-section-ids sections)))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic FFI declarations (issue #76)
;;; -------------------------------------------------------------------------------------

(defun wasm-extern-module ()
  "A module that declares an extern and calls it from an ffi function."
  '(ir-module example/ffi
     (version "0.1")
     (imports)
     (externs
       (extern ext-mix
         (params (a i32) (b i32))
         (ret i32)
         (effects ffi)
         (symbol "c_mix")))
     (globals)
     (types)
     (fns
       (ir-fn mix
         (params (a i32) (b i32))
         (ret i32)
         (effects ffi)
         (locals)
         (body (return (call ext-mix a b)))))
     (exports (mix (capability ffi)))))

(defun wasm-extern-unused-module ()
  "The same module with an extern that no function references."
  '(ir-module example/ffi-unused
     (version "0.1")
     (imports)
     (externs
       (extern ext-mix
         (params (a i32) (b i32))
         (ret i32)
         (effects ffi)
         (symbol "c_mix")))
     (globals)
     (types)
     (fns
       (ir-fn add
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.add a b)))))
     (exports (add))))

(defun wasm-plain-add-module ()
  "The unreferenced-extern module written without any externs member."
  '(ir-module example/ffi-unused
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn add
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.add a b)))))
     (exports (add))))

(defun test-wasm-externs ()
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-extern-module))
    (expect-equal "wasm extern: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm extern: the module is a wasm binary"
                 (and (vectorp bytes) (wasm-magic-p bytes)))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm extern: framing holds" ok)
      (expect-equal "wasm extern: the import section is present"
                    (list 1 2 3 7 10)
                    (wasm-section-ids sections))
      (let ((import-section (find 2 sections :key #'first)))
        (expect-true "wasm extern: the import section carries env.c_mix"
                     (equalp (wasm-section-payload bytes import-section)
                             (vector 1
                                     3 101 110 118
                                     5 99 95 109 105 120
                                     0
                                     0)))))
    (multiple-value-bind (again again-diagnostics) (wasm-emit (wasm-extern-module))
      (expect-equal "wasm extern: second run diagnostics" 0 (length again-diagnostics))
      (expect-true "wasm extern: byte identical across runs" (equalp bytes again))))
  ;; An unreferenced extern declaration emits no import and leaves the bytes unchanged.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-extern-unused-module))
    (expect-equal "wasm extern unused: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm extern unused: no Import section is written"
                 (not (member 2 (wasm-section-ids (wasm-sections bytes)))))
    (multiple-value-bind (plain plain-diagnostics) (wasm-emit (wasm-plain-add-module))
      (expect-equal "wasm extern unused: plain module diagnostics" 0 (length plain-diagnostics))
      (expect-true "wasm extern unused: bytes equal the module without externs"
                   (equalp bytes plain))))
  ;; The WebAssembly text carries the matching env import.
  (multiple-value-bind (text text-diagnostics)
      (drogen:emit-wat-module (ast (wasm-extern-module)))
    (expect-equal "wasm extern wat: no diagnostics" 0 (length text-diagnostics))
    (expect-true "wasm extern wat: the import is declared"
                 (and (search "(import \"env\" \"c_mix\" (func $c_mix (param i32 i32) (result i32)))"
                              text)
                      t))
    (expect-true "wasm extern wat: the call names the import"
                 (and (search "call $c_mix" text) t))))

;;; -------------------------------------------------------------------------------------
;;; Capability gated fs and env host shims (issue #75)
;;; -------------------------------------------------------------------------------------

(defun wasm-host-all-module ()
  "A module that uses every fs and env host shim of issue #75, so the Import section holds
   the five imports in canonical table order and the module exports its memory."
  '(ir-module example/host-all
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn shims
         (params (p i32) (l i32) (out i32) (cap i32))
         (ret i32)
         (effects fs env alloc)
         (locals (a i32) (b i32) (c i32) (d i32) (e i32))
         (body
           (let a i32 (fs-read-file p l out cap))
           (let b i32 (fs-write-file p l out cap))
           (let c i32 (env-argc))
           (let d i32 (env-get-arg p out cap))
           (let e i32 (env-get-var p l out cap))
           (return a))))
     (exports (shims (capability fs)))))

(defun wasm-host-argc-module ()
  "A module that only calls env-argc, the one shim that carries no buffer, so the Import
   section holds one entry and no memory export is written."
  '(ir-module example/host-argc
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn count
         (params (n i32))
         (ret i32)
         (effects env)
         (locals)
         (body
           (return (env-argc)))))
     (exports (count (capability env)))))

(defun wasm-pure-add-module ()
  "A pure module that reaches no capability at all."
  '(ir-module example/pure-host-free
     (version "0.1")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn add
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals)
         (body
           (return (binop i32.add a b)))))
     (exports (add))))

(defun test-wasm-host-shims ()
  ;; The full fs and env module emits five imports in canonical table order and exports its
  ;; memory, because four of the five shims hand the host a byte range.
  (let ((form (wasm-host-all-module)))
    (multiple-value-bind (bytes diagnostics) (wasm-emit form)
      (expect-equal "wasm host shims: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm host shims: magic and version" (wasm-magic-p bytes))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "wasm host shims: framing holds" ok)
        (expect-equal "wasm host shims: section order"
                      (list 1 2 3 5 7 10)
                      (wasm-section-ids sections))
        (let* ((import-section (find 2 sections :key #'first))
               (export-section (find 7 sections :key #'first))
               (import-payload (wasm-section-payload bytes import-section))
               (export-payload (wasm-section-payload bytes export-section))
               (import-text (map 'string #'code-char import-payload)))
          (expect-equal "wasm host shims: five imports" 5 (aref import-payload 0))
          (expect-true "wasm host shims: env.fs_read_file import name"
                       (and (search "fs_read_file" import-text) t))
          (expect-true "wasm host shims: env.fs_write_file import name"
                       (and (search "fs_write_file" import-text) t))
          (expect-true "wasm host shims: env.env_argc import name"
                       (and (search "env_argc" import-text) t))
          (expect-true "wasm host shims: env.env_get_arg import name"
                       (and (search "env_get_arg" import-text) t))
          (expect-true "wasm host shims: env.env_get_var import name"
                       (and (search "env_get_var" import-text) t))
          (expect-true "wasm host shims: no unused io import appears"
                       (not (or (search "print_str" import-text)
                                (search "print_i32" import-text))))
          ;; The memory export named memory is the last export entry: name, kind 2, index 0.
          (expect-true "wasm host shims: exports its memory for the buffer shims"
                       (wasm-find-bytes export-payload
                                        (vector 6 109 101 109 111 114 121 2 0)
                                        0 (length export-payload)))
          ;; The defined function index shifts past the five imports: the shims export
          ;; entry is the name shims, kind 0, function index 5.
          (expect-true "wasm host shims: export index shifts past five imports"
                       (wasm-find-bytes export-payload
                                        (vector 5 115 104 105 109 115 0 5)
                                        0 (length export-payload)))))
      (multiple-value-bind (again again-diagnostics) (wasm-emit form)
        (expect-equal "wasm host shims: second run diagnostics" 0
                      (length again-diagnostics))
        (expect-true "wasm host shims: byte identical across runs"
                     (equalp bytes again))))
    (multiple-value-bind (text diagnostics) (drogen:emit-wat-module (ast form))
      (expect-equal "wasm host shims wat: no diagnostics" 0 (length diagnostics))
      (expect-true "wasm host shims wat: import fs_read_file with its i32 result"
                   (and (search "(import \"env\" \"fs_read_file\" (func $fs_read_file (param i32 i32 i32 i32) (result i32)))"
                                text)
                        t))
      (expect-true "wasm host shims wat: import fs_write_file"
                   (and (search "(import \"env\" \"fs_write_file\" (func $fs_write_file (param i32 i32 i32 i32) (result i32)))"
                                text)
                        t))
      (expect-true "wasm host shims wat: import env_argc with no parameter"
                   (and (search "(import \"env\" \"env_argc\" (func $env_argc (result i32)))"
                                text)
                        t))
      (expect-true "wasm host shims wat: import env_get_arg"
                   (and (search "(import \"env\" \"env_get_arg\" (func $env_get_arg (param i32 i32 i32) (result i32)))"
                                text)
                        t))
      (expect-true "wasm host shims wat: import env_get_var"
                   (and (search "(import \"env\" \"env_get_var\" (func $env_get_var (param i32 i32 i32 i32) (result i32)))"
                                text)
                        t))
      (expect-true "wasm host shims wat: export memory"
                   (and (search "(export \"memory\" (memory 0))" text) t))))
  ;; env-argc alone emits one import, and no memory export because it names no buffer.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-host-argc-module))
    (expect-equal "wasm host argc: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm host argc: framing holds" ok)
      (expect-equal "wasm host argc: section order"
                    (list 1 2 3 7 10)
                    (wasm-section-ids sections))
      (let* ((import-payload (wasm-section-payload bytes (find 2 sections :key #'first)))
             (export-payload (wasm-section-payload bytes (find 7 sections :key #'first))))
        (expect-equal "wasm host argc: count is one" 1 (aref import-payload 0))
        (expect-true "wasm host argc: no memory export"
                     (not (search "memory" (map 'string #'code-char export-payload)))))))
  ;; A pure module keeps no Import section at all, so a module that uses no capability is
  ;; unchanged by issue #75.
  (multiple-value-bind (bytes diagnostics) (wasm-emit (wasm-pure-add-module))
    (expect-equal "wasm pure module: no diagnostics" 0 (length diagnostics))
    (multiple-value-bind (sections ok) (wasm-sections bytes)
      (expect-true "wasm pure module: framing holds" ok)
      (expect-equal "wasm pure module: no Import section"
                    (list 1 3 7 10)
                    (wasm-section-ids sections))))
  ;; A statement position discards the i32 result of a shim with drop, and a wrong argument
  ;; count of a shim is a backend diagnostic through the checker, never a silent emission.
  (multiple-value-bind (bytes diagnostics)
      (wasm-emit
       '(ir-module example/host-statement
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn write
              (params (p i32) (l i32) (d i32) (n i32))
              (ret i32)
              (effects fs alloc)
              (locals)
              (body
                (fs-write-file p l d n)
                (return p))))
          (exports (write (capability fs)))))
    (expect-equal "wasm host statement: no diagnostics" 0 (length diagnostics))
    (expect-true "wasm host statement: emits a module" (and (vectorp bytes) t)))
  (multiple-value-bind (bytes diagnostics)
      (wasm-emit
       '(ir-module example/host-bad-arity
          (version "0.1")
          (imports)
          (globals)
          (types)
          (fns
            (ir-fn bad
              (params (p i32))
              (ret i32)
              (effects env)
              (locals (r i32))
              (body
                (let r i32 (env-get-arg p))
                (return r))))
          (exports (bad (capability env)))))
    (expect-true "wasm host bad arity: emits no module" (null bytes))
    (expect-true "wasm host bad arity: reports DRG-E3002"
                 (member "DRG-E3002" (wasm-diagnostic-codes diagnostics)
                         :test #'string=))))
