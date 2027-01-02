;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Cleanroom System V AMD64 (x86-64) machine-code encoder (issue #191,
;;; docs/NATIVE_CODEGEN.md stages S2 and S5).
;;;
;;; Original pure Common Lisp encoder written directly from the published Intel 64 and
;;; AMD64 instruction set encoding rules (REX, ModRM, SIB, disp8/disp32, SSE scalar
;;; prefixes F3/F2/66). Zero external dependencies, zero FFI, zero assembler calls,
;;; zero uninitialized padding bytes.
;;;
;;; Produces deterministic byte vectors for .text, .rodata, .data, and .bss size, plus
;;; ordered symbol and relocation tables ready for the ELF64 object writer.

;;; -------------------------------------------------------------------------------------
;;; Output buffer and data structures
;;; -------------------------------------------------------------------------------------

(defstruct x64-buf
  (bytes (make-array 256 :element-type '(unsigned-byte 8)
                         :adjustable t :fill-pointer 0))
  (relocs '())
  (fixups '())
  (labels '()))

(defstruct x64-reloc
  (offset 0 :type integer)
  (symbol "" :type string)
  (type :pc32 :type symbol)
  (addend -4 :type integer))

(defstruct x64-sym
  (name "" :type string)
  (section :text :type symbol)
  (binding :global :type symbol)
  (sym-type :notype :type symbol)
  (offset 0 :type integer)
  (size 0 :type integer))

(defstruct x64-object-input
  (text (make-array 0 :element-type '(unsigned-byte 8)))
  (rodata (make-array 0 :element-type '(unsigned-byte 8)))
  (data (make-array 0 :element-type '(unsigned-byte 8)))
  (bss-size 0 :type integer)
  (symbols '())
  (text-relocs '()))

(defun x64-pos (buf)
  (fill-pointer (x64-buf-bytes buf)))

(defun x64-u8 (buf byte)
  (vector-push-extend (logand byte #xFF) (x64-buf-bytes buf)))

(defun x64-bytes (buf &rest bytes)
  (dolist (b bytes) (x64-u8 buf b)))

(defun x64-u32 (buf val)
  (let ((v (ldb (byte 32 0) val)))
    (x64-u8 buf (ldb (byte 8 0) v))
    (x64-u8 buf (ldb (byte 8 8) v))
    (x64-u8 buf (ldb (byte 8 16) v))
    (x64-u8 buf (ldb (byte 8 24) v))))

(defun x64-u64 (buf val)
  (let ((v (ldb (byte 64 0) val)))
    (x64-u32 buf (ldb (byte 32 0) v))
    (x64-u32 buf (ldb (byte 32 32) v))))

(defun x64-patch-i32 (buf offset val)
  (let ((v (ldb (byte 32 0) val))
        (arr (x64-buf-bytes buf)))
    (setf (aref arr offset)       (ldb (byte 8 0) v)
          (aref arr (+ offset 1)) (ldb (byte 8 8) v)
          (aref arr (+ offset 2)) (ldb (byte 8 16) v)
          (aref arr (+ offset 3)) (ldb (byte 8 24) v))))

(defun x64-align (buf align)
  "Zero-pad BUF to a multiple of ALIGN bytes."
  (loop while (/= (mod (x64-pos buf) align) 0)
        do (x64-u8 buf 0)))

(defun x64-vec-copy (vec)
  "Copy adjustable byte vector VEC into a simple-array (unsigned-byte 8)."
  (let* ((n (length vec))
         (out (make-array n :element-type '(unsigned-byte 8) :initial-element 0)))
    (replace out vec)
    out))

(defun x64-append-vec (buf vec)
  (dotimes (i (length vec))
    (x64-u8 buf (aref vec i))))

(defun x64-append-cstr (buf text)
  "Append UTF-8-safe ASCII/bytes C string TEXT followed by a NUL byte."
  (loop for ch across text
        do (x64-u8 buf (logand (char-code ch) #xFF)))
  (x64-u8 buf 0))

;;; -------------------------------------------------------------------------------------
;;; Hardware register numbers and encoding helpers
;;; -------------------------------------------------------------------------------------

(defparameter *x64-gpr-ids*
  '((:rax . 0) (:rcx . 1) (:rdx . 2) (:rbx . 3)
    (:rsp . 4) (:rbp . 5) (:rsi . 6) (:rdi . 7)
    (:r8 . 8)  (:r9 . 9)  (:r10 . 10) (:r11 . 11)
    (:r12 . 12) (:r13 . 13) (:r14 . 14) (:r15 . 15)))

(defparameter *x64-xmm-ids*
  '((:xmm0 . 0) (:xmm1 . 1) (:xmm2 . 2) (:xmm3 . 3)
    (:xmm4 . 4) (:xmm5 . 5) (:xmm6 . 6) (:xmm7 . 7)
    (:xmm8 . 8) (:xmm9 . 9) (:xmm10 . 10) (:xmm11 . 11)
    (:xmm12 . 12) (:xmm13 . 13) (:xmm14 . 14) (:xmm15 . 15)))

(defparameter *x64-arg-int-regs* '(:rdi :rsi :rdx :rcx :r8 :r9))
(defparameter *x64-arg-flt-regs* '(:xmm0 :xmm1 :xmm2 :xmm3 :xmm4 :xmm5 :xmm6 :xmm7))

(defun x64-gpr (kw)
  (let ((e (assoc kw *x64-gpr-ids*)))
    (if e (cdr e) (error "unknown GPR ~S" kw))))

(defun x64-xmm (kw)
  (let ((e (assoc kw *x64-xmm-ids*)))
    (if e (cdr e) (error "unknown XMM ~S" kw))))

(defun x64-rex-byte (w r x b)
  (logior #x40
          (if w 8 0)
          (if (and r (plusp r)) 4 0)
          (if (and x (plusp x)) 2 0)
          (if (and b (plusp b)) 1 0)))

(defun x64-emit-rex (buf w r x b &key force)
  (let ((rex (x64-rex-byte w r x b)))
    (when (or force (/= rex #x40))
      (x64-u8 buf rex))))

(defun x64-modrm (mod reg rm)
  (logior (ash (logand mod 3) 6)
          (ash (logand reg 7) 3)
          (logand rm 7)))

(defun x64-sib (scale index base)
  (logior (ash (logand scale 3) 6)
          (ash (logand index 7) 3)
          (logand base 7)))

(defun x64-emit-modrm-rbp (buf reg disp)
  "Emit ModRM + disp8/disp32 addressing [rbp + disp]."
  (if (and (>= disp -128) (<= disp 127))
      (progn
        (x64-u8 buf (x64-modrm 1 reg 5))
        (x64-u8 buf (ldb (byte 8 0) disp)))
      (progn
        (x64-u8 buf (x64-modrm 2 reg 5))
        (x64-u32 buf disp))))

(defun x64-emit-modrm-rsp (buf reg disp)
  "Emit ModRM + SIB + disp32 addressing [rsp + disp]."
  (x64-u8 buf (x64-modrm 2 reg 4))
  (x64-u8 buf (x64-sib 0 4 4))
  (x64-u32 buf disp))

(defun x64-reloc-here (buf sym type &optional (addend -4))
  (push (make-x64-reloc :offset (x64-pos buf) :symbol sym :type type :addend addend)
        (x64-buf-relocs buf))
  (x64-u32 buf 0))

;;; -------------------------------------------------------------------------------------
;;; Core instruction emitters
;;; -------------------------------------------------------------------------------------

(defun x64-mov-r64-imm64 (buf dst val)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf t 0 0 (ash d -3))
    (x64-u8 buf (+ #xB8 (logand d 7)))
    (x64-u64 buf val)))

(defun x64-mov-r32-imm32 (buf dst val)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf nil 0 0 (ash d -3))
    (x64-u8 buf (+ #xB8 (logand d 7)))
    (x64-u32 buf val)))

(defun x64-mov-r64-r64 (buf dst src)
  (let ((d (x64-gpr dst))
        (s (x64-gpr src)))
    (unless (= d s)
      (x64-emit-rex buf t (ash s -3) 0 (ash d -3))
      (x64-u8 buf #x89)
      (x64-u8 buf (x64-modrm 3 s d)))))

(defun x64-mov-r32-r32 (buf dst src)
  (let ((d (x64-gpr dst))
        (s (x64-gpr src)))
    ;; Always emit even if d=s when zero-extending upper 32 bits matters.
    (x64-emit-rex buf nil (ash s -3) 0 (ash d -3))
    (x64-u8 buf #x89)
    (x64-u8 buf (x64-modrm 3 s d))))

(defun x64-store-rbp-r64 (buf disp src)
  (let ((s (x64-gpr src)))
    (x64-emit-rex buf t (ash s -3) 0 0)
    (x64-u8 buf #x89)
    (x64-emit-modrm-rbp buf s disp)))

(defun x64-load-r64-rbp (buf dst disp)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf t (ash d -3) 0 0)
    (x64-u8 buf #x8B)
    (x64-emit-modrm-rbp buf d disp)))

(defun x64-store-rsp-r64 (buf disp src)
  (let ((s (x64-gpr src)))
    (x64-emit-rex buf t (ash s -3) 0 0)
    (x64-u8 buf #x89)
    (x64-emit-modrm-rsp buf s disp)))

(defun x64-load-r64-rsp (buf dst disp)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf t (ash d -3) 0 0)
    (x64-u8 buf #x8B)
    (x64-emit-modrm-rsp buf d disp)))

(defun x64-movs-xmm-xmm (buf dst src double-p)
  (let ((d (x64-xmm dst))
        (s (x64-xmm src)))
    (unless (= d s)
      (x64-u8 buf (if double-p #xF2 #xF3))
      (x64-emit-rex buf nil (ash d -3) 0 (ash s -3))
      (x64-bytes buf #x0F #x10)
      (x64-u8 buf (x64-modrm 3 d s)))))

(defun x64-load-xmm-rbp (buf dst disp double-p)
  (let ((d (x64-xmm dst)))
    (x64-u8 buf (if double-p #xF2 #xF3))
    (x64-emit-rex buf nil (ash d -3) 0 0)
    (x64-bytes buf #x0F #x10)
    (x64-emit-modrm-rbp buf d disp)))

(defun x64-store-rbp-xmm (buf disp src double-p)
  (let ((s (x64-xmm src)))
    (x64-u8 buf (if double-p #xF2 #xF3))
    (x64-emit-rex buf nil (ash s -3) 0 0)
    (x64-bytes buf #x0F #x11)
    (x64-emit-modrm-rbp buf s disp)))

(defun x64-load-xmm-rsp (buf dst disp double-p)
  (let ((d (x64-xmm dst)))
    (x64-u8 buf (if double-p #xF2 #xF3))
    (x64-emit-rex buf nil (ash d -3) 0 0)
    (x64-bytes buf #x0F #x10)
    (x64-emit-modrm-rsp buf d disp)))

(defun x64-store-rsp-xmm (buf disp src double-p)
  (let ((s (x64-xmm src)))
    (x64-u8 buf (if double-p #xF2 #xF3))
    (x64-emit-rex buf nil (ash s -3) 0 0)
    (x64-bytes buf #x0F #x11)
    (x64-emit-modrm-rsp buf s disp)))

(defun x64-movd-xmm-r32 (buf dst src)
  (let ((d (x64-xmm dst))
        (s (x64-gpr src)))
    (x64-u8 buf #x66)
    (x64-emit-rex buf nil (ash d -3) 0 (ash s -3))
    (x64-bytes buf #x0F #x6E)
    (x64-u8 buf (x64-modrm 3 d s))))

(defun x64-movq-xmm-r64 (buf dst src)
  (let ((d (x64-xmm dst))
        (s (x64-gpr src)))
    (x64-u8 buf #x66)
    (x64-emit-rex buf t (ash d -3) 0 (ash s -3))
    (x64-bytes buf #x0F #x6E)
    (x64-u8 buf (x64-modrm 3 d s))))

(defun x64-push (buf reg)
  (let ((r (x64-gpr reg)))
    (x64-emit-rex buf nil 0 0 (ash r -3))
    (x64-u8 buf (+ #x50 (logand r 7)))))

(defun x64-pop (buf reg)
  (let ((r (x64-gpr reg)))
    (x64-emit-rex buf nil 0 0 (ash r -3))
    (x64-u8 buf (+ #x58 (logand r 7)))))

(defun x64-sub-rsp (buf n)
  (when (plusp n)
    (if (<= n 127)
        (x64-bytes buf #x48 #x83 #xEC n)
        (progn
          (x64-bytes buf #x48 #x81 #xEC)
          (x64-u32 buf n)))))

(defun x64-add-rsp (buf n)
  (when (plusp n)
    (if (<= n 127)
        (x64-bytes buf #x48 #x83 #xC4 n)
        (progn
          (x64-bytes buf #x48 #x81 #xC4)
          (x64-u32 buf n)))))

(defun x64-lea-rip (buf dst sym)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf t (ash d -3) 0 0)
    (x64-u8 buf #x8D)
    (x64-u8 buf (x64-modrm 0 d 5))
    (x64-reloc-here buf sym :pc32 -4)))

(defun x64-mov-r64-rip (buf dst sym)
  (let ((d (x64-gpr dst)))
    (x64-emit-rex buf t (ash d -3) 0 0)
    (x64-u8 buf #x8B)
    (x64-u8 buf (x64-modrm 0 d 5))
    (x64-reloc-here buf sym :pc32 -4)))

(defun x64-cmp-r64-rip (buf reg sym)
  (let ((r (x64-gpr reg)))
    (x64-emit-rex buf t (ash r -3) 0 0)
    (x64-u8 buf #x3B)
    (x64-u8 buf (x64-modrm 0 r 5))
    (x64-reloc-here buf sym :pc32 -4)))

(defun x64-call-sym (buf sym)
  (x64-u8 buf #xE8)
  (x64-reloc-here buf sym :plt32 -4))

(defun x64-jmp-sym (buf sym reloc-type)
  (x64-u8 buf #xE9)
  (x64-reloc-here buf sym reloc-type -4))

(defun x64-jcc-sym (buf cond-op sym)
  "Emit 0F <cond-op> rel32 targeting an external/module symbol via PC32."
  (x64-bytes buf #x0F cond-op)
  (x64-reloc-here buf sym :pc32 -4))

;;; Local label fixups (within a single function or stub)

(defun x64-define-label (buf label)
  (push (cons label (x64-pos buf)) (x64-buf-labels buf)))

(defun x64-jmp-label (buf label)
  (x64-u8 buf #xE9)
  (push (cons (x64-pos buf) label) (x64-buf-fixups buf))
  (x64-u32 buf 0))

(defun x64-jcc-label (buf cond-op label)
  (x64-bytes buf #x0F cond-op)
  (push (cons (x64-pos buf) label) (x64-buf-fixups buf))
  (x64-u32 buf 0))

(defun x64-resolve-fixups (buf)
  (dolist (fx (x64-buf-fixups buf))
    (let* ((patch-pos (car fx))
           (label (cdr fx))
           (target (cdr (assoc label (x64-buf-labels buf) :test #'equal))))
      (unless target
        (error "x86-64: unresolved local label ~S" label))
      (x64-patch-i32 buf patch-pos (- target (+ patch-pos 4)))))
  (setf (x64-buf-fixups buf) nil
        (x64-buf-labels buf) nil))

;;; -------------------------------------------------------------------------------------
;;; Virtual register load/store helpers using allocated locations
;;; -------------------------------------------------------------------------------------

(defvar *x64-regalloc* nil)

(defun x64-vreg-loc (vreg)
  (let ((e (assoc vreg *x64-regalloc*)))
    (if e (cdr e) (error "x86-64: missing regalloc for v~D" vreg))))

(defun x64-load-int (buf dst-gpr vreg &optional (width 64))
  (let ((loc (x64-vreg-loc vreg)))
    (if (eq (first loc) :reg)
        (if (= width 32)
            (x64-mov-r32-r32 buf dst-gpr (second loc))
            (x64-mov-r64-r64 buf dst-gpr (second loc)))
        (progn
          (x64-load-r64-rbp buf dst-gpr (second loc))
          (when (= width 32)
            (x64-mov-r32-r32 buf dst-gpr dst-gpr))))))

(defun x64-store-int (buf vreg src-gpr &optional (width 64))
  (let ((loc (x64-vreg-loc vreg)))
    (if (eq (first loc) :reg)
        (if (= width 32)
            (x64-mov-r32-r32 buf (second loc) src-gpr)
            (x64-mov-r64-r64 buf (second loc) src-gpr))
        (progn
          (when (= width 32)
            ;; Ensure upper 32 bits are clean in the spill slot.
            (x64-mov-r32-r32 buf src-gpr src-gpr))
          (x64-store-rbp-r64 buf (second loc) src-gpr)))))

(defun x64-load-flt (buf dst-xmm vreg double-p)
  (let ((loc (x64-vreg-loc vreg)))
    (if (eq (first loc) :reg)
        (x64-movs-xmm-xmm buf dst-xmm (second loc) double-p)
        (x64-load-xmm-rbp buf dst-xmm (second loc) double-p))))

(defun x64-store-flt (buf vreg src-xmm double-p)
  (let ((loc (x64-vreg-loc vreg)))
    (if (eq (first loc) :reg)
        (x64-movs-xmm-xmm buf (second loc) src-xmm double-p)
        (x64-store-rbp-xmm buf (second loc) src-xmm double-p))))

;;; -------------------------------------------------------------------------------------
;;; Per-instruction encoding
;;; -------------------------------------------------------------------------------------

(defun x64-vreg-class (mfn vreg)
  (let ((e (assoc vreg (mir-fn-vreg-classes mfn))))
    (if e (cadr e) :int)))

(defun x64-vreg-width (mfn vreg)
  (let ((e (assoc vreg (mir-fn-vreg-classes mfn))))
    (if e (cddr e) 32)))

(defun x64-setcc-opcode (mir-op signedness)
  (case mir-op
    (:cmp-eq #x94)
    (:cmp-ne #x95)
    (:cmp-lt (if (eq signedness :unsigned) #x92 #x9C))
    (:cmp-le (if (eq signedness :unsigned) #x96 #x9E))
    (:cmp-gt (if (eq signedness :unsigned) #x97 #x9F))
    (:cmp-ge (if (eq signedness :unsigned) #x93 #x9D))
    (t (error "x86-64: unknown comparison ~S" mir-op))))

(defun x64-emit-call-sequence (buf mfn arg-vregs arg-types dst ret-type target-kind target)
  "Stage call arguments onto stack (zero aliasing), align rsp to 16, call, restore rsp."
  (declare (ignore target-kind))
  (let* ((int-args '())
         (flt-args '())
         (stack-args '()))
    (loop for av in arg-vregs
          for at in arg-types
          for cls = (or (mir-type-class at) (x64-vreg-class mfn av))
          do (cond
               ((eq cls :float)
                (if (< (length flt-args) 8)
                    (push (list av at (length flt-args)) flt-args)
                    (push (list av at :float) stack-args)))
               (t
                (if (< (length int-args) 6)
                    (push (list av at (length int-args)) int-args)
                    (push (list av at :int) stack-args)))))
    (setf int-args (nreverse int-args)
          flt-args (nreverse flt-args)
          stack-args (nreverse stack-args))
    ;; Layout: [stack args at rsp+0..] [reg save staging above stack args]
    (let* ((n-stack (length stack-args))
           (n-reg (+ (length int-args) (length flt-args)))
           (stack-raw (* 8 n-stack))
           ;; Keep rsp 16-byte aligned at call site: stack-bytes must be multiple of 16.
           (stack-bytes (if (oddp n-stack) (+ stack-raw 8) stack-raw))
           (stage-bytes (if (oddp n-reg) (* 8 (1+ n-reg)) (* 8 n-reg)))
           (int-base stack-bytes)
           (flt-base (+ stack-bytes (* 8 (length int-args)))))
      ;; Allocate stack args + staging space.
      (when (plusp (+ stack-bytes stage-bytes))
        (x64-sub-rsp buf (+ stack-bytes stage-bytes)))
      ;; Materialize stack args first (reading from rbp/regs, writing to rsp+8*i).
      (loop for entry in stack-args
            for i from 0
            do (let ((av (first entry))
                     (at (second entry))
                     (cls (third entry)))
                 (if (eq cls :float)
                     (let ((dp (string= at "f64")))
                       (x64-load-flt buf :xmm14 av dp)
                       (x64-store-rsp-xmm buf (* 8 i) :xmm14 dp))
                     (progn
                       (x64-load-int buf :rax av (mir-type-width at))
                       (x64-store-rsp-r64 buf (* 8 i) :rax)))))
      ;; Materialize register args into staging area (zero aliasing!).
      (dolist (entry int-args)
        (let ((av (first entry))
              (at (second entry))
              (idx (third entry)))
          (x64-load-int buf :rax av (mir-type-width at))
          (x64-store-rsp-r64 buf (+ int-base (* 8 idx)) :rax)))
      (dolist (entry flt-args)
        (let* ((av (first entry))
               (at (second entry))
               (idx (third entry))
               (dp (string= at "f64")))
          (x64-load-flt buf :xmm14 av dp)
          (x64-store-rsp-xmm buf (+ flt-base (* 8 idx)) :xmm14 dp)))
      ;; Load register args from staging into ABI registers.
      (dolist (entry int-args)
        (let ((idx (third entry)))
          (x64-load-r64-rsp buf (nth idx *x64-arg-int-regs*) (+ int-base (* 8 idx)))))
      (dolist (entry flt-args)
        (let* ((at (second entry))
               (idx (third entry))
               (dp (string= at "f64")))
          (x64-load-xmm-rsp buf (nth idx *x64-arg-flt-regs*) (+ flt-base (* 8 idx)) dp)))
      ;; Drop staging area so rsp points directly at stack args (still 16-byte aligned).
      (when (plusp stage-bytes)
        (x64-add-rsp buf stage-bytes))
      ;; Emit call (for indirect, slot is already in r11d which staging never touches).
      (x64-call-sym buf target)
      ;; Restore outgoing stack args space.
      (when (plusp stack-bytes)
        (x64-add-rsp buf stack-bytes))
      ;; Store return value if non-unit.
      (when dst
        (let ((rcls (mir-type-class ret-type)))
          (if (eq rcls :float)
              (x64-store-flt buf dst :xmm0 (string= ret-type "f64"))
              (x64-store-int buf dst :rax (mir-type-width ret-type))))))))

(defun x64-emit-inst (buf mfn inst trap-sym)
  (let* ((op (mir-inst-opcode inst))
         (w (mir-inst-width inst))
         (s (mir-inst-signedness inst))
         (dst (mir-inst-dst inst))
         (ops (mir-inst-operands inst))
         (meta (mir-inst-meta inst))
         (id (mir-inst-id inst)))
    (case op
      (:nop (x64-u8 buf #x90))

      (:arg-in
       (let* ((src (first ops))
              (kind (first src))
              (idx (second src)))
         (case kind
           (:abi-int
            (x64-store-int buf dst (nth idx *x64-arg-int-regs*) w))
           (:abi-flt
            (x64-store-flt buf dst (nth idx *x64-arg-flt-regs*) (= w 64)))
           (:abi-stack
            (let ((disp (+ 16 (* 8 idx))))
              (if (eq (x64-vreg-class mfn dst) :float)
                  (progn
                    (x64-load-xmm-rbp buf :xmm14 disp (= w 64))
                    (x64-store-flt buf dst :xmm14 (= w 64)))
                  (progn
                    (x64-load-r64-rbp buf :rax disp)
                    (x64-store-int buf dst :rax w)))))
           (t (native-fail (mir-inst-span inst) (format nil "arg-in ~S" src))))))

      (:const-int
       (let ((val (second (first ops))))
         (if (= w 64)
             (x64-mov-r64-imm64 buf :rax val)
             (x64-mov-r32-imm32 buf :rax val))
         (x64-store-int buf dst :rax w)))

      (:const-float
       (let ((bits (second (first ops))))
         (if (= w 64)
             (progn
               (x64-mov-r64-imm64 buf :rax bits)
               (x64-movq-xmm-r64 buf :xmm14 :rax)
               (x64-store-flt buf dst :xmm14 t))
             (progn
               (x64-mov-r32-imm32 buf :rax bits)
               (x64-movd-xmm-r32 buf :xmm14 :rax)
               (x64-store-flt buf dst :xmm14 nil)))))

      (:mov
       (let ((src (second (first ops))))
         (if (eq (x64-vreg-class mfn dst) :float)
             (let ((dp (= w 64)))
               (x64-load-flt buf :xmm14 src dp)
               (x64-store-flt buf dst :xmm14 dp))
             (progn
               (x64-load-int buf :rax src w)
               (x64-store-int buf dst :rax w)))))

      (:add
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64)
           (x64-bytes buf #x48 #x01 #xC8)  ; add rax, rcx
           (x64-bytes buf #x01 #xC8))      ; add eax, ecx
       (x64-store-int buf dst :rax w))

      (:sub
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64)
           (x64-bytes buf #x48 #x29 #xC8)  ; sub rax, rcx
           (x64-bytes buf #x29 #xC8))      ; sub eax, ecx
       (x64-store-int buf dst :rax w))

      (:mul
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64)
           (x64-bytes buf #x48 #x0F #xAF #xC1) ; imul rax, rcx
           (x64-bytes buf #x0F #xAF #xC1))     ; imul eax, ecx
       (x64-store-int buf dst :rax w))

      ((:div-s :rem-s)
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (let ((do-lbl (list :div-do id))
             (done-lbl (list :div-done id)))
         (if (= w 64)
             (progn
               ;; Guard divisor == 0
               (x64-bytes buf #x48 #x85 #xC9)       ; test rcx, rcx
               (x64-jcc-sym buf #x84 trap-sym)       ; je trap_stub
               ;; Guard INT64_MIN / -1 (or % -1 -> 0)
               (x64-mov-r64-imm64 buf :r10 #x8000000000000000)
               (x64-bytes buf #x4C #x39 #xD0)       ; cmp rax, r10
               (x64-jcc-label buf #x85 do-lbl)      ; jne do
               (x64-bytes buf #x48 #x83 #xF9 #xFF)  ; cmp rcx, -1
               (if (eq op :div-s)
                   (x64-jcc-sym buf #x84 trap-sym)  ; je trap_stub
                   (progn
                     (x64-jcc-label buf #x85 do-lbl)
                     (x64-bytes buf #x48 #x31 #xC0) ; xor rax, rax
                     (x64-jmp-label buf done-lbl)))
               (x64-define-label buf do-lbl)
               (x64-bytes buf #x48 #x99)            ; cqo
               (x64-bytes buf #x48 #xF7 #xF9)       ; idiv rcx
               (when (eq op :rem-s)
                 (x64-bytes buf #x48 #x89 #xD0))    ; mov rax, rdx
               (x64-define-label buf done-lbl))
             (progn
               ;; Guard divisor == 0
               (x64-bytes buf #x85 #xC9)            ; test ecx, ecx
               (x64-jcc-sym buf #x84 trap-sym)      ; je trap_stub
               ;; Guard INT32_MIN / -1 (or % -1 -> 0)
               (x64-u8 buf #x3D)                    ; cmp eax, INT32_MIN
               (x64-u32 buf #x80000000)
               (x64-jcc-label buf #x85 do-lbl)      ; jne do
               (x64-bytes buf #x83 #xF9 #xFF)       ; cmp ecx, -1
               (if (eq op :div-s)
                   (x64-jcc-sym buf #x84 trap-sym)  ; je trap_stub
                   (progn
                     (x64-jcc-label buf #x85 do-lbl)
                     (x64-bytes buf #x31 #xC0)      ; xor eax, eax
                     (x64-jmp-label buf done-lbl)))
               (x64-define-label buf do-lbl)
               (x64-u8 buf #x99)                    ; cdq
               (x64-bytes buf #xF7 #xF9)            ; idiv ecx
               (when (eq op :rem-s)
                 (x64-bytes buf #x89 #xD0))         ; mov eax, edx
               (x64-define-label buf done-lbl))))
       (x64-store-int buf dst :rax w))

      ((:div-u :rem-u)
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64)
           (progn
             (x64-bytes buf #x48 #x85 #xC9)         ; test rcx, rcx
             (x64-jcc-sym buf #x84 trap-sym)        ; je trap_stub
             (x64-bytes buf #x31 #xD2)              ; xor edx, edx
             (x64-bytes buf #x48 #xF7 #xF1)         ; div rcx
             (when (eq op :rem-u)
               (x64-bytes buf #x48 #x89 #xD0)))     ; mov rax, rdx
           (progn
             (x64-bytes buf #x85 #xC9)              ; test ecx, ecx
             (x64-jcc-sym buf #x84 trap-sym)        ; je trap_stub
             (x64-bytes buf #x31 #xD2)              ; xor edx, edx
             (x64-bytes buf #xF7 #xF1)              ; div ecx
             (when (eq op :rem-u)
               (x64-bytes buf #x89 #xD0))))         ; mov eax, edx
       (x64-store-int buf dst :rax w))

      (:and
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64) (x64-bytes buf #x48 #x21 #xC8) (x64-bytes buf #x21 #xC8))
       (x64-store-int buf dst :rax w))

      (:or
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64) (x64-bytes buf #x48 #x09 #xC8) (x64-bytes buf #x09 #xC8))
       (x64-store-int buf dst :rax w))

      (:xor
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64) (x64-bytes buf #x48 #x31 #xC8) (x64-bytes buf #x31 #xC8))
       (x64-store-int buf dst :rax w))

      ((:shl :shr-s :shr-u)
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       ;; Mask shift count to width - 1 (Wasm wrapping shift semantics).
       (x64-bytes buf #x83 #xE1 (if (= w 64) #x3F #x1F)) ; and ecx, 63|31
       (let ((modrm (case op (:shl #xE0) (:shr-u #xE8) (:shr-s #xF8))))
         (if (= w 64)
             (x64-bytes buf #x48 #xD3 modrm)
             (x64-bytes buf #xD3 modrm)))
       (x64-store-int buf dst :rax w))

      ((:cmp-eq :cmp-ne :cmp-lt :cmp-le :cmp-gt :cmp-ge)
       (x64-load-int buf :rax (second (first ops)) w)
       (x64-load-int buf :rcx (second (second ops)) w)
       (if (= w 64)
           (x64-bytes buf #x48 #x39 #xC8)   ; cmp rax, rcx
           (x64-bytes buf #x39 #xC8))       ; cmp eax, ecx
       (x64-bytes buf #x0F (x64-setcc-opcode op s) #xC0)
       (x64-bytes buf #x0F #xB6 #xC0)       ; movzx eax, al
       (x64-store-int buf dst :rax 32))

      (:eqz
       (x64-load-int buf :rax (second (first ops)) w)
       (if (= w 64)
           (x64-bytes buf #x48 #x85 #xC0)   ; test rax, rax
           (x64-bytes buf #x85 #xC0))       ; test eax, eax
       (x64-bytes buf #x0F #x94 #xC0)       ; sete al
       (x64-bytes buf #x0F #xB6 #xC0)       ; movzx eax, al
       (x64-store-int buf dst :rax 32))

      ((:bool-and :bool-or :bool-xor)
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-load-int buf :rcx (second (second ops)) 32)
       (x64-bytes buf #x85 #xC0)            ; test eax, eax
       (x64-bytes buf #x0F #x95 #xC0)       ; setne al
       (x64-bytes buf #x85 #xC9)            ; test ecx, ecx
       (x64-bytes buf #x0F #x95 #xC1)       ; setne cl
       (case op
         (:bool-and (x64-bytes buf #x20 #xC8)) ; and al, cl
         (:bool-or  (x64-bytes buf #x08 #xC8)) ; or al, cl
         (:bool-xor (x64-bytes buf #x30 #xC8))) ; xor al, cl
       (x64-bytes buf #x0F #xB6 #xC0)       ; movzx eax, al
       (x64-store-int buf dst :rax 32))

      ;; Scalar IEEE-754 floating point (never FMA!)
      ((:fadd :fsub :fmul :fdiv)
       (let ((dp (= w 64))
             (opc (case op (:fadd #x58) (:fsub #x5C) (:fmul #x59) (:fdiv #x5E))))
         (x64-load-flt buf :xmm14 (second (first ops)) dp)
         (x64-load-flt buf :xmm15 (second (second ops)) dp)
         (x64-u8 buf (if dp #xF2 #xF3))
         (x64-bytes buf #x45 #x0F opc #xF6) ; op xmm14, xmm15 (R=1,B=1 -> 45, ModRM 3,6,7=F6)
         (x64-store-flt buf dst :xmm14 dp)))

      ((:fcmp-eq :fcmp-ne :fcmp-lt :fcmp-le :fcmp-gt :fcmp-ge)
       (let ((dp (= w 64))
             (swap (member op '(:fcmp-lt :fcmp-le) :test #'eq)))
         (if swap
             (progn
               (x64-load-flt buf :xmm15 (second (first ops)) dp)
               (x64-load-flt buf :xmm14 (second (second ops)) dp))
             (progn
               (x64-load-flt buf :xmm14 (second (first ops)) dp)
               (x64-load-flt buf :xmm15 (second (second ops)) dp)))
         (when dp (x64-u8 buf #x66))
         (x64-bytes buf #x45 #x0F #x2E #xF7) ; ucomis{s,d} xmm14, xmm15
         (case op
           (:fcmp-eq
            (x64-bytes buf #x0F #x94 #xC0)   ; sete al
            (x64-bytes buf #x0F #x9B #xC1)   ; setnp cl
            (x64-bytes buf #x20 #xC8))       ; and al, cl
           (:fcmp-ne
            (x64-bytes buf #x0F #x95 #xC0)   ; setne al
            (x64-bytes buf #x0F #x9A #xC1)   ; setp cl
            (x64-bytes buf #x08 #xC8))       ; or al, cl
           ((:fcmp-lt :fcmp-gt)
            (x64-bytes buf #x0F #x97 #xC0))  ; seta al (0 on NaN)
           ((:fcmp-le :fcmp-ge)
            (x64-bytes buf #x0F #x93 #xC0))) ; setae al (0 on NaN)
         (x64-bytes buf #x0F #xB6 #xC0)      ; movzx eax, al
         (x64-store-int buf dst :rax 32)))

      (:fneg
       (let ((dp (= w 64)))
         (x64-load-flt buf :xmm14 (second (first ops)) dp)
         (if dp
             (progn
               (x64-mov-r64-imm64 buf :rax #x8000000000000000)
               (x64-movq-xmm-r64 buf :xmm15 :rax)
               (x64-bytes buf #x66 #x45 #x0F #x57 #xF7)) ; xorpd xmm14, xmm15
             (progn
               (x64-mov-r32-imm32 buf :rax #x80000000)
               (x64-movd-xmm-r32 buf :xmm15 :rax)
               (x64-bytes buf #x45 #x0F #x57 #xF7)))     ; xorps xmm14, xmm15
         (x64-store-flt buf dst :xmm14 dp)))

      (:fabs
       (let ((dp (= w 64)))
         (x64-load-flt buf :xmm14 (second (first ops)) dp)
         (if dp
             (progn
               (x64-mov-r64-imm64 buf :rax #x7FFFFFFFFFFFFFFF)
               (x64-movq-xmm-r64 buf :xmm15 :rax)
               (x64-bytes buf #x66 #x45 #x0F #x54 #xF7)) ; andpd xmm14, xmm15
             (progn
               (x64-mov-r32-imm32 buf :rax #x7FFFFFFF)
               (x64-movd-xmm-r32 buf :xmm15 :rax)
               (x64-bytes buf #x45 #x0F #x54 #xF7)))     ; andps xmm14, xmm15
         (x64-store-flt buf dst :xmm14 dp)))

      ;; Conversions
      (:sext-32-64
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #x48 #x63 #xC0)       ; movsxd rax, eax
       (x64-store-int buf dst :rax 64))

      (:zext-32-64
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #x89 #xC0)            ; mov eax, eax (clears upper 32)
       (x64-store-int buf dst :rax 64))

      ((:trunc-64-32 :bitcast-32)
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-store-int buf dst :rax 32))

      (:bitcast-64
       (x64-load-int buf :rax (second (first ops)) 64)
       (x64-store-int buf dst :rax 64))

      (:i32-to-f32
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #xF3 #x44 #x0F #x2A #xF0) ; cvtsi2ss xmm14, eax
       (x64-store-flt buf dst :xmm14 nil))

      (:i32-to-f64
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #xF2 #x44 #x0F #x2A #xF0) ; cvtsi2sd xmm14, eax
       (x64-store-flt buf dst :xmm14 t))

      (:i64-to-f32
       (x64-load-int buf :rax (second (first ops)) 64)
       (x64-bytes buf #xF3 #x4C #x0F #x2A #xF0) ; cvtsi2ss xmm14, rax
       (x64-store-flt buf dst :xmm14 nil))

      (:i64-to-f64
       (x64-load-int buf :rax (second (first ops)) 64)
       (x64-bytes buf #xF2 #x4C #x0F #x2A #xF0) ; cvtsi2sd xmm14, rax
       (x64-store-flt buf dst :xmm14 t))

      (:f32-to-f64
       (x64-load-flt buf :xmm14 (second (first ops)) nil)
       (x64-bytes buf #xF3 #x45 #x0F #x5A #xF6) ; cvtss2sd xmm14, xmm14
       (x64-store-flt buf dst :xmm14 t))

      (:f64-to-f32
       (x64-load-flt buf :xmm14 (second (first ops)) t)
       (x64-bytes buf #xF2 #x45 #x0F #x5A #xF6) ; cvtsd2ss xmm14, xmm14
       (x64-store-flt buf dst :xmm14 nil))

      ;; Linear memory (bounds-checked against drg_mem_size and non-null drg_mem_base)
      (:mem-load
       (let ((bw (getf meta :byte-width))
             (vcls (getf meta :value-class)))
         (x64-load-int buf :rax (second (first ops)) 32) ; zero-extends i32 addr -> rax
         (x64-bytes buf #x4C #x8D #x50 bw)               ; lea r10, [rax + bw]
         (x64-cmp-r64-rip buf :r10 "drg_mem_size")
         (x64-jcc-sym buf #x87 trap-sym)                 ; ja trap_stub
         (x64-mov-r64-rip buf :r10 "drg_mem_base")
         (x64-bytes buf #x4D #x85 #xD2)                  ; test r10, r10
         (x64-jcc-sym buf #x84 trap-sym)                 ; jz trap_stub
         (cond
           ((eq vcls :float)
            (if (= bw 8)
                (progn
                  (x64-bytes buf #xF2 #x45 #x0F #x10 #x34 #x02) ; movsd xmm14, [r10+rax]
                  (x64-store-flt buf dst :xmm14 t))
                (progn
                  (x64-bytes buf #xF3 #x45 #x0F #x10 #x34 #x02) ; movss xmm14, [r10+rax]
                  (x64-store-flt buf dst :xmm14 nil))))
           ((= bw 1)
            (x64-bytes buf #x41 #x0F #xB6 #x04 #x02)            ; movzx eax, byte [r10+rax]
            (x64-store-int buf dst :rax 32))
           ((= bw 4)
            (x64-bytes buf #x41 #x8B #x04 #x02)                 ; mov eax, dword [r10+rax]
            (x64-store-int buf dst :rax 32))
           ((= bw 8)
            (x64-bytes buf #x49 #x8B #x04 #x02)                 ; mov rax, qword [r10+rax]
            (x64-store-int buf dst :rax 64)))))

      (:mem-store
       (let ((bw (getf meta :byte-width))
             (vcls (getf meta :value-class)))
         (x64-load-int buf :rax (second (first ops)) 32)
         (if (eq vcls :float)
             (x64-load-flt buf :xmm14 (second (second ops)) (= bw 8))
             (x64-load-int buf :rcx (second (second ops)) (if (= bw 8) 64 32)))
         (x64-bytes buf #x4C #x8D #x50 bw)               ; lea r10, [rax + bw]
         (x64-cmp-r64-rip buf :r10 "drg_mem_size")
         (x64-jcc-sym buf #x87 trap-sym)                 ; ja trap_stub
         (x64-mov-r64-rip buf :r10 "drg_mem_base")
         (x64-bytes buf #x4D #x85 #xD2)                  ; test r10, r10
         (x64-jcc-sym buf #x84 trap-sym)                 ; jz trap_stub
         (cond
           ((eq vcls :float)
            (if (= bw 8)
                (x64-bytes buf #xF2 #x45 #x0F #x11 #x34 #x02)   ; movsd [r10+rax], xmm14
                (x64-bytes buf #xF3 #x45 #x0F #x11 #x34 #x02))) ; movss [r10+rax], xmm14
           ((= bw 1)
            (x64-bytes buf #x41 #x88 #x0C #x02))                ; mov byte [r10+rax], cl
           ((= bw 4)
            (x64-bytes buf #x41 #x89 #x0C #x02))                ; mov dword [r10+rax], ecx
           ((= bw 8)
            (x64-bytes buf #x49 #x89 #x0C #x02)))))             ; mov qword [r10+rax], rcx

      ;; Globals
      (:global-get
       (let ((sym (second (first ops)))
             (flt-p (eq (x64-vreg-class mfn dst) :float)))
         (x64-lea-rip buf :r10 sym)
         (cond
           (flt-p
            (if (= w 64)
                (x64-bytes buf #xF2 #x45 #x0F #x10 #x32) ; movsd xmm14, [r10]
                (x64-bytes buf #xF3 #x45 #x0F #x10 #x32)) ; movss xmm14, [r10]
            (x64-store-flt buf dst :xmm14 (= w 64)))
           ((= w 64)
            (x64-bytes buf #x49 #x8B #x02)               ; mov rax, [r10]
            (x64-store-int buf dst :rax 64))
           (t
            (x64-bytes buf #x41 #x8B #x02)               ; mov eax, [r10]
            (x64-store-int buf dst :rax 32)))))

      (:global-set
       (let* ((sym (second (first ops)))
              (vv (second (second ops)))
              (flt-p (eq (x64-vreg-class mfn vv) :float)))
         (x64-lea-rip buf :r10 sym)
         (cond
           (flt-p
            (x64-load-flt buf :xmm14 vv (= w 64))
            (if (= w 64)
                (x64-bytes buf #xF2 #x45 #x0F #x11 #x32)  ; movsd [r10], xmm14
                (x64-bytes buf #xF3 #x45 #x0F #x11 #x32))) ; movss [r10], xmm14
           ((= w 64)
            (x64-load-int buf :rax vv 64)
            (x64-bytes buf #x49 #x89 #x02))               ; mov [r10], rax
           (t
            (x64-load-int buf :rax vv 32)
            (x64-bytes buf #x41 #x89 #x02)))))            ; mov [r10], eax

      ;; Deterministic fuel tick
      (:fuel-tick
       (let ((sym (second (first ops))))
         (x64-lea-rip buf :r10 sym)
         (x64-bytes buf #x49 #x83 #x2A #x01) ; sub qword ptr [r10], 1
         (x64-jcc-sym buf #x88 trap-sym)))  ; js trap_stub

      ;; Calls
      (:call
       (let ((sym (second (first ops)))
             (arg-vregs (mapcar #'second (rest ops))))
         (x64-emit-call-sequence buf mfn arg-vregs (getf meta :arg-types)
                                 dst (getf meta :ret-type) :direct sym)))

      (:call-indirect
       (let ((slot-vreg (second (first ops)))
             (arg-vregs (mapcar #'second (rest ops)))
             (disp-sym (getf meta :dispatch-sym)))
         (x64-load-int buf :r11 slot-vreg 32)
         (x64-emit-call-sequence buf mfn arg-vregs (getf meta :arg-types)
                                 dst (getf meta :ret-type) :indirect disp-sym)))

      ;; Control flow
      (:br-zero
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #x85 #xC0) ; test eax, eax
       (x64-jcc-label buf #x84 (list :blk (second (second ops)))))

      (:jmp
       (x64-jmp-label buf (list :blk (second (first ops)))))

      (:trap-if-nz
       (x64-load-int buf :rax (second (first ops)) 32)
       (x64-bytes buf #x85 #xC0) ; test eax, eax
       (x64-jcc-sym buf #x85 trap-sym))

      (:trap
       (x64-jmp-sym buf trap-sym :pc32))

      (:ret
       (when (and ops (not (eq (mir-fn-return-class mfn) :unit)))
         (let ((rv (second (first ops))))
           (if (eq (mir-fn-return-class mfn) :float)
               (x64-load-flt buf :xmm0 rv (= w 64))
               (x64-load-int buf :rax rv w))))
       (x64-jmp-label buf (list :blk (mir-fn-epilogue-label mfn))))

      (:epilogue-ret
       ;; Emitted explicitly at the end of x64-encode-fn.
       nil)

      (t
       (native-fail (mir-inst-span inst) (format nil "x86-64 opcode ~S" op))))))

;;; -------------------------------------------------------------------------------------
;;; Function, trap stub, and dispatch stub encoding
;;; -------------------------------------------------------------------------------------

(defun x64-emit-staged-arg-in (buf mfn arg-in-insts)
  "Copy all incoming ABI register and stack arguments into their allocated vregs
   via a temporary stack staging buffer so argument registers never alias each other."
  (when arg-in-insts
    (let* ((n (length arg-in-insts))
           (stage-bytes (if (oddp n) (* 8 (1+ n)) (* 8 n))))
      (x64-sub-rsp buf stage-bytes)
      ;; Phase 1: Snapshot every incoming ABI source into [rsp + 8*i].
      (loop for inst in arg-in-insts
            for i from 0
            for src = (first (mir-inst-operands inst))
            for kind = (first src)
            for idx = (second src)
            for w = (mir-inst-width inst)
            do (case kind
                 (:abi-int
                  (x64-store-rsp-r64 buf (* 8 i) (nth idx *x64-arg-int-regs*)))
                 (:abi-flt
                  (x64-store-rsp-xmm buf (* 8 i) (nth idx *x64-arg-flt-regs*) (= w 64)))
                 (:abi-stack
                  (let ((disp (+ 16 (* 8 idx))))
                    (if (eq (x64-vreg-class mfn (mir-inst-dst inst)) :float)
                        (progn
                          (x64-load-xmm-rbp buf :xmm14 disp (= w 64))
                          (x64-store-rsp-xmm buf (* 8 i) :xmm14 (= w 64)))
                        (progn
                          (x64-load-r64-rbp buf :rax disp)
                          (x64-store-rsp-r64 buf (* 8 i) :rax)))))
                 (t (native-fail (mir-inst-span inst) (format nil "arg-in ~S" src)))))
      ;; Phase 2: Load every snapshot into its allocated vreg destination.
      (loop for inst in arg-in-insts
            for i from 0
            for dst = (mir-inst-dst inst)
            for w = (mir-inst-width inst)
            do (if (eq (x64-vreg-class mfn dst) :float)
                   (progn
                     (x64-load-xmm-rsp buf :xmm14 (* 8 i) (= w 64))
                     (x64-store-flt buf dst :xmm14 (= w 64)))
                   (progn
                     (x64-load-r64-rsp buf :rax (* 8 i))
                     (x64-store-int buf dst :rax w))))
      (x64-add-rsp buf stage-bytes))))

(defun x64-encode-fn (buf mfn trap-sym)
  "Encode one MIR function MFN into BUF and return its x64-sym descriptor."
  (x64-align buf 16)
  (let* ((start (x64-pos buf))
         (fr (mir-fn-frame mfn))
         (callee (mir-frame-layout-callee-saved fr))
         (body-bytes (mir-frame-layout-body-bytes fr))
         (*x64-regalloc* (mir-fn-regalloc mfn)))
    ;; Prologue: single entry, saves only used callee-saved regs in ascending order.
    (x64-push buf :rbp)
    (x64-mov-r64-r64 buf :rbp :rsp)
    (dolist (reg callee)
      (x64-push buf reg))
    (x64-sub-rsp buf body-bytes)
    ;; Body blocks in declaration order (epilogue label is emitted at the single exit below).
    (dolist (blk (mir-fn-blocks mfn))
      (unless (= (mir-block-id blk) (mir-fn-epilogue-label mfn))
        (x64-define-label buf (list :blk (mir-block-id blk)))
        (let ((insts (mir-block-instructions blk))
              (arg-ins '()))
          (loop while (and insts (eq (mir-inst-opcode (first insts)) :arg-in))
                do (push (pop insts) arg-ins))
          (when arg-ins
            (x64-emit-staged-arg-in buf mfn (nreverse arg-ins)))
          (dolist (inst insts)
            (x64-emit-inst buf mfn inst trap-sym)))))
    ;; Single epilogue: restores callee-saved regs in descending order and returns.
    (x64-define-label buf (list :blk (mir-fn-epilogue-label mfn)))
    (x64-add-rsp buf body-bytes)
    (dolist (reg (reverse callee))
      (x64-pop buf reg))
    (x64-pop buf :rbp)
    (x64-u8 buf #xC3) ; ret
    (x64-resolve-fixups buf)
    (make-x64-sym :name (mir-fn-symbol-name mfn)
                  :section :text
                  :binding :global
                  :sym-type :func
                  :offset start
                  :size (- (x64-pos buf) start))))

(defun x64-encode-trap-stub (buf)
  "Emit the single module-level drg_trap_stub calling external hook drg_native_trap."
  (x64-align buf 16)
  (let ((start (x64-pos buf)))
    ;; Guarantee 16-byte stack alignment before calling imported hook.
    (x64-bytes buf #x48 #x83 #xE4 #xF0) ; and rsp, -16
    (x64-lea-rip buf :rdi ".L_trap_msg")
    (x64-call-sym buf "drg_native_trap")
    (x64-bytes buf #x0F #x0B)           ; ud2
    (make-x64-sym :name "drg_trap_stub"
                  :section :text
                  :binding :global
                  :sym-type :func
                  :offset start
                  :size (- (x64-pos buf) start))))

(defun x64-encode-dispatch-stub (buf group trap-sym)
  "Emit a deterministic tail-jump dispatch stub for one indirect call signature group.
   Expects the function table slot in r11d and preserves all ABI argument registers."
  (x64-align buf 16)
  (let* ((start (x64-pos buf))
         (idx (first group))
         (entries (third group))
         (sym-name (format nil "drg_dispatch_~D" idx)))
    (loop for entry in entries
          for k from 0
          for slot = (car entry)
          for fn-sym = (c99-function-id (c99-function-name (cdr entry)))
          for match-lbl = (list :disp-match idx k)
          for next-lbl = (list :disp-next idx k)
          do (x64-bytes buf #x41 #x81 #xFB) ; cmp r11d, imm32
             (x64-u32 buf slot)
             (x64-jcc-label buf #x85 next-lbl)
             (x64-define-label buf match-lbl)
             (x64-jmp-sym buf fn-sym :plt32)
             (x64-define-label buf next-lbl))
    (x64-jmp-sym buf trap-sym :pc32)
    (x64-resolve-fixups buf)
    (make-x64-sym :name sym-name
                  :section :text
                  :binding :global
                  :sym-type :func
                  :offset start
                  :size (- (x64-pos buf) start))))

;;; -------------------------------------------------------------------------------------
;;; Module compilation to object input sections
;;; -------------------------------------------------------------------------------------

(defun x64-compile-module (mmod)
  "Compile MIR module MMOD into an x64-object-input ready for ELF64 serialization.
   Returns (values obj-input diagnostics)."
  (let ((*native-diagnostics* nil)
        (text (make-x64-buf))
        (rodata (make-x64-buf))
        (data (make-x64-buf))
        (bss-offset 0)
        (local-syms '())
        (global-syms '())
        (undef-syms '())
        (trap-sym "drg_trap_stub"))
    ;; .rodata: trap message first (fixed order), then optional static data blob.
    (let ((msg-off (x64-pos rodata)))
      (x64-append-cstr rodata "drogen trap")
      (push (make-x64-sym :name ".L_trap_msg"
                          :section :rodata
                          :binding :local
                          :sym-type :object
                          :offset msg-off
                          :size (- (x64-pos rodata) msg-off))
            local-syms))
    (when (mir-module-data-blob mmod)
      (x64-align rodata 8)
      (let ((blob (mir-module-data-blob mmod))
            (off (x64-pos rodata)))
        (x64-append-vec rodata blob)
        (push (make-x64-sym :name "drg_data_blob"
                            :section :rodata
                            :binding :global
                            :sym-type :object
                            :offset off
                            :size (length blob))
              global-syms)))
    ;; .text: module functions in declaration order, then dispatch stubs, then trap stub.
    (dolist (mfn (mir-module-functions mmod))
      (push (x64-encode-fn text mfn trap-sym) global-syms))
    (dolist (group (mir-module-dispatch-groups mmod))
      (push (x64-encode-dispatch-stub text group trap-sym) global-syms))
    (push (x64-encode-trap-stub text) global-syms)
    ;; .bss: shared linear memory words (fixed order per docs/NATIVE_CODEGEN.md 3.5).
    (push (make-x64-sym :name "drg_mem_base"
                        :section :bss
                        :binding :global
                        :sym-type :object
                        :offset bss-offset
                        :size 8)
          global-syms)
    (incf bss-offset 8)
    (push (make-x64-sym :name "drg_mem_size"
                        :section :bss
                        :binding :global
                        :sym-type :object
                        :offset bss-offset
                        :size 8)
          global-syms)
    (incf bss-offset 8)
    ;; .data: module globals in declaration order (including __drg_fuel when declared).
    (dolist (g (mir-module-globals mmod))
      (let ((align (if (= (mir-global-init-width g) 64) 8 4)))
        (x64-align data align)
        (let ((off (x64-pos data)))
          (if (= (mir-global-init-width g) 64)
              (x64-u64 data (mir-global-init-bits g))
              (x64-u32 data (mir-global-init-bits g)))
          (push (make-x64-sym :name (mir-global-symbol-name g)
                              :section :data
                              :binding :global
                              :sym-type :object
                              :offset off
                              :size (if (= (mir-global-init-width g) 64) 8 4))
                global-syms))))
    ;; Undefined imported hook symbol (always drg_native_trap; no direct syscalls).
    (push (make-x64-sym :name "drg_native_trap"
                        :section :undef
                        :binding :global
                        :sym-type :notype
                        :offset 0
                        :size 0)
          undef-syms)
    (if *native-diagnostics*
        (values nil (ir-sort-diagnostics *native-diagnostics*))
        (values (make-x64-object-input
                 :text (x64-vec-copy (x64-buf-bytes text))
                 :rodata (x64-vec-copy (x64-buf-bytes rodata))
                 :data (x64-vec-copy (x64-buf-bytes data))
                 :bss-size bss-offset
                 :symbols (append (nreverse local-syms)
                                  (nreverse global-syms)
                                  (nreverse undef-syms))
                 :text-relocs (nreverse (x64-buf-relocs text)))
                nil))))
