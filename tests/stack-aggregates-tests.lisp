;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for stack-allocated aggregates with value semantics (issue #170).
;;;
;;; A stack aggregate is a struct or a fixed-size array that lives in the shadow stack
;;; frame of the function that created it, so building, reading, writing, copying, and
;;; passing one of these values needs no effect at all: every function of the fixture below
;;; declares (effects pure) and still manipulates aggregates. The checks pin the four
;;; properties the issue asks for:
;;;
;;;   - a pure function constructs, reads, mutates, copies, and passes small structs and
;;;     fixed-size arrays by value with no alloc effect;
;;;   - both backends lower the same deterministic bytes, the shadow stack frame of
;;;     docs/ABI.md section 5.2, and reach no arena helper at all;
;;;   - the emitted WebAssembly runs with the expected values and traps on an out of range
;;;     stack array index, exactly like the arena allocated array of issue #62;
;;;   - a module that uses no stack aggregate keeps the emission it had before the issue.

;;; -------------------------------------------------------------------------------------
;;; Fixture
;;; -------------------------------------------------------------------------------------

(defun st-module ()
  "A module whose pure functions build and read stack aggregates."
  '(ir-module example/stack-aggregates
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type point
         (struct (x i32) (y i32))
         (layout (size 8) (align 4) (fields (x 0) (y 4))))
       (ir-type pair
         (struct (a i32) (b i64) (c i32))
         (layout (size 24) (align 8) (fields (a 0) (b 8) (c 16))))
       (ir-type vec4
         (array i32 4)
         (layout (size 16) (align 4) (stride 4))))
     (fns
       (ir-fn point-sum
         (params (px i32) (py i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32))
         (body
           (let %t0 i32 (stack-alloc point))
           (stack-field-set %t0 point x px)
           (stack-field-set %t0 point y py)
           (let %t1 i32 (stack-field-get %t0 point x))
           (let %t2 i32 (stack-field-get %t0 point y))
           (let %t3 i32 (binop i32.add %t1 %t2))
           (return %t3)))
       (ir-fn pair-b-intact
         (params (a i32) (b i64) (c i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i64) (%t2 i32))
         (body
           (let %t0 i32 (stack-alloc pair))
           (stack-field-set %t0 pair b b)
           (stack-field-set %t0 pair a a)
           (stack-field-set %t0 pair c c)
           (let %t1 i64 (stack-field-get %t0 pair b))
           (let %t2 i32 (i64.to-i32-wrap %t1))
           (return %t2)))
       (ir-fn vec4-sum
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32))
         (body
           (let %t0 i32 (stack-alloc vec4))
           (stack-array-set %t0 vec4 0 a)
           (stack-array-set %t0 vec4 3 b)
           (let %t1 i32 (stack-array-get %t0 vec4 0))
           (let %t2 i32 (stack-array-get %t0 vec4 3))
           (let %t3 i32 (binop i32.add %t1 %t2))
           (return %t3)))
       (ir-fn vec4-at
         (params (idx i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32))
         (body
           (let %t0 i32 (stack-alloc vec4))
           (stack-array-set %t0 vec4 1 42)
           (let %t1 i32 (stack-array-get %t0 vec4 idx))
           (return %t1)))
       (ir-fn point-copy
         (params (px i32) (py i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32) (%t4 i32))
         (body
           (let %t0 i32 (stack-alloc point))
           (let %t1 i32 (stack-alloc point))
           (stack-field-set %t0 point x px)
           (stack-field-set %t0 point y py)
           (stack-copy %t1 %t0 point)
           (let %t2 i32 (stack-field-get %t1 point x))
           (let %t3 i32 (stack-field-get %t1 point y))
           (let %t4 i32 (binop i32.add %t2 %t3))
           (return %t4)))
       (ir-fn sret-fill
         (params (out i32) (px i32) (py i32))
         (ret unit)
         (effects pure)
         (locals (%t0 i32))
         (body
           (let %t0 i32 (stack-alloc point))
           (stack-field-set %t0 point x px)
           (stack-field-set %t0 point y py)
           (stack-copy out %t0 point)))
       (ir-fn caller-sret
         (params (px i32) (py i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32))
         (body
           (let %t0 i32 (stack-alloc point))
           (call sret-fill %t0 px py)
           (let %t1 i32 (stack-field-get %t0 point x))
           (let %t2 i32 (stack-field-get %t0 point y))
           (let %t3 i32 (binop i32.add %t1 %t2))
           (return %t3))))
     (exports (point-sum) (pair-b-intact) (vec4-sum) (vec4-at) (point-copy)
              (caller-sret))))

(defun st-arena-module ()
  "The same values through the arena, which still needs the alloc effect."
  '(ir-module example/stack-arena-compare
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type point
         (struct (x i32) (y i32))
         (layout (size 8) (align 4) (fields (x 0) (y 4)))))
     (fns
       (ir-fn arena-only
         (params (px i32))
         (ret i32)
         (effects pure)
         (locals (%t0 i32) (%t1 i32))
         (body
           (let %t0 i32 (alloc-bytes 8))
           (field-set %t0 point x px)
           (let %t1 i32 (field-get %t0 point x))
           (return %t1))))
     (exports (arena-only))))

(defun st-global-module ()
  "A module whose module level global of issue #89 shares the Global section with the
   shadow stack pointer, so the global indices of the arena and of the module must both
   survive the extra entry."
  '(ir-module example/stack-global
     (version "0.1")
     (imports)
     (globals (global counter i32 (init i32 100) (mut)))
     (types
       (ir-type point
         (struct (x i32) (y i32))
         (layout (size 8) (align 4) (fields (x 0) (y 4)))))
     (fns
       (ir-fn bump
         (params (px i32))
         (ret i32)
         (effects alloc)
         (locals (%t0 i32) (%t1 i32) (%t2 i32) (%t3 i32))
         (body
           (let %t0 i32 (stack-alloc point))
           (stack-field-set %t0 point x px)
           (let %t1 i32 (stack-field-get %t0 point x))
           (let %t2 i32 (global-get counter))
           (global-set counter %t2)
           (let %t3 i32 (binop i32.add %t1 %t2))
           (return %t3))))
     (exports (bump))))

(defun st-emit-wasm (form)
  "Emit FORM for WebAssembly and return (values bytes diagnostics)."
  (wasm-emit form))

(defun st-emit-c99 (form)
  "Emit FORM for C99 and return (values text diagnostics)."
  (c99-emit form))

(defun st-codes (diagnostics)
  "The diagnostic codes of DIAGNOSTICS."
  (mapcar #'drogen:diagnostic-code diagnostics))

;;; -------------------------------------------------------------------------------------
;;; The pure subset
;;; -------------------------------------------------------------------------------------

(defun st-check-pure-aggregates ()
  "A pure function builds, reads, writes, copies, and passes stack aggregates."
  (multiple-value-bind (ok diagnostics) (check-module-form (st-module))
    (expect-equal "stack aggregates: no diagnostics" 0 (length diagnostics))
    (expect-true "stack aggregates: the module is accepted" ok))
  ;; The same functions through the arena still need the alloc effect, so the new
  ;; instructions extend the subset instead of relaxing the effect rules of issue #61.
  (multiple-value-bind (ok diagnostics) (check-module-form (st-arena-module))
    (expect-true "stack aggregates: arena field access still rejected in a pure function"
                 (not ok))
    (expect-true "stack aggregates: arena field access reports DRG-E3004"
                 (member "DRG-E3004" (st-codes diagnostics) :test #'string=)))
  ;; A stack field access writes no heap byte, so it is accepted where the arena access is
  ;; refused: the same pointer operand, the same offset, and no effect at all.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       '(ir-module example/stack-pure-field
          (version "0.1")
          (imports)
          (globals)
          (types
            (ir-type point
              (struct (x i32) (y i32))
              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
          (fns
            (ir-fn write-then-read
              (params (px i32))
              (ret i32)
              (effects pure)
              (locals (%t0 i32) (%t1 i32))
              (body
                (let %t0 i32 (stack-alloc point))
                (stack-field-set %t0 point x px)
                (let %t1 i32 (stack-field-get %t0 point x))
                (return %t1))))
          (exports (write-then-read))))
    (expect-equal "stack aggregates: a pure stack field access has no diagnostic"
                  0 (length diagnostics))
    (expect-true "stack aggregates: a pure stack field access is accepted" ok)))

;;; -------------------------------------------------------------------------------------
;;; Rejections
;;; -------------------------------------------------------------------------------------

(defun st-rejection-module (body-locals body-form)
  "A one function module whose body holds BODY-FORM and declares BODY-LOCALS."
  `(ir-module example/stack-rejection
     (version "0.1")
     (imports)
     (globals)
     (types
       (ir-type point
         (struct (x i32) (y i32))
         (layout (size 8) (align 4) (fields (x 0) (y 4))))
       (ir-type vec4
         (array i32 4)
         (layout (size 16) (align 4) (stride 4))))
     (fns
       (ir-fn bad
         (params (n i32) (m i64))
         (ret i32)
         (effects pure)
         (locals ,@body-locals)
         (body
           ,@body-form
           (return n))))
     (exports (bad))))

(defun st-check-rejections ()
  "The stack aggregate instructions report the diagnostic codes of the Core IR checker."
  ;; A stack-alloc of a type that is not a struct or a fixed-size array is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module '((%t0 i32)) '((let %t0 i32 (stack-alloc i32)))))
    (expect-true "stack aggregates: stack-alloc of a scalar is rejected" (not ok))
    (expect-true "stack aggregates: stack-alloc of a scalar reports DRG-E3001"
                 (member "DRG-E3001" (st-codes diagnostics) :test #'string=)))
  ;; One operand too many is DRG-E3002.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module '((%t0 i32)) '((let %t0 i32 (stack-alloc point extra)))))
    (expect-true "stack aggregates: a stack-alloc arity error is rejected" (not ok))
    (expect-true "stack aggregates: a stack-alloc arity error reports DRG-E3002"
                 (member "DRG-E3002" (st-codes diagnostics) :test #'string=)))
  ;; A stack-copy without the type operand is DRG-E3002.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module
        '((%t0 i32) (%t1 i32))
        '((let %t0 i32 (stack-alloc point))
          (let %t1 i32 (stack-alloc point))
          (stack-copy %t1 %t0))))
    (expect-true "stack aggregates: a stack-copy arity error is rejected" (not ok))
    (expect-true "stack aggregates: a stack-copy arity error reports DRG-E3002"
                 (member "DRG-E3002" (st-codes diagnostics) :test #'string=)))
  ;; An i64 operand where a frame address is required is DRG-E3003.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module '((%t0 i32)) '((let %t0 i32 (stack-field-get m point x)))))
    (expect-true "stack aggregates: a stack field access on an i64 pointer is rejected"
                 (not ok))
    (expect-true "stack aggregates: a stack field access on an i64 pointer reports DRG-E3003"
                 (member "DRG-E3003" (st-codes diagnostics) :test #'string=)))
  ;; A field label the type does not declare is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module
        '((%t0 i32))
        '((let %t0 i32 (stack-alloc point))
          (stack-field-set %t0 point z n))))
    (expect-true "stack aggregates: an unknown stack field is rejected" (not ok))
    (expect-true "stack aggregates: an unknown stack field reports DRG-E3001"
                 (member "DRG-E3001" (st-codes diagnostics) :test #'string=)))
  ;; A stack-array-get of an undeclared array type is DRG-E3001.
  (multiple-value-bind (ok diagnostics)
      (check-module-form
       (st-rejection-module
        '((%t0 i32) (%t1 i32))
        '((let %t0 i32 (stack-alloc vec4))
          (let %t1 i32 (stack-array-get %t0 nothing 0)))))
    (expect-true "stack aggregates: an undeclared stack array is rejected" (not ok))
    (expect-true "stack aggregates: an undeclared stack array reports DRG-E3001"
                 (member "DRG-E3001" (st-codes diagnostics) :test #'string=))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic emission
;;; -------------------------------------------------------------------------------------

(defun st-wasm-known-p (label)
  "Emit the fixture twice and check the bytes are identical and well formed."
  (multiple-value-bind (bytes diagnostics) (st-emit-wasm (st-module))
    (expect-equal (format nil "~A: no wasm diagnostic" label) 0 (length diagnostics))
    (expect-true (format nil "~A: wasm bytes are produced" label) (and bytes t))
    (expect-true (format nil "~A: the wasm magic and version are written" label)
                 (wasm-magic-p bytes))
    (multiple-value-bind (again again-diagnostics) (st-emit-wasm (st-module))
      (expect-equal (format nil "~A: the second emission is clean" label)
                    0 (length again-diagnostics))
      (expect-true (format nil "~A: the bytes are deterministic" label)
                   (equalp bytes again)))))

(defun st-check-determinism ()
  "Both backends emit the same bytes on every run."
  (st-wasm-known-p "stack aggregates")
  (multiple-value-bind (source diagnostics) (st-emit-c99 (st-module))
    (expect-equal "stack aggregates: no c99 diagnostic" 0 (length diagnostics))
    (expect-true "stack aggregates: the c99 text is produced" (and (stringp source) t))
    (multiple-value-bind (again again-diagnostics) (st-emit-c99 (st-module))
      (expect-equal "stack aggregates: the second c99 emission is clean"
                    0 (length again-diagnostics))
      (expect-true "stack aggregates: the c99 text is deterministic"
                   (string= source again)))))

;;; -------------------------------------------------------------------------------------
;;; Zero heap allocation
;;; -------------------------------------------------------------------------------------

(defun st-check-zero-heap ()
  "The shadow stack of docs/ABI.md section 5.2 reaches no arena helper."
  (multiple-value-bind (source diagnostics) (st-emit-c99 (st-module))
    (expect-equal "stack aggregates: the c99 emission is clean" 0 (length diagnostics))
    (expect-true "stack aggregates: the frame reservation is emitted"
                 (c99-contains-p "drg_stack_enter(" source))
    (expect-true "stack aggregates: the frame release is emitted"
                 (c99-contains-p "drg_stack_leave(" source))
    (expect-true "stack aggregates: the frame address comes from the stack pointer"
                 (c99-contains-p "drg_stack_addr(" source))
    (expect-true "stack aggregates: no arena byte is allocated"
                 (not (c99-contains-p "drg_arena_alloc" source)))
    (expect-true "stack aggregates: no memory growth helper is reached"
                 (not (c99-contains-p "drg_mem_grow" source)))
    ;; The frame of the first function holds one eight byte point at offset 0.
    (expect-true "stack aggregates: the point frame is eight bytes"
                 (c99-contains-p "drg_stack_enter(8);" source))
    ;; A function that reserves one point twice reserves sixteen bytes.
    (expect-true "stack aggregates: two point slots make a sixteen byte frame"
                 (c99-contains-p "drg_stack_enter(16);" source))
    ;; The copy of one point transfers both fields, one load and one store each.
    (expect-true "stack aggregates: a struct copy transfers the aligned field"
                 (c99-contains-p "drg_mem_store_i32(drg_i32_add(drg_v__x0025t1, 0), drg_mem_load_i32(drg_i32_add(drg_v__x0025t0, 0)));"
                                 source))
    (expect-true "stack aggregates: a struct copy transfers the second field"
                 (c99-contains-p "drg_mem_store_i32(drg_i32_add(drg_v__x0025t1, 4), drg_mem_load_i32(drg_i32_add(drg_v__x0025t0, 4)));"
                                 source))
    ;; The generated unit declares no host aggregate type.
    (expect-true "stack aggregates: no host aggregate type is declared"
                 (not (c99-contains-p "struct point" source))))
  (multiple-value-bind (wat wat-diagnostics) (drogen:emit-wat-module (ast (st-module)))
    (expect-equal "stack aggregates: the wat emission is clean" 0 (length wat-diagnostics))
    (expect-true "stack aggregates: the wat declares the stack pointer global"
                 (c99-contains-p "__drg_stack_pointer (mut i32) (i32.const 65536)" wat))
    (expect-true "stack aggregates: the wat reserves the frame in the prologue"
                 (c99-contains-p "global.set $__drg_stack_pointer" wat))))

(defun st-check-arena-path-unchanged ()
  "A module that uses no stack aggregate emits no shadow stack at all."
  (multiple-value-bind (source diagnostics)
      (st-emit-c99 (c99-structs-module))
    (expect-equal "stack aggregates: the arena module stays clean" 0 (length diagnostics))
    (expect-true "stack aggregates: the arena module reaches no shadow stack helper"
                 (not (c99-contains-p "drg_stack_" source))))
  (multiple-value-bind (wat wat-diagnostics)
      (drogen:emit-wat-module (ast (c99-structs-module)))
    (expect-equal "stack aggregates: the arena wat emission is clean"
                  0 (length wat-diagnostics))
    (expect-true "stack aggregates: the arena module declares no stack pointer global"
                 (not (c99-contains-p "__drg_stack_pointer" wat)))))

;;; -------------------------------------------------------------------------------------
;;; WebAssembly execution parity
;;; -------------------------------------------------------------------------------------

(defun st-write-text (path text)
  "Write TEXT to PATH as UTF-8."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun st-node-report (wasm-path script-text)
  "Run the node script SCRIPT-TEXT against WASM-PATH and return its output text."
  (let* ((directory (uiop:temporary-directory))
         (script (merge-pathnames "drogen-stack-driver.mjs" directory)))
    (unwind-protect
         (progn
           (st-write-text script script-text)
           (uiop:run-program (list "node" (namestring script))
                             :output :string
                             :error-output :string
                             :ignore-error-status t))
      (when (probe-file script)
        (ignore-errors (delete-file script))))))

(defun st-normalize-newlines (text)
  "TEXT with every carriage return removed."
  (with-output-to-string (stream)
    (loop for character across text
          unless (char= character #\Return)
            do (write-char character stream))))

(defun st-check-global-section ()
  "The shadow stack pointer shares the Global section with the module level globals."
  (multiple-value-bind (bytes diagnostics) (st-emit-wasm (st-global-module))
    (expect-equal "stack aggregates: the mixed global module is clean"
                  0 (length diagnostics))
    (expect-true "stack aggregates: the mixed global module emits bytes" (and bytes t))
    ;; The bump pins both index assignments: the module global of issue #89 sits after the
    ;; stack pointer, so a wrong index would read 0 instead of 100 or trap.
    (if (not (cli-test-program-on-path-p "node"))
        (expect-true "stack aggregates: the mixed global run is skipped without node" t)
        (let* ((directory (uiop:temporary-directory))
               (wasm (merge-pathnames "drogen-stack-globals.wasm" directory)))
          (unwind-protect
               (progn
                 (with-open-file (stream wasm
                                         :direction :output
                                         :element-type '(unsigned-byte 8)
                                         :if-exists :supersede
                                         :if-does-not-exist :create)
                   (write-sequence bytes stream))
                 (expect-equal "stack aggregates: the module global keeps its value"
                               (format nil "105~%107~%")
                               (st-normalize-newlines
                                (st-node-report
                                 wasm
                                 (format nil
                                         "import fs from \"node:fs\";~%~
                                          const bytes = fs.readFileSync(~S);~%~
                                          const { instance } = await WebAssembly.instantiate(bytes, {});~%~
                                          const e = instance.exports;~%~
                                          console.log(e[\"bump\"](5));~%~
                                          console.log(e[\"bump\"](7));~%"
                                         (namestring wasm))))))
            (when (probe-file wasm)
              (ignore-errors (delete-file wasm))))))))

(defun st-check-wasm-execution ()
  "The emitted WebAssembly runs on node and produces the expected values and trap."
  (if (not (cli-test-program-on-path-p "node"))
      (expect-true "stack aggregates: wasm execution skipped without node" t)
      (let* ((directory (uiop:temporary-directory))
             (wasm (merge-pathnames "drogen-stack-aggregates.wasm" directory))
             (expected (format nil "7~%3~%11~%15~%42~%705032704~%")))
        (unwind-protect
             (multiple-value-bind (bytes diagnostics) (st-emit-wasm (st-module))
               (expect-equal "stack aggregates: the wasm fixture is clean"
                             0 (length diagnostics))
               (with-open-file (stream wasm
                                       :direction :output
                                       :element-type '(unsigned-byte 8)
                                       :if-exists :supersede
                                       :if-does-not-exist :create)
                 (write-sequence bytes stream))
               (let ((report
                       (st-node-report
                        wasm
                        (format nil
                                "import fs from \"node:fs\";~%~
                                 const bytes = fs.readFileSync(~S);~%~
                                 const { instance } = await WebAssembly.instantiate(bytes, {});~%~
                                 const e = instance.exports;~%~
                                 console.log(e[\"point-sum\"](3, 4));~%~
                                 console.log(e[\"vec4-sum\"](1, 2));~%~
                                 console.log(e[\"point-copy\"](5, 6));~%~
                                 console.log(e[\"caller-sret\"](7, 8));~%~
                                 console.log(e[\"vec4-at\"](1));~%~
                                 console.log(e[\"pair-b-intact\"](10, 5000000000n, 32));~%"
                                (namestring wasm)))))
                 (expect-equal "stack aggregates: the wasm values match"
                               expected
                               (st-normalize-newlines report)))
               ;; An index outside 0 <= idx < 4 traps through unreachable, the same rule
               ;; the arena allocated array of issue #62 follows.
               (let ((trap
                       (st-node-report
                        wasm
                        (format nil
                                "import fs from \"node:fs\";~%~
                                 const bytes = fs.readFileSync(~S);~%~
                                 const { instance } = await WebAssembly.instantiate(bytes, {});~%~
                                 try {~%~
                                   console.log(instance.exports[\"vec4-at\"](4));~%~
                                 } catch (error) {~%~
                                   console.log(String(error));~%~
                                 }~%"
                                (namestring wasm)))))
                 (expect-true "stack aggregates: an out of range stack index traps"
                              (c99-contains-p "RuntimeError" trap))))
          (when (probe-file wasm)
            (ignore-errors (delete-file wasm)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-stack-aggregates-tests ()
  "Run every stack aggregate check and return the number of checks that passed."
  (let ((*check-count* 0))
    (st-check-pure-aggregates)
    (st-check-rejections)
    (st-check-determinism)
    (st-check-zero-heap)
    (st-check-arena-path-unchanged)
    (st-check-global-section)
    (st-check-wasm-execution)
    (when (zerop *check-count*)
      (error "stack aggregate checks produced no checks"))
    *check-count*))
