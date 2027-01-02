;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Comprehensive tests for the cleanroom direct native x86-64 ELF64 backend (#191).
;;;
;;; Covers:
;;;   - MIR / regalloc / frame layout deterministic text dump byte-identity.
;;;   - Double-emit byte identity on ELF64 .o bytes (DRG-E4003 verifier).
;;;   - Cleanroom ELF64 structural self-reader (header, fixed section order, zero
;;;     timestamps/padding, symbol declaration order, relocation instruction order).
;;;   - DRG-E4001 refusal parity for unsupported Core IR nodes and checker rejection.
;;;   - Scalar arithmetic, guarded div/rem, masked shifts, f32/f64 SSE, loops/recur,
;;;     linear memory load/store, struct/array layout, globals, fuel-tick, direct and
;;;     indirect calls, and CLI --target elf64 / --target native.

(defparameter *native-test-count* 0)

(defun native-test-check (label condition &optional (fmt "") &rest fmt-args)
  (incf *native-test-count*)
  (unless condition
    (error "native-codegen test FAILED (~A): ~A"
           label
           (apply #'format nil fmt fmt-args))))

(defun native-test-equal (label expected actual)
  (native-test-check label (equal expected actual)
                     "expected ~S, got ~S" expected actual))

(defun native-test-bytes-equal (label a b)
  (native-test-check label
                     (and (arrayp a) (arrayp b)
                          (= (length a) (length b))
                          (equalp a b))
                     "byte vectors differ (len ~D vs ~D)"
                     (if a (length a) -1) (if b (length b) -1)))

(defun native-test-has-code (diags code)
  (some (lambda (d) (string= (drogen:diagnostic-code d) code)) diags))

(defparameter *native-test-scalar-ir*
  "(ir-module native-scalar
     (version \"0.1\")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn add2
         (params (a i32) (b i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.add a b))))
       (ir-fn divmod
         (params (a i32) (b i32))
         (ret i32)
         (effects panic)
         (locals (q i32) (r i32))
         (body
           (let q i32 (i32.div-s a b))
           (let r i32 (i32.rem-s a b))
           (return (i32.add q r))))
       (ir-fn shifts
         (params (x i32) (n i32))
         (ret i32)
         (effects pure)
         (locals (a i32) (b i32))
         (body
           (let a i32 (i32.shl x n))
           (let b i32 (i32.shr-s x n))
           (return (i32.xor a b))))
       (ir-fn sum-to
         (params (n i32))
         (ret i32)
         (effects pure)
         (locals (acc i32) (i i32) (c bool) (na i32) (ni i32))
         (body
           (loop ((acc i32 0i32) (i i32 n))
             (let c bool (i32.lt 0i32 i))
             (if c
                 (then
                   (let na i32 (i32.add acc i))
                   (let ni i32 (i32.sub i 1i32))
                   (recur na ni))
                 (else
                   (return acc))))
           (return 0i32))))
     (exports (add2) (divmod) (shifts) (sum-to)))")

(defparameter *native-test-mem-ir*
  "(ir-module native-mem
     (version \"0.1\")
     (imports)
     (globals (global gcounter i32 (init i32 7i32) (mut)))
     (types
       (type pair (struct (x i32) (y i32))))
     (fns
       (ir-fn store-load-i32
         (params (addr i32) (val i32))
         (ret i32)
         (effects alloc)
         (locals (t0 i32))
         (body
           (mem-store-i32 addr val)
           (let t0 i32 (mem-load-i32 addr))
           (return t0)))
       (ir-fn store-load-f64
         (params (addr i32) (val f64))
         (ret f64)
         (effects alloc)
         (locals (t0 f64))
         (body
           (mem-store-f64 addr val)
           (let t0 f64 (mem-load-f64 addr))
           (return t0)))
       (ir-fn pair-sum
         (params (p i32) (a i32) (b i32))
         (ret i32)
         (effects alloc)
         (locals (x i32) (y i32))
         (body
           (field-set p pair x a)
           (field-set p pair y b)
           (let x i32 (field-get p pair x))
           (let y i32 (field-get p pair y))
           (return (i32.add x y))))
       (ir-fn bump
         (params (d i32))
         (ret i32)
         (effects alloc)
         (locals (cur i32) (nxt i32))
         (body
           (let cur i32 (global-get gcounter))
           (let nxt i32 (i32.add cur d))
           (global-set gcounter nxt)
           (return nxt))))
     (exports (store-load-i32) (store-load-f64) (pair-sum) (bump)))")

(defparameter *native-test-indirect-ir*
  "(ir-module native-indirect
     (version \"0.1\")
     (imports)
     (globals)
     (types)
     (fns
       (ir-fn inc
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.add x 1i32))))
       (ir-fn dec
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (i32.sub x 1i32))))
       (ir-fn apply-it
         (params (f (fn (i32) i32 (effects pure))) (x i32))
         (ret i32)
         (effects pure)
         (locals)
         (body (return (call-indirect f x))))
       (ir-fn run-inc
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals (f (fn (i32) i32 (effects pure))))
         (body
           (let f (fn (i32) i32 (effects pure)) (fn-ref inc))
           (return (call apply-it f x))))
       (ir-fn run-dec
         (params (x i32))
         (ret i32)
         (effects pure)
         (locals (f (fn (i32) i32 (effects pure))))
         (body
           (let f (fn (i32) i32 (effects pure)) (fn-ref dec))
           (return (call apply-it f x)))))
     (exports (run-inc) (run-dec)))")

(defun test-native-mir-determinism ()
  (multiple-value-bind (d1 err1) (drogen:dump-native-ir-source *native-test-scalar-ir*)
    (native-test-check "mir dump 1 clean" (null err1) "diags: ~S" err1)
    (multiple-value-bind (d2 err2) (drogen:dump-native-ir-source *native-test-scalar-ir*)
      (native-test-check "mir dump 2 clean" (null err2) "diags: ~S" err2)
      (native-test-equal "mir dump byte-identical" d1 d2)
      (native-test-check "mir dump names target"
                         (not (null (search "target=x86_64-unknown-linux-gnu container=elf64" d1)))
                         "missing target line")
      (native-test-check "mir dump has frame layout"
                         (not (null (search "frame callee-saved=" d1)))
                         "missing frame line")
      (native-test-check "mir dump has regalloc"
                         (not (null (search "alloc v0 ->" d1)))
                         "missing alloc line")
      (native-test-check "mir dump marks trap effect on div-s"
                         (not (null (search "div-s.32.signed" d1)))
                         "missing div-s.32.signed in dump"))))

(defun test-native-elf64-determinism-and-self-reader ()
  ;; Double-emit check via verify-native-determinism (DRG-E4003 guard)
  (multiple-value-bind (nodes rdiags) (drogen:read-source *native-test-scalar-ir*)
    (native-test-check "parse scalar ir" (and (null rdiags) (= (length nodes) 1)))
    (multiple-value-bind (ok bytes diags) (drogen:verify-native-determinism (first nodes))
      (native-test-check "scalar verify-native-determinism" ok "diags: ~S" diags)
      (native-test-check "scalar elf64 non-empty" (> (length bytes) 256))
      ;; Parse back with cleanroom self-reader
      (multiple-value-bind (parsed err) (drogen:elf64-read-object bytes)
        (native-test-check "elf64 self-read ok" (null err) "err: ~A" err)
        (native-test-equal "elf64 exact section order"
                           '("" ".text" ".rodata" ".data" ".bss"
                             ".symtab" ".strtab" ".rela.text" ".shstrtab")
                           (mapcar #'drogen:elf64-parsed-section-name
                                   (drogen:elf64-parsed-sections parsed)))
        ;; Verify ELF magic & header invariants (ELF64 LE ET_REL EM_X86_64 zero e_ident pad)
        (native-test-check "elf64 magic"
                           (and (= (aref bytes 0) #x7F)
                                (= (aref bytes 1) #x45)
                                (= (aref bytes 2) #x4C)
                                (= (aref bytes 3) #x46)
                                (= (aref bytes 4) 2)
                                (= (aref bytes 5) 1)
                                (= (aref bytes 6) 1)))
        (native-test-check "elf64 zero header padding"
                           (every #'zerop (subseq bytes 7 16)))
        ;; Verify symbol table preserves declaration order (locals first, then fns, runtime, undef)
        (let ((sym-names (mapcar #'drogen:elf64-parsed-symbol-name
                                 (drogen:elf64-parsed-symbols parsed))))
          (native-test-equal "elf64 sym 0 is null" "" (first sym-names))
          (native-test-equal "elf64 local trap msg first" ".L_trap_msg" (second sym-names))
          (let ((p-add (position "drg_fn_add2" sym-names :test #'string=))
                (p-div (position "drg_fn_divmod" sym-names :test #'string=))
                (p-shf (position "drg_fn_shifts" sym-names :test #'string=))
                (p-sum (position "drg_fn_sum_x002dto" sym-names :test #'string=))
                (p-trp (position "drg_trap_stub" sym-names :test #'string=))
                (p-mb  (position "drg_mem_base" sym-names :test #'string=))
                (p-ms  (position "drg_mem_size" sym-names :test #'string=))
                (p-hk  (position "drg_native_trap" sym-names :test #'string=)))
            (native-test-check "elf64 fn symbols in decl order"
                               (and p-add p-div p-shf p-sum p-trp p-mb p-ms p-hk
                                    (< p-add p-div p-shf p-sum p-trp p-mb p-ms p-hk))
                               "bad symbol order: ~S" sym-names)))
        ;; Relocations must reference drg_trap_stub and drg_native_trap
        (let ((rels (drogen:elf64-parsed-text-relocs parsed)))
          (native-test-check "elf64 has relocations" (plusp (length rels)))
          (native-test-check "elf64 relocs target drg_native_trap"
                             (some (lambda (r)
                                     (and (string= (drogen:elf64-parsed-reloc-symbol r)
                                                   "drg_native_trap")
                                          (eq (drogen:elf64-parsed-reloc-type r) :plt32)))
                                   rels))
          (native-test-check "elf64 reloc offsets strictly increasing"
                             (loop for (a b) on rels while b
                                   always (<= (drogen::elf64-parsed-reloc-offset a)
                                              (drogen::elf64-parsed-reloc-offset b))))))))
  ;; Self-reader must reject tampered padding byte!
  (multiple-value-bind (bytes diags) (drogen:emit-native-source *native-test-scalar-ir*)
    (native-test-check "scalar emit clean" (null diags))
    (let ((tampered (copy-seq bytes)))
      (setf (aref tampered 9) 1)
      (multiple-value-bind (parsed err) (drogen:elf64-read-object tampered)
        (native-test-check "self-reader catches non-zero e_ident byte"
                           (and (null parsed) (not (null err))))))))

(defun test-native-memory-globals-and-fuel ()
  (multiple-value-bind (b1 d1) (drogen:emit-native-source *native-test-mem-ir*)
    (native-test-check "mem emit clean" (null d1) "diags: ~S" d1)
    (multiple-value-bind (b2 d2) (drogen:emit-native-source *native-test-mem-ir*)
      (native-test-check "mem emit 2 clean" (null d2))
      (native-test-bytes-equal "mem elf64 byte-identical" b1 b2)
      (multiple-value-bind (parsed err) (drogen:elf64-read-object b1)
        (native-test-check "mem self-read ok" (null err) "err: ~A" err)
        (let ((syms (mapcar #'drogen:elf64-parsed-symbol-name
                            (drogen:elf64-parsed-symbols parsed))))
          (native-test-check "mem declares gcounter global"
                             (member "drg_g_gcounter" syms :test #'string=))
          (native-test-check "mem declares drg_mem_base"
                             (member "drg_mem_base" syms :test #'string=))
          (native-test-check "mem declares drg_mem_size"
                             (member "drg_mem_size" syms :test #'string=))))))
  ;; Metered build emits __drg_fuel symbol in .data
  (multiple-value-bind (b1 d1) (drogen:emit-native-source *native-test-scalar-ir* :max-fuel 42)
    (native-test-check "fuel emit clean" (null d1) "diags: ~S" d1)
    (multiple-value-bind (b2 d2) (drogen:emit-native-source *native-test-scalar-ir* :max-fuel 42)
      (native-test-check "fuel emit 2 clean" (null d2))
      (native-test-bytes-equal "fuel elf64 byte-identical" b1 b2)
      (multiple-value-bind (parsed err) (drogen:elf64-read-object b1)
        (native-test-check "fuel self-read ok" (null err) "err: ~A" err)
        (native-test-check "fuel declares __drg_fuel"
                           (member "__drg_fuel"
                                   (mapcar #'drogen:elf64-parsed-symbol-name
                                           (drogen:elf64-parsed-symbols parsed))
                                   :test #'string=))))))

(defun test-native-indirect-calls ()
  (multiple-value-bind (b1 d1) (drogen:emit-native-source *native-test-indirect-ir*)
    (native-test-check "indirect emit clean" (null d1) "diags: ~S" d1)
    (multiple-value-bind (parsed err) (drogen:elf64-read-object b1)
      (native-test-check "indirect self-read ok" (null err) "err: ~A" err)
      (let ((syms (mapcar #'drogen:elf64-parsed-symbol-name
                          (drogen:elf64-parsed-symbols parsed))))
        (native-test-check "indirect emits drg_dispatch_0"
                           (member "drg_dispatch_0" syms :test #'string=))
        (native-test-check "indirect references drg_dispatch_0"
                           (some (lambda (r)
                                   (string= (drogen:elf64-parsed-reloc-symbol r)
                                            "drg_dispatch_0"))
                                 (drogen:elf64-parsed-text-relocs parsed)))))))

(defun test-native-refusal-parity ()
  ;; 1. Checker rejection yields zero bytes and diagnostic
  (let ((bad "(ir-module bad (version \"0.1\") (imports) (globals) (types)
                (fns (ir-fn f (params (x i32)) (ret i32) (effects pure) (locals)
                       (body (return bogus))))
                (exports (f)))"))
    (multiple-value-bind (bytes diags) (drogen:emit-native-source bad)
      (native-test-check "checker reject yields nil bytes" (null bytes))
      (native-test-check "checker reject yields diagnostics" (not (null diags)))))
  ;; 2. Unsupported runtime call (print-i32) yields DRG-E4001 and zero bytes
  (let ((io-mod "(ir-module unsupported-io (version \"0.1\") (imports) (globals) (types)
                   (fns (ir-fn f (params (x i32)) (ret i32) (effects io) (locals)
                          (body (print-i32 x) (return x))))
                   (exports (f (capability io))))"))
    (multiple-value-bind (bytes diags) (drogen:emit-native-source io-mod)
      (native-test-check "unsupported io yields nil bytes" (null bytes))
      (native-test-check "unsupported io yields DRG-E4001"
                         (native-test-has-code diags "DRG-E4001")
                         "got diags: ~S" (mapcar #'drogen:diagnostic-code diags))))
  ;; 3. Unsupported conversion (f64.to-i32-trunc-s) yields DRG-E4001 and zero bytes
  (let ((conv-mod "(ir-module unsupported-conv (version \"0.1\") (imports) (globals) (types)
                     (fns (ir-fn f (params (x f64)) (ret i32) (effects panic) (locals)
                            (body (return (f64.to-i32-trunc-s x)))))
                     (exports (f)))"))
    (multiple-value-bind (bytes diags) (drogen:emit-native-source conv-mod)
      (native-test-check "unsupported conv yields nil bytes" (null bytes))
      (native-test-check "unsupported conv yields DRG-E4001"
                         (native-test-has-code diags "DRG-E4001")
                         "got diags: ~S" (mapcar #'drogen:diagnostic-code diags)))))

(defun test-native-cli-targets ()
  (let* ((root (asdf:system-source-directory "drogen"))
         (math (namestring (merge-pathnames "examples/math_utils.drg" root)))
         (out-native (namestring (merge-pathnames "drogen-test-math-native.o" (uiop:temporary-directory))))
         (out-elf64 (namestring (merge-pathnames "drogen-test-math-elf64.o" (uiop:temporary-directory)))))
    (unwind-protect
         (let ((e1 (make-string-output-stream))
               (o1 (make-string-output-stream))
               (e2 (make-string-output-stream))
               (o2 (make-string-output-stream)))
           (let ((c1 (drogen:cli-run (list "build" math "--target" "native" "-o" out-native "--no-cache")
                                     :out o1 :err e1))
                 (c2 (drogen:cli-run (list "build" math "--target" "elf64" "-o" out-elf64 "--no-cache")
                                     :out o2 :err e2)))
             (native-test-equal "cli build --target native exit 0" 0 c1)
             (native-test-equal "cli build --target elf64 exit 0" 0 c2)
             (let ((b1 (drogen::cache-read-bytes out-native))
                   (b2 (drogen::cache-read-bytes out-elf64)))
               (native-test-check "cli native and elf64 non-empty" (and b1 (> (length b1) 64)))
               (native-test-bytes-equal "cli --target native equals --target elf64" b1 b2)
               (multiple-value-bind (parsed err) (drogen:elf64-read-object b1)
                 (native-test-check "cli elf64 self-read ok" (null err) "err: ~A" err)
                 (let ((syms (mapcar #'drogen:elf64-parsed-symbol-name
                                     (drogen:elf64-parsed-symbols parsed))))
                   (native-test-check "cli math_utils defines drg_fn_square"
                                      (member "drg_fn_square" syms :test #'string=))
                   (native-test-check "cli math_utils defines drg_fn_clamp_x002dpositive"
                                      (member "drg_fn_clamp_x002dpositive" syms :test #'string=))
                   (native-test-check "cli math_utils defines drg_fn_sum_x002dof_x002dsquares"
                                      (member "drg_fn_sum_x002dof_x002dsquares" syms :test #'string=)))))))
      (ignore-errors (delete-file out-native))
      (ignore-errors (delete-file out-elf64)))))

(defun test-native-epilogue-jump ()
  ;; Verify both then-arm and final jmp (E9) in clamp-positive target the single epilogue (pop rbp; ret).
  (let* ((root (asdf:system-source-directory "drogen"))
         (math-src (uiop:read-file-string (merge-pathnames "examples/math_utils.drg" root)))
         (ir (nth-value 1 (drogen::cli-lower-surface math-src "examples/math_utils.drg")))
         (bytes (drogen:emit-native-module ir)))
    (multiple-value-bind (parsed err) (drogen:elf64-read-object bytes)
      (native-test-check "math_utils epilogue check self-read" (null err) "err: ~A" err)
      (let* ((txt (find ".text" (drogen:elf64-parsed-sections parsed)
                        :key #'drogen:elf64-parsed-section-name :test #'string=))
             (txt-off (drogen::elf64-parsed-section-offset txt))
             (clamp (find "drg_fn_clamp_x002dpositive" (drogen:elf64-parsed-symbols parsed)
                          :key #'drogen:elf64-parsed-symbol-name :test #'string=))
             (base (+ txt-off (drogen::elf64-parsed-symbol-value clamp)))
             (size (drogen::elf64-parsed-symbol-size clamp))
             (epi (- size 2)))
        (native-test-check "clamp ends with pop rbp; ret"
                           (and (= (aref bytes (+ base epi)) #x5D)
                                (= (aref bytes (+ base epi 1)) #xC3)))
        (dolist (jmp-pos (list (- size 19) (- epi 5)))
          (let* ((op (aref bytes (+ base jmp-pos)))
                 (rel (drogen::elf-get-u32 bytes (+ base jmp-pos 1)))
                 (srel (if (>= rel #x80000000) (- rel #x100000000) rel))
                 (target (+ jmp-pos 5 srel)))
            (native-test-equal "clamp jmp opcode is E9" #xE9 op)
            (native-test-equal "clamp jmp targets epilogue" epi target)))))))

(defun test-native-arg-in-no-aliasing ()
  ;; Verify 2-arg leaf functions snapshot rdi/rsi to stack before assigning vregs
  ;; (regression test: mov esi, edi must not clobber incoming rsi before reading arg1).
  (multiple-value-bind (bytes diags) (drogen:emit-native-source *native-test-scalar-ir*)
    (native-test-check "arg-in emit clean" (null diags) "diags: ~S" diags)
    (multiple-value-bind (parsed err) (drogen:elf64-read-object bytes)
      (native-test-check "arg-in self-read ok" (null err) "err: ~A" err)
      (let* ((txt (find ".text" (drogen:elf64-parsed-sections parsed)
                        :key #'drogen:elf64-parsed-section-name :test #'string=))
             (sym (find "drg_fn_add2" (drogen:elf64-parsed-symbols parsed)
                        :key #'drogen:elf64-parsed-symbol-name :test #'string=))
             (off (+ (drogen::elf64-parsed-section-offset txt)
                     (drogen::elf64-parsed-symbol-value sym))))
        ;; After push rbp (55) + mov rbp, rsp (48 89 E5), must emit sub rsp, 16 (48 83 EC 10)
        ;; and save rdi (48 89 BC 24 00 00 00 00) + rsi (48 89 B4 24 08 00 00 00).
        (native-test-equal "add2 stages args via sub rsp, 16"
                           '(#x55 #x48 #x89 #xE5 #x48 #x83 #xEC #x10)
                           (loop for i from 0 below 8 collect (aref bytes (+ off i))))
        (native-test-equal "add2 snapshots rdi then rsi"
                           '(#x48 #x89 #xBC #x24 #x00 #x00 #x00 #x00
                             #x48 #x89 #xB4 #x24 #x08 #x00 #x00 #x00)
                           (loop for i from 8 below 24 collect (aref bytes (+ off i))))))))

(defun run-native-codegen-tests ()
  "Run all direct native x86-64 ELF64 backend tests (#191)."
  (let ((*native-test-count* 0))
    (test-native-mir-determinism)
    (test-native-elf64-determinism-and-self-reader)
    (test-native-memory-globals-and-fuel)
    (test-native-indirect-calls)
    (test-native-refusal-parity)
    (test-native-cli-targets)
    (test-native-epilogue-jump)
    (test-native-arg-in-no-aliasing)
    *native-test-count*))
