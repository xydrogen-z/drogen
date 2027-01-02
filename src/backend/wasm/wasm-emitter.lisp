;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Cleanroom WebAssembly MVP backend emitter (issue #9).
;;;
;;; The emitter consumes a validated Core IR ast-node tree and produces either a
;;; deterministic WebAssembly MVP binary or deterministic WebAssembly text. Every module is
;;; validated with check-ir-module first, so a module that fails validation never reaches
;;; byte emission and no partial wasm buffer is ever returned.
;;;
;;; Supported subset (details in docs/BACKEND_WASM.md):
;;;
;;;   types     unit, bool, i32, u32, i64, u64, f32, f64
;;;   constants i32.const, i64.const, f32.const, f64.const
;;;   locals    local.get, local.set
;;;   calls     call, return, unreachable
;;;   memory    every load and store of *ir-memory-ops*, and the Memory section they need
;;;   control   block, loop, if, else, end, br, br_if
;;;   integer   add, sub, mul, div_s, div_u, eq, ne, lt_s, lt_u, gt_s, gt_u, and, or, xor
;;;   float     f32 and f64 add, sub, mul, div and their comparisons
;;;
;;; Anything outside that subset becomes a structured DRG-E4001 diagnostic at stage
;;; "backend-wasm" and the emission is abandoned.
;;;
;;; Nothing here is copied from a third party: the encoder, the opcode table, and the
;;; section layout are written from the WebAssembly MVP definition and from
;;; docs/CORE_IR.md.

;;; -------------------------------------------------------------------------------------
;;; Deterministic byte buffers
;;; -------------------------------------------------------------------------------------

(defun wasm-buffer (&optional (size 0))
  "A fresh adjustable buffer of unsigned bytes."
  (make-array size
              :element-type '(unsigned-byte 8)
              :adjustable t
              :fill-pointer 0))

(defun wasm-push-byte (buffer byte)
  "Append the low eight bits of byte to buffer and return buffer."
  (vector-push-extend (logand byte #xFF) buffer)
  buffer)

(defun wasm-append-bytes (buffer bytes)
  "Append every byte of the vector bytes to buffer and return buffer."
  (let ((n (length bytes)))
    (loop for i from 0 below n
          do (wasm-push-byte buffer (aref bytes i))))
  buffer)

(defun wasm-finish (buffer)
  "Copy the filled prefix of buffer into a fresh simple byte vector."
  (let* ((n (length buffer))
         (result (make-array n :element-type '(unsigned-byte 8))))
    (loop for i from 0 below n
          do (setf (aref result i) (aref buffer i)))
    result))

(defparameter *wasm-magic* #(0 97 115 109)
  "The WebAssembly binary magic, the ASCII codes of the four magic bytes.")

(defparameter *wasm-version* #(1 0 0 0)
  "The WebAssembly binary format version 1.")

;;; -------------------------------------------------------------------------------------
;;; LEB128 encoders
;;; -------------------------------------------------------------------------------------

(defun wasm-wrap-signed (value width)
  "Wrap value into the signed two's complement range of a width bit integer."
  (let* ((modulus (ash 1 width))
         (half (ash 1 (1- width)))
         (wrapped (mod value modulus)))
    (if (>= wrapped half) (- wrapped modulus) wrapped)))

(defun encode-u32-leb128 (value)
  "The unsigned LEB128 bytes of the low 32 bits of value."
  (let ((buffer (wasm-buffer 5))
        (n (logand value #xFFFFFFFF)))
    (loop repeat 5
          do (let ((byte (logand n #x7F)))
               (setf n (ash n -7))
               (if (zerop n)
                   (progn (wasm-push-byte buffer byte) (return))
                   (wasm-push-byte buffer (logior byte #x80)))))
    (wasm-finish buffer)))

(defun wasm-encode-sleb (value width)
  "The signed LEB128 bytes of value wrapped to a width bit signed integer."
  (let ((buffer (wasm-buffer width))
        (n (wasm-wrap-signed value width)))
    (loop repeat 10
          do (let* ((byte (logand n #x7F))
                    (rest (floor n 128))
                    (sign-set (not (zerop (logand byte #x40))))
                    (done (or (and (zerop rest) (not sign-set))
                              (and (= rest -1) sign-set))))
               (setf n rest)
               (if done
                   (progn (wasm-push-byte buffer byte) (return))
                   (wasm-push-byte buffer (logior byte #x80)))))
    (wasm-finish buffer)))

(defun encode-s32-leb128 (value)
  "The signed LEB128 bytes of a 32 bit signed integer."
  (wasm-encode-sleb value 32))

(defun encode-s64-leb128 (value)
  "The signed LEB128 bytes of a 64 bit signed integer."
  (wasm-encode-sleb value 64))

;;; -------------------------------------------------------------------------------------
;;; IEEE-754 little endian encoders
;;; -------------------------------------------------------------------------------------

(defun wasm-le-bytes (word byte-count)
  "The low byte-count bytes of the non negative integer word, least significant first."
  (let ((buffer (wasm-buffer byte-count)))
    (loop for i from 0 below byte-count
          do (wasm-push-byte buffer (logand (ash word (* -8 i)) #xFF)))
    (wasm-finish buffer)))

(defun wasm-float-bits (value precision exponent-bits)
  "The IEEE-754 bit pattern of value at the given precision and exponent width."
  (let* ((exponent-max (1- (ash 1 exponent-bits)))
         (bias (1- (ash 1 (1- exponent-bits))))
         (fraction-bits (1- precision))
         (sign-bit (ash 1 (1- (+ precision exponent-bits))))
         (negative (and (realp value) (< value 0)))
         (sign (if negative sign-bit 0))
         (magnitude (if negative (- value) value)))
    (cond
      ((not (realp magnitude))
       (logior sign (ash exponent-max fraction-bits)))
      ((zerop magnitude) sign)
      (t
       (multiple-value-bind (sig exp sg) (ignore-errors (integer-decode-float magnitude))
         (declare (ignore sg))
         (if (null sig)
             (logior sign (ash exponent-max fraction-bits))
             (let* ((sig-bits (integer-length sig))
                    (mantissa (ash sig (- precision sig-bits)))
                    (exponent (+ exp sig-bits -1 bias)))
               (cond
                 ((>= exponent exponent-max)
                  (logior sign (ash exponent-max fraction-bits)))
                 ((<= exponent 0)
                  (let* ((shift (+ exp bias fraction-bits -1))
                         (fraction (if (>= shift 0) (ash sig shift) 0)))
                    (if (>= fraction (ash 1 fraction-bits))
                        (logior sign (ash 1 fraction-bits))
                        (logior sign fraction))))
                 (t
                  (logior sign
                          (ash exponent fraction-bits)
                          (logand mantissa (1- (ash 1 fraction-bits)))))))))))))

(defun encode-f32-le (value)
  "The IEEE-754 binary32 little endian bytes of value."
  (wasm-le-bytes (wasm-float-bits (float value 1.0) 24 8) 4))

(defun encode-f64-le (value)
  "The IEEE-754 binary64 little endian bytes of value."
  (wasm-le-bytes (wasm-float-bits (float value 1.0d0) 53 11) 8))

;;; -------------------------------------------------------------------------------------
;;; Names and section framing
;;; -------------------------------------------------------------------------------------

(defun wasm-utf8-bytes (string)
  "The UTF-8 encoding of string as a byte vector."
  (let ((buffer (wasm-buffer (length string))))
    (loop for character across string
          for code = (char-code character)
          do (cond
               ((< code #x80)
                (wasm-push-byte buffer code))
               ((< code #x800)
                (wasm-push-byte buffer (logior #xC0 (ash code -6)))
                (wasm-push-byte buffer (logior #x80 (logand code #x3F))))
               ((< code #x10000)
                (wasm-push-byte buffer (logior #xE0 (ash code -12)))
                (wasm-push-byte buffer (logior #x80 (logand (ash code -6) #x3F)))
                (wasm-push-byte buffer (logior #x80 (logand code #x3F))))
               (t
                (wasm-push-byte buffer (logior #xF0 (ash code -18)))
                (wasm-push-byte buffer (logior #x80 (logand (ash code -12) #x3F)))
                (wasm-push-byte buffer (logior #x80 (logand (ash code -6) #x3F)))
                (wasm-push-byte buffer (logior #x80 (logand code #x3F))))))
    (wasm-finish buffer)))

(defun encode-name (string)
  "The WebAssembly name encoding of string: a u32 length followed by UTF-8 bytes."
  (let* ((text (wasm-utf8-bytes string))
         (buffer (wasm-buffer (+ 4 (length text)))))
    (wasm-append-bytes buffer (encode-u32-leb128 (length text)))
    (wasm-append-bytes buffer text)
    (wasm-finish buffer)))

(defun encode-section (section-id payload)
  "A WebAssembly section: the id, the u32 length of payload, then payload."
  (let* ((body (if payload (wasm-finish payload) (wasm-buffer)))
         (buffer (wasm-buffer (+ 1 (length body)))))
    (wasm-push-byte buffer section-id)
    (wasm-append-bytes buffer (encode-u32-leb128 (length body)))
    (wasm-append-bytes buffer body)
    (wasm-finish buffer)))

;;; -------------------------------------------------------------------------------------
;;; WebAssembly MVP opcode table
;;; -------------------------------------------------------------------------------------

(defparameter *wasm-opcodes*
  '(("unreachable" . #x00)
    ("nop" . #x01)
    ("block" . #x02)
    ("loop" . #x03)
    ("if" . #x04)
    ("else" . #x05)
    ("end" . #x0B)
    ("br" . #x0C)
    ("br_if" . #x0D)
    ("return" . #x0F)
    ("call" . #x10)
    ;; indirect call through the function reference table of issue #70
    ("call_indirect" . #x11)
    ("drop" . #x1A)
    ("local.get" . #x20)
    ("local.set" . #x21)
    ;; globals of the deterministic arena bump pointer (issue #66)
    ("global.get" . #x23)
    ("global.set" . #x24)
    ;; linear memory accesses, one pair per scalar width (issue #54 and issue #65)
    ("i32.load" . #x28)
    ("i64.load" . #x29)
    ("f32.load" . #x2A)
    ("f64.load" . #x2B)
    ("i32.load8_u" . #x2D)
    ("i32.store" . #x36)
    ("i64.store" . #x37)
    ("f32.store" . #x38)
    ("f64.store" . #x39)
    ("i32.store8" . #x3A)
    ;; dynamic linear memory growth (issue #107)
    ("memory.size" . #x3F)
    ("memory.grow" . #x40)
    ("i32.const" . #x41)
    ("i64.const" . #x42)
    ("f32.const" . #x43)
    ("f64.const" . #x44)
    ("i32.eqz" . #x45)
    ("i32.eq" . #x46)
    ("i32.ne" . #x47)
    ("i32.lt_s" . #x48)
    ("i32.lt_u" . #x49)
    ("i32.gt_s" . #x4A)
    ("i32.gt_u" . #x4B)
    ("i32.le_s" . #x4C)
    ("i32.le_u" . #x4D)
    ("i32.ge_s" . #x4E)
    ("i32.ge_u" . #x4F)
    ("i64.eqz" . #x50)
    ("i64.eq" . #x51)
    ("i64.ne" . #x52)
    ("i64.lt_s" . #x53)
    ("i64.lt_u" . #x54)
    ("i64.gt_s" . #x55)
    ("i64.gt_u" . #x56)
    ("i64.le_s" . #x57)
    ("i64.le_u" . #x58)
    ("i64.ge_s" . #x59)
    ("i64.ge_u" . #x5A)
    ("f32.eq" . #x5B)
    ("f32.ne" . #x5C)
    ("f32.lt" . #x5D)
    ("f32.gt" . #x5E)
    ("f32.le" . #x5F)
    ("f32.ge" . #x60)
    ("f64.eq" . #x61)
    ("f64.ne" . #x62)
    ("f64.lt" . #x63)
    ("f64.gt" . #x64)
    ("f64.le" . #x65)
    ("f64.ge" . #x66)
    ("i32.clz" . #x67)
    ("i32.ctz" . #x68)
    ("i32.add" . #x6A)
    ("i32.sub" . #x6B)
    ("i32.mul" . #x6C)
    ("i32.div_s" . #x6D)
    ("i32.div_u" . #x6E)
    ("i32.rem_s" . #x6F)
    ("i32.rem_u" . #x70)
    ("i32.and" . #x71)
    ("i32.or" . #x72)
    ("i32.xor" . #x73)
    ("i32.shl" . #x74)
    ("i32.shr_s" . #x75)
    ("i32.shr_u" . #x76)
    ("i64.clz" . #x79)
    ("i64.ctz" . #x7A)
    ("i64.add" . #x7C)
    ("i64.sub" . #x7D)
    ("i64.mul" . #x7E)
    ("i64.div_s" . #x7F)
    ("i64.div_u" . #x80)
    ("i64.rem_s" . #x81)
    ("i64.rem_u" . #x82)
    ("i64.and" . #x83)
    ("i64.or" . #x84)
    ("i64.xor" . #x85)
    ("i64.shl" . #x86)
    ("i64.shr_s" . #x87)
    ("i64.shr_u" . #x88)
    ("f32.abs" . #x8B)
    ("f32.neg" . #x8C)
    ("f32.add" . #x92)
    ("f32.sub" . #x93)
    ("f32.mul" . #x94)
    ("f32.div" . #x95)
    ("f64.abs" . #x99)
    ("f64.neg" . #x9A)
    ("f64.add" . #xA0)
    ("f64.sub" . #xA1)
    ("f64.mul" . #xA2)
    ("f64.div" . #xA3)
    ;; explicit numeric conversions (issue #86)
    ("i32.wrap_i64" . #xA7)
    ("i32.trunc_f32_s" . #xA8)
    ("i32.trunc_f32_u" . #xA9)
    ("i32.trunc_f64_s" . #xAA)
    ("i32.trunc_f64_u" . #xAB)
    ("i64.extend_i32_s" . #xAC)
    ("i64.extend_i32_u" . #xAD)
    ("i64.trunc_f32_s" . #xAE)
    ("i64.trunc_f32_u" . #xAF)
    ("i64.trunc_f64_s" . #xB0)
    ("i64.trunc_f64_u" . #xB1)
    ("f32.convert_i32_s" . #xB2)
    ("f32.convert_i32_u" . #xB3)
    ("f32.convert_i64_s" . #xB4)
    ("f32.convert_i64_u" . #xB5)
    ("f32.demote_f64" . #xB6)
    ("f64.convert_i32_s" . #xB7)
    ("f64.convert_i32_u" . #xB8)
    ("f64.convert_i64_s" . #xB9)
    ("f64.convert_i64_u" . #xBA)
    ("f64.promote_f32" . #xBB))
  "The WebAssembly MVP opcodes this backend can emit, keyed by text mnemonic.")

(declaim (special *wasm-types*))

(defun wasm-value-type (type-text)
  "The WebAssembly value type byte of a Core IR scalar type, or nil when unsupported."
  (cond
    ((null type-text) nil)
    ((or (string= type-text "i32") (string= type-text "u32") (string= type-text "bool")) #x7F)
    ((or (string= type-text "i64") (string= type-text "u64")) #x7E)
    ((string= type-text "f32") #x7D)
    ((string= type-text "f64") #x7C)
    ;; A str, bytes, or (slice T) value of issue #67 is an i32 offset of an eight byte
    ;; fat pointer descriptor in the static data region, so its WebAssembly value type is
    ;; i32 and the payload bytes are addressed through that descriptor.
    ((member type-text '("str" "bytes") :test #'string=) #x7F)
    ((not (null (ir-slice-element-type type-text))) #x7F)
    ;; An (opt T) value and a (res T E) value are tagged unions carried by an i32 pointer
    ;; to linear memory, exactly like an enum value of issue #63, so their WebAssembly
    ;; value type is i32 and the payload bytes live behind that address.
    ((not (null (nth-value 0 (ir-opt-res-parts type-text)))) #x7F)
    ;; Ownership wrappers of issue #180 carry zero runtime overhead: their value
    ;; representation is identical to their wrapped payload type.
    ((ir-ownership-type-p type-text)
     (wasm-value-type (ir-ownership-inner-type type-text)))
    ;; A (ptr T) and a (mut-ptr T) value of issue #169 are one i32 byte offset into linear
    ;; memory, which is the rep of docs/ABI.md section 5.1, so their WebAssembly value
    ;; type is i32 whatever the pointee type is.
    ((ir-ptr-type-p type-text) #x7F)
    ;; A callback pointer of docs/FFI.md section 9.3 is one i32 funcref table slot.
    ((ir-callback-type-p type-text) #x7F)
    ;; A C-compatible struct passed by value crosses as an i32 linear memory offset
    ;; (docs/ABI.md section 6.5 and docs/FFI.md section 9.1).
    ((and *wasm-types* (ir-c-abi-struct-p type-text *wasm-types*)) #x7F)
    ;; A function reference of issue #70 is the i32 index of a funcref table entry, so
    ;; its WebAssembly value type is i32 whatever the signature of the function is.
    ((nth-value 3 (ir-fn-type-parts type-text)) #x7F)
    ;; A dynamic trait object (dyn T) of issue #174 is the i32 byte offset of its eight
    ;; byte fat pointer descriptor {data_ptr, vtable_ptr}.
    ((ir-dyn-type-p type-text) #x7F)
    (t nil)))

(defun wasm-supportable-type-p (type-text)
  "True when type-text is a Core IR type this backend can represent."
  (and (stringp type-text)
       (or (string= type-text "unit")
           (not (null (wasm-value-type type-text))))))

(defun wasm-block-type (type-text)
  "The WebAssembly block type keyword of a Core IR type text, or nil when unknown."
  (cond
    ((null type-text) nil)
    ((string= type-text "unit") :void)
    (t
     (let ((byte (wasm-value-type type-text)))
       (cond
         ((eql byte #x7F) :i32)
         ((eql byte #x7E) :i64)
         ((eql byte #x7D) :f32)
         ((eql byte #x7C) :f64)
         (t nil))))))

(defun wasm-block-type-byte (block)
  "The block type immediate byte of a block type keyword."
  (case block
    (:i32 #x7F)
    (:i64 #x7E)
    (:f32 #x7D)
    (:f64 #x7C)
    (otherwise #x40)))

;;; -------------------------------------------------------------------------------------
;;; Emitter state and diagnostics
;;; -------------------------------------------------------------------------------------

(defvar *wasm-diagnostics* nil
  "Diagnostics collected by the current emit run.")

(defvar *wasm-functions* nil
  "The wasm-function records of the module being emitted, in declaration order.")

(defvar *wasm-globals* nil
  "An alist of global name to initializer node for the module being emitted.")

(defvar *wasm-local-table* nil
  "An alist of local name to WebAssembly local index for the function being emitted.")

(defvar *wasm-labels* nil
  "The stack of enclosing Wasm control frames of the function being emitted, innermost
  first. Each entry is a label name string for a named block or loop, the keyword :loop
  for a loop with recur, or nil for an if without a name.")

(defvar *wasm-loop-context* nil
  "The stack of enclosing (loop [(var T init) ...] ...) headers of the function being
  emitted, innermost first. Each entry is the ((name . type) ...) alist of one header.")

(defvar *wasm-current-return* nil
  "The declared return type of the function being emitted.")

(defvar *wasm-temp-count* 0
  "The number of i32 temporaries the function being emitted has claimed so far.
  A constructor of issue #64 and a try form of issue #64 need a scratch local to hold the
  address of the tagged union they build or propagate, so the function grows a trailing
  run of i32 locals that no source binding can name.")

(defvar *wasm-temp-base* 0
  "The local index of the first temporary of the function being emitted, which is one
  past its last declared parameter or local slot.")

(defvar *wasm-temp-types* nil
  "The Core IR type of every scratch temporary of the function being emitted so far, in
  claim order. Most temporaries are i32; the checked pointer arithmetic of issue #172
  also claims i64 temporaries, so the local declaration prefix reads the type of each
  one from here instead of assuming one run of i32.")

(defun wasm-fresh-temp-of-type (type)
  "The local index of one fresh scratch temporary of TYPE in the function being emitted."
  (let ((index (+ *wasm-temp-base* *wasm-temp-count*)))
    (setf *wasm-temp-count* (1+ *wasm-temp-count*))
    (push type *wasm-temp-types*)
    index))

(defun wasm-fresh-temp ()
  "The local index of one fresh i32 temporary of the function being emitted."
  (wasm-fresh-temp-of-type "i32"))

(defvar *wasm-memory-used* nil
  "True when the module being emitted requires a linear memory.")

(defvar *wasm-arena-used* nil
  "True when the module being emitted calls an arena primitive of issue #66, so it needs
  the Global section and the Memory section of the bump allocator.")

(defvar *wasm-stack-used* nil
  "True when the module being emitted uses one of the stack aggregate instructions of
  issue #170, so it needs the shadow stack pointer global of docs/ABI.md section 5.2.")

(defvar *wasm-stack-offsets* nil
  "An eq hash table mapping every (stack-alloc Type) node of the function being emitted
  to its byte offset inside that function's shadow stack frame.")

(defvar *wasm-stack-frame-size* 0
  "The byte size of the shadow stack frame of the function being emitted, rounded up to
  eight, or zero when the function reserves no stack aggregate.")

(defvar *wasm-arena-alloc-index* nil
  "The function index of the internal alloc-bytes helper, or nil when the module never
  calls alloc-bytes.")

(defvar *wasm-arena-reset-index* nil
  "The function index of the internal arena-reset helper, or nil when the module never
  calls arena-reset.")

(defvar *wasm-io-import-p* nil
  "True when the module being emitted calls any capability gated io primitive of issue #74.")

(defvar *wasm-io-imports* nil
  "The *ir-capability-builtins* entries the module being emitted uses, in table order. The
  order is canonical, so the Import section and the function import indices of every module
  are deterministic and two modules using the same capability primitives emit them in the
  same order. A module that uses no capability primitive keeps the empty list, so it emits
  no Import section at all.")

(defvar *wasm-io-import-indexes* nil
  "An alist of Core IR io primitive name to its WebAssembly function import index. A used
  import takes the index of its position in the used table, so the defined functions start
  right after the last import.")

(defvar *wasm-extern-defs* nil
  "The (name params ret effects symbol) extern records the module being emitted declares,
  in declaration order. It is nil for a module without externs.")

(defvar *wasm-extern-imports* nil
  "The subset of *wasm-extern-defs* the module being emitted actually references, in
  declaration order. A module that declares an extern without calling it emits no import,
  so an unreferenced extern never changes its bytes.")

(defvar *wasm-callback-defs* nil
  "The callback records declared in the module being emitted (docs/FFI.md section 9.3).")

(defvar *wasm-ext-ffi-types* nil
  "The struct field alist retained across wasm-assemble-module and wasm-wat-text so
  wasm-extern-signature can identify sret struct returns cleanly.")

(defvar *wasm-ext-ffi-memory-p* nil
  "True when at least one referenced extern passes or returns a struct, pointer, nullable
  pointer, or view descriptor, so the module exports its linear memory for the host.")

(defvar *wasm-ext-ffi-table-p* nil
  "True when the module declares callbacks and builds a funcref table, so the table is
  exported as __indirect_function_table for host invocation.")

(defvar *wasm-types* nil
  "An alist of struct type name to its field alist for the module being emitted.")

(defvar *wasm-arrays* nil
  "An alist of array type name to its (element-type . length) declaration for the module
  being emitted.")

(defvar *wasm-enums* nil
  "An alist of enum type name to its ((variant . payload-type) ...) alist for the module
  being emitted.")

(defvar *wasm-data-entries* nil
  "The static data layout entries of issue #67 for the module being emitted.")

(defvar *wasm-local-types* nil
  "The (name . type) bindings of the function being emitted, for type directed lowering.")

(defvar *wasm-data-blob* nil
  "The static data blob of issue #67 placed at byte offset 8, or nil when the module has
  no literals.")

(defvar *wasm-dyn-traits* nil
  "Alist of (trait-name . ((mname params ret effects) ...)) for issue #174.")

(defvar *wasm-dyn-vtables* nil
  "List of (vtable-name trait-name type-name size align wrappers) for issue #174.")

(defvar *wasm-vtable-offsets* nil
  "Alist of (vtable-name . byte-offset) in linear memory for issue #174.")

(defvar *wasm-fn-table* nil
  "An alist of function name to its funcref table slot for the module being emitted, in
  declaration order. It is nil when the module never mentions fn-ref or call-indirect, so
  a module that does not use function references emits no Table section and no Element
  section and stays byte identical to the module it was before issue #70.")

(defun wasm-fn-table-p ()
  "True when the module being emitted needs the funcref table of issue #70."
  (and *wasm-fn-table* t))

(defun wasm-fn-table-slot (name)
  "The funcref table slot of the function called NAME, or nil when it has none."
  (cdr (assoc name *wasm-fn-table* :test #'string=)))

(defparameter *wasm-opt-res-constructors* '("opt/none" "opt/some" "res/ok" "res/err")
  "The four opt and res constructor instructions of issue #64. Every one of them allocates
  one tagged union, so a module that mentions one of them needs the internal alloc-bytes
  helper of issue #66 even when it never calls alloc-bytes by name.")

(defun wasm-opt-res-constructor-p (name)
  "True when NAME is one of the four opt or res constructors of issue #64."
  (and (stringp name)
       (not (null (member name *wasm-opt-res-constructors* :test #'string=)))))

(defparameter *wasm-io-import-module* "env"
  "The WebAssembly import module name of the capability gated io shim.")

(defun wasm-io-import-count ()
  "The number of io function imports the module being emitted declares."
  (length *wasm-io-imports*))

(defun wasm-extern-carrier-type (type-text)
  "The WebAssembly carrier type string for one extern parameter or return type."
  (cond
    ((member type-text '("i32" "i64" "u32" "u64" "f32" "f64" "bool" "unit") :test #'string=)
     type-text)
    (t "i32")))

(defun wasm-extern-struct-return-p (record)
  "True when extern RECORD returns a C-compatible struct by value (sret convention)."
  (ir-c-abi-struct-p (third record) (or *wasm-types* *wasm-ext-ffi-types*)))

(defun wasm-extern-uses-memory-p (record)
  "True when extern RECORD transfers a struct, pointer, nullable pointer, or view descriptor
   through linear memory (false for scalar-only v0.1 externs)."
  (let ((types (cons (third record) (mapcar #'cdr (second record)))))
    (some (lambda (ty)
            (not (member ty '("i32" "i64" "u32" "u64" "f32" "f64" "bool" "unit") :test #'string=)))
          types)))

(defun wasm-extern-signature (record)
  "The Type section signature key of one extern record.
   For a struct return (sret), prepends a leading i32 destination parameter and sets the
   result to unit (docs/ABI.md section 6.5 and docs/FFI.md section 9.1)."
  (let ((params (mapcar (lambda (param) (wasm-extern-carrier-type (cdr param)))
                        (second record)))
        (ret (third record)))
    (if (wasm-extern-struct-return-p record)
        (list (cons "i32" params) "unit")
        (list params (wasm-extern-carrier-type ret)))))

(defun wasm-module-callback-defs (node)
  "The callback records the module node NODE declares, in declaration order."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (cb-node (ir-member members "callbacks")))
    (if cb-node
        (remove nil (mapcar #'ir-callback-record (rest (ir-children cb-node))))
        '())))

(defun wasm-extern-import-count ()
  "The number of extern function imports the module being emitted declares."
  (length *wasm-extern-imports*))

(defun wasm-total-import-count ()
  "The total number of function imports the module being emitted declares."
  (+ (wasm-io-import-count) (wasm-extern-import-count)))

(defun wasm-extern-record-of (name)
  "The extern record named NAME, or nil."
  (find name *wasm-extern-defs* :key #'first :test #'string=))

(defun wasm-extern-import-index-of (name)
  "The WebAssembly function import index of the extern named NAME, or nil when the module
   does not import it."
  (let ((position (position name *wasm-extern-imports* :key #'first :test #'string=)))
    (and position (+ (wasm-io-import-count) position))))

(defun wasm-extern-import-field (record)
  "The WebAssembly import field name of one extern record: its C symbol."
  (fifth record))

(defun wasm-module-extern-defs (node)
  "The extern records the module node NODE declares, in declaration order."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (externs-node (ir-member members "externs")))
    (if externs-node
        (remove nil (mapcar #'ir-extern-record (rest (ir-children externs-node))))
        '())))

(defun wasm-module-extern-imports (node defs)
  "The extern records of DEFS that the module node NODE actually references.
   A module that never calls an extern emits no Import entry for it, so an unreferenced
   extern leaves the binary identical to a module that does not declare it."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (fns-node (ir-member members "fns")))
    (if fns-node
        (remove-if-not (lambda (record)
                         (wasm-node-references-io-p fns-node (first record)))
                       defs)
        '())))

(defun wasm-io-import-index-of (name)
  "The function import index of the io primitive name, or nil when it is not imported."
  (cdr (assoc name *wasm-io-import-indexes* :test #'string=)))

(defun wasm-io-import-entry (name)
  "The *ir-io-builtins* entry of the io primitive name, or nil."
  (ir-io-builtin-entry name))

(defun wasm-io-entry-field (entry)
  "The WebAssembly import field name of one *ir-io-builtins* entry."
  (fourth entry))

(defun wasm-io-entry-wasm-params (entry)
  "The WebAssembly parameter types of one *ir-io-builtins* entry."
  (fifth entry))

(defun wasm-io-entry-core-param (entry)
  "The single Core IR parameter type of one *ir-io-builtins* entry."
  (cdr (first (second entry))))

(defvar *wasm-net-imports-enabled* nil
  "When true, the WebAssembly backend emits env.net_* imports for referenced net
   primitives. Defaults to nil (default-deny per docs/NET_IO.md section 7): any module
   referencing a net primitive is refused at build time with DRG-E4001 naming the first
   net primitive in source order.")

(defvar *wasm-os-imports-enabled* nil
  "When true, the WebAssembly backend emits env.clock_* / env.proc_* / env.signal_*
   imports for referenced clock and proc primitives. Defaults to nil (default-deny per
   docs/OS_RUNTIME.md section 6): any module referencing a clock or proc primitive is
   refused at build time with DRG-E4001 naming the first primitive in source order.")

(defvar *wasm-threads-imports-enabled* nil
  "When true, the WebAssembly backend emits env.atomic_* / env.mutex_* / env.condvar_* /
   env.thread_* imports for referenced threads primitives. Defaults to nil (default-deny
   per docs/THREADS.md section 7): any module referencing a threads primitive is refused
   at build time with DRG-E4001 naming the first primitive in source order.")

(defparameter *wasm-host-memory-builtins*
  '("fs-read-file" "fs-write-file" "env-get-arg" "env-get-var"
    "fs-open" "fs-read" "fs-write" "fs-seek" "fs-stat"
    "fs-mkdir" "fs-readdir" "fs-rename" "fs-remove"
    "tcp-listen" "tcp-accept" "tcp-connect" "sock-read" "sock-write"
    "udp-bind" "udp-send" "udp-recv" "poll"
    "clock-monotonic-ns" "clock-wall-utc" "proc-spawn" "proc-wait"
    "proc-stdin" "proc-stdout" "proc-stderr" "signal-poll"
    "atomic-i32-new" "atomic-i32-load" "atomic-i32-add" "atomic-i32-cas"
    "atomic-i64-new" "atomic-i64-load" "atomic-i64-add" "atomic-i64-cas"
    "mutex-new" "mutex-try-lock" "condvar-new" "condvar-wait"
    "condvar-wait-timeout-ns" "thread-spawn" "thread-join")
  "The fs, env, net, clock, proc, and threads host shims of issues #75, #184, #185, #186,
   and #188 that read or write a byte buffer in linear memory, so the host keeps a
   reference to the memory of the module. env-argc, fs-flush, fs-close, sock-close,
   sleep-ns, proc-kill, proc-close, signal-watch, signal-unwatch, atomic-i32-store,
   atomic-i64-store, mutex-lock, mutex-unlock, mutex-close, condvar-signal,
   condvar-broadcast, condvar-close, and thread-yield carry no pointer and touch no
   buffer.")

(defun wasm-io-export-memory-p (io-imports)
  "True when the module uses print-str, whose host import reads the bytes of a str from
  linear memory, or any fs or env buffer shim of issue #75, whose host import reads or
  writes a byte buffer there, so the module exports its memory as the name memory for the
  host."
  (and io-imports
       (not (null (find-if (lambda (entry)
                             (or (string= (first entry) "print-str")
                                 (member (first entry) *wasm-host-memory-builtins*
                                         :test #'string=)))
                           io-imports)))
       t))

(defparameter *wasm-memory-offset* 0
  "The static offset immediate of every memory access this backend emits.")

(defun wasm-memory-builtin-p (name)
  "True when name is one of the linear memory primitives of *ir-memory-ops*."
  (and (stringp name) (not (null (ir-memory-op-spec name)))))

(defun wasm-memory-builtin-store-p (name)
  "True when name is a linear memory store primitive of *ir-memory-ops*."
  (ir-memory-op-store-p (ir-memory-op-spec name)))

(defun wasm-memory-opcode-p (mnemonic)
  "True when mnemonic is a linear memory access opcode of *ir-memory-ops*."
  (and (stringp mnemonic)
       (not (null (find mnemonic *ir-memory-ops*
                        :key #'ir-memory-op-wasm-mnemonic :test #'string=)))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic arena bump allocator (issue #66)
;;;
;;; The three arena primitives lower to one mutable i32 global, shared by every function of
;;; the module, plus two internal helper functions. The global holds the bump pointer, it
;;; starts at DRG_HEAP_BASE 8 because addresses 0..7 are the null sentinel of docs/ABI.md,
;;; and it is only declared when the module actually calls an arena primitive, so a pure
;;; module keeps emitting neither a Memory nor a Global section.
;;;
;;; alloc-bytes and arena-reset need scratch space that is not a caller local, so they are
;;; lowered by a call of an internal helper appended after the user functions:
;;;
;;;   $__drg_alloc_bytes (param i32) (result i32)   with one i32 local for the aligned mark
;;;   $__drg_arena_reset (param i32)
;;;
;;; arena-mark needs no scratch space, so it is just a global.get of the bump pointer.
;;; -------------------------------------------------------------------------------------

(defparameter *wasm-arena-global-index* 0
  "The global index of the arena bump pointer of issue #66.")

(defparameter *wasm-heap-base* 8
  "The initial value of the bump pointer has to be the null sentinel of docs/ABI.md.")

(defparameter *wasm-stack-top* 65536
  "The initial value of the shadow stack pointer of issue #170: the first byte past the
  first 64 KiB page of docs/ABI.md section 3.1, so a frame reservation subtracts from it
  and every frame byte stays inside the page the Memory section declares.")

(defparameter *wasm-stack-global-name* "__drg_stack_pointer"
  "The WAT name of the shadow stack pointer global of issue #170.")

(defparameter *wasm-mem-size* 65536
  "The byte size of one 64 KiB page of linear memory.")

(defparameter *wasm-max-mem-pages* 16
  "The page ceiling the Memory section declares as its maximum, sixteen pages or one MiB.
  It is the default ceiling every build uses unless --max-mem lowers or raises it, and the
  same default the C99 runtime header keeps in DRG_MEM_MAX_PAGES, so both backends refuse
  the same growth requests.")

(defparameter *wasm-mem-pages-name* "mem-pages"
  "The Core IR name of the linear memory page count primitive of issue #107.")

(defparameter *wasm-mem-grow-name* "mem-grow"
  "The Core IR name of the linear memory growth primitive of issue #107.")

(defparameter *wasm-arena-alloc-name* "alloc-bytes"
  "The Core IR name of the arena allocation primitive.")

(defparameter *wasm-arena-mark-name* "arena-mark"
  "The Core IR name of the arena mark primitive.")

(defparameter *wasm-arena-reset-name* "arena-reset"
  "The Core IR name of the arena reset primitive.")

(defparameter *wasm-arena-alloc-helper-name* "__drg_alloc_bytes"
  "The WebAssembly name of the internal alloc-bytes helper function.")

(defparameter *wasm-arena-reset-helper-name* "__drg_arena_reset"
  "The WebAssembly name of the internal arena-reset helper function.")

(defparameter *wasm-arena-global-name* "__drg_heap_ptr"
  "The WebAssembly name of the arena bump pointer global.")

(defun wasm-arena-builtin-p (name)
  "True when name is one of the three arena primitives of issue #66 or one of the two
   dynamic linear memory primitives of issue #107."
  (and (stringp name)
       (or (string= name *wasm-arena-alloc-name*)
           (string= name *wasm-arena-mark-name*)
           (string= name *wasm-arena-reset-name*)
           (string= name *wasm-mem-pages-name*)
           (string= name *wasm-mem-grow-name*))))

(defun wasm-memory-growth-builtin-p (name)
  "True when name is one of the dynamic linear memory primitives of issue #107."
  (and (stringp name)
       (or (string= name *wasm-mem-pages-name*)
           (string= name *wasm-mem-grow-name*))))

(defun wasm-node-references-name-p (node name)
  "True when node is or contains a call of the named primitive."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((let ((symbol (ir-symbol-name node)))
       (and (stringp symbol) (string= symbol name)))
     t)
    ((ir-node-list-p node) (some (lambda (kid) (wasm-node-references-name-p kid name))
                                 (ir-children node)))
    (t nil)))

(defun wasm-module-calls-p (node name)
  "True when any function body of the module node calls the named primitive."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (fns-node (ir-member members "fns")))
    (and fns-node (wasm-node-references-name-p fns-node name) t)))

(defun wasm-module-uses-allocator-p (node)
  "True when the module node needs the internal alloc-bytes helper of issue #66.
   That holds when a function calls alloc-bytes by name, when a function builds an opt or
   a res value of issue #64, and when a function builds a closure of issue #88, because
   each of those constructors allocates one record out of the arena."
  (or (wasm-module-calls-p node *wasm-arena-alloc-name*)
      (some (lambda (name) (wasm-module-calls-p node name)) *wasm-opt-res-constructors*)
      (wasm-module-calls-p node "closure-make")
      ;; addr-of of issue #169 promotes its place into one arena slot, so the module
      ;; needs the internal alloc-bytes helper even when it calls no arena primitive.
      (wasm-module-calls-p node "addr-of")
      ;; slice-sub of issue #172 writes its eight byte result descriptor into the arena.
      (wasm-module-calls-p node "slice-sub")
      ;; dyn-make of issue #174 allocates its eight byte fat-pointer descriptor in the arena.
      (wasm-module-calls-p node "dyn-make")))

(defun wasm-module-uses-arena-p (node)
  "True when the module node calls any arena primitive, so the module needs the Memory
   and Global sections of issue #66 as well as the arena helpers."
  (or (wasm-module-uses-allocator-p node)
      (wasm-module-calls-p node *wasm-arena-mark-name*)
      (wasm-module-calls-p node *wasm-arena-reset-name*)))

(defparameter *wasm-stack-heads*
  '("stack-alloc" "stack-field-get" "stack-field-set" "stack-array-get" "stack-array-set"
    "stack-copy")
  "The stack aggregate instruction heads of issue #170.")

(defun wasm-module-uses-stack-p (node)
  "True when any function of the module node uses a stack aggregate instruction of issue
   #170, so the module needs the shadow stack pointer global and the Memory section."
  (some (lambda (head) (wasm-module-calls-p node head)) *wasm-stack-heads*))

(defun wasm-stack-global-index ()
  "The global index of the shadow stack pointer of issue #170: zero when the module emits
   no arena bump pointer and one when it does, because the bump pointer keeps index zero."
  (if *wasm-arena-used* 1 0))

(defun wasm-node-references-io-p (node name)
  "True when node is or contains a reference to the io primitive called name."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((and (ir-symbol-name node) (string= (ir-symbol-name node) name)) t)
    ((ir-node-list-p node)
     (some (lambda (kid) (wasm-node-references-io-p kid name)) (ir-children node)))
    (t nil)))

(defun wasm-first-net-reference-in-expr (node)
  "Walk one Core IR expression in left-to-right source order and return
   (values name ast-node) for the first call to a net primitive of issue #185, or
   (values nil nil) when none is present."
  (when (and node (ast-node-p node) (ir-node-list-p node))
    (let* ((kids (ir-children node))
           (head (ir-head node)))
      (cond
        ((and head (string= head "call") (second kids))
         (let ((target (ir-symbol-name (second kids))))
           (when (ir-net-builtin-p target)
             (return-from wasm-first-net-reference-in-expr
               (values target (second kids)))))
         (dolist (arg (cddr kids))
           (multiple-value-bind (name hit) (wasm-first-net-reference-in-expr arg)
             (when name
               (return-from wasm-first-net-reference-in-expr (values name hit))))))
        ((and head (member head '("let" "const") :test #'string=))
         ;; (let name type init) or (let name type init body...)
         (dolist (sub (cdddr kids))
           (multiple-value-bind (name hit) (wasm-first-net-reference-in-expr sub)
             (when name
               (return-from wasm-first-net-reference-in-expr (values name hit))))))
        ((ir-net-builtin-p head)
         (return-from wasm-first-net-reference-in-expr (values head node)))
        (t
         (dolist (kid (rest kids))
           (multiple-value-bind (name hit) (wasm-first-net-reference-in-expr kid)
             (when name
               (return-from wasm-first-net-reference-in-expr (values name hit)))))))))
  (values nil nil))

(defun wasm-first-net-reference (fns-node)
  "Walk every (ir-fn ...) body of fns-node in source order and return
   (values name ast-node) for the first net primitive call of issue #185, or
   (values nil nil) when no function references a net primitive."
  (when (and fns-node (ast-node-p fns-node) (ir-node-list-p fns-node))
    (dolist (fn-node (rest (ir-children fns-node)))
      (when (and (ir-node-list-p fn-node)
                 (equal "ir-fn" (ir-head fn-node)))
        (let ((body (ir-member (cddr (ir-children fn-node)) "body")))
          (when body
            (dolist (stmt (rest (ir-children body)))
              (multiple-value-bind (name hit) (wasm-first-net-reference-in-expr stmt)
                (when name
                  (return-from wasm-first-net-reference (values name hit))))))))))
  (values nil nil))

(defun wasm-first-os-reference-in-expr (node)
  "Walk one Core IR expression in left-to-right source order and return
   (values name ast-node) for the first call to a clock or proc primitive of issue #186,
   or (values nil nil) when none is present."
  (when (and node (ast-node-p node) (ir-node-list-p node))
    (let* ((kids (ir-children node))
           (head (ir-head node)))
      (cond
        ((and head (string= head "call") (second kids))
         (let ((target (ir-symbol-name (second kids))))
           (when (ir-os-builtin-p target)
             (return-from wasm-first-os-reference-in-expr
               (values target (second kids)))))
         (dolist (arg (cddr kids))
           (multiple-value-bind (name hit) (wasm-first-os-reference-in-expr arg)
             (when name
               (return-from wasm-first-os-reference-in-expr (values name hit))))))
        ((and head (member head '("let" "const") :test #'string=))
         (dolist (sub (cdddr kids))
           (multiple-value-bind (name hit) (wasm-first-os-reference-in-expr sub)
             (when name
               (return-from wasm-first-os-reference-in-expr (values name hit))))))
        ((ir-os-builtin-p head)
         (return-from wasm-first-os-reference-in-expr (values head node)))
        (t
         (dolist (kid (rest kids))
           (multiple-value-bind (name hit) (wasm-first-os-reference-in-expr kid)
             (when name
               (return-from wasm-first-os-reference-in-expr (values name hit)))))))))
  (values nil nil))

(defun wasm-first-os-reference (fns-node)
  "Walk every (ir-fn ...) body of fns-node in source order and return
   (values name ast-node) for the first clock or proc primitive call of issue #186, or
   (values nil nil) when no function references one."
  (when (and fns-node (ast-node-p fns-node) (ir-node-list-p fns-node))
    (dolist (fn-node (rest (ir-children fns-node)))
      (when (and (ir-node-list-p fn-node)
                 (equal "ir-fn" (ir-head fn-node)))
        (let ((body (ir-member (cddr (ir-children fn-node)) "body")))
          (when body
            (dolist (stmt (rest (ir-children body)))
              (multiple-value-bind (name hit) (wasm-first-os-reference-in-expr stmt)
                (when name
                  (return-from wasm-first-os-reference (values name hit))))))))))
  (values nil nil))

(defun wasm-first-threads-reference-in-expr (node)
  "Walk one Core IR expression in left-to-right source order and return
   (values name ast-node) for the first call to a threads primitive or with-lock of
   issue #188, or (values nil nil) when none is present."
  (when (and node (ast-node-p node) (ir-node-list-p node))
    (let* ((kids (ir-children node))
           (head (ir-head node)))
      (cond
        ((and head (string= head "call") (second kids))
         (let ((target (ir-symbol-name (second kids))))
           (when (ir-threads-builtin-p target)
             (return-from wasm-first-threads-reference-in-expr
               (values target (second kids)))))
         (dolist (arg (cddr kids))
           (multiple-value-bind (name hit) (wasm-first-threads-reference-in-expr arg)
             (when name
               (return-from wasm-first-threads-reference-in-expr (values name hit))))))
        ((and head (member head '("let" "const") :test #'string=))
         (dolist (sub (cdddr kids))
           (multiple-value-bind (name hit) (wasm-first-threads-reference-in-expr sub)
             (when name
               (return-from wasm-first-threads-reference-in-expr (values name hit))))))
        ((or (ir-threads-builtin-p head) (and head (string= head "with-lock")))
         (return-from wasm-first-threads-reference-in-expr (values head node)))
        (t
         (dolist (kid (rest kids))
           (multiple-value-bind (name hit) (wasm-first-threads-reference-in-expr kid)
             (when name
               (return-from wasm-first-threads-reference-in-expr (values name hit)))))))))
  (values nil nil))

(defun wasm-first-threads-reference (fns-node)
  "Walk every (ir-fn ...) body of fns-node in source order and return
   (values name ast-node) for the first threads primitive call of issue #188, or
   (values nil nil) when no function references one."
  (when (and fns-node (ast-node-p fns-node) (ir-node-list-p fns-node))
    (dolist (fn-node (rest (ir-children fns-node)))
      (when (and (ir-node-list-p fn-node)
                 (equal "ir-fn" (ir-head fn-node)))
        (let ((body (ir-member (cddr (ir-children fn-node)) "body")))
          (when body
            (dolist (stmt (rest (ir-children body)))
              (multiple-value-bind (name hit) (wasm-first-threads-reference-in-expr stmt)
                (when name
                  (return-from wasm-first-threads-reference (values name hit))))))))))
  (values nil nil))

(defun wasm-module-io-imports (node)
  "The *ir-capability-builtins* entries the module node actually references, in table order.
   A module that never calls a capability primitive gets the empty list, so it emits no
   Import section and keeps its defined function indices starting at zero, which is why a
   module that uses neither io, fs, nor env stays byte identical to the module it was."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (fns-node (ir-member members "fns")))
    (if fns-node
        (remove-if-not (lambda (entry)
                         (wasm-node-references-io-p fns-node (first entry)))
                       *ir-capability-builtins*)
        '())))

(defun wasm-module-uses-io-p (node)
  "True when the module node calls any capability gated io primitive of issue #74.
   A module that never calls one emits no Import section and keeps its defined function
   indices starting at zero, so every pure module stays byte identical."
  (and (wasm-module-io-imports node) t))

(defun wasm-diag (code span &key expected found message repair-hint)
  "Record one backend diagnostic and return nil."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "backend-wasm"
                         :span span
                         :expected expected
                         :found found
                         :message (or message "")
                         :repair-hint repair-hint)
        *wasm-diagnostics*)
  nil)

(defun wasm-fail (span what)
  "Report DRG-E4001 for an unsupported construct and return nil."
  (wasm-diag "DRG-E4001" span
             :expected "a Core IR construct supported by the WebAssembly MVP backend"
             :found what
             :message (format nil "~A is not supported by the WebAssembly MVP backend yet." what)
             :repair-hint "use only the supported Core IR subset documented in docs/BACKEND_WASM.md")
  nil)

;;; -------------------------------------------------------------------------------------
;;; Typed opcode names
;;; -------------------------------------------------------------------------------------

(defparameter *wasm-integer-op-aliases*
  '(("div" . "div_s")
    ("rem" . "rem_s")
    ("shr" . "shr_s")
    ("lt" . "lt_s")
    ("gt" . "gt_s")
    ("le" . "le_s")
    ("ge" . "ge_s")
    ("div-s" . "div_s")
    ("div-u" . "div_u")
    ("rem-s" . "rem_s")
    ("rem-u" . "rem_u")
    ("shr-s" . "shr_s")
    ("shr-u" . "shr_u")
    ("lt-s" . "lt_s")
    ("lt-u" . "lt_u")
    ("le-s" . "le_s")
    ("le-u" . "le_u")
    ("gt-s" . "gt_s")
    ("gt-u" . "gt_u")
    ("ge-s" . "ge_s")
    ("ge-u" . "ge_u"))
  "The Drogen integer opcode names that differ from their WebAssembly spelling.")

(defparameter *wasm-integer-plain-ops*
  '("add" "sub" "mul" "and" "or" "xor" "shl" "eq" "ne")
  "Integer and bool opcode names spelled the same in Core IR and WebAssembly.")

(defparameter *wasm-integer-unary-ops* '("eqz" "clz" "ctz")
  "Integer unary opcode names spelled the same in Core IR and WebAssembly.")

(defparameter *wasm-float-binary-ops*
  '("add" "sub" "mul" "div" "eq" "ne" "lt" "gt" "le" "ge")
  "Float binary opcode names spelled the same in Core IR and WebAssembly.")

(defparameter *wasm-float-unary-ops* '("abs" "neg")
  "Float unary opcode names spelled the same in Core IR and WebAssembly.")

(defun wasm-binary-op-name (carrier op)
  "The operation part of the WebAssembly mnemonic for a binary op, or nil."
  (cond
    ((member carrier '("f32" "f64") :test #'string=)
     (and (member op *wasm-float-binary-ops* :test #'string=) op))
    (t
     (cond
       ((member op *wasm-integer-plain-ops* :test #'string=) op)
       (t (cdr (assoc op *wasm-integer-op-aliases* :test #'string=)))))))

(defun wasm-unary-op-name (carrier op)
  "The operation part of the WebAssembly mnemonic for a unary op, or nil."
  (cond
    ((member carrier '("f32" "f64") :test #'string=)
     (and (member op *wasm-float-unary-ops* :test #'string=) op))
    (t
     (cond
       ((member op *wasm-integer-unary-ops* :test #'string=) op)
       ((equal op "not") "eqz")
       (t nil)))))

(defun wasm-conversion-mnemonic (opcode)
  "The WebAssembly mnemonic of one explicit numeric conversion, or nil.

   The mnemonic comes from the single conversion table in the checker, so the emitted
   instruction and the checked type always agree. A :noop entry means the conversion is a
   same width reinterpretation that pushes no instruction of its own."
  (let ((entry (and (stringp opcode)
                    (assoc opcode *ir-conversion-ops* :test #'string=))))
    (and entry (fifth entry))))

(defun wasm-opcode-mnemonic (opcode kind)
  "The WebAssembly mnemonic of a Drogen typed opcode, or nil when unsupported."
  (let ((conversion (wasm-conversion-mnemonic opcode)))
    (when conversion
      (return-from wasm-opcode-mnemonic conversion)))
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (cond
      ((or (null prefix) (null op)) nil)
      (t
       (let ((carrier (cond
                        ((or (string= prefix "i32")
                             (string= prefix "u32")
                             (string= prefix "bool"))
                         "i32")
                        ((or (string= prefix "i64") (string= prefix "u64")) "i64")
                        ((string= prefix "f32") "f32")
                        ((string= prefix "f64") "f64")
                        (t nil))))
         (when carrier
           (let ((name (if (eq kind :unary)
                           (wasm-unary-op-name carrier op)
                           (wasm-binary-op-name carrier op))))
             (when name
               (format nil "~A.~A" carrier name)))))))))

;;; -------------------------------------------------------------------------------------
;;; Module records
;;; -------------------------------------------------------------------------------------

(defstruct wasm-function
  (name "" :type string)
  (node nil)
  (params '())
  (locals '())
  (return-type "unit" :type string)
  (body-nodes '())
  (instructions '())
  (temp-count 0 :type integer)
  (temp-types '())
  (index 0))

(defun wasm-function-type (fn)
  "The signature key of fn: the ordered parameter types and the return type."
  (list (mapcar #'cdr (wasm-function-params fn))
        (wasm-function-return-type fn)))

(defun wasm-find-function (name)
  "The function record named name, or nil."
  (find name *wasm-functions* :key #'wasm-function-name :test #'string=))

(defun wasm-local-table (fn)
  "An alist mapping every parameter and local name of fn to its local index."
  (let ((index 0)
        (table '()))
    (dolist (binding (wasm-function-params fn))
      (push (cons (car binding) index) table)
      (setf index (1+ index)))
    (dolist (binding (wasm-function-locals fn))
      (push (cons (car binding) index) table)
      (setf index (1+ index)))
    (nreverse table)))

(defun wasm-type-text (node)
  "The Core IR type text of a type node, or nil when node is not a type."
  (or (ir-canonical-type node)
      (ir-symbol-name node)))

(defun wasm-parse-bindings (node)
  "The ((name . type) ...) alist of a params or locals member."
  (let ((result '()))
    (dolist (entry (rest (ir-children node)))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (wasm-type-text type-node))))
        (when (and name type)
          (push (cons name type) result))))
    (nreverse result)))

(defun wasm-slot-bindings (bindings)
  "The bindings of a locals member that own a WebAssembly local slot.
   A unit binding carries no value and has no WebAssembly value type byte, so it never
   takes a slot, and the slots of the remaining bindings stay monotonically indexed."
  (remove-if (lambda (binding) (equal (cdr binding) "unit")) bindings))

(defstruct wasm-global
  "One module level WebAssembly global of issue #89: its Core IR name, its Core IR type,
   whether the (mut) marker makes it writable, its initializer literal node, and the
   global index its global.get and global.set instructions carry."
  (name "" :type string)
  (type "i32" :type string)
  (mutable nil)
  (value nil)
  (index 0))

(defun wasm-collect-globals (members &optional (start-index 0))
  "An alist of global name to its wasm-global record, in declaration order.
   START-INDEX is the first global index the module globals take, which is zero for a
   module that emits no arena bump pointer and one for a module that does, so the arena
   global of issue #66 stays at index zero and every arena instruction keeps naming it."
  (let ((result '())
        (index start-index)
        (globals-node (ir-member members "globals")))
    (when globals-node
      (dolist (entry (rest (ir-children globals-node)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type (and (third kids) (ir-type-text (third kids))))
               (init-node (fourth kids))
               (init-kids (ir-children init-node))
               (value (third init-kids))
               (mutable (and (fifth kids) t)))
          (when (and name value)
            (push (cons name (make-wasm-global :name name
                                               :type (or type "i32")
                                               :mutable mutable
                                               :value value
                                               :index index))
                  result)
            (setf index (1+ index))))))
    (nreverse result)))

(defun wasm-collect-types (members)
  "An alist of struct type name to its ((field-name . field-type) ...) field alist.
   The layout of each one is recomputed by the shared ir-struct-layout helper of the
   checker, so the offset an emitted access reaches is the one docs/ABI.md section 4.1
   fixes and never a number read back out of the source."
  (let ((result '())
        (types-node (ir-member members "types")))
    (when types-node
      (dolist (entry (rest (ir-children types-node)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type-node (third kids))
               (fields (and type-node (ir-type-fields type-node))))
          (when (and name fields)
            (push (cons name fields) result)))))
    (nreverse result)))

(defun wasm-collect-enums (members)
  "An alist of enum type name to its ((variant . payload-type) ...) alist.
   Every access recomputes the tag, the payload offset, and the total size through the
   shared ir-enum-info helper of the checker, so the offsets an emitted access uses are
   the ones docs/ABI.md section 4.3 fixes and never numbers read back out of the source."
  (let ((result '())
        (types-node (ir-member members "types")))
    (when types-node
      (dolist (entry (rest (ir-children types-node)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type-node (third kids))
               (variants (and type-node (ir-enum-variants type-node))))
          (when (and name variants)
            (push (cons name variants) result)))))
    (nreverse result)))

(defun wasm-collect-arrays (members)
  "An alist of array type name to its (element-type . length) declaration.
   Every access recomputes the stride and the total size through the shared
   ir-array-info helper of the checker, so the number an emitted access uses is the one
   docs/ABI.md section 4.2 fixes and never a number read back out of the source."
  (let ((result '())
        (types-node (ir-member members "types")))
    (when types-node
      (dolist (entry (rest (ir-children types-node)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type-node (third kids))
               (spec (and type-node (ir-array-spec-of type-node))))
          (when (and name spec)
            (push (cons name spec) result)))))
    (nreverse result)))

(defun wasm-collect-functions (members)
  "The wasm-function records of a module, in declaration order."
  (let ((result '())
        (fns-node (ir-member members "fns")))
    (when fns-node
      (dolist (fn-node (rest (ir-children fns-node)))
        (let* ((kids (ir-children fn-node))
               (name (ir-symbol-name (second kids)))
               (fn-members (cddr kids))
               (params-node (ir-member fn-members "params"))
               (ret-node (ir-member fn-members "ret"))
               (locals-node (ir-member fn-members "locals"))
               (body-node (ir-member fn-members "body"))
               (params (if params-node (wasm-parse-bindings params-node) '()))
               (locals (if locals-node
                           (wasm-slot-bindings (wasm-parse-bindings locals-node))
                           '()))
               (ret (if ret-node
                        (or (wasm-type-text (second (ir-children ret-node))) "unit")
                        "unit"))
               (body (if body-node (rest (ir-children body-node)) '())))
          (when name
            (push (make-wasm-function :name name
                                      :node fn-node
                                      :params params
                                      :locals locals
                                      :return-type ret
                                      :body-nodes body)
                  result)))))
    (nreverse result)))

;;; -------------------------------------------------------------------------------------
;;; Lowered instruction forms
;;; -------------------------------------------------------------------------------------
;;;
;;; A lowered instruction is a list (mnemonic . operands). The same list is encoded to
;;; bytes and rendered to text, so the binary and the text emitter always agree.

(defun wasm-lower-atom (node &optional wanted)
  "Lower an atom node to instructions that leave its value on the stack.
   wanted is the Core IR type the context expects, used for value producing if forms."
  (cond
    ((null node)
     (wasm-fail nil "an instruction with a missing operand")
     '())
    ((ir-symbol-name node)
     (let* ((name (ir-symbol-name node))
            (entry (assoc name *wasm-local-table* :test #'string=)))
       (cond
         (entry (list (list "local.get" (cdr entry))))
         (t
          (wasm-diag "DRG-E4001" (ir-span node)
                     :expected "a parameter, local, or temporary in scope"
                     :found name
                     :message (format nil "Symbol ~A has no WebAssembly local slot." name)
                     :repair-hint "declare it in params or in the locals member of the ir-fn")
          '()))))
    ((eq :int (ast-node-kind node))
     (let ((type (getf (ast-node-value node) :type))
           (value (getf (ast-node-value node) :value)))
       (cond
         ((or (equal type "i32") (equal type "u32"))
          (list (list "i32.const" value)))
         ((or (equal type "i64") (equal type "u64"))
          (list (list "i64.const" value)))
         (t
          (wasm-fail (ir-span node) (format nil "an integer literal of type ~A" type))
          '()))))
    ((eq :bool (ast-node-kind node))
     (list (list "i32.const" (if (ast-node-value node) 1 0))))
    ((eq :float (ast-node-kind node))
     (let* ((type (getf (ast-node-value node) :type))
            (raw (getf (ast-node-value node) :raw))
            (value (and (stringp raw)
                        (let ((*read-default-float-format* 'double-float))
                          (ignore-errors (read-from-string raw))))))
       (cond
         ((not (realp value))
          (wasm-fail (ir-span node) "a float literal that is not a readable number")
          '())
         ((equal type "f32") (list (list "f32.const" (float value 1.0))))
         ((equal type "f64") (list (list "f64.const" (float value 1.0d0))))
         (t
          (wasm-fail (ir-span node) (format nil "a float literal of type ~A" type))
          '()))))
    ((eq :unit (ast-node-kind node)) '())
    ((member (ast-node-kind node) '(:string :bytes) :test #'eq)
     (let ((address (ir-data-descriptor node *wasm-data-entries*)))
       (cond
         ((null address)
          (wasm-fail (ir-span node)
                     (format nil "a ~(~A~) literal outside the static data region"
                             (ast-node-kind node)))
          '())
         (t
          (setf *wasm-memory-used* t)
          (list (list "i32.const" address))))))
    ((ir-node-list-p node) (wasm-lower-expression node wanted))
    (t
     (wasm-fail (ir-span node) (format nil "an unsupported ~(~A~) atom" (ast-node-kind node)))
     '())))

(defvar *wasm-actor-used* nil
  "True when the module declares (actor-entries ...) or references any actor built-in (#187).")
(defvar *wasm-actor-entries* nil
  "Ordered list of actor entry function names from (actor-entries ...) (#187).")
(defvar *wasm-actor-quantum* nil
  "Optional --actor-quantum override (#187).")
(defvar *wasm-actor-seed* nil
  "Optional --actor-seed override (#187).")
(defvar *wasm-actor-trace* nil
  "True when --actor-trace is enabled (#187).")
(defvar *wasm-actor-max-fuel* nil
  "Optional initial scheduler fuel budget (#187).")
(defvar *wasm-actor-fn-indices* nil
  "Alist mapping internal guest actor helper name strings to Wasm function indices (#187).")
(defvar *wasm-actor-step-mode* nil
  "True while lowering an actor entry function body into a resumable state machine (#187).")

(defun wasm-lower-actor-call (name args)
  "Lower a call to one of the 14 guest WebAssembly actor built-ins (#187).
   Zero host imports: every call targets an internal guest helper function."
  (let ((index (wa-builtin-index name)))
    (cond
      ((null index)
       (wasm-fail nil (format nil "the actor primitive ~A without a guest helper index" name))
       '())
      (t
       (let ((instructions '()))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg "i32"))))
         (append instructions (list (list "call" index))))))))

(defun wasm-lower-expression (node wanted)
  "Lower a list node in value position: an operator, a call, a global, or an if."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((null head)
       (wasm-fail (ir-span node) "an instruction without a head symbol")
       '())
      ((string= head "binop") (wasm-lower-operator (ir-symbol-name (second kids)) (cddr kids) node))
      ((string= head "unop") (wasm-lower-operator (ir-symbol-name (second kids)) (cddr kids) node))
      ((string= head "call") (wasm-lower-call node))
      ((string= head "fn-ref") (wasm-lower-fn-ref node))
      ((string= head "callback-ref") (wasm-lower-callback-ref node))
      ((string= head "call-indirect") (wasm-lower-call-indirect node))
      ((ir-io-builtin-p head) (wasm-lower-io-call head (rest kids)))
      ((wasm-host-builtin-p head) (wasm-lower-host-call head (rest kids)))
      ((ir-actor-builtin-p head) (wasm-lower-actor-call head (rest kids)))
      ((wasm-memory-builtin-p head) (wasm-lower-memory-primitive head (rest kids)))
      ((string= head "field-get") (wasm-lower-field-access node :load))
      ((string= head "struct-size") (wasm-lower-struct-size node))
      ((string= head "array-get") (wasm-lower-array-access node :load))
      ((string= head "stack-alloc") (wasm-stack-alloc-instructions node))
      ((string= head "stack-field-get") (wasm-lower-field-access node :load))
      ((string= head "stack-array-get") (wasm-lower-array-access node :load))
      ((member head '("array-size" "array-len") :test #'string=)
       (wasm-lower-array-const node head))
      ((member head '("enum-size" "enum-tag") :test #'string=)
       (wasm-lower-enum-const node head))
      ((string= head "enum-is") (wasm-lower-enum-access node :is))
      ((string= head "enum-payload") (wasm-lower-enum-access node :payload))
      ((wasm-opt-res-constructor-p head) (wasm-lower-opt-res-constructor node))
      ((string= head "closure-make") (wasm-lower-closure-make node))
      ((string= head "vtable-ref") (wasm-lower-vtable-ref node))
      ((string= head "dyn-make") (wasm-lower-dyn-make node))
      ((string= head "dyn-call") (wasm-lower-dyn-call node))
      ((wasm-arena-builtin-p head) (wasm-lower-arena-primitive head (rest kids) node))
      ((member head '("str-len" "bytes-len" "slice-len" "bytes-get" "slice-get")
               :test #'string=)
       (wasm-lower-view-primitive node))
      ((string= head "addr-of") (wasm-lower-addr-of node))
      ((string= head "ptr-read") (wasm-lower-ptr-access node :load))
      ((string= head "ptr-write") (wasm-lower-ptr-access node :store))
      ((string= head "ptr-offset") (wasm-lower-ptr-offset node :add))
      ((string= head "ptr-sub") (wasm-lower-ptr-offset node :sub))
      ((string= head "ptr-diff") (wasm-lower-ptr-diff node))
      ((string= head "slice-sub") (wasm-lower-slice-sub node))
      ((string= head "raw-cast") (wasm-lower-raw-cast node))
      ((member head '("borrow" "borrow-mut") :test #'string=)
       (wasm-lower-atom (second kids) wanted))
      ((string= head "const") (wasm-lower-const node))
      ((string= head "global-get") (wasm-lower-global-get node))
      ((string= head "global-set") (wasm-lower-global-set node))
      ((string= head "if") (wasm-lower-if-value node wanted))
      ((find #\. head) (wasm-lower-operator head (rest kids) node))
      (t
       (wasm-fail (ir-span node) (format nil "the instruction ~A in value position" head))
       '()))))

(defun wasm-lower-operator (opcode args node)
  "Lower a typed opcode applied to one or two atom arguments."
  (let ((mnemonic (wasm-opcode-mnemonic opcode
                                        (if (= (length args) 1) :unary :binary))))
    (cond
      ((null opcode)
       (wasm-fail (ir-span node) "a typed operator without a name")
       '())
      ((null mnemonic)
       (wasm-fail (ir-span node) (format nil "the operator ~A" opcode))
       '())
      (t
       (let ((instructions '())
             (wanted (subseq opcode 0 (or (position #\. opcode) 0))))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg wanted))))
         ;; A :noop conversion is a same width reinterpretation: the operand is already on
         ;; the stack, so no opcode byte is emitted at all.
         (if (eq mnemonic :noop)
             instructions
             (append instructions (list (list mnemonic)))))))))

(defun wasm-lower-io-call (name args)
  "Lower a call to one capability gated io primitive of issue #74 from its arguments.
   Every io primitive returns unit and is one function import at the index the used
   import table assigned it, so the lowered form is the arguments followed by a call of
   that index and no drop. print-str takes a str fat pointer, so it loads the payload
   offset at byte 0 and the byte length at byte 4 through a scratch i32 temporary and
   passes both words to env.print_str, which reads the bytes from linear memory."
  (let ((entry (wasm-io-import-entry name))
        (index (wasm-io-import-index-of name)))
    (cond
      ((or (null entry) (null index))
       (wasm-fail nil (format nil "the io primitive ~A without an import index" name))
       '())
      ((string= name "print-str")
       (setf *wasm-memory-used* t)
       (let ((temp (wasm-fresh-temp))
             (arg (first args)))
         (append (wasm-lower-atom arg "i32")
                 (list (list "local.set" temp)
                       (list "local.get" temp)
                       (list "i32.load" 2)
                       (list "local.get" temp)
                       (list "i32.const" 4)
                       (list "i32.add")
                       (list "i32.load" 2)
                       (list "call" index)))))
      (t
       (let ((wanted (wasm-io-entry-core-param entry))
             (instructions '()))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg wanted))))
         (append instructions (list (list "call" index))))))))

(defun wasm-lower-memory-primitive (name args)
  "Lower one linear memory primitive from its argument nodes.
   A store pops the address and the value and pushes nothing; a load pops the address and
   pushes the loaded value. Both set the memory flag, so the module writes its Memory
   section whenever any of the fourteen primitives is used. The mnemonic, the alignment
   exponent, and the value type come from the single shared *ir-memory-ops* table of the
   checker, and the static offset is always zero."
  (let ((spec (ir-memory-op-spec name))
        (instructions '()))
    (setf *wasm-memory-used* t)
    (when spec
      (let ((store-p (ir-memory-op-store-p spec))
            (value-type (ir-memory-op-value-type spec))
            (index 0))
        (dolist (arg args)
          (let ((wanted (if (and store-p (= index 1)) value-type "i32")))
            (setf instructions (append instructions (wasm-lower-atom arg wanted))))
          (setf index (1+ index)))
        (setf instructions
              (append instructions
                      (list (list (ir-memory-op-wasm-mnemonic spec)
                                  (ir-memory-op-wasm-align spec)
                                  *wasm-memory-offset*))))))
    instructions))

(defun wasm-lower-field-access (node kind)
  "Lower (field-get pointer type field) or (field-set pointer type field value).
   A field access is a memory access at a deterministic offset: the pointer is pushed, the
   field offset of docs/ABI.md section 4.1 is added with i32.add, and the exact mem-load or
   mem-store opcode of *ir-memory-ops* transfers the field. A field access uses no new
   WebAssembly opcode, and it sets the memory flag so the module writes its Memory section."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (field (ir-symbol-name (fourth kids)))
         (value (fifth kids)))
    (multiple-value-bind (field-type offset size)
        (ir-struct-field-info type-node field *wasm-types*)
      (declare (ignore size))
      (let ((spec (and field-type (ir-field-memory-op field-type kind))))
        (cond
          ((null spec)
           (wasm-fail (ir-span node)
                      (format nil "a field access of ~A.~A"
                              (or (ir-symbol-name type-node) "a struct") field))
           '())
          (t
           (setf *wasm-memory-used* t)
           (let ((instructions (wasm-lower-atom pointer "i32")))
             (setf instructions
                   (append instructions
                           (list (list "i32.const" offset) (list "i32.add"))))
             (when (eq kind :store)
               (setf instructions
                     (append instructions (wasm-lower-atom value field-type))))
             (append instructions
                     (list (list (ir-memory-op-wasm-mnemonic spec)
                                 (ir-memory-op-wasm-align spec)))))))))))

(defun wasm-lower-struct-size (node)
  "Lower (struct-size type) to the i32 constant of its deterministic byte size."
  (let* ((type-node (second (ir-children node)))
         (size (and type-node (ir-struct-size-of type-node *wasm-types*))))
    (cond
      ((null size)
       (wasm-fail (ir-span node)
                  (format nil "the struct type ~A"
                          (or (ir-symbol-name type-node) "in this position")))
       '())
      (t (list (list "i32.const" size))))))

(defun wasm-lower-array-access (node kind)
  "Lower (array-get pointer name index) or (array-set pointer name index value).
   The index is checked with a single unsigned comparison: i32.ge_u catches both a
   negative index and an index at or past N, and the guarded branch traps through
   unreachable before any address arithmetic reaches memory. The element address is
   pointer + index * stride of docs/ABI.md section 4.2, and the exact mem-load or
   mem-store opcode of the element type transfers the element, so no new opcode is
   introduced and the Memory section is written when an array is accessed."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (index (fourth kids))
         (value (fifth kids)))
    (multiple-value-bind (element length stride align total)
        (ir-array-info type-node *wasm-arrays*)
      (declare (ignore align total))
      (let ((spec (and element (ir-array-memory-op element kind))))
        (cond
          ((null spec)
           (wasm-fail (ir-span node)
                      (format nil "an array access of ~A"
                              (or (ir-symbol-name type-node) "an array")))
           '())
          (t
           (setf *wasm-memory-used* t)
           (let ((instructions
                   (append (wasm-lower-atom index "i32")
                           (list (list "i32.const" length)
                                 (list "i32.ge_u")
                                 (list "if" :void)
                                 (list "unreachable")
                                 (list "end")))))
             (setf instructions
                   (append instructions
                           (wasm-lower-atom pointer "i32")
                           (wasm-lower-atom index "i32")
                           (list (list "i32.const" stride)
                                 (list "i32.mul")
                                 (list "i32.add"))))
             (when (eq kind :store)
               (setf instructions
                     (append instructions (wasm-lower-atom value element))))
             (append instructions
                     (list (list (ir-memory-op-wasm-mnemonic spec)
                                 (ir-memory-op-wasm-align spec)))))))))))

(defun wasm-lower-array-const (node head)
  "Lower (array-size name) or (array-len name) to its i32 constant."
  (let ((type-node (second (ir-children node))))
    (multiple-value-bind (element length stride align total)
        (and type-node (ir-array-info type-node *wasm-arrays*))
      (declare (ignore element stride align))
      (cond
        ((null total)
         (wasm-fail (ir-span node)
                    (format nil "the array type ~A"
                            (or (ir-symbol-name type-node) "in this position")))
         '())
        (t (list (list "i32.const" (if (string= head "array-len") length total))))))))

;;; -------------------------------------------------------------------------------------
;;; Stack aggregate lowering (issue #170)
;;; -------------------------------------------------------------------------------------
;;;
;;; A stack aggregate lives in the shadow stack frame of docs/ABI.md section 5.2, which is
;;; the region the module's stack pointer global points at: the frame reservation of the
;;; function prologue subtracts the frame size from the pointer, so the pointer itself is
;;; the frame base and a stack-alloc site is one i32.add of its deterministic offset. The
;;; field, array, and copy instructions then reach the very same offsets and the very same
;;; mem-load and mem-store opcodes the arena allocated instructions reach, so a byte on the
;;; shadow stack and a byte in the arena are transferred identically.

(defun wasm-stack-alloc-instructions (node)
  "Lower (stack-alloc Type) to the i32 address of its slot in the shadow stack frame."
  (let ((offset (and *wasm-stack-offsets* (gethash node *wasm-stack-offsets*))))
    (cond
      ((null offset)
       (wasm-fail (ir-span node)
                  (format nil "the stack aggregate ~A"
                          (or (ir-symbol-name (second (ir-children node))) "in this position")))
       '())
      (t
       (setf *wasm-memory-used* t)
       (list (list "global.get" (wasm-stack-global-index))
             (list "i32.const" offset)
             (list "i32.add"))))))

(defun wasm-stack-field-copy-instructions (entries destination source)
  "One load and one store per struct field ENTRY, in declaration order."
  (let ((instructions '()))
    (dolist (entry entries)
      (let* ((field-type (second entry))
             (offset (third entry))
             (load (ir-field-memory-op field-type :load))
             (store (ir-field-memory-op field-type :store)))
        (when (and load store)
          (setf instructions
                (append instructions
                        (wasm-lower-atom destination "i32")
                        (list (list "i32.const" offset)
                              (list "i32.add"))
                        (wasm-lower-atom source "i32")
                        (list (list "i32.const" offset)
                              (list "i32.add")
                              (list (ir-memory-op-wasm-mnemonic load)
                                    (ir-memory-op-wasm-align load))
                              (list (ir-memory-op-wasm-mnemonic store)
                                    (ir-memory-op-wasm-align store))))))))
    instructions))

(defun wasm-stack-element-copy-instructions (element length stride destination source)
  "One load and one store per element of a fixed-size array, in index order."
  (let ((load (ir-array-memory-op element :load))
        (store (ir-array-memory-op element :store))
        (instructions '()))
    (if (or (null load) (null store))
        instructions
        (progn
          (dotimes (index length)
            (let ((offset (* index stride)))
              (setf instructions
                    (append instructions
                            (wasm-lower-atom destination "i32")
                            (list (list "i32.const" offset)
                                  (list "i32.add"))
                            (wasm-lower-atom source "i32")
                            (list (list "i32.const" offset)
                                  (list "i32.add")
                                  (list (ir-memory-op-wasm-mnemonic load)
                                        (ir-memory-op-wasm-align load))
                                  (list (ir-memory-op-wasm-mnemonic store)
                                        (ir-memory-op-wasm-align store)))))))
          instructions))))

(defun wasm-stack-copy-instructions (node)
  "Lower (stack-copy dst src type) to the full byte range transfer of one aggregate.
   The transfer walks the scalar layout of the type: one field per field of a struct, one
   element per element of a fixed-size array. Both slots start zero filled, so the padding
   bytes of the source are zero and the destination keeps the same padding, which is the
   value semantics of docs/ABI.md section 5.2 without any bulk copy instruction."
  (let* ((kids (ir-children node))
         (destination (second kids))
         (source (third kids))
         (type-node (fourth kids))
         (fields (ir-struct-fields-for type-node *wasm-types*)))
    (cond
      (fields
       (multiple-value-bind (entries total align) (ir-struct-layout fields)
         (declare (ignore total align))
         (setf *wasm-memory-used* t)
         (wasm-stack-field-copy-instructions entries destination source)))
      (t
       (multiple-value-bind (element length stride align total)
           (ir-array-info type-node *wasm-arrays*)
         (declare (ignore align))
         (cond
           ((null total)
            (wasm-fail (ir-span node)
                       (format nil "the stack aggregate ~A"
                               (or (ir-symbol-name type-node) "in this position")))
            '())
           (t
            (setf *wasm-memory-used* t)
            (wasm-stack-element-copy-instructions element length stride
                                                  destination source))))))))

(defun wasm-stack-frame-enter-instructions (frame-size)
  "The shadow stack frame reservation of one function prologue."
  (list (list "global.get" (wasm-stack-global-index))
        (list "i32.const" frame-size)
        (list "i32.sub")
        (list "i32.const" -8)
        (list "i32.and")
        (list "global.set" (wasm-stack-global-index))))

(defun wasm-stack-frame-leave-instructions (frame-size)
  "The shadow stack frame release of one function exit."
  (list (list "global.get" (wasm-stack-global-index))
        (list "i32.const" frame-size)
        (list "i32.add")
        (list "global.set" (wasm-stack-global-index))))

(defun wasm-instrument-stack-frame (instructions frame-size)
  "Release the frame of FRAME-SIZE on every exit of the instruction list.
   A WebAssembly return leaves the function directly, so every return of the list is
   preceded by the release, and a unit body that falls off its end gets one at the end.
   A trap ends the whole computation, so no release is needed there."
  (let ((result '())
        (leave (wasm-stack-frame-leave-instructions frame-size)))
    (dolist (instruction instructions)
      (when (equal (first instruction) "return")
        (setf result (append result leave)))
      (setf result (append result (list instruction))))
    (append result leave)))

;;; -------------------------------------------------------------------------------------
;;; Enum lowering (issue #63)
;;; -------------------------------------------------------------------------------------
;;;
;;; An enum of docs/ABI.md section 4.3 is addressed through the very same linear memory
;;; primitives a struct or an array reaches: the tag is an i32 at offset 0 and the payload
;;; is one mem-load or mem-store at the payload offset the shared ir-enum-info helper
;;; computes. No new WebAssembly opcode is introduced, and every instruction sets the
;;; memory flag so the module writes its Memory section.

(defun wasm-memory-transfer (type-name kind)
  "The *ir-memory-ops* entry that transfers one scalar of TYPE-NAME in linear memory."
  (let ((spec (ir-field-memory-op type-name kind)))
    (and spec
         (list (ir-memory-op-wasm-mnemonic spec) (ir-memory-op-wasm-align spec)))))

(defun wasm-lower-enum-tag-load (pointer)
  "Instructions that push the i32 discriminant tag at offset 0 of the enum at POINTER."
  (setf *wasm-memory-used* t)
  (append (wasm-lower-atom pointer "i32")
          (list (list "i32.const" 0) (list "i32.add")
                (wasm-memory-transfer "i32" :load))))

(defun wasm-lower-enum-const (node head)
  "Lower (enum-size name) or (enum-tag name variant) to its pure i32 constant."
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (variant (ir-symbol-name (third kids))))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *wasm-enums*))
      (declare (ignore offset align))
      (cond
        ((null entries)
         (wasm-fail (ir-span node)
                    (format nil "the enum type ~A"
                            (or (ir-symbol-name type-node) "in this position")))
         '())
        ((string= head "enum-size") (list (list "i32.const" total)))
        (t
         (let ((entry (find variant entries :key #'first :test #'string=)))
           (if entry
               (list (list "i32.const" (second entry)))
               (progn
                 (wasm-fail (ir-span node)
                            (format nil "the variant ~A" (or variant "in this position")))
                 '()))))))))

(defun wasm-lower-enum-access (node kind)
  "Lower (enum-is ptr name variant), (enum-payload ptr name variant), or
   (enum-set ptr name variant [value]). KIND is :is, :payload, or :set.
   enum-is compares the tag at offset 0 with the discriminant, enum-set writes the tag and
   then the payload, and enum-payload traps through unreachable when the tag disagrees
   before the payload is read."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (variant (ir-symbol-name (fourth kids)))
         (value (fifth kids)))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *wasm-enums*))
      (declare (ignore total align))
      (let ((entry (and entries (find variant entries :key #'first :test #'string=))))
        (cond
          ((null entry)
           (wasm-fail (ir-span node)
                      (format nil "an enum access of ~A.~A"
                              (or (ir-symbol-name type-node) "an enum")
                              (or variant "in this position")))
           '())
          (t
           (setf *wasm-memory-used* t)
           (let ((tag (second entry))
                 (payload (third entry))
                 (instructions '()))
             (cond
               ((eq kind :is)
                (append (wasm-lower-enum-tag-load pointer)
                        (list (list "i32.const" tag) (list "i32.eq"))))
               ((eq kind :set)
                (setf instructions
                      (append (wasm-lower-atom pointer "i32")
                              (list (list "i32.const" 0) (list "i32.add")
                                    (list "i32.const" tag)
                                    (wasm-memory-transfer "i32" :store))))
                (unless (string= payload "unit")
                  (setf instructions
                        (append instructions
                                (wasm-lower-atom pointer "i32")
                                (list (list "i32.const" offset) (list "i32.add"))
                                (wasm-lower-atom value payload)
                                (list (wasm-memory-transfer payload :store)))))
                instructions)
               (t
                (let ((mismatch (list (list "if" :void) (list "unreachable") (list "end"))))
                  (append (wasm-lower-enum-tag-load pointer)
                          (list (list "i32.const" tag) (list "i32.ne"))
                          mismatch
                          (wasm-lower-atom pointer "i32")
                          (list (list "i32.const" offset) (list "i32.add"))
                          (list (wasm-memory-transfer payload :load)))))))))))))

(defun wasm-match-arm-body (arm pointer entries offset)
  "The lowered instructions of one match arm, including the payload load that binds the
   payload to the local the arm names."
  (let* ((kids (ir-children arm))
         (variant (ir-symbol-name (first kids)))
         (bind (ir-symbol-name (second kids)))
         (body (cddr kids))
         (entry (find variant entries :key #'first :test #'string=))
         (instructions '()))
    (when (and entry bind (not (string= bind "_")) (not (string= (third entry) "unit")))
      (let ((transfer (wasm-memory-transfer (third entry) :load))
            (slot (cdr (assoc bind *wasm-local-table* :test #'string=))))
        (cond
          ((null transfer) nil)
          ((null slot)
           (wasm-diag "DRG-E4001" (ir-span arm)
                      :expected "a binding declared in (locals ...)"
                      :found bind
                      :message (format nil "The match bind ~A has no WebAssembly local slot." bind)
                      :repair-hint "list every binding in the locals member of the ir-fn"))
          (t
           (setf *wasm-memory-used* t)
           (setf instructions
                 (append (wasm-lower-atom pointer "i32")
                         (list (list "i32.const" offset) (list "i32.add"))
                         (list transfer)
                         (list (list "local.set" slot))))))))
    (append instructions (wasm-lower-body body))))

(defun wasm-lower-match (node)
  "Lower an exhaustive (match ptr Name arm ...) into a nested if/else chain.
   Every arm but a wildcard arm becomes one tag comparison and one guarded if block, and a
   match without a wildcard arm traps through unreachable on the tag that no arm covers,
   exactly as reading a tag outside the declared range is a trap in docs/ABI.md
   section 4.3. No new WebAssembly opcode is introduced."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (arms (cdddr kids)))
    (multiple-value-bind (entries offset total align) (ir-enum-info type-node *wasm-enums*)
      (declare (ignore total align))
      (cond
        ((null entries)
         (wasm-fail (ir-span node)
                    (format nil "the enum type ~A"
                            (or (ir-symbol-name type-node) "in this position")))
         '())
        (t
         (setf *wasm-memory-used* t)
         (let ((instructions '())
               (depth 0)
               (terminated nil))
           (dolist (arm arms)
             (unless terminated
               (let* ((variant (ir-symbol-name (first (ir-children arm))))
                      (entry (find variant entries :key #'first :test #'string=)))
                 (cond
                   ((equal variant "_")
                    (setf instructions
                          (append instructions
                                  (wasm-match-arm-body arm pointer entries offset)))
                    (setf terminated t))
                   ((null entry) nil)
                   (t
                    (setf instructions
                          (append instructions
                                  (wasm-lower-enum-tag-load pointer)
                                  (list (list "i32.const" (second entry)) (list "i32.eq"))
                                  (list (list "if" :void))
                                  (wasm-match-arm-body arm pointer entries offset)
                                  (list (list "else"))))
                    (setf depth (1+ depth)))))))
           (unless terminated
             (setf instructions (append instructions (list (list "unreachable")))))
           (append instructions
                   (make-list depth :initial-element (list "end")))))))))

;;; -------------------------------------------------------------------------------------
;;; Optional and result lowering (issue #64)
;;; -------------------------------------------------------------------------------------
;;;
;;; An (opt T) value and a (res T E) value are the tagged unions of docs/ABI.md section 4.3,
;;; so every instruction of issue #64 reaches the same mem-load and mem-store opcodes the
;;; enum lowering above reaches. A constructor asks the internal alloc-bytes helper of
;;; issue #66 for one eight byte aligned value, writes the tag at offset 0, writes the
;;; payload at the deterministic payload offset, and leaves the address on the stack. A try
;;; form reads the tag once and returns the value the enclosing function was handed when
;;; the tag names the failing variant, so no exception and no opaque control flow exists.

(defun wasm-opt-res-constructor-variant (head)
  "The variant name an opt or res constructor HEAD builds, or nil."
  (cond
    ((string= head "opt/none") *ir-opt-none-variant*)
    ((string= head "opt/some") *ir-opt-some-variant*)
    ((string= head "res/ok") *ir-res-ok-variant*)
    ((string= head "res/err") *ir-res-err-variant*)
    (t nil)))

(defun wasm-opt-res-constructor-type (node)
  "The canonical type text of the value an opt or res constructor NODE builds, or nil."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((member head '("opt/none" "opt/some") :test #'string=)
       (let ((payload (wasm-type-text (second kids))))
         (and payload (format nil "(opt ~A)" payload))))
      ((member head '("res/ok" "res/err") :test #'string=)
       (let ((ok (wasm-type-text (second kids)))
             (err (wasm-type-text (third kids))))
         (and ok err (format nil "(res ~A ~A)" ok err))))
      (t nil))))

(defun wasm-opt-res-constructor-value (node)
  "The payload value node of one opt or res constructor NODE, or nil when it carries none."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((string= head "opt/some") (third kids))
      ((member head '("res/ok" "res/err") :test #'string=) (fourth kids))
      (t nil))))

(defun wasm-lower-opt-res-constructor (node)
  "Lower one opt or res constructor to a fresh tagged union value.
   The result is one i32 address, so the constructor composes with every atom position a
   pointer already occupies, and the payload bytes live exactly where enum-payload of
   issue #63 reads them."
  (let* ((head (ir-head node))
         (type-text (wasm-opt-res-constructor-type node))
         (value-node (wasm-opt-res-constructor-value node)))
    (multiple-value-bind (entries offset total align)
        (and type-text (ir-enum-info type-text *wasm-enums*))
      (declare (ignore align))
      (let* ((variant (wasm-opt-res-constructor-variant head))
             (entry (and entries (find variant entries :key #'first :test #'string=))))
        (cond
          ((null entry)
           (wasm-fail (ir-span node) (format nil "an opt or res constructor ~A" head))
           '())
          ((null *wasm-arena-alloc-index*)
           (wasm-fail (ir-span node) "the internal alloc-bytes helper")
           '())
          (t
           (setf *wasm-memory-used* t)
           (let* ((temp (wasm-fresh-temp))
                  (instructions
                    (append
                     (list (list "i32.const" total))
                     (list (list "call" *wasm-arena-alloc-index*))
                     (list (list "local.set" temp))
                     (list (list "local.get" temp)
                           (list "i32.const" 0)
                           (list "i32.add")
                           (list "i32.const" (second entry))
                           (wasm-memory-transfer "i32" :store))))) 
             (unless (string= (third entry) "unit")
               (setf instructions
                     (append instructions
                             (list (list "local.get" temp)
                                   (list "i32.const" offset)
                                   (list "i32.add"))
                             (wasm-lower-atom value-node (third entry))
                             (list (wasm-memory-transfer (third entry) :store)))))
             (append instructions (list (list "local.get" temp))))))))))

(defun wasm-lower-closure-make (node)
  "Lower (closure-make EnvType ClosureType slot capture ...) to one environment record.
   The record is allocated out of the arena of issue #66 with its deterministic byte size,
   the table slot of the lifted trampoline is stored at offset 0, and every captured value
   is stored at the offset the shared ir-struct-layout helper of issue #61 fixes. The
   result is the i32 pointer of the record, which is what the closure type of issue #88
   carries, so the closure call of wasm-lower-call-indirect reads the slot back and passes
   the pointer as the environment argument."
  (let* ((kids (ir-children node))
         (env-node (second kids))
         (slot-node (fourth kids))
         (captures (cddddr kids))
         (total (and env-node (ir-struct-size-of env-node *wasm-types*))))
    (cond
      ((null total)
       (wasm-fail (ir-span node) "a closure environment record type")
       '())
      ((null *wasm-arena-alloc-index*)
       (wasm-fail (ir-span node) "the internal alloc-bytes helper")
       '())
      (t
       (setf *wasm-memory-used* t)
       (let* ((temp (wasm-fresh-temp))
              (instructions
                (append (list (list "i32.const" total))
                        (list (list "call" *wasm-arena-alloc-index*))
                        (list (list "local.set" temp))
                        (list (list "local.get" temp)
                              (list "i32.const" 0)
                              (list "i32.add")))))
         ;; The slot word of the trampoline sits at offset 0 of the record.
         (setf instructions
               (append instructions
                       (wasm-lower-atom slot-node "i32")
                       (list (wasm-memory-transfer "i32" :store))))
         (loop for capture in captures
               for index from 0
               do (multiple-value-bind (field-type offset)
                      (wasm-closure-capture-field env-node index)
                    (if (null offset)
                        (progn
                          (wasm-fail (ir-span node)
                                     (format nil "the closure capture field ~D" index))
                          (return))
                        (setf instructions
                              (append instructions
                                      (list (list "local.get" temp)
                                            (list "i32.const" offset)
                                            (list "i32.add"))
                                      (wasm-lower-atom capture field-type)
                                      (list (wasm-memory-transfer field-type :store)))))))
         (append instructions (list (list "local.get" temp))))))))

(defun wasm-closure-capture-field (env-node index)
  "The (values field-type offset) of the capture field at INDEX of one closure record."
  (let ((name (ir-symbol-name env-node)))
    (when name
      (let ((fields (cdr (assoc name *wasm-types* :test #'string=))))
        (multiple-value-bind (entries total align) (ir-struct-layout fields)
          (declare (ignore total align))
          (let ((entry (nth (1+ index) entries)))
            (if entry
                (values (second entry) (third entry))
                (values nil nil))))))))

(defun wasm-lower-try (node)
  "Lower (try expr (x T) (er E) body ...) into an early return of the failing variant.
   The operand is evaluated once into a scratch local, its tag at offset 0 is compared
   with the discriminant of the failing variant of the enclosing return type, and the
   address itself is returned when the comparison holds. The deferred cleanup of every
   lexical scope the early return exits, the flush section of issue #179, is lowered
   inside that branch before the return. Otherwise the payload of the remaining variant is
   loaded into the local the binding names and the body runs."
  (let* ((kids (ir-children node))
         (expr (second kids))
         (ok-binding (third kids))
         (bind-node (first (ir-children ok-binding)))
         (bind (ir-symbol-name bind-node))
         (flush-nodes (ir-try-flush-nodes node))
         (body (ir-try-body-nodes node))
         (return-type *wasm-current-return*))
    (multiple-value-bind (entries offset total align)
        (and return-type (ir-enum-info return-type *wasm-enums*))
      (declare (ignore total align))
      (cond
        ((null entries)
         (wasm-fail (ir-span node)
                    "a try inside a function that returns an opt or a res value")
         '())
        (t
         (setf *wasm-memory-used* t)
         (let* ((fail-tag (second (first entries)))
                (hit (second entries))
                (temp (wasm-fresh-temp))
                (instructions
                  (append
                   (wasm-lower-atom expr return-type)
                   (list (list "local.set" temp))
                   (list (list "local.get" temp)
                         (list "i32.const" 0)
                         (list "i32.add")
                         (wasm-memory-transfer "i32" :load)
                         (list "i32.const" fail-tag)
                         (list "i32.eq"))
                   (list (list "if" :void))
                   (wasm-lower-body flush-nodes)
                   (list (list "local.get" temp))
                   (list (list "return"))
                   (list (list "end")))))
           (when (and hit bind (not (string= bind "_")) (not (string= (third hit) "unit")))
             (let ((slot (cdr (assoc bind *wasm-local-table* :test #'string=))))
               (when slot
                 (setf instructions
                       (append instructions
                               (list (list "local.get" temp)
                                     (list "i32.const" offset)
                                     (list "i32.add"))
                               (list (wasm-memory-transfer (third hit) :load))
                               (list (list "local.set" slot)))))))
           (append instructions (wasm-lower-body body))))))))

(defun wasm-arena-builtin-return-type (name)
  "The Core IR return type of one arena primitive of issue #66."
  (cond
    ((string= name *wasm-arena-reset-name*) "unit")
    (t "i32")))

(defun wasm-lower-arena-primitive (name args node)
  "Lower one arena primitive of issue #66 or one dynamic linear memory primitive of
   issue #107 to Wasm instructions.
   arena-mark is a single global.get of the bump pointer. alloc-bytes pushes its size then
   calls the internal alloc-bytes helper, and arena-reset pushes its mark then calls the
   internal reset helper, because both need scratch space that a caller local cannot
   supply. Every one of them marks the module as using the arena, so the Memory and Global
   sections of the bump allocator are written.
   mem-pages lowers to memory.size, which pushes the page count of the linear memory, and
   mem-grow lowers to memory.grow, which pushes the delta and leaves the previous page
   count on the stack, or -1 when the request would pass the maximum of the Memory
   section. Neither of the two needs the bump pointer global, so they only set the memory
   flag."
  (cond
    ((string= name *wasm-mem-pages-name*)
     (setf *wasm-memory-used* t)
     (if args
         (progn
           (wasm-fail (ir-span node) "a mem-pages with arguments")
           '())
         (list (list "memory.size" 0))))
    ((string= name *wasm-mem-grow-name*)
     (setf *wasm-memory-used* t)
     (if (or (null args) (cdr args))
         (progn
           (wasm-fail (ir-span node) "a mem-grow without exactly one argument")
           '())
         (append (wasm-lower-atom (first args) "i32")
                 (list (list "memory.grow" 0)))))
    (t
     (setf *wasm-arena-used* t)
     (setf *wasm-memory-used* t)
     (cond
       ((string= name *wasm-arena-mark-name*)
        (if args
            (progn
              (wasm-fail (ir-span node) "an arena-mark without arguments")
              '())
            (list (list "global.get" *wasm-arena-global-index*))))
       (t
        (let ((index (if (string= name *wasm-arena-reset-name*)
                         *wasm-arena-reset-index*
                         *wasm-arena-alloc-index*))
              (instructions '()))
          (cond
            ((null index)
             (wasm-fail (ir-span node) "an arena helper the module did not reserve")
             '())
            (t
             (dolist (arg args)
               (setf instructions (append instructions (wasm-lower-atom arg "i32"))))
             (append instructions (list (list "call" index)))))))))))

;;; -------------------------------------------------------------------------------------
;;; View primitives (issue #67)
;;; -------------------------------------------------------------------------------------
;;;
;;; A str, bytes, or (slice T) value is an i32 address of the eight byte fat pointer
;;; descriptor that docs/ABI.md section 5 fixes: the payload offset at byte 0 and the
;;; length at byte 4. str-len, bytes-len, and slice-len load the length word. bytes-get
;;; loads the length, traps through unreachable when the unsigned index is at or past it,
;;; and then loads the addressed byte with i32.load8_u. slice-get does the same with the
;;; element stride of docs/ABI.md section 4.2 and the element mem-load opcode. Every one
;;; of them sets the memory flag so the Memory section is written.

(defun wasm-atom-type-text (node)
  "The Core IR type text of the atom NODE in the function being emitted, or nil."
  (cond
    ((null node) nil)
    ((ir-symbol-name node)
     (let ((entry (assoc (ir-symbol-name node) *wasm-local-types* :test #'string=)))
       (and entry (cdr entry))))
    ((eq :string (ast-node-kind node)) "str")
    ((eq :bytes (ast-node-kind node)) "bytes")
    (t nil)))

(defun wasm-lower-view-length (node)
  "Lower one view length instruction to a load of the length word at offset 4."
  (let ((view (second (ir-children node))))
    (setf *wasm-memory-used* t)
    (append (wasm-lower-atom view "i32")
            (list (list "i32.const" 4)
                  (list "i32.add")
                  (list "i32.load" 2)))))

(defun wasm-lower-view-bounds-check (view index)
  "Lower INDEX, push the length of VIEW, and trap unless index < len (unsigned)."
  (append (wasm-lower-atom index "i32")
          (wasm-lower-atom view "i32")
          (list (list "i32.const" 4)
                (list "i32.add")
                (list "i32.load" 2))
          (list (list "i32.ge_u")
                (list "if" :void)
                (list "unreachable")
                (list "end"))))

(defun wasm-lower-view-payload-address (view index stride)
  "Push the payload offset of VIEW plus INDEX times STRIDE."
  (append (wasm-lower-atom view "i32")
          (list (list "i32.load" 2))
          (wasm-lower-atom index "i32")
          (if (= stride 1)
              nil
              (list (list "i32.const" stride)
                    (list "i32.mul")))
          (list (list "i32.add"))))

(defun wasm-lower-view-primitive (node)
  "Lower one view primitive of issue #67."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (setf *wasm-memory-used* t)
    (cond
      ((member head '("str-len" "bytes-len" "slice-len") :test #'string=)
       (wasm-lower-view-length node))
      ((string= head "bytes-get")
       (let ((view (second kids))
             (index (third kids)))
         (append (wasm-lower-view-bounds-check view index)
                 (wasm-lower-view-payload-address view index 1)
                 (list (list "i32.load8_u" 0)))))
      ((string= head "slice-get")
       (let* ((view (second kids))
              (index (third kids))
              (view-type (wasm-atom-type-text view))
              (element (and view-type (ir-slice-element-type view-type))))
         (multiple-value-bind (size align) (ir-scalar-size-align element)
           (let ((spec (and size (ir-field-memory-op element :load)))
                 (stride (and size (ir-align-up size (min align *ir-max-align*)))))
             (cond
               ((or (null spec) (null stride))
                (wasm-fail (ir-span node)
                           (format nil "a slice-get of element type ~A"
                                   (or element "unknown")))
                '())
               (t
                (append (wasm-lower-view-bounds-check view index)
                        (wasm-lower-view-payload-address view index stride)
                        (list (list (ir-memory-op-wasm-mnemonic spec)
                                    (ir-memory-op-wasm-align spec))))))))))
      (t
       (wasm-fail (ir-span node) (format nil "the view primitive ~A" head))
       '()))))

(defun wasm-ptr-access-info (pointer node)
  "The (values pointee spec align) of the typed pointer atom POINTER of NODE, or nil.
   POINTEE is the type the pointer addresses, SPEC is the *ir-memory-ops* entry that
   transfers one value of that type, and ALIGN is the alignment of the pointee capped at
   *ir-max-align*, which is the alignment the trap check of docs/ABI.md section 5.1
   compares the address against. Reports DRG-E4001 and returns nil when the operand is
   not a typed pointer the backend can address."
  (let* ((pointer-type (wasm-atom-type-text pointer))
         (pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
    (multiple-value-bind (size align) (ir-scalar-size-align pointee)
      (let ((spec (and size (ir-field-memory-op pointee :load))))
        (cond
          ((null spec)
           (wasm-fail (ir-span node)
                      (format nil "a typed pointer access of ~A"
                              (or pointer-type "an unknown type")))
           nil)
          (t (values pointee spec (min align *ir-max-align*))))))))

(defun wasm-lower-ptr-alignment-check (pointer align)
  "Instructions that trap unless the address in POINTER is aligned to ALIGN bytes.
   The address is masked with ALIGN minus one and the mask is tested for a non zero
   result, so a misaligned address reaches the unreachable trap before any byte of the
   access is transferred, the rule of docs/ABI.md section 5.1."
  (append (wasm-lower-atom pointer "i32")
          (list (list "i32.const" (1- align))
                (list "i32.and")
                (list "if" :void)
                (list "unreachable")
                (list "end"))))

(defun wasm-lower-ptr-access (node kind)
  "Lower (ptr-read p) or (ptr-write p value) to one checked linear memory access.
   The address of the pointer operand is checked against the natural alignment of the
   pointee before the transfer, and the mnemonic and the alignment exponent of the access
   come from the single *ir-memory-ops* table of the checker, so the extent trap of an
   access that runs past the last page is the one WebAssembly reports for the address.
   A store pops the address and the value and pushes nothing, a load pushes the value."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (value (third kids)))
    (multiple-value-bind (pointee spec align) (wasm-ptr-access-info pointer node)
      (cond
        ((null spec) '())
        (t
         (setf *wasm-memory-used* t)
         (let ((instructions (append (wasm-lower-ptr-alignment-check pointer align)
                                     (wasm-lower-atom pointer "i32"))))
           (when (eq kind :store)
             (setf instructions (append instructions (wasm-lower-atom value pointee))))
           (append instructions
                   (list (wasm-memory-transfer pointee kind)))))))))

;;; -------------------------------------------------------------------------------------
;;; Pointer arithmetic and slice sub-ranging (issue #172)
;;; -------------------------------------------------------------------------------------
;;;
;;; The four checked primitives of docs/POINTER_ARITH.md sections 2 and 4 build on the
;;; typed pointers of issue #169. The element step step(T) is size-of(T) read from the
;;; shared ir-scalar-size-align helper of the checker, never from a backend table. Every
;;; address is computed in the 64 bit signed arithmetic of section 3.3 and is narrowed by
;;; one i32.wrap_i64 after the range check of section 2.3, so the emitted code contains no
;;; wrapping path and no 32 bit signed overflow. ptr-offset, ptr-sub, and ptr-diff read no
;;; byte of the linear memory, so they leave the memory flag alone; slice-sub writes the
;;; two words of its result descriptor with the ordinary store of the target.

(defparameter *wasm-ptr-mem-guard* 8
  "The first allocatable address of the region map of docs/ABI.md section 3.3, the
  DRG_MEM_GUARD of docs/POINTER_ARITH.md section 2.3. A pointer arithmetic result below
  it is a trap on both backends.")

(defun wasm-ptr-arith-step (pointer node)
  "The element step step(T) of the typed pointer atom POINTER, or nil.
   Reports DRG-E4001 and returns nil when the operand is not a typed pointer whose element
   type has a byte size, which is the rule of docs/POINTER_ARITH.md section 2.2."
  (let* ((pointer-type (wasm-atom-type-text pointer))
         (pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
    (multiple-value-bind (size align) (ir-scalar-size-align pointee)
      (declare (ignore align))
      (cond
        ((or (null size) (< size 1))
         (wasm-fail (ir-span node)
                    (format nil "pointer arithmetic on ~A"
                            (or pointer-type "an unknown type")))
         nil)
        (t size)))))

(defun wasm-ptr-arith-range-check (temp)
  "Instructions that trap unless the 64 bit signed address in TEMP is usable.
   The two comparisons are the checked contract of docs/POINTER_ARITH.md section 2.3 in
   the order that section fixes: first the guard of 0x0008, then the byte size of the
   linear memory. A result equal to the memory size is the one past the end pointer and
   is a legal result, so the second comparison is strictly greater than."
  (list (list "local.get" temp)
        (list "i64.const" *wasm-ptr-mem-guard*)
        (list "i64.lt_s")
        (list "if" :void)
        (list "unreachable")
        (list "end")
        (list "local.get" temp)
        (list "i64.const" *wasm-mem-size*)
        (list "i64.gt_s")
        (list "if" :void)
        (list "unreachable")
        (list "end")))

(defun wasm-lower-ptr-offset (node kind)
  "Lower (ptr-offset p n) or (ptr-sub p n) to the checked address arithmetic.
   KIND is :add for (ptr-offset p n) and :sub for (ptr-sub p n). The address is computed
   once in 64 bit signed arithmetic, held in one i64 scratch local across the range check
   of section 2.3, and narrowed by one i32.wrap_i64 that runs after the check."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (count (third kids))
         (step (wasm-ptr-arith-step pointer node)))
    (cond
      ((null step) '())
      (t
       (let ((temp (wasm-fresh-temp-of-type "i64")))
         (append (wasm-lower-atom pointer "i32")
                 (list (list "i64.extend_i32_s"))
                 (wasm-lower-atom count "i32")
                 (list (list "i64.extend_i32_s")
                       (list "i64.const" step)
                       (list "i64.mul")
                       (list (if (eq kind :sub) "i64.sub" "i64.add"))
                       (list "local.set" temp))
                 (wasm-ptr-arith-range-check temp)
                 (list (list "local.get" temp)
                       (list "i32.wrap_i64"))))))))

(defun wasm-lower-ptr-diff (node)
  "Lower (ptr-diff a b) to the signed element distance of section 2.5.
   The byte delta of the two carriers is computed in 64 bit signed arithmetic, the
   remainder of the division by step(T) is the trap of section 3.2, and the quotient is
   the i64 result."
  (let* ((kids (ir-children node))
         (a (second kids))
         (b (third kids))
         (step (wasm-ptr-arith-step a node)))
    (cond
      ((null step) '())
      (t
       (let ((temp (wasm-fresh-temp-of-type "i64")))
         (append (wasm-lower-atom a "i32")
                 (list (list "i64.extend_i32_s"))
                 (wasm-lower-atom b "i32")
                 (list (list "i64.extend_i32_s")
                       (list "i64.sub")
                       (list "local.set" temp)
                       ;; The remainder is the trap of section 3.2, so the temp is pushed
                       ;; again as the dividend of the i64.rem_s that tests it.
                       (list "local.get" temp)
                       (list "i64.const" step)
                       (list "i64.rem_s")
                       (list "i64.eqz")
                       (list "i32.eqz")
                       (list "if" :void)
                       (list "unreachable")
                       (list "end")
                       (list "local.get" temp)
                       (list "i64.const" step)
                       (list "i64.div_s"))))))))

(defun wasm-lower-slice-sub (node)
  "Lower (slice-sub s start end) to the half open range check and result descriptor of
   docs/POINTER_ARITH.md section 4.2.
   The four comparisons of the half open rule run first, then the payload offset is
   computed in the 64 bit arithmetic of section 2.3 with the same range check, and the
   two words of the new descriptor are stored ptr then len into one eight byte arena
   slot, which is the address the form yields."
  (let* ((kids (ir-children node))
         (view (second kids))
         (start (third kids))
         (end (fourth kids))
         (view-type (wasm-atom-type-text view))
         (element (and view-type (ir-slice-element-type view-type)))
         (step (and element (nth-value 0 (ir-scalar-size-align element)))))
    (cond
      ((or (null step) (< step 1))
       (wasm-fail (ir-span node)
                  (format nil "a slice-sub of ~A" (or view-type "an unknown type")))
       '())
      ((null *wasm-arena-alloc-index*)
       (wasm-fail (ir-span node) "the internal alloc-bytes helper")
       '())
      (t
       (setf *wasm-memory-used* t)
       (let ((start-temp (wasm-fresh-temp))
             (end-temp (wasm-fresh-temp))
             (slot-temp (wasm-fresh-temp))
             (address (wasm-fresh-temp-of-type "i64")))
         (append (wasm-lower-atom start "i32")
                 (list (list "local.set" start-temp)
                       (list "local.get" start-temp)
                       (list "i32.const" 0)
                       (list "i32.lt_s")
                       (list "if" :void)
                       (list "unreachable")
                       (list "end"))
                 (wasm-lower-atom end "i32")
                 (list (list "local.set" end-temp)
                       (list "local.get" end-temp)
                       (list "i32.const" 0)
                       (list "i32.lt_s")
                       (list "if" :void)
                       (list "unreachable")
                       (list "end")
                       (list "local.get" start-temp)
                       (list "local.get" end-temp)
                       (list "i32.gt_s")
                       (list "if" :void)
                       (list "unreachable")
                       (list "end")
                       (list "local.get" end-temp))
                 (wasm-lower-atom view "i32")
                 (list (list "i32.const" 4)
                       (list "i32.add")
                       (list "i32.load" 2)
                       (list "i32.gt_u")
                       (list "if" :void)
                       (list "unreachable")
                       (list "end")
                       (list "i32.const" 8)
                       (list "call" *wasm-arena-alloc-index*)
                       (list "local.set" slot-temp))
                 (wasm-lower-atom view "i32")
                 (list (list "i32.load" 2)
                       (list "i64.extend_i32_s")
                       (list "local.get" start-temp)
                       (list "i64.extend_i32_s")
                       (list "i64.const" step)
                       (list "i64.mul")
                       (list "i64.add")
                       (list "local.set" address))
                 (wasm-ptr-arith-range-check address)
                 (list (list "local.get" slot-temp)
                       (list "local.get" address)
                       (list "i32.wrap_i64")
                       (list "i32.store" 2)
                       (list "local.get" slot-temp)
                       (list "i32.const" 4)
                       (list "i32.add")
                       (list "local.get" end-temp)
                       (list "local.get" start-temp)
                       (list "i32.sub")
                       (list "i32.store" 2)
                       (list "local.get" slot-temp))))))))

(defun wasm-lower-raw-cast (node)
  "Lower (raw-cast T x) of issue #181 to the operand itself.
   A raw pointer cast of docs/CAPABILITIES.md section 8.2 reinterprets one i32 address word
   between an integer address and a typed pointer, and both ends are carried by the same
   i32 word on this backend, so the cast emits no byte of its own and no memory is
   touched: the operand is pushed as one i32 word whichever word type the cast names.
   The emitted bytes of a program that casts an address therefore depend only on the
   operand it casts, which keeps the two backends in step."
  (wasm-lower-atom (third (ir-children node)) "i32"))

(defun wasm-lower-addr-of (node)
  "Lower (addr-of place) to one eight byte aligned arena slot holding a copy of PLACE.
   The alloc-bytes helper of the arena of issue #66 hands back an eight byte aligned non
   zero address, so the pointer the form yields satisfies the non null and alignment
   invariants of docs/ABI.md section 5.1 without a separate check. The value of the place
   is stored at offset 0 of the slot and the address of the slot is the result."
  (let* ((kids (ir-children node))
         (place (second kids))
         (place-type (wasm-atom-type-text place)))
    (multiple-value-bind (size align) (ir-scalar-size-align place-type)
      (let ((spec (and size (ir-field-memory-op place-type :store))))
        (declare (ignore align))
        (cond
          ((null spec)
           (wasm-fail (ir-span node)
                      (format nil "an addr-of of a place of type ~A"
                              (or place-type "unknown")))
           '())
          ((null *wasm-arena-alloc-index*)
           (wasm-fail (ir-span node) "the internal alloc-bytes helper")
           '())
          (t
           (setf *wasm-memory-used* t)
           (let* ((temp (wasm-fresh-temp))
                  (instructions
                    (append (list (list "i32.const" size))
                            (list (list "call" *wasm-arena-alloc-index*))
                            (list (list "local.set" temp))
                            (list (list "local.get" temp))
                            (wasm-lower-atom place place-type)
                            (list (list (ir-memory-op-wasm-mnemonic spec)
                                        (ir-memory-op-wasm-align spec)
                                        *wasm-memory-offset*)))))
             (append instructions (list (list "local.get" temp))))))))))

(defun wasm-collect-fn-refs (node functions &optional vtables)
  "An alist of function name to its funcref table slot for the module NODE.
   Every function of FUNCTIONS that some (fn-ref name) node of the module mentions, or
   that appears as a vtable wrapper in VTABLES (issue #174), takes one slot numbered
   from zero in declaration order, so the table of a module is a deterministic function
   of its source."
  (let ((referenced '())
        (result '()))
    (labels ((walk (item)
               (cond
                 ((null item) nil)
                 ((not (ast-node-p item)) nil)
                 ((ir-node-list-p item)
                  (when (member (ir-head item) '("fn-ref" "callback-ref") :test #'string=)
                    (let ((name (if (equal "callback-ref" (ir-head item))
                                    (ir-symbol-name (third (ir-children item)))
                                    (ir-symbol-name (second (ir-children item))))))
                      (when name (push name referenced))))
                  (dolist (child (ir-children item)) (walk child))))))
      (walk node)
      (dolist (vt vtables)
        (dolist (wname (sixth vt))
          (when wname (push wname referenced))))
      (setf referenced (nreverse referenced))
      (let ((slot 0))
        (dolist (fn functions)
          (let ((name (wasm-function-name fn)))
            (when (member name referenced :test #'string=)
              (push (cons name slot) result)
              (setf slot (1+ slot)))))))
    (nreverse result)))

(defun wasm-module-type-list ()
  "The ordered Type section signature list of the module being emitted.
   It is recomputed with the same rule wasm-assemble-module applies, so the type index a
   call_indirect carries is always the one the Type section gives the same signature."
  (let ((types (append (mapcar #'wasm-io-signature *wasm-io-imports*)
                       (mapcar #'wasm-extern-signature *wasm-extern-imports*))))
    (dolist (fn *wasm-functions*)
      (let ((key (wasm-function-type fn)))
        (unless (position key types :test #'equal)
          (setf types (append types (list key))))))
    types))

(defun wasm-lower-fn-ref (node)
  "Lower (fn-ref name) to the i32.const of the table slot of the named function."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (slot (and name (wasm-fn-table-slot name))))
    (cond
      ((null name)
       (wasm-fail (ir-span node) "a function reference without a name")
       '())
      ((null slot)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a function referenced by the module"
                  :found name
                  :message (format nil "The function ~A has no funcref table slot." name)
                  :repair-hint "reference a function declared in (fns ...)")
       '())
      (t
       (list (list "i32.const" slot))))))

(defun wasm-lower-vtable-ref (node)
  "Lower (vtable-ref Name) to the i32.const byte offset of the static vtable record."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (offset (and name (cdr (assoc name *wasm-vtable-offsets* :test #'string=)))))
    (cond
      ((null name)
       (wasm-fail (ir-span node) "a vtable-ref without a name")
       '())
      ((null offset)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a vtable emitted in the static data region"
                  :found name
                  :message (format nil "The vtable ~A has no static data offset." name)
                  :repair-hint "emit the vtable in (vtables ...)")
       '())
      (t
       (setf *wasm-memory-used* t)
       (list (list "i32.const" offset))))))

(defun wasm-lower-dyn-make (node)
  "Lower (dyn-make (dyn T) %data %vtable) to one 8-byte {data_ptr, vtable_ptr} descriptor
   allocated in the bump arena (docs/DYN_TRAITS.md section 3.1 & 4.2)."
  (let* ((kids (ir-children node))
         (data-node (third kids))
         (vt-node (fourth kids)))
    (cond
      ((null *wasm-arena-alloc-index*)
       (wasm-fail (ir-span node) "the internal alloc-bytes helper for dyn-make")
       '())
      (t
       (setf *wasm-memory-used* t)
       (let ((temp (wasm-fresh-temp)))
         (append (list (list "i32.const" 8)
                       (list "call" *wasm-arena-alloc-index*)
                       (list "local.set" temp)
                       (list "local.get" temp))
                 (wasm-lower-atom data-node "i32")
                 (list (list "i32.store" 2 0)
                       (list "local.get" temp))
                 (wasm-lower-atom vt-node "i32")
                 (list (list "i32.store" 2 4)
                       (list "local.get" temp))))))))

(defun wasm-dyn-method-info (tname mname)
  "Return (values method-entry method-index) for method MNAME of trait TNAME."
  (let* ((trait-entry (assoc tname *wasm-dyn-traits* :test #'string=))
         (methods (cdr trait-entry))
         (idx (and methods (position mname methods :key #'first :test #'string=))))
    (when idx
      (values (nth idx methods) idx))))

(defun wasm-lower-dyn-call (node)
  "Lower (dyn-call Trait method %obj %arg ...) using the exact 5-step sequence of
   docs/DYN_TRAITS.md section 4.4:
     1. load data_ptr at offset 0
     2. load vtable_ptr at offset 4
     3. load slot_i at offset 8 + 4 * i
     4. push data_ptr, then method arguments in declaration order
     5. call_indirect with the wrapper signature type index and table 0."
  (let* ((kids (ir-children node))
         (tname (ir-symbol-name (second kids)))
         (mname (ir-symbol-name (third kids)))
         (obj-node (fourth kids))
         (args (cddddr kids)))
    (multiple-value-bind (method-entry method-index) (wasm-dyn-method-info tname mname)
      (cond
        ((null method-entry)
         (wasm-diag "DRG-E4001" (ir-span node)
                    :expected "a trait method declared in (traits ...)"
                    :found (format nil "~A/~A" (or tname "?") (or mname "?"))
                    :message "The target trait method of dyn-call is missing from (traits ...)."
                    :repair-hint "declare the trait and method in (traits ...)")
         '())
        (t
         (let* ((params (second method-entry))
                (ret (third method-entry))
                (key (list (cons "i32" params) ret))
                (type-index (position key (wasm-module-type-list) :test #'equal)))
           (cond
             ((null type-index)
              (wasm-diag "DRG-E4001" (ir-span node)
                         :expected "a dyn-call wrapper signature in the Type section"
                         :found (format nil "~S" key)
                         :message "No wrapper function with the dyn-call signature exists in the Type section."
                         :repair-hint "ensure a vtable wrapper is emitted for this trait method")
              '())
             (t
              (setf *wasm-memory-used* t)
              (let ((arg-insts '()))
                (dolist (arg args)
                  (setf arg-insts (append arg-insts (wasm-lower-atom arg))))
                ;; Emit exact three i32.load immediates: align=2 offset=0, offset=4, offset=8+4*i.
                (append (wasm-lower-atom obj-node "i32")
                        (list (list "i32.load" 2 0))
                        arg-insts
                        (wasm-lower-atom obj-node "i32")
                        (list (list "i32.load" 2 4)
                              (list "i32.load" 2 (+ 8 (* 4 method-index)))
                              (list "call_indirect" type-index))))))))))))

(defun wasm-lower-callback-ref (node)
  "Lower (callback-ref cb-name fn-name) to the i32.const of the funcref table slot of
   the top-level target function."
  (let* ((name (ir-symbol-name (third (ir-children node))))
         (slot (and name (wasm-fn-table-slot name))))
    (cond
      ((null name)
       (wasm-fail (ir-span node) "a callback-ref without a target function name")
       '())
      ((null slot)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a top-level function referenced by the module"
                  :found name
                  :message (format nil "The callback target ~A has no funcref table slot." name)
                  :repair-hint "reference a top-level function declared in (fns ...)")
       '())
      (t (list (list "i32.const" slot))))))

(defun wasm-callee-type-text (node)
  "The function type text of the callee atom NODE, or nil when it has none."
  (cond
    ((null node) nil)
    ((ir-symbol-name node) (wasm-atom-type-text node))
    ((and (ir-node-list-p node) (equal "fn-ref" (ir-head node)))
     (let* ((name (ir-symbol-name (second (ir-children node))))
            (callee (and name (wasm-find-function name))))
       (and callee
            (ir-fn-type-text (mapcar #'cdr (wasm-function-params callee))
                             (wasm-function-return-type callee)
                             '("pure")))))
    (t nil)))

(defun wasm-lower-call-indirect (node)
  "Lower (call-indirect callee arg ...) to the arguments, the table index, and the
   call_indirect of the exact Type section index of the callee signature.
   A callee of closure type of issue #88 is the i32 pointer of one environment record of
   docs/ABI.md section 6.7: the pointer is passed as the first argument of the lifted
   trampoline and the table index is the i32 at offset 0 of that record."
  (let* ((kids (ir-children node))
         (callee (second kids))
         (args (cddr kids))
         (callee-type (wasm-callee-type-text callee)))
    (multiple-value-bind (params ret effects ok) (ir-fn-type-parts callee-type)
      (declare (ignore effects))
      (cond
        ((null callee)
         (wasm-fail (ir-span node) "a call-indirect without a callee operand")
         '())
        ((not ok)
         (wasm-diag "DRG-E4001" (ir-span node)
                    :expected "a callee operand of function or closure type"
                    :found (or callee-type "an untyped operand")
                    :message "The callee of call-indirect has no function type."
                    :repair-hint "pass a parameter or binding declared with a (fn ...) or (closure ...) type")
         '())
        (t
         (let* ((closure-p (ir-closure-type-p callee-type))
                (key (if closure-p (list (cons "i32" params) ret) (list params ret)))
                (type-index (position key (wasm-module-type-list) :test #'equal))
                (arg-instructions '()))
           (cond
             ((null type-index)
              (wasm-diag "DRG-E4001" (ir-span node)
                         :expected "a call_indirect signature in the Type section"
                         :found callee-type
                         :message "The signature of the indirect callee has no Type section index."
                         :repair-hint "declare a function with the callback signature in (fns ...)")
              '())
             (t
              (dolist (arg args)
                (setf arg-instructions (append arg-instructions (wasm-lower-atom arg))))
              (when closure-p (setf *wasm-memory-used* t))
              (if closure-p
                  (append (wasm-lower-atom callee "i32")
                          arg-instructions
                          (wasm-lower-atom callee "i32")
                          (list (list "i32.load" 2))
                          (list (list "call_indirect" type-index)))
                  (append arg-instructions
                          (wasm-lower-atom callee)
                          (list (list "call_indirect" type-index))))))))))))

(defun wasm-lower-call (node)
  "Lower (call name arg ...) to instructions that leave the result on the stack."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (args (cddr kids))
         (callee (and name (wasm-find-function name))))
    (cond
      ((null name)
       (wasm-fail (ir-span node) "a call without a callee name")
       '())
      ((ir-io-builtin-p name) (wasm-lower-io-call name args))
      ((wasm-host-builtin-p name) (wasm-lower-host-call name args))
      ((ir-actor-builtin-p name) (wasm-lower-actor-call name args))
      ((wasm-memory-builtin-p name) (wasm-lower-memory-primitive name args))
      ((wasm-arena-builtin-p name) (wasm-lower-arena-primitive name args node))
      ((wasm-extern-import-index-of name)
       (let ((instructions '()))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg))))
         (append instructions (list (list "call" (wasm-extern-import-index-of name))))))
      ((null callee)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a function declared in this module"
                  :found name
                  :message (format nil "Call target ~A is not available to the WebAssembly emitter." name)
                  :repair-hint "declare the callee in (fns ...); imported functions are not supported")
       '())
      (t
       (let ((instructions '()))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg))))
         (append instructions (list (list "call" (wasm-function-index callee)))))))))

(defun wasm-call-return-type (node)
  "The declared return type of the callee named by a call node, or nil."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (callee (and name (wasm-find-function name))))
    (cond
      ((ir-io-builtin-p name) "unit")
      ((wasm-host-builtin-p name) (third (ir-host-builtin-entry name)))
      ((ir-actor-builtin-p name) "i32")
      ((wasm-arena-builtin-p name) (wasm-arena-builtin-return-type name))
      ((wasm-memory-builtin-p name)
       (let ((spec (ir-memory-op-spec name)))
         (if (ir-memory-op-store-p spec) "unit" (ir-memory-op-value-type spec))))
      ((wasm-extern-record-of name)
       (let ((rec (wasm-extern-record-of name)))
         (if (wasm-extern-struct-return-p rec) "unit" (third rec))))
      (t (and callee (wasm-function-return-type callee))))))

(defun wasm-lower-const (node)
  "Lower (const type value) in value position."
  (let ((rest (rest (ir-children node))))
    (cond
      ((= (length rest) 2) (wasm-lower-atom (second rest)))
      (t
       (wasm-fail (ir-span node) "a const form in value position")
       '()))))

(defun wasm-lower-fuel-tick (node)
  "Lower (fuel-tick) of issue #96 into a decrement of the fuel global and a deterministic
   trap when the new value is negative.
   The sequence is global.get, i64.const 1, i64.sub, global.set for the charge and then
   global.get, i64.const 0, i64.lt_s and an if with unreachable for the guard, so a
   metered module that runs out of budget traps through the WebAssembly unreachable
   instruction instead of running forever. The tick names the global by the index the
   Global section gave it, which keeps the arena bump pointer at index zero."
  (let* ((name *fuel-global-name*)
         (entry (and name (assoc name *wasm-globals* :test #'string=))))
    (if (null entry)
        (progn
          (wasm-diag "DRG-E4001" (ir-span node)
                     :expected "a declared fuel global"
                     :found (or name "nothing")
                     :message "The fuel global is not available to the WebAssembly emitter."
                     :repair-hint "instrument the module with instrument-ir-fuel")
          '())
        (let ((index (wasm-global-index (cdr entry))))
          (list (list "global.get" index)
                (list "i64.const" 1)
                (list "i64.sub")
                (list "global.set" index)
                (list "global.get" index)
                (list "i64.const" 0)
                (list "i64.lt_s")
                (list "if" :void)
                (list "unreachable")
                (list "end"))))))

(defun wasm-lower-global-get (node)
  "Lower (global-get Name) to the global.get of the global index the Global section of
   issue #89 gave the named global."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (entry (and name (assoc name *wasm-globals* :test #'string=))))
    (cond
      ((null entry)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a declared global"
                  :found (or name "nothing")
                  :message (format nil "Global ~A is not available to the WebAssembly emitter."
                                   (or name "nothing"))
                  :repair-hint "declare the global in (globals ...)")
       '())
      (t (list (list "global.get" (wasm-global-index (cdr entry))))))))

(defun wasm-lower-global-set (node)
  "Lower (global-set Name value) to a global.set of the named global.
   The value is lowered first so it stays on the stack for the store, and the checker has
   already refused any write to an immutable global."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (value (third kids))
         (entry (and name (assoc name *wasm-globals* :test #'string=))))
    (cond
      ((null entry)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a declared global"
                  :found (or name "nothing")
                  :message (format nil "Global ~A is not available to the WebAssembly emitter."
                                   (or name "nothing"))
                  :repair-hint "declare the global in (globals ...)")
       '())
      ((not (wasm-global-mutable (cdr entry)))
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a mutable global"
                  :found (wasm-global-name (cdr entry))
                  :message (format nil "Global ~A is immutable, so the WebAssembly backend cannot write it."
                                   (wasm-global-name (cdr entry)))
                  :repair-hint "declare the global with the (mut) marker")
       '())
      (t
       (append (wasm-lower-atom value (wasm-global-type (cdr entry)))
               (list (list "global.set" (wasm-global-index (cdr entry)))))))))

(defun wasm-lower-if-value (node wanted)
  "Lower an if form used as a value. Both arms produce one value of type wanted."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids))
         (block (wasm-block-type wanted)))
    (cond
      ((null block)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "an if form whose result type the backend knows"
                  :found "a value producing if without a known result type"
                  :message "The WebAssembly MVP backend cannot place this if form."
                  :repair-hint "return from both arms with (return value) instead")
       '())
      ((null else-node)
       (wasm-fail (ir-span node) "an if form without an else arm")
       '())
      (t
       (append (wasm-lower-atom cond-node)
               (list (list "if" block))
               (wasm-lower-arm-value then-node wanted)
               (list (list "else"))
               (wasm-lower-arm-value else-node wanted)
               (list (list "end")))))))

(defun wasm-lower-arm-value (node wanted)
  "Lower one arm of a value producing if form."
  (cond
    ((null node) '())
    ((and (ir-node-list-p node)
          (member (ir-head node) '("then" "else") :test #'string=))
     (let ((body (rest (ir-children node))))
       (if (= (length body) 1)
           (wasm-lower-atom (first body) wanted)
           (progn
             (wasm-fail (ir-span node) "an if arm with more than one instruction")
             '()))))
    (t (wasm-lower-atom node wanted))))

(defun wasm-lower-body (nodes)
  "Lower an instruction sequence into a flat list of lowered instructions."
  (let ((instructions '()))
    (dolist (node nodes)
      (setf instructions (append instructions (wasm-lower-instruction node))))
    instructions))

(defun wasm-lower-instruction (node)
  "Lower one instruction of a body sequence."
  (cond
    ((null node) '())
    ((not (ir-node-list-p node))
     (let ((instructions (wasm-lower-atom node)))
       (if (eq :unit (ast-node-kind node))
           instructions
           (append instructions (list (list "drop"))))))
    (t
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((null head)
          (wasm-fail (ir-span node) "an instruction without a head symbol")
          '())
         ((string= head "let") (wasm-lower-let node))
         ((string= head "const") (wasm-lower-binding node "const"))
         ((string= head "return") (wasm-lower-return node))
         ((string= head "if") (wasm-lower-if node))
         ((string= head "block") (wasm-lower-labelled node "block"))
         ((string= head "loop")
          (if (wasm-loop-header-p node)
              (wasm-lower-recur-loop node)
              (wasm-lower-labelled node "loop")))
         ((string= head "recur") (wasm-lower-recur node))
         ((string= head "br") (wasm-lower-br node nil))
         ((string= head "br-if") (wasm-lower-br-if node))
         ((string= head "unreachable") (list (list "unreachable")))
         ((string= head "trap") (list (list "unreachable")))
         ((string= head "fuel-tick") (wasm-lower-fuel-tick node))
         ((member head '("scope-enter" "scope-exit") :test #'string=) '())
         ((string= head "call")
          (let ((instructions (wasm-lower-call node))
                (ret (wasm-call-return-type node)))
            (if (equal ret "unit")
                instructions
                (append instructions (list (list "drop"))))))
         ((string= head "fn-ref")
          (append (wasm-lower-fn-ref node) (list (list "drop"))))
         ((string= head "callback-ref")
          (append (wasm-lower-callback-ref node) (list (list "drop"))))
         ((string= head "call-indirect")
          (let* ((instructions (wasm-lower-call-indirect node))
                 (callee-type (wasm-callee-type-text (second kids)))
                 (ret (nth-value 1 (ir-fn-type-parts callee-type))))
            (if (or (null ret) (equal ret "unit"))
                instructions
                (append instructions (list (list "drop"))))))
         ((ir-io-builtin-p head) (wasm-lower-io-call head (rest kids)))
         ((wasm-host-builtin-p head)
          ;; The fs and env host shims return an i32 byte count, which a statement position
          ;; discards with drop, exactly like any other value producing instruction.
          (append (wasm-lower-host-call head (rest kids)) (list (list "drop"))))
         ((ir-actor-builtin-p head)
          (append (wasm-lower-actor-call head (rest kids)) (list (list "drop"))))
         ((wasm-memory-builtin-p head)
          (let ((instructions (wasm-lower-memory-primitive head (rest kids))))
            (if (wasm-memory-builtin-store-p head)
                instructions
                (append instructions (list (list "drop"))))))
         ((wasm-arena-builtin-p head)
          (let ((instructions (wasm-lower-arena-primitive head (rest kids) node)))
            (if (equal (wasm-arena-builtin-return-type head) "unit")
                instructions
                (append instructions (list (list "drop"))))))
         ((string= head "binop")
          (append (wasm-lower-operator (ir-symbol-name (second kids)) (cddr kids) node)
                  (list (list "drop"))))
         ((string= head "unop")
          (append (wasm-lower-operator (ir-symbol-name (second kids)) (cddr kids) node)
                  (list (list "drop"))))
         ((find #\. head)
          (append (wasm-lower-operator head (rest kids) node)
                  (list (list "drop"))))
         ((string= head "global-get")
          (append (wasm-lower-global-get node) (list (list "drop"))))
         ((string= head "global-set") (wasm-lower-global-set node))
         ((string= head "field-get")
          (append (wasm-lower-field-access node :load) (list (list "drop"))))
         ((string= head "field-set")
          (wasm-lower-field-access node :store))
         ((string= head "stack-field-set")
          (wasm-lower-field-access node :store))
         ((string= head "stack-array-set")
          (wasm-lower-array-access node :store))
         ((string= head "stack-field-get")
          (append (wasm-lower-field-access node :load) (list (list "drop"))))
         ((string= head "stack-array-get")
          (append (wasm-lower-array-access node :load) (list (list "drop"))))
         ((string= head "stack-alloc")
          (append (wasm-stack-alloc-instructions node) (list (list "drop"))))
         ((string= head "stack-copy") (wasm-stack-copy-instructions node))
         ((string= head "struct-size")
          (append (wasm-lower-struct-size node) (list (list "drop"))))
         ((string= head "array-set")
          (wasm-lower-array-access node :store))
         ((string= head "array-get")
          (append (wasm-lower-array-access node :load) (list (list "drop"))))
         ((member head '("array-size" "array-len") :test #'string=)
          (append (wasm-lower-array-const node head) (list (list "drop"))))
         ((member head '("enum-size" "enum-tag") :test #'string=)
          (append (wasm-lower-enum-const node head) (list (list "drop"))))
         ((string= head "enum-is")
          (append (wasm-lower-enum-access node :is) (list (list "drop"))))
         ((string= head "enum-payload")
          (append (wasm-lower-enum-access node :payload) (list (list "drop"))))
         ((string= head "enum-set")
          (wasm-lower-enum-access node :set))
         ((string= head "match")
          (wasm-lower-match node))
         ((wasm-opt-res-constructor-p head)
          (append (wasm-lower-opt-res-constructor node) (list (list "drop"))))
         ((string= head "closure-make")
          (append (wasm-lower-closure-make node) (list (list "drop"))))
         ((string= head "vtable-ref")
          (append (wasm-lower-vtable-ref node) (list (list "drop"))))
         ((string= head "dyn-make")
          (append (wasm-lower-dyn-make node) (list (list "drop"))))
         ((string= head "dyn-call")
          (let* ((kids (ir-children node))
                 (entry (wasm-dyn-method-info (ir-symbol-name (second kids))
                                              (ir-symbol-name (third kids))))
                 (instructions (wasm-lower-dyn-call node)))
            (if (or (null entry) (string= (third entry) "unit"))
                instructions
                (append instructions (list (list "drop"))))))
         ((member head '("str-len" "bytes-len" "slice-len" "bytes-get" "slice-get")
                  :test #'string=)
          (append (wasm-lower-view-primitive node) (list (list "drop"))))
         ((string= head "addr-of")
          (append (wasm-lower-addr-of node) (list (list "drop"))))
         ((string= head "ptr-read")
          (append (wasm-lower-ptr-access node :load) (list (list "drop"))))
         ((string= head "ptr-write")
          (wasm-lower-ptr-access node :store))
         ((string= head "ptr-offset")
          (append (wasm-lower-ptr-offset node :add) (list (list "drop"))))
         ((string= head "ptr-sub")
          (append (wasm-lower-ptr-offset node :sub) (list (list "drop"))))
         ((string= head "ptr-diff")
          (append (wasm-lower-ptr-diff node) (list (list "drop"))))
         ((string= head "slice-sub")
          (append (wasm-lower-slice-sub node) (list (list "drop"))))
         ((string= head "raw-cast")
          (append (wasm-lower-raw-cast node) (list (list "drop"))))
         ((string= head "try")
          (wasm-lower-try node))
         ((member head '("alloc" "load" "store" "tag-get"
                         "region-push" "region-pop")
                  :test #'string=)
          (setf *wasm-memory-used* t)
          (wasm-fail (ir-span node)
                     (format nil "the ~A instruction and the linear memory it needs" head))
          '())
         (t
          (wasm-fail (ir-span node) (format nil "the instruction ~A" head))
          '()))))))

(defun wasm-lower-let (node)
  "Lower a single let binding or a let binding list with a body."
  (let ((rest (rest (ir-children node))))
    (cond
      ((null rest)
       (wasm-fail (ir-span node) "an empty let form")
       '())
      ((ir-node-list-p (first rest))
       (let ((instructions '())
             (body (rest rest)))
         (dolist (binding (ir-children (first rest)))
           (setf instructions (append instructions (wasm-lower-binding binding nil))))
         (append instructions (wasm-lower-body body))))
      (t (wasm-lower-binding node nil)))))

(defun wasm-lower-binding (node default-head)
  "Lower one binding form into a value and a local.set for its name."
  (let* ((kids (ir-children node))
         (rest (cond
                 (default-head (rest kids))
                 ((member (ir-head node) '("let" "const") :test #'string=) (rest kids))
                 (t kids)))
         (name (ir-symbol-name (first rest)))
         (entry (and name (assoc name *wasm-local-table* :test #'string=)))
         (wanted (and (= (length rest) 3) (wasm-type-text (second rest))))
         (value-node (cond
                       ((= (length rest) 3) (third rest))
                       ((= (length rest) 2) (second rest))
                       (t nil))))
    (cond
      ((null name)
       (wasm-fail (ir-span node) "a binding without a name")
       '())
      ((null value-node)
       (wasm-fail (ir-span node) "a binding without a value")
       '())
      ((equal wanted "unit")
       ;; A unit binding holds no value: it has no WebAssembly local slot and the operand
       ;; stack stays balanced, so only the side effects of the initializer are emitted
       ;; and no local.set follows, exactly like a discarded unit instruction.
       (wasm-lower-atom value-node wanted))
      ((null entry)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a binding declared in (locals ...)"
                  :found name
                  :message (format nil "The binding ~A has no WebAssembly local slot." name)
                  :repair-hint "list every binding in the locals member of the ir-fn")
       '())
      (t
       (let ((instructions (wasm-lower-atom value-node wanted)))
         (append instructions (list (list "local.set" (cdr entry)))))))))

(defun wasm-lower-return (node)
  "Lower (return atom) against the declared return type of the function."
  (let ((value-node (second (ir-children node))))
    (cond
      ((null value-node)
       (if (equal *wasm-current-return* "unit")
           (list (list "return"))
           (progn
             (wasm-fail (ir-span node) "a return without a value")
             '())))
      (*wasm-actor-step-mode*
       (let ((ab-idx (first *wasm-actor-step-mode*)))
         (append (list (list "local.get" ab-idx))
                 (wasm-lower-atom value-node "i32")
                 (list (list "i32.store" 2 *wa-a-result*)
                       (list "i32.const" *wa-step-done*)
                       (list "return")))))
      (t
       (append (wasm-lower-atom value-node *wasm-current-return*)
               (list (list "return")))))))

(defun wasm-lower-if (node)
  "Lower a statement if form into a control block with an empty result."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (cond
      ((null cond-node)
       (wasm-fail (ir-span node) "an if form without a condition")
       '())
      ((null else-node)
       (wasm-fail (ir-span node) "an if form without an else arm")
       '())
      (t
       (append (wasm-lower-atom cond-node)
               (list (list "if" :void))
               (let ((*wasm-labels* (cons nil *wasm-labels*)))
                 (append (wasm-lower-arm then-node)
                         (list (list "else"))
                         (wasm-lower-arm else-node)))
               (list (list "end")))))))

(defun wasm-lower-arm (node)
  "Lower a then or else arm of a statement if form."
  (cond
    ((null node) '())
    ((and (ir-node-list-p node)
          (member (ir-head node) '("then" "else") :test #'string=))
     (wasm-lower-body (rest (ir-children node))))
    (t (wasm-lower-body (list node)))))

(defun wasm-lower-labelled (node mnemonic)
  "Lower (block $label body ...) and (loop $label body ...)."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (body (cddr kids)))
    (if (null label)
        (progn
          (wasm-fail (ir-span node) (format nil "a ~A form without a label" mnemonic))
          '())
        (let ((*wasm-labels* (cons label *wasm-labels*)))
          (append (list (list mnemonic :void))
                  (wasm-lower-body body)
                  (list (list "end")))))))

(defun wasm-label-depth (label)
  "The WebAssembly relative depth of an enclosing label, or nil when it is not in scope."
  (let ((index 0)
        (found nil))
    (dolist (entry *wasm-labels* found)
      (when (and (stringp entry) (string= entry label))
        (return-from wasm-label-depth index))
      (setf index (1+ index)))
    found))

(defun wasm-loop-depth ()
  "The WebAssembly relative depth of the innermost enclosing loop with recur, or nil."
  (let ((index 0)
        (found nil))
    (dolist (entry *wasm-labels* found)
      (when (eq :loop entry)
        (return-from wasm-loop-depth index))
      (setf index (1+ index)))
    found))

(defun wasm-loop-header-p (node)
  "True when node is the binding list of a (loop [(var T init) ...] body ...) form."
  (ir-node-list-p (second (ir-children node))))

(defun wasm-loop-bindings (node)
  "The ((name . type) . init-node) entries of a loop header, in declaration order."
  (let ((result '()))
    (dolist (entry (ir-children node))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (wasm-type-text type-node)))
             (init (third kids)))
        (when (and name type init)
          (push (list name type init) result))))
    (nreverse result)))

(defun wasm-lower-recur-loop (node)
  "Lower (loop [(var T init) ...] body ...) into a structured WebAssembly loop.
   Every loop variable is initialized before the loop is entered, and the body is lowered
   inside a :loop frame so a recur can branch back to the loop header at any depth."
  (let* ((kids (ir-children node))
         (bindings-node (second kids))
         (body (cddr kids))
         (bindings (wasm-loop-bindings bindings-node))
         (instructions '())
         (ok t))
    (dolist (binding bindings)
      (let* ((name (first binding))
             (type (second binding))
             (init (third binding))
             (entry (assoc name *wasm-local-table* :test #'string=)))
        (cond
          ((null entry)
           (wasm-diag "DRG-E4001" (ir-span node)
                      :expected "a loop variable declared in (locals ...)"
                      :found name
                      :message (format nil "The loop variable ~A has no WebAssembly local slot." name)
                      :repair-hint "list every loop variable in the locals member of the ir-fn")
           (setf ok nil))
          (t
           (setf instructions
                 (append instructions
                         (wasm-lower-atom init type)
                         (list (list "local.set" (cdr entry)))))))))
    (cond
      ((null bindings)
       (wasm-fail (ir-span node) "a loop without bindings")
       '())
      ((not ok) '())
      (t
       (append instructions
               (list (list "loop" :void))
               (let ((*wasm-labels* (cons :loop *wasm-labels*))
                     (*wasm-loop-context* (cons (mapcar (lambda (binding)
                                                         (cons (first binding) (second binding)))
                                                       bindings)
                                                *wasm-loop-context*)))
                 (wasm-lower-body body))
               (list (list "end")))))))

(defun wasm-lower-recur (node)
  "Lower (recur atom ...) into the assignments and the branch back to the loop header.
   All the new values are pushed on the operand stack first and only then stored, so the
   simultaneous update of the loop variables never clobbers a value still to be read."
  (let* ((args (rest (ir-children node)))
         (depth (wasm-loop-depth))
         (bindings (first *wasm-loop-context*))
         (entries (mapcar (lambda (binding)
                            (assoc (car binding) *wasm-local-table* :test #'string=))
                          bindings)))
    (cond
      ((or (null *wasm-loop-context*) (null depth))
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "an enclosing loop with recur bindings"
                  :found "a recur outside any loop"
                  :message "The recur instruction is not inside a loop that the WebAssembly emitter lowered."
                  :repair-hint "place the recur inside the body of a loop")
       '())
      ((some #'null entries)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "a loop variable declared in (locals ...)"
                  :found "a loop variable without a local slot"
                  :message "A loop variable of the target loop has no WebAssembly local slot."
                  :repair-hint "list every loop variable in the locals member of the ir-fn")
       '())
      ((/= (length args) (length bindings))
       (wasm-fail (ir-span node)
                  (format nil "a recur with ~D arguments for a loop of ~D variables"
                          (length args) (length bindings)))
       '())
      (t
       (let ((instructions '()))
         (dolist (arg args)
           (setf instructions (append instructions (wasm-lower-atom arg))))
         (append instructions
                 (mapcar (lambda (entry) (list "local.set" (cdr entry)))
                         (reverse entries))
                 (list (list "br" depth))))))))

(defun wasm-lower-br (node extra)
  "Lower (br $label) when extra is nil, otherwise a br_if with an extra condition node."
  (let* ((kids (ir-children node))
         (label (ir-symbol-name (second kids)))
         (depth (and label (wasm-label-depth label))))
    (cond
      ((null label)
       (wasm-fail (ir-span node) "a branch without a label")
       '())
      ((null depth)
       (wasm-diag "DRG-E4001" (ir-span node)
                  :expected "an enclosing block or loop label"
                  :found label
                  :message (format nil "The branch label ~A is not in scope in the WebAssembly emitter."
                                   label)
                  :repair-hint "branch to a label declared by an enclosing block or loop")
       '())
      ((null extra) (list (list "br" depth)))
      (t
       (append (wasm-lower-atom extra)
               (list (list "br_if" depth)))))))

(defun wasm-lower-br-if (node)
  "Lower (br-if $label cond)."
  (wasm-lower-br node (third (ir-children node))))

;;; -------------------------------------------------------------------------------------
;;; Function lowering
;;; -------------------------------------------------------------------------------------

(defun wasm-type-fail (fn label type-text)
  "Report the unsupported type of one parameter, local, or return value."
  (wasm-diag "DRG-E4001" (ir-span (wasm-function-node fn))
             :expected "a Core IR type the WebAssembly MVP backend can represent"
             :found type-text
             :message (format nil "The ~A type ~A of function ~A is not supported by the WebAssembly MVP backend."
                              label type-text (wasm-function-name fn))
             :repair-hint "use unit, bool, i32, u32, i64, u64, f32, or f64")
  nil)

(defun wasm-check-function-types (fn)
  "Report DRG-E4001 for every parameter, local, or return type outside the MVP subset."
  (when (null (wasm-function-node fn))
    (return-from wasm-check-function-types nil))
  (dolist (binding (wasm-function-params fn))
    (cond
      ;; A unit parameter carries no value and has no WebAssembly value type byte, so the
      ;; backend reports it instead of writing a parameter with no type.
      ((equal (cdr binding) "unit")
       (wasm-diag "DRG-E4001" (ir-span (wasm-function-node fn))
                  :expected "a parameter type with a WebAssembly value type"
                  :found "unit"
                  :message (format nil "The parameter ~A of function ~A is declared unit."
                                   (car binding) (wasm-function-name fn))
                  :repair-hint "use bool, i32, u32, i64, u64, f32, or f64"))
      ((not (wasm-supportable-type-p (cdr binding)))
       (wasm-type-fail fn "parameter" (cdr binding)))))
  (dolist (binding (wasm-function-locals fn))
    (unless (wasm-supportable-type-p (cdr binding))
      (wasm-type-fail fn "local" (cdr binding))))
  (unless (wasm-supportable-type-p (wasm-function-return-type fn))
    (wasm-type-fail fn "return" (wasm-function-return-type fn)))
  nil)

(defun wasm-terminator-p (instruction)
  "True when a lowered instruction never falls through to the next one."
  (and (consp instruction)
       (member (first instruction) '("return" "unreachable" "br") :test #'string=)
       t))

(defun wasm-guard-fallthrough (instructions return-type)
  "Append an unreachable guard when a non unit body can fall off its end.
   An if form whose arms all return leaves the stack empty but reachable for the
   validator, so a function that must produce a value needs an explicit terminator."
  (cond
    ((string= return-type "unit") instructions)
    ((wasm-terminator-p (car (last instructions))) instructions)
    (t (append instructions (list (list "unreachable"))))))

(defun wasm-lower-function (fn)
  "Lower the body of one function record into lowered instructions.
   The scratch temporaries a constructor or a try form claims are counted while the body is
   lowered and recorded on the function record, so the local declaration prefix of the
   emitted body declares them after every named slot."
  (let ((*wasm-local-table* (wasm-local-table fn))
        (*wasm-local-types* (append (wasm-function-params fn)
                                    (wasm-function-locals fn)))
        (*wasm-labels* nil)
        (*wasm-loop-context* nil)
        (*wasm-temp-count* 0)
        (*wasm-temp-types* nil)
        (*wasm-temp-base* (length (wasm-local-table fn)))
        (*wasm-current-return* (wasm-function-return-type fn)))
    (multiple-value-bind (frame-size offsets)
        (ir-stack-frame-layout (wasm-function-body-nodes fn) *wasm-types* *wasm-arrays*)
      (setf *wasm-stack-frame-size* frame-size)
      (setf *wasm-stack-offsets* offsets)
      (setf (wasm-function-instructions fn)
            (let ((body (wasm-guard-fallthrough
                         (wasm-lower-body (wasm-function-body-nodes fn))
                         (wasm-function-return-type fn))))
              (if (zerop frame-size)
                  body
                  (append (wasm-stack-frame-enter-instructions frame-size)
                          (wasm-instrument-stack-frame body frame-size))))))
    (setf (wasm-function-temp-count fn) *wasm-temp-count*)
    (setf (wasm-function-temp-types fn) (reverse *wasm-temp-types*)))
  fn)

(defun wasm-collect-exports (members functions)
  "The export entries (name . function-index) of a module, in declaration order."
  (let ((result '())
        (exports-node (ir-member members "exports")))
    (when exports-node
      (dolist (entry (rest (ir-children exports-node)))
        (let* ((name (ir-symbol-name (first (ir-children entry))))
               (fn (and name (find name functions
                                   :key #'wasm-function-name :test #'string=))))
          (cond
            ((null name)
             (wasm-fail (ir-span entry) "an export entry without a name"))
            ((null fn)
             (wasm-diag "DRG-E4001" (ir-span entry)
                        :expected "a function declared in this module"
                        :found name
                        :message (format nil "Export ~A names no function that the emitter lowered." name)
                        :repair-hint "export a function declared in (fns ...)"))
            (t (push (cons name (wasm-function-index fn)) result))))))
    (nreverse result)))

(defun wasm-arena-alloc-helper-instructions ()
  "The lowered Wasm body of the internal alloc-bytes helper.
   Local 0 is the requested size, local 1 is the eight byte aligned mark, local 2 is the
   first byte past the allocation, and local 3 is the page count the allocation needs. A
   negative size traps, and so does an allocation whose end wraps the address space, and
   otherwise the bump pointer advances by the unaligned size while the aligned mark is
   returned, so every allocation the primitive hands back is eight byte aligned and never
   zero. The final local.get leaves the result on the stack. The unsigned comparisons keep
   the check free of signed overflow.

   Issue #107 lifts the fixed 64 KiB page: the helper computes the page count the end of
   the allocation needs, and when that count is above memory.size it calls memory.grow for
   exactly the missing pages. memory.grow returns -1 when the request would pass the
   maximum of the Memory section, and that -1 becomes an unreachable trap, so a request
   past the configured ceiling is a deterministic trap and never a silent failure. A
   request inside the ceiling crosses the page boundary without losing a byte, and every
   page memory.grow adds is zero filled, the rule the WebAssembly specification fixes."
  (list
   (list "local.get" 0)
   (list "i32.const" 0)
   (list "i32.lt_s")
   (list "if" :void)
   (list "unreachable")
   (list "end")
   (list "global.get" *wasm-arena-global-index*)
   (list "i32.const" 7)
   (list "i32.add")
   (list "i32.const" -8)
   (list "i32.and")
   (list "local.set" 1)
   ;; local 2 = first byte past the allocation, trapping when the sum wrapped.
   (list "local.get" 1)
   (list "local.get" 0)
   (list "i32.add")
   (list "local.set" 2)
   (list "local.get" 2)
   (list "local.get" 1)
   (list "i32.lt_u")
   (list "if" :void)
   (list "unreachable")
   (list "end")
   ;; local 3 = (end + 65535) >>> 16, the page count the whole allocation needs.
   (list "local.get" 2)
   (list "i32.const" (1- *wasm-mem-size*))
   (list "i32.add")
   (list "i32.const" 16)
   (list "i32.shr_u")
   (list "local.set" 3)
   ;; Grow only when the allocation needs more pages than the memory holds.
   (list "local.get" 3)
   (list "memory.size" 0)
   (list "i32.gt_u")
   (list "if" :void)
   (list "local.get" 3)
   (list "memory.size" 0)
   (list "i32.sub")
   (list "memory.grow" 0)
   (list "i32.const" -1)
   (list "i32.eq")
   (list "if" :void)
   (list "unreachable")
   (list "end")
   (list "end")
   (list "local.get" 2)
   (list "global.set" *wasm-arena-global-index*)
   (list "local.get" 1)))

(defun wasm-arena-reset-helper-instructions ()
  "The lowered Wasm body of the internal arena-reset helper.
   Local 0 is the mark. A mark below the null sentinel 8 or above the current bump pointer
   traps, and otherwise the bump pointer moves back to the mark, which hands the whole
   suffix of the page back to the next allocation."
  (list
   (list "local.get" 0)
   (list "i32.const" *wasm-heap-base*)
   (list "i32.lt_s")
   (list "if" :void)
   (list "unreachable")
   (list "end")
   (list "local.get" 0)
   (list "global.get" *wasm-arena-global-index*)
   (list "i32.gt_u")
   (list "if" :void)
   (list "unreachable")
   (list "end")
   (list "local.get" 0)
   (list "global.set" *wasm-arena-global-index*)))

(defun wasm-arena-helper-functions (node start-index)
  "The internal arena helper function records the module node needs.
   start-index is the function index the first helper takes, which is one past the last
   user function. The helpers are returned in a fixed order, alloc-bytes then arena-reset,
   so the emitted bytes are deterministic, and each helper is only created when the module
   actually calls its primitive."
  (let ((alloc-p (wasm-module-uses-allocator-p node))
        (reset-p (wasm-module-calls-p node *wasm-arena-reset-name*))
        (index start-index)
        (helpers '()))
    (when alloc-p
      (setf *wasm-arena-alloc-index* index)
      (push (make-wasm-function
             :name *wasm-arena-alloc-helper-name*
             :node nil
             :params (list (cons "size" "i32"))
             :locals (list (cons "aligned" "i32")
                           (cons "end" "i32")
                           (cons "pages" "i32"))
             :return-type "i32"
             :body-nodes '()
             :instructions (wasm-arena-alloc-helper-instructions)
             :index index)
            helpers)
      (setf index (1+ index)))
    (when reset-p
      (setf *wasm-arena-reset-index* index)
      (push (make-wasm-function
             :name *wasm-arena-reset-helper-name*
             :node nil
             :params (list (cons "mark" "i32"))
             :locals '()
             :return-type "unit"
             :body-nodes '()
             :instructions (wasm-arena-reset-helper-instructions)
             :index index)
            helpers)
      (setf index (1+ index)))
    (nreverse helpers)))

(defun wasm-global-section (arena-p globals)
  "The Global section payload of issue #89.
   When ARENA-P is true the first entry is the mutable i32 global holding the arena bump
   pointer of issue #66, initialized to the null sentinel base of docs/ABI.md, so its
   index stays zero and every arena instruction keeps naming it. The mutable i32 global of
   the shadow stack pointer of issue #170 follows when the module uses a stack aggregate,
   initialized to the top of the first page so a frame reservation subtracts from it. The
   module level globals follow in declaration order: an immutable def-const is a mut=0
   entry whose initializer is its literal, and a mutable def-global is a mut=1 one."
  (let ((payload (wasm-buffer 16))
        (count (length globals))
        (stack-p *wasm-stack-used*))
    (wasm-append-bytes payload (encode-u32-leb128 (+ count (if arena-p 1 0)
                                                    (if stack-p 1 0))))
    (when arena-p
      (wasm-push-byte payload (wasm-value-type "i32"))
      (wasm-push-byte payload #x01)
      (wasm-push-byte payload (cdr (assoc "i32.const" *wasm-opcodes* :test #'string=)))
      (wasm-append-bytes payload (encode-s32-leb128 *wasm-heap-base*))
      (wasm-push-byte payload (cdr (assoc "end" *wasm-opcodes* :test #'string=))))
    (when stack-p
      (wasm-push-byte payload (wasm-value-type "i32"))
      (wasm-push-byte payload #x01)
      (wasm-push-byte payload (cdr (assoc "i32.const" *wasm-opcodes* :test #'string=)))
      (wasm-append-bytes payload (encode-s32-leb128 *wasm-stack-top*))
      (wasm-push-byte payload (cdr (assoc "end" *wasm-opcodes* :test #'string=))))
    (dolist (entry globals)
      (let ((type (wasm-global-type entry)))
        (wasm-push-byte payload (wasm-value-type type))
        (wasm-push-byte payload (if (wasm-global-mutable entry) #x01 #x00))
        (dolist (instruction (wasm-lower-atom (wasm-global-value entry) type))
          (wasm-write-instruction payload instruction))
        (wasm-push-byte payload (cdr (assoc "end" *wasm-opcodes* :test #'string=)))))
    (wasm-finish payload)))

(defun wasm-compile-module (node &key memory)
  "Validate and lower one Core IR module node.
   Returns (values functions exports ok-p diagnostics memory-used io-import arena-used
   data-blob globals extern-import). arena-used is true when the module calls an arena primitive of
   issue #66, so the Memory and Global sections of the bump allocator have to be written;
   data-blob is the static data blob of issue #67 placed at byte offset 8, or nil when the
   module has no literals; globals are the wasm-global records of issue #89 in index
   order. A module that never touches linear memory keeps its bytes unchanged."
  (let ((*wasm-diagnostics* nil)
        (*wasm-functions* nil)
        (*wasm-globals* nil)
        (*wasm-local-table* nil)
        (*wasm-labels* nil)
        (*wasm-loop-context* nil)
        (*wasm-current-return* nil)
        (*wasm-memory-used* (if memory t nil))
        (*wasm-types* nil)
        (*wasm-arrays* nil)
        (*wasm-enums* nil)
        (*wasm-data-entries* nil)
        (*wasm-data-blob* nil)
        (*wasm-dyn-traits* nil)
        (*wasm-dyn-vtables* nil)
        (*wasm-vtable-offsets* nil)
        (*wasm-io-import-p* nil)
        (*wasm-io-imports* nil)
        (*wasm-io-import-indexes* nil)
        (*wasm-extern-defs* nil)
        (*wasm-extern-imports* nil)
        (*wasm-arena-used* nil)
        (*wasm-arena-alloc-index* nil)
        (*wasm-arena-reset-index* nil))
    (setf *wasm-fn-table* nil)
    (setf *wasm-callback-defs* nil)
    (setf *wasm-ext-ffi-types* nil)
    (setf *wasm-ext-ffi-memory-p* nil)
    (setf *wasm-ext-ffi-table-p* nil)
    (multiple-value-bind (check-ok check-diagnostics) (check-ir-module node)
      (unless check-ok
        (return-from wasm-compile-module
          (values nil nil nil check-diagnostics *wasm-memory-used* nil nil nil nil))))
    (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
           (imports-node (ir-member members "imports")))
      (when (and imports-node (rest (ir-children imports-node)))
        (wasm-diag "DRG-E4001" (ir-span imports-node)
                   :expected "a module without import declarations"
                   :found "one or more import declarations"
                   :message "Imported functions are not supported by the WebAssembly MVP backend yet."
                   :repair-hint "remove the imports member or inline the imported function"))
      (let* ((fns-node (ir-member members "fns"))
             (literals (if fns-node (ir-collect-data-literals fns-node) '())))
        (when (and (not *wasm-net-imports-enabled*) fns-node)
          (multiple-value-bind (net-name net-node) (wasm-first-net-reference fns-node)
            (when net-name
              (wasm-diag "DRG-E4001" (ir-span net-node)
                         :expected "a target with registered net host imports"
                         :found net-name
                         :message (format nil
                                          "The WebAssembly target provides no socket host imports; ~A requires the env.net_* host namespace."
                                          net-name)
                         :repair-hint "build for the C99 target with -DDRG_ENABLE_NET, or register env.net_* host imports in the embedding")
              (return-from wasm-compile-module
                (values nil nil nil *wasm-diagnostics* *wasm-memory-used* nil nil nil nil nil)))))
        (when (and (not *wasm-threads-imports-enabled*) fns-node)
          (multiple-value-bind (th-name th-node) (wasm-first-threads-reference fns-node)
            (when th-name
              (wasm-diag "DRG-E4001" (ir-span th-node)
                         :expected "a target with registered threads host imports"
                         :found th-name
                         :message (format nil
                                          "The WebAssembly target provides no threads host imports; ~A requires the threads host namespace."
                                          th-name)
                         :repair-hint "build for the C99 target with -DDRG_ENABLE_THREADS, or register the threads host imports in the embedding")
              (return-from wasm-compile-module
                (values nil nil nil *wasm-diagnostics* *wasm-memory-used* nil nil nil nil nil)))))
        (when (and (not *wasm-os-imports-enabled*) fns-node)
          (multiple-value-bind (os-name os-node) (wasm-first-os-reference fns-node)
            (when os-name
              (let ((ns (if (or (string= os-name "clock-monotonic-ns")
                                (string= os-name "clock-wall-utc")
                                (string= os-name "sleep-ns"))
                            "clock"
                            "proc")))
                (wasm-diag "DRG-E4001" (ir-span os-node)
                           :expected (format nil "a target with registered ~A host imports" ns)
                           :found os-name
                           :message (format nil
                                            "The WebAssembly target provides no ~A host imports; ~A requires the ~A host namespace."
                                            ns os-name ns)
                           :repair-hint "build for the C99 target with -DDRG_ENABLE_OS, or register the clock/proc host imports in the embedding"))
              (return-from wasm-compile-module
                (values nil nil nil *wasm-diagnostics* *wasm-memory-used* nil nil nil nil nil)))))
        (when (and (not *wasm-threads-imports-enabled*) fns-node)
          (multiple-value-bind (th-name th-node) (wasm-first-threads-reference fns-node)
            (when th-name
              (wasm-diag "DRG-E4001" (ir-span th-node)
                         :expected "a target with registered threads host imports"
                         :found th-name
                         :message (format nil
                                          "The WebAssembly target provides no threads host imports; ~A requires the threads host namespace."
                                          th-name)
                         :repair-hint "build for the C99 target with -DDRG_ENABLE_THREADS, or register the threads host imports in the embedding")
              (return-from wasm-compile-module
                (values nil nil nil *wasm-diagnostics* *wasm-memory-used* nil nil nil nil nil)))))
        (multiple-value-bind (entries blob heap-base) (ir-data-layout literals)
          (setf *wasm-data-entries* entries)
          (setf *wasm-data-blob* (if (plusp (length blob)) blob nil))
          (let ((*wasm-heap-base* heap-base))
            (setf *wasm-io-imports* (wasm-module-io-imports node))
            (setf *wasm-io-import-p* (and *wasm-io-imports* t))
            (setf *wasm-io-import-indexes*
                  (loop for entry in *wasm-io-imports*
                        for index from 0
                        collect (cons (first entry) index)))
            (setf *wasm-extern-defs* (wasm-module-extern-defs node))
            (setf *wasm-extern-imports* (wasm-module-extern-imports node *wasm-extern-defs*))
            (setf *wasm-callback-defs* (wasm-module-callback-defs node))
            (setf *wasm-ext-ffi-memory-p*
                  (some #'wasm-extern-uses-memory-p *wasm-extern-imports*))
            (setf *wasm-actor-entries* (wa-collect-actor-entries members))
            (setf *wasm-actor-used* (or (not (null *wasm-actor-entries*))
                                        (and fns-node (wa-node-references-actor-p fns-node))))
            (setf *wasm-arena-used* (or (wasm-module-uses-arena-p node)
                                        *wasm-actor-used*))
            (setf *wasm-stack-used* (wasm-module-uses-stack-p node))
            (when (or *wasm-arena-used* *wasm-stack-used* *wasm-data-blob*
                      *wasm-ext-ffi-memory-p* *wasm-actor-used*)
              (setf *wasm-memory-used* t))
            ;; An fs or env buffer shim hands the host a byte range of the linear memory, so
            ;; the module needs the Memory section and the memory export even when it
            ;; allocates nothing itself.
            (when (wasm-io-export-memory-p *wasm-io-imports*)
              (setf *wasm-memory-used* t))
            (setf *wasm-globals* (wasm-collect-globals members
                                                      (+ (if *wasm-arena-used* 1 0)
                                                         (if *wasm-stack-used* 1 0))))
            (setf *wasm-types* (wasm-collect-types members))
            (setf *wasm-ext-ffi-types* *wasm-types*)
            (setf *wasm-arrays* (wasm-collect-arrays members))
            (setf *wasm-enums* (wasm-collect-enums members))
            (let* ((functions (wasm-collect-functions members))
                   (helpers nil))
              (setf *wasm-functions* functions)
              (setf *wasm-dyn-traits* (ir-collect-traits-from-module node))
              (setf *wasm-dyn-vtables* (ir-collect-vtables-from-module node))
              (setf *wasm-fn-table* (wasm-collect-fn-refs node functions *wasm-dyn-vtables*))
              (setf *wasm-ext-ffi-table-p*
                    (and *wasm-callback-defs* (wasm-fn-table-p)))
              (when *wasm-dyn-vtables*
                (multiple-value-bind (entries2 blob2 heap-base2 vtable-offsets)
                    (ir-data-layout literals *wasm-dyn-vtables* *wasm-fn-table*)
                  (setf *wasm-data-entries* entries2)
                  (setf *wasm-data-blob* (if (plusp (length blob2)) blob2 nil))
                  (setf *wasm-vtable-offsets* vtable-offsets)
                  (setf *wasm-memory-used* t)
                  (setf *wasm-heap-base* heap-base2)))
              (let ((index (wasm-total-import-count)))
                (dolist (fn functions)
                  (setf (wasm-function-index fn) index)
                  (setf index (1+ index)))
                ;; The internal arena helpers take the indices after the last user
                ;; function, so they are created before any body is lowered and their
                ;; calls can name them.
                (setf helpers (wasm-arena-helper-functions node index))
                (when *wasm-actor-used*
                  (setf index (+ index (length helpers)))
                  (wa-register-helper-indices index)
                  (setf *wasm-arena-alloc-index* (wa-idx "wa_arena_alloc"))))
              (dolist (fn functions)
                (wasm-check-function-types fn)
                (wasm-lower-function fn))
              (when *wasm-actor-used*
                (setf helpers (append helpers (wa-build-helpers functions))))
              (let* ((all (append functions helpers))
                     (exports (wasm-collect-exports members functions)))
                (setf *wasm-functions* all)
                (if *wasm-diagnostics*
                    (values nil nil nil (ir-sort-diagnostics *wasm-diagnostics*)
                            *wasm-memory-used* *wasm-io-imports* *wasm-arena-used*
                            *wasm-data-blob* nil *wasm-extern-imports*)
                    (values all exports t nil *wasm-memory-used* *wasm-io-imports*
                            *wasm-arena-used* *wasm-data-blob*
                            (mapcar #'cdr *wasm-globals*)
                            *wasm-extern-imports*))))))))))

;;; -------------------------------------------------------------------------------------
;;; Binary encoding of lowered instructions
;;; -------------------------------------------------------------------------------------

(defun wasm-write-operand (buffer mnemonic operand &optional offset)
  "Append the immediate of one lowered instruction to buffer."
  (cond
    ((string= mnemonic "i32.const") (wasm-append-bytes buffer (encode-s32-leb128 operand)))
    ((string= mnemonic "i64.const") (wasm-append-bytes buffer (encode-s64-leb128 operand)))
    ((string= mnemonic "f32.const") (wasm-append-bytes buffer (encode-f32-le (float operand 1.0))))
    ((string= mnemonic "f64.const") (wasm-append-bytes buffer (encode-f64-le (float operand 1.0d0))))
    ((member mnemonic '("block" "loop" "if") :test #'string=)
     (wasm-push-byte buffer (wasm-block-type-byte operand)))
    ((member mnemonic '("memory.size" "memory.grow") :test #'string=)
     ;; Both carry the memory index of the single linear memory of the module as one zero
     ;; byte, which is the encoding of the reserved zero immediate.
     (wasm-push-byte buffer #x00))
    ((wasm-memory-opcode-p mnemonic)
     ;; A memory access carries two immediates: the alignment exponent and the static
     ;; offset, both unsigned LEB128.
     (wasm-append-bytes buffer (encode-u32-leb128 operand))
     (wasm-append-bytes buffer (encode-u32-leb128 (or offset *wasm-memory-offset*))))
    ((member mnemonic '("local.get" "local.set" "call" "br" "br_if"
                         "global.get" "global.set")
             :test #'string=)
     (wasm-append-bytes buffer (encode-u32-leb128 operand)))
    ((string= mnemonic "call_indirect")
     ;; call_indirect carries the type index of the callee signature followed by the
     ;; reserved zero byte of the single function table of issue #70.
     (wasm-append-bytes buffer (encode-u32-leb128 operand))
     (wasm-push-byte buffer #x00))
    (t buffer))
  buffer)

(defun wasm-write-instruction (buffer instruction)
  "Append the encoded bytes of one lowered instruction to buffer."
  (let* ((mnemonic (first instruction))
         (byte (cdr (assoc mnemonic *wasm-opcodes* :test #'string=))))
    (cond
      ((null byte)
       (wasm-fail nil (format nil "the opcode ~A" mnemonic)))
      (t
       (wasm-push-byte buffer byte)
       (wasm-write-operand buffer mnemonic (second instruction) (third instruction))))
    buffer))

(defun wasm-local-declarations (fn)
  "The compressed local declaration prefix of one function body."
  (let ((runs '())
        (count 0)
        (current nil))
    (dolist (binding (wasm-function-locals fn))
      (let ((type (cdr binding)))
        (if (equal type current)
            (setf count (1+ count))
            (progn
              (when current (push (cons count current) runs))
              (setf current type count 1)))))
    ;; The scratch temporaries of issue #64 and issue #172 follow every named slot in the
    ;; order they were claimed, each one with the type it was claimed with.
    (dolist (type (wasm-function-temp-types fn))
      (if (equal type current)
          (setf count (1+ count))
          (progn
            (when current (push (cons count current) runs))
            (setf current type count 1))))
    (when current (push (cons count current) runs))
    (let ((payload (wasm-buffer 8)))
      (wasm-append-bytes payload (encode-u32-leb128 (length runs)))
      (dolist (run (nreverse runs))
        (wasm-append-bytes payload (encode-u32-leb128 (car run)))
        (wasm-push-byte payload (wasm-value-type (cdr run))))
      (wasm-finish payload))))

(defun wasm-function-code-bytes (fn)
  "The code entry body of one function: local declarations, code, and the end opcode."
  (let ((buffer (wasm-buffer 64)))
    (wasm-append-bytes buffer (wasm-local-declarations fn))
    (dolist (instruction (wasm-function-instructions fn))
      (wasm-write-instruction buffer instruction))
    (wasm-push-byte buffer #x0B)
    (wasm-finish buffer)))

;;; -------------------------------------------------------------------------------------
;;; Section assembly
;;; -------------------------------------------------------------------------------------

(defun wasm-type-section (types)
  "The Type section payload of the ordered signature list types."
  (let ((payload (wasm-buffer 32)))
    (wasm-append-bytes payload (encode-u32-leb128 (length types)))
    (dolist (signature types)
      (wasm-push-byte payload #x60)
      (let ((params (first signature))
            (ret (second signature)))
        (wasm-append-bytes payload (encode-u32-leb128 (length params)))
        (dolist (param params)
          (wasm-push-byte payload (wasm-value-type param)))
        (if (or (null ret) (string= ret "unit"))
            (wasm-append-bytes payload (encode-u32-leb128 0))
            (progn
              (wasm-append-bytes payload (encode-u32-leb128 1))
              (wasm-push-byte payload (wasm-value-type ret))))))
    (wasm-finish payload)))

(defun wasm-io-signature (entry)
  "The Type section signature key of one capability gated import entry: its WebAssembly
   parameter types and its return type, which is unit for every io primitive of issue #74
   and i32 for every fs or env host shim of issue #75."
  (list (wasm-io-entry-wasm-params entry) (third entry)))

(defun wasm-host-builtin-p (name)
  "True when name is one of the capability gated fs or env host shims of issue #75."
  (ir-host-builtin-p name))

(defun wasm-lower-host-call (name args)
  "Lower a call to one capability gated host shim from its arguments. Each argument is
   lowered according to its parameter type in *ir-host-builtins* (i32 or i64), followed by
   a call of the import index the used import table assigned the shim. The shim returns an
   i32 status or count, which the value position keeps and the statement position drops."
  (let ((entry (ir-host-builtin-entry name))
        (index (wasm-io-import-index-of name)))
    (cond
      ((or (null entry) (null index))
       (wasm-fail nil (format nil "the host primitive ~A without an import index" name))
       '())
      (t
       (when (member name *wasm-host-memory-builtins* :test #'string=)
         (setf *wasm-memory-used* t))
       (let ((ptypes (fifth entry))
             (instructions '()))
         (loop for arg in args
               for ptype in (append ptypes (make-list (max 0 (- (length args) (length ptypes)))
                                                      :initial-element "i32"))
               do (setf instructions (append instructions (wasm-lower-atom arg ptype))))
         (append instructions (list (list "call" index))))))))

(defun wasm-import-section (io-imports extern-imports types)
  "The Import section payload: one function import per used io primitive of issue #74 and
   then one per referenced extern declaration of issue #76, in declaration order. Every
   import is one function of module env named by the import field of its entry, and it
   carries the type index its signature key takes in types, so the Import section and the
   Type section always agree."
  (let ((payload (wasm-buffer 32)))
    (wasm-append-bytes payload
                       (encode-u32-leb128 (+ (length io-imports) (length extern-imports))))
    (dolist (entry io-imports)
      (wasm-append-bytes payload (encode-name *wasm-io-import-module*))
      (wasm-append-bytes payload (encode-name (wasm-io-entry-field entry)))
      (wasm-push-byte payload #x00)
      (wasm-append-bytes payload
                         (encode-u32-leb128
                          (or (position (wasm-io-signature entry) types :test #'equal)
                              0))))
    (dolist (record extern-imports)
      (wasm-append-bytes payload (encode-name *wasm-io-import-module*))
      (wasm-append-bytes payload (encode-name (wasm-extern-import-field record)))
      (wasm-push-byte payload #x00)
      (wasm-append-bytes payload
                         (encode-u32-leb128
                          (or (position (wasm-extern-signature record) types :test #'equal)
                              0))))
    (wasm-finish payload)))

(defun wasm-table-section ()
  "The Table section payload (section id 4) of issue #70: one funcref table of exactly as
   many slots as the module has referenced functions, with no declared maximum."
  (let ((payload (wasm-buffer 8)))
    (wasm-append-bytes payload (encode-u32-leb128 1))
    (wasm-push-byte payload #x70)
    (wasm-push-byte payload #x00)
    (wasm-append-bytes payload (encode-u32-leb128 (length *wasm-fn-table*)))
    (wasm-finish payload)))

(defun wasm-element-section (functions)
  "The Element section payload (section id 9) of issue #70: one active segment that places
   the function index of every table slot at the matching table index."
  (let ((payload (wasm-buffer 32)))
    (wasm-append-bytes payload (encode-u32-leb128 1))
    (wasm-push-byte payload #x00)
    (wasm-push-byte payload (cdr (assoc "i32.const" *wasm-opcodes* :test #'string=)))
    (wasm-append-bytes payload (encode-s32-leb128 0))
    (wasm-push-byte payload (cdr (assoc "end" *wasm-opcodes* :test #'string=)))
    (wasm-append-bytes payload (encode-u32-leb128 (length *wasm-fn-table*)))
    (dolist (entry *wasm-fn-table*)
      (let ((fn (find (car entry) functions :key #'wasm-function-name :test #'string=)))
        (wasm-append-bytes payload
                           (encode-u32-leb128 (if fn (wasm-function-index fn) 0)))))
    (wasm-finish payload)))

(defun wasm-function-section (type-indices)
  "The Function section payload: one type index per defined function."
  (let ((payload (wasm-buffer 16)))
    (wasm-append-bytes payload (encode-u32-leb128 (length type-indices)))
    (dolist (index type-indices)
      (wasm-append-bytes payload (encode-u32-leb128 index)))
    (wasm-finish payload)))

(defun wasm-memory-section ()
  "The Memory section payload: one memory of at least one 64 KiB page.
   Issue #107 gives the memory a declared maximum of *wasm-max-mem-pages* pages, sixteen
   pages or one MiB unless --max-mem changes it, so the memory.grow instructions of the
   module are bounded deterministically: a growth request past the maximum leaves -1 on
   the stack instead of consuming all the memory the host has."
  (let ((payload (wasm-buffer 8)))
    (wasm-append-bytes payload (encode-u32-leb128 1))
    (wasm-push-byte payload #x01)
    (wasm-append-bytes payload (encode-u32-leb128 1))
    (wasm-append-bytes payload (encode-u32-leb128 *wasm-max-mem-pages*))
    (wasm-finish payload)))

(defun wasm-data-section (blob)
  "The Data section payload (section id 11) of issue #67: one active segment
   placing the static data blob at byte offset 8, below the bump heap base."
  (let ((payload (wasm-buffer (+ 16 (length blob)))))
    (wasm-append-bytes payload (encode-u32-leb128 1))
    (wasm-push-byte payload #x00)
    (wasm-push-byte payload (cdr (assoc "i32.const" *wasm-opcodes* :test #'string=)))
    (wasm-append-bytes payload (encode-s32-leb128 8))
    (wasm-push-byte payload (cdr (assoc "end" *wasm-opcodes* :test #'string=)))
    (wasm-append-bytes payload (encode-u32-leb128 (length blob)))
    (wasm-append-bytes payload blob)
    (wasm-finish payload)))

(defun wasm-export-section (exports &optional memory-export table-export)
  "The Export section payload: the exported functions in declaration order, followed by
   the memory export named memory when memory-export is true, and the funcref table export
   named __indirect_function_table when table-export is true (for callback trampolines of
   docs/FFI.md section 9.3). Scalar-only and non-FFI modules emit neither extra export."
  (let ((payload (wasm-buffer 32)))
    (wasm-append-bytes payload
                       (encode-u32-leb128 (+ (length exports)
                                             (if memory-export 1 0)
                                             (if table-export 1 0))))
    (dolist (entry exports)
      (wasm-append-bytes payload (encode-name (car entry)))
      (wasm-push-byte payload #x00)
      (wasm-append-bytes payload (encode-u32-leb128 (cdr entry))))
    (when memory-export
      (wasm-append-bytes payload (encode-name "memory"))
      (wasm-push-byte payload #x02)
      (wasm-append-bytes payload (encode-u32-leb128 0)))
    (when table-export
      (wasm-append-bytes payload (encode-name "__indirect_function_table"))
      (wasm-push-byte payload #x01)
      (wasm-append-bytes payload (encode-u32-leb128 0)))
    (wasm-finish payload)))

(defun wasm-code-section (functions)
  "The Code section payload: one code entry per defined function."
  (let ((payload (wasm-buffer 128)))
    (wasm-append-bytes payload (encode-u32-leb128 (length functions)))
    (dolist (fn functions)
      (let ((body (wasm-function-code-bytes fn)))
        (wasm-append-bytes payload (encode-u32-leb128 (length body)))
        (wasm-append-bytes payload body)))
    (wasm-finish payload)))

(defun wasm-assemble-module (functions exports memory io-imports &optional arena data globals
                                                                        extern-imports)
  "Assemble the complete WebAssembly MVP binary of one lowered module.
   io-imports is the list of used *ir-io-builtins* entries of issue #74. When it is not
   empty the module adds Import section 2 and puts the signature of every used import first
   in the Type section in table order, so the imports take indices 0 and up and every
   defined function index shifts by the number of imports. When it is nil no Import section
   is written and defined function indices start at zero. arena is true when the module
   calls an arena primitive of issue #66, which adds the mutable bump pointer global of
   Global section 6 between the Memory and Export sections. globals are the module level
   globals of issue #89, which share that section after the bump pointer."
  (let ((out (wasm-buffer 128))
        (types (append (mapcar #'wasm-io-signature io-imports)
                       (mapcar #'wasm-extern-signature extern-imports)))
        (type-indices '())
        (memory-export (or (wasm-io-export-memory-p io-imports)
                           *wasm-ext-ffi-memory-p*
                           *wasm-actor-used*))
        (table-export *wasm-ext-ffi-table-p*))
    (wasm-append-bytes out *wasm-magic*)
    (wasm-append-bytes out *wasm-version*)
    (dolist (fn functions)
      (let* ((key (wasm-function-type fn))
             (index (position key types :test #'equal)))
        (unless index
          (setf index (length types))
          (setf types (append types (list key))))
        (push index type-indices)))
    (setf type-indices (nreverse type-indices))
    (when types
      (wasm-append-bytes out (encode-section 1 (wasm-type-section types))))
    (when (or io-imports extern-imports)
      (wasm-append-bytes out
                         (encode-section 2 (wasm-import-section io-imports extern-imports
                                                                types))))
    (when functions
      (wasm-append-bytes out (encode-section 3 (wasm-function-section type-indices))))
    (when (wasm-fn-table-p)
      (wasm-append-bytes out (encode-section 4 (wasm-table-section))))
    (when memory
      (wasm-append-bytes out (encode-section 5 (wasm-memory-section))))
    (when (or arena globals *wasm-stack-used*)
      (let ((*wasm-heap-base* (if data (+ 8 (length data)) 8)))
        (wasm-append-bytes out (encode-section 6 (wasm-global-section arena globals)))))
    (when (or exports memory-export table-export)
      (wasm-append-bytes out
                         (encode-section 7 (wasm-export-section exports memory-export
                                                                table-export))))
    (when (wasm-fn-table-p)
      (wasm-append-bytes out (encode-section 9 (wasm-element-section functions))))
    (when functions
      (wasm-append-bytes out (encode-section 10 (wasm-code-section functions))))
    (when data
      (wasm-append-bytes out (encode-section 11 (wasm-data-section data))))
    (wasm-finish out)))

;;; -------------------------------------------------------------------------------------
;;; WebAssembly text rendering
;;; -------------------------------------------------------------------------------------

(defun wasm-wat-value-type (type-text)
  "The WebAssembly text of a Core IR scalar type."
  (let ((byte (wasm-value-type type-text)))
    (cond
      ((eql byte #x7E) "i64")
      ((eql byte #x7D) "f32")
      ((eql byte #x7C) "f64")
      (t "i32"))))

(defun wasm-wat-const-keyword (type-text)
  "The WebAssembly text const opcode of one Core IR scalar type."
  (cond
    ((member type-text '("i64" "u64") :test #'string=) "i64.const")
    ((string= type-text "f32") "f32.const")
    ((string= type-text "f64") "f64.const")
    (t "i32.const")))

(defun wasm-wat-global-value (entry)
  "The WebAssembly text of the initializer literal of the wasm-global ENTRY."
  (let ((node (wasm-global-value entry)))
    (cond
      ((null node) "0")
      ((eq :bool (ast-node-kind node)) (if (ast-node-value node) "1" "0"))
      ((eq :int (ast-node-kind node))
       (format nil "~D" (getf (ast-node-value node) :value)))
      ((eq :float (ast-node-kind node))
       (let ((raw (getf (ast-node-value node) :raw)))
         (or raw "0")))
      (t "0"))))

(defun wasm-wat-block-result (block)
  "The result text of a block type keyword, or nil for an empty result."
  (case block
    (:i32 "i32")
    (:i64 "i64")
    (:f32 "f32")
    (:f64 "f64")
    (otherwise nil)))

(defun wasm-wat-float (value)
  "A deterministic decimal rendering of a float literal."
  (let ((*read-default-float-format* 'double-float))
    (format nil "~F" value)))

(defun wasm-wat-global-name (index)
  "The WAT name of the global at INDEX, or nil when no global takes that index.
   The arena bump pointer keeps index zero, and the module level globals follow it in
   declaration order."
  (cond
    ((and *wasm-stack-used* (= index (wasm-stack-global-index)))
     *wasm-stack-global-name*)
    ((= index *wasm-arena-global-index*)
     (and *wasm-arena-used* *wasm-arena-global-name*))
    (t
     (let* ((entry (find index *wasm-globals* :key (lambda (pair)
                                                     (wasm-global-index (cdr pair))))))
       (and entry (wasm-global-name (cdr entry)))))))

(defun wasm-wat-id (name)
  "A WebAssembly text identifier for a Core IR name."
  (with-output-to-string (stream)
    (loop for character across name
          do (write-char (if (or (alphanumericp character)
                                 (find character "-_.$"))
                             character
                             #\_)
                         stream))))

(defun wasm-wat-local-name (fn index)
  "The WAT name of a local index, or nil when the index is out of range."
  (let ((names (append (mapcar #'car (wasm-function-params fn))
                       (mapcar #'car (wasm-function-locals fn)))))
    (if (and (integerp index) (>= index 0) (< index (length names)))
        (nth index names)
        nil)))

(defun wasm-render-instruction (instruction fn)
  "Render one lowered instruction as a line of WebAssembly text."
  (let ((mnemonic (first instruction))
        (operand (second instruction)))
    (cond
      ((member mnemonic '("block" "loop" "if") :test #'string=)
       (let ((result (wasm-wat-block-result operand)))
         (if result (format nil "~A (result ~A)" mnemonic result) mnemonic)))
      ((member mnemonic '("local.get" "local.set") :test #'string=)
       (let ((name (wasm-wat-local-name fn operand)))
         (if name
             (format nil "~A $~A" mnemonic (wasm-wat-id name))
             (format nil "~A ~D" mnemonic operand))))
      ((string= mnemonic "call_indirect")
       (format nil "call_indirect (type $t~D)" operand))
      ((string= mnemonic "call")
       (let* ((io-count (length *wasm-io-imports*))
              (import (and (< operand io-count) (nth operand *wasm-io-imports*)))
              (extern (and (>= operand io-count)
                           (< operand (+ io-count (length *wasm-extern-imports*)))
                           (nth (- operand io-count) *wasm-extern-imports*))))
         (cond
           (import
            (format nil "call $~A" (wasm-wat-id (wasm-io-entry-field import))))
           (extern
            (format nil "call $~A"
                    (wasm-wat-id (wasm-extern-import-field extern))))
           (t
            (let ((callee (nth (- operand (+ io-count (length *wasm-extern-imports*)))
                               *wasm-functions*)))
              (if callee
                  (format nil "call $~A" (wasm-wat-id (wasm-function-name callee)))
                  (format nil "call ~D" operand)))))))
      ((member mnemonic '("br" "br_if") :test #'string=)
       (format nil "~A ~D" mnemonic operand))
      ((member mnemonic '("global.get" "global.set") :test #'string=)
       (let ((name (wasm-wat-global-name operand)))
         (if name
             (format nil "~A $~A" mnemonic (wasm-wat-id name))
             (format nil "~A ~D" mnemonic operand))))
      ((member mnemonic '("i32.const" "i64.const") :test #'string=)
       (format nil "~A ~D" mnemonic operand))
      ((member mnemonic '("f32.const" "f64.const") :test #'string=)
       (format nil "~A ~A" mnemonic (wasm-wat-float operand)))
      ((and (wasm-memory-opcode-p mnemonic) (third instruction) (plusp (third instruction)))
       (format nil "~A offset=~D" mnemonic (third instruction)))
      (t mnemonic))))

(defun wasm-wat-params (bindings)
  "The WAT parameter list of one function, naming every parameter."
  (with-output-to-string (stream)
    (dolist (binding bindings)
      (format stream " (param $~A ~A)" (wasm-wat-id (car binding))
              (wasm-wat-value-type (cdr binding))))))

(defun wasm-wat-param-types (types)
  "The WAT parameter list of one function type, without names."
  (if (null types)
      ""
      (format nil " (param ~{~A~^ ~})" (mapcar #'wasm-wat-value-type types))))

(defun wasm-wat-result (type-text)
  "The WAT result of a Core IR return type, or an empty string for unit."
  (if (or (null type-text) (string= type-text "unit"))
      ""
      (format nil " (result ~A)" (wasm-wat-value-type type-text))))

(defun wasm-wat-function (fn type-index)
  "The WAT lines of one function definition."
  (let ((lines '()))
    (push (format nil "  (func $~A (type $t~D)~A~A"
                  (wasm-wat-id (wasm-function-name fn))
                  type-index
                  (wasm-wat-params (wasm-function-params fn))
                  (wasm-wat-result (wasm-function-return-type fn)))
          lines)
    (dolist (binding (wasm-function-locals fn))
      (push (format nil "    (local $~A ~A)" (wasm-wat-id (car binding))
                    (wasm-wat-value-type (cdr binding)))
            lines))
    (dolist (instruction (wasm-function-instructions fn))
      (push (format nil "    ~A" (wasm-render-instruction instruction fn)) lines))
    (push "  )" lines)
    (nreverse lines)))

(defun wasm-wat-io-import (entry)
  "The WAT line of one env import of a capability gated io primitive of issue #74 or of an
   fs or env host shim of issue #75. Every io primitive returns unit and so declares no
   result, while every fs and env shim declares its i32 byte count result."
  (let ((field (wasm-io-entry-field entry)))
    (format nil "  (import ~S ~S (func $~A~A~A))"
            *wasm-io-import-module*
            field
            (wasm-wat-id field)
            (if (wasm-io-entry-wasm-params entry)
                (format nil " (param ~{~A~^ ~})"
                        (mapcar #'wasm-wat-value-type (wasm-io-entry-wasm-params entry)))
                "")
            (wasm-wat-result (third entry)))))

(defun wasm-wat-extern-import (record)
  "The WAT line of one env import of a referenced extern declaration of issue #76 / #182."
  (let* ((field (wasm-extern-import-field record))
         (sig (wasm-extern-signature record))
         (params (first sig))
         (ret (second sig)))
    (format nil "  (import ~S ~S (func $~A~A~A))"
            *wasm-io-import-module*
            field
            (wasm-wat-id field)
            (if params
                (format nil " (param ~{~A~^ ~})"
                        (mapcar #'wasm-wat-value-type params))
                "")
            (if (string= ret "unit")
                ""
                (format nil " (result ~A)" (wasm-wat-value-type ret))))))

(defun wasm-wat-text (functions exports io-imports memory &optional arena data globals
                                                                   extern-imports)
  "The deterministic WebAssembly text of one lowered module.
   io-imports is the list of used io primitives of issue #74: each one declares an env
   import, and the defined function type and call indices of the module then follow the
   imports. memory declares the single 64 KiB page of linear memory the memory primitives
   of issue #54 address, and is nil for every module that never touches linear memory."
  (let ((lines '())
        (types (append (mapcar #'wasm-io-signature io-imports)
                       (mapcar #'wasm-extern-signature extern-imports))))
    (dolist (fn functions)
      (let ((key (wasm-function-type fn)))
        (unless (member key types :test #'equal)
          (setf types (append types (list key))))))
    (push "(module" lines)
    (dolist (entry io-imports)
      (push (wasm-wat-io-import entry) lines))
    (dolist (record extern-imports)
      (push (wasm-wat-extern-import record) lines))
    (let ((index 0))
      (dolist (type types)
        (push (format nil "  (type $t~D (func~A~A))"
                      index
                      (wasm-wat-param-types (first type))
                      (wasm-wat-result (second type)))
              lines)
        (setf index (1+ index))))
    (when (wasm-fn-table-p)
      (push (format nil "  (table ~D funcref)" (length *wasm-fn-table*)) lines)
      (let ((names '()))
        (dolist (entry *wasm-fn-table*)
          (let ((fn (find (car entry) functions :key #'wasm-function-name
                                                    :test #'string=)))
            (when fn (push (format nil "$~A" (wasm-wat-id (wasm-function-name fn))) names))))
        (when names
          (push (format nil "  (elem (i32.const 0) ~{~A~^ ~})" (nreverse names)) lines))))
    (when memory
      (push (format nil "  (memory 1 ~D)" *wasm-max-mem-pages*) lines))
    (when data
      (push (format nil "  (data (i32.const 8) \"~{~2,'0x~}\")"
                    (coerce data 'list))
            lines))
    (when arena
      (push (format nil "  (global $~A (mut i32) (i32.const ~D))"
                    (wasm-wat-id *wasm-arena-global-name*)
                    *wasm-heap-base*)
            lines))
    (when *wasm-stack-used*
      (push (format nil "  (global $~A (mut i32) (i32.const ~D))"
                    (wasm-wat-id *wasm-stack-global-name*)
                    *wasm-stack-top*)
            lines))
    (dolist (entry globals)
      (push (format nil "  (global $~A (~A~A) (~A ~A))"
                    (wasm-wat-id (wasm-global-name entry))
                    (if (wasm-global-mutable entry) "mut " "")
                    (wasm-wat-value-type (wasm-global-type entry))
                    (wasm-wat-const-keyword (wasm-global-type entry))
                    (wasm-wat-global-value entry))
            lines))
    (dolist (fn functions)
      (let ((type-index (position (wasm-function-type fn) types :test #'equal)))
        (dolist (line (wasm-wat-function fn type-index))
          (push line lines))))
    (let ((offset (+ (length io-imports) (length extern-imports))))
      (dolist (entry exports)
        (let ((fn (nth (- (cdr entry) offset) functions)))
          (when fn
            (push (format nil "  (export ~S (func $~A))" (car entry)
                          (wasm-wat-id (wasm-function-name fn)))
                  lines)))))
    (when (or (wasm-io-export-memory-p io-imports) *wasm-ext-ffi-memory-p* *wasm-actor-used*)
      (push "  (export \"memory\" (memory 0))" lines))
    (when *wasm-ext-ffi-table-p*
      (push "  (export \"__indirect_function_table\" (table 0))" lines))
    (push ")" lines)
    (format nil "~{~A~%~}" (nreverse lines))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun emit-wasm-module (node &key memory (max-mem-pages *wasm-max-mem-pages*) max-fuel
                                actor-quantum actor-seed actor-trace)
  "Emit the deterministic WebAssembly MVP binary of one validated Core IR module node.
   Returns (values bytes diagnostics). bytes is nil when any diagnostic was recorded, so
   a failed emission never yields a partial module. memory requests one 64 KiB page of
   linear memory in the Memory section. max-mem-pages is the page ceiling the Memory
   section declares as its maximum, sixteen pages unless --max-mem changes it. max-fuel
   meters the module with instrument-ir-fuel of issue #96 before emission, so a metered
   module traps deterministically when its budget is spent; a NIL max-fuel emits the
   module exactly as it was handed in."
  (let* ((*wasm-max-mem-pages* max-mem-pages)
         (*wasm-actor-quantum* actor-quantum)
         (*wasm-actor-seed* actor-seed)
         (*wasm-actor-trace* actor-trace)
         (*wasm-actor-max-fuel* max-fuel)
         (*wasm-actor-used* nil)
         (*wasm-actor-entries* nil)
         (*wasm-actor-fn-indices* nil)
         (*wasm-actor-step-mode* nil)
         (ir (if max-fuel (instrument-ir-fuel node max-fuel) node)))
    (multiple-value-bind (functions exports ok diagnostics memory-used io-import arena-used
                          data-blob globals extern-import)
        (wasm-compile-module ir :memory memory)
      (if (not ok)
          (values nil diagnostics)
          (values (wasm-assemble-module functions exports memory-used io-import arena-used
                                         data-blob globals extern-import)
                  nil)))))

(defun emit-wat-module (node &key max-fuel)
  "Emit deterministic WebAssembly text for one validated Core IR module node.
   Returns (values text diagnostics). text is nil when any diagnostic was recorded.
   max-fuel meters the module with instrument-ir-fuel of issue #96 before emission, and a
   NIL max-fuel emits the module exactly as it was handed in."
  (multiple-value-bind (functions exports ok diagnostics memory-used io-import arena-used
                        data-blob globals extern-import)
      (wasm-compile-module (if max-fuel (instrument-ir-fuel node max-fuel) node))
    (if (not ok)
        (values nil diagnostics)
        (let ((*wasm-functions* functions)
              (*wasm-io-imports* io-import)
              (*wasm-io-import-p* (and io-import t))
              (*wasm-extern-imports* extern-import)
              (*wasm-arena-used* arena-used)
              (*wasm-globals* (mapcar (lambda (entry) (cons (wasm-global-name entry) entry))
                                      globals))
              (*wasm-heap-base* (if data-blob (+ 8 (length data-blob)) 8)))
          (values (wasm-wat-text functions exports io-import memory-used arena-used
                                  data-blob globals extern-import)
                  nil)))))

(defun emit-wasm-source (source &key (file "<input>") (max-mem-pages *wasm-max-mem-pages*)
                                   max-fuel actor-quantum actor-seed actor-trace)
  "Read, validate, and emit WebAssembly MVP bytes for Core IR source text.
   Returns (values bytes diagnostics). max-mem-pages is the page ceiling the Memory
   section declares as its maximum, and max-fuel meters the module as emit-wasm-module
   does."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (cond
      (reader-diagnostics (values nil reader-diagnostics))
      ((/= (length nodes) 1)
       (values nil
               (list (make-diagnostic
                      :severity :error
                      :code "DRG-E4001"
                      :stage "backend-wasm"
                      :expected "exactly one ir-module form"
                      :found (format nil "~D top level forms" (length nodes))
                      :message "The WebAssembly MVP backend emits exactly one ir-module per source unit."
                      :repair-hint "write exactly one ir-module in the source text"))))
      (t (emit-wasm-module (first nodes) :max-mem-pages max-mem-pages
                                         :max-fuel max-fuel
                                         :actor-quantum actor-quantum
                                         :actor-seed actor-seed
                                         :actor-trace actor-trace)))))

(defun write-wasm-file (bytes path)
  "Write the wasm byte vector bytes to path as a binary file and return path."
  (with-open-file (stream path
                          :direction :output
                          :element-type '(unsigned-byte 8)
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (let ((n (length bytes)))
      (loop for i from 0 below n
            do (write-byte (aref bytes i) stream))))
  path)
