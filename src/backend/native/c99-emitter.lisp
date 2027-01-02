;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic C99 native backend emitter (issue #25).
;;;
;;; The emitter consumes the canonical AST of one Core IR module that check-ir-module has
;;; already accepted and renders a portable C99 translation unit that includes
;;; "drogen_rt.h". The rendering is a pure function of the module: instructions appear in
;;; source order, names are mapped by a fixed escape table, and nothing about the host
;;; leaks into the text, so identical modules always produce byte identical C source.
;;;
;;; The supported Core IR subset is the one of the WebAssembly MVP backend: const, let,
;;; binop, unop, call, global-get, if/else, return, unreachable, print-i32, and every
;;; linear memory primitive of the shared *ir-memory-ops* table of the checker. Anything
;;; else becomes a structured DRG-E4001 diagnostic at stage "backend-native" and no
;;; partial translation unit is returned.
;;;
;;; Signed arithmetic is never emitted as a bare C operator. Every wrapping operation goes
;;; through the drg_i32_* and drg_i64_* helpers of include/drogen_rt.h, which perform the
;;; operation on the matching unsigned type and convert the bit pattern back.

;;; -------------------------------------------------------------------------------------
;;; Emitter state
;;; -------------------------------------------------------------------------------------

(defvar *c99-diagnostics* nil
  "Diagnostics collected by the current emit-c99-module run.")

(defvar *c99-functions* nil
  "The c99-function records of the module that is currently being emitted.")

(defstruct c99-global
  "One module level C99 global of issue #89: its Core IR name, its Core IR type, whether
   the (mut) marker makes it writable, and its initializer literal node."
  (name "" :type string)
  (type "i32" :type string)
  (mutable nil)
  (value nil))

(defvar *c99-globals* nil
  "An alist of global name to its c99-global record for the module being emitted.")

(defvar *c99-externs* nil
  "An alist of extern name to its (name params ret effects symbol) record for the module
  being emitted, in declaration order. It is nil for a module without externs, so a
  non-FFI module emits no extern prototypes and stays byte identical.")

(defvar *c99-callbacks* nil
  "An alist of callback name to its (name params ret effects symbol) record for the
  module being emitted (docs/FFI.md section 9.3). It is nil when no callbacks exist.")

(defvar *c99-callback-trampolines* nil
  "Deduplicated list of (cb-name fn-name tramp-c-name) records for every
  (callback-ref cb-name fn-name) referenced in the module being emitted.")

(defvar *c99-types* nil
  "An alist of struct type name to its ((field-name . field-type) ...) field alist for the
  module being emitted.")

(defvar *c99-enums* nil
  "An alist of enum type name to its ((variant . payload-type) ...) alist for the module
  being emitted.")

(defvar *c99-arrays* nil
  "An alist of array type name to its (element-type . length) declaration for the module
  being emitted.")

(defvar *c99-data-entries* nil
  "The static data layout entries of issue #67 for the module being emitted.")

(defvar *c99-data-blob* nil
  "The static data blob of issue #67 placed at byte offset 8, or nil when the module has
  no literals.")

(defvar *c99-local-types* nil
  "The (name . type) bindings of the function being emitted, for type directed lowering.")

(defvar *c99-fn-table* nil
  "An alist of function name to its function reference table slot for the module being
  emitted, in declaration order, or nil when the module never mentions fn-ref or
  call-indirect.")

(defvar *c99-dispatch-groups* nil
  "The dispatch records of issue #70 for the module being emitted, one per distinct
  indirect call signature in first use order. Each record is (group-index signature
  entries), where entries is a list of (slot . c99-function-record) pairs.")

(defvar *c99-dyn-traits* nil
  "Alist of (trait-name . ((mname params ret effects) ...)) for issue #174.")

(defvar *c99-dyn-vtables* nil
  "List of (vtable-name trait-name type-name size align wrappers) for issue #174.")

(defvar *c99-vtable-offsets* nil
  "Alist of (vtable-name . byte-offset) in linear memory for issue #174.")

(defvar *c99-dyn-make-used* nil
  "True when the module being emitted uses dyn-make (issue #174).")

(defvar *c99-closure-helpers* nil
  "The closure environment constructors of issue #88 the module uses, most recent first.
  Each record is (name fields offsets total). One constructor is emitted per distinct
  environment record type, and every closure-make of that record calls it.")

(defvar *c99-temp-index* 0
  "The monotonic scratch counter of the function under emission. A try form of issue #64
  evaluates its operand once into a block scoped temporary before it compares the tag, so
  the operand is never evaluated twice.")

(defun c99-fresh-temp ()
  "The C99 identifier of one fresh scratch temporary of the function under emission."
  (let ((name (format nil "_drg_tmp_~D" *c99-temp-index*)))
    (setf *c99-temp-index* (1+ *c99-temp-index*))
    name))

(defvar *c99-exported-functions* nil
  "The names of the functions that the c-lib target of docs/BINDGEN.md section 4 gives
  external linkage, through the DRG_EXPORT macro of the header the companion unit
  includes. Every other function keeps the static linkage of a plain C99 build, so a
  --target c unit stays byte identical.")

(defvar *c99-current-return* "unit"
  "The declared Core IR return type of the function that is currently being emitted.")

(defvar *c99-thread-entries* nil
  "Ordered list of thread entry function names from (thread-entries ...) (#188).")

(defvar *c99-actor-entries* nil
  "Ordered list of actor entry function names from (actor-entries ...) (#187).")

(defvar *c99-actor-used* nil
  "True when the module declares (actor-entries ...) or calls any actor built-in (#187).")

(defvar *c99-actor-quantum* nil
  "Optional override for DRG_SCHED_QUANTUM_INIT (#187).")

(defvar *c99-actor-seed* nil
  "Optional override for DRG_SCHED_SEED_INIT (#187).")

(defvar *c99-actor-trace* nil
  "True when emitting with --actor-trace enabled (#187).")

(defvar *c99-actor-step-mode* nil
  "True while emitting an explicit continuation step function for an actor entry (#187).")

(defvar *c99-debug-lines* nil
  "Optional alist of (fn-name line . posix-rel-path) for #line emission under --debug (#192).
  NIL outside debug mode so default C99 output stays byte-identical.")

(defvar *c99-active-locks* nil
  "Stack of C99 mutex temp variable names held by enclosing (with-lock ...) regions (#188).")

(defvar *c99-loop-context* nil
  "The stack of enclosing (loop [(var T init) ...] body ...) headers of the function being
  emitted, innermost first. Each entry is the ((name . type) ...) alist of one header.")

(defvar *c99-stack-offsets* nil
  "An eq hash table mapping every (stack-alloc Type) node of the function being emitted to
  its byte offset inside that function's shadow stack frame of issue #170.")

(defvar *c99-stack-frame-size* 0
  "The byte size of the shadow stack frame of the function being emitted, rounded up to
  eight, or zero when the function reserves no stack aggregate.")

(defstruct c99-function
  (name "" :type string)
  (node nil)
  (params '())
  (locals '())
  (return-type "unit" :type string)
  (body-nodes '())
  (bindings '())
  (lines '()))

(defun c99-diag (code span &key expected found message repair-hint)
  "Record one structured backend-native diagnostic and return nil."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "backend-native"
                         :span span
                         :expected expected
                         :found found
                         :message (or message "")
                         :repair-hint repair-hint)
        *c99-diagnostics*)
  nil)

(defun c99-fail (span what)
  "Report DRG-E4001 for an IR construct the C99 backend cannot render."
  (c99-diag "DRG-E4001" span
            :expected "a Core IR construct supported by the C99 backend"
            :found what
            :message (format nil "~A is not supported by the C99 backend yet." what)
            :repair-hint "use only the supported Core IR subset documented in docs/BACKEND_NATIVE.md")
  nil)

;;; -------------------------------------------------------------------------------------
;;; Types
;;; -------------------------------------------------------------------------------------

(defun c99-type-text (node)
  "The Core IR type text of a type node, or nil when node is not a type."
  (or (ir-canonical-type node) (ir-symbol-name node)))

(defun c99-type-name (type-text)
  "The C99 type text of a Core IR type, or nil when the backend has no C99 type for it."
  (cond
    ((null type-text) nil)
    ((string= type-text "i32") "int32_t")
    ((string= type-text "i64") "int64_t")
    ((string= type-text "u32") "uint32_t")
    ((string= type-text "u64") "uint64_t")
    ((string= type-text "f32") "float")
    ((string= type-text "f64") "double")
    ((string= type-text "bool") "int32_t")
    ((string= type-text "unit") "void")
    ;; A str, bytes, or (slice T) value of issue #67 is the int32_t address of an eight
    ;; byte fat pointer descriptor in the static data region.
    ((member type-text '("str" "bytes") :test #'string=) "int32_t")
    ((not (null (ir-slice-element-type type-text))) "int32_t")
    ;; An (opt T) value and a (res T E) value are tagged unions carried by an i32 pointer
    ;; to linear memory, exactly like an enum value of issue #63, so their C99 type is the
    ;; int32_t address the constructors of issue #64 hand back.
    ((not (null (nth-value 0 (ir-opt-res-parts type-text)))) "int32_t")
    ;; Ownership wrappers of issue #180 carry zero runtime overhead: their C99 type is
    ;; identical to their wrapped payload type.
    ((ir-ownership-type-p type-text)
     (c99-type-name (ir-ownership-inner-type type-text)))
    ;; A (ptr T) and a (mut-ptr T) value of issue #169 are one int32_t byte offset into
    ;; linear memory, which is the rep of docs/ABI.md section 5.1, so their C99 type is
    ;; the int32_t address the pointer helpers take and hand back.
    ((ir-ptr-type-p type-text) "int32_t")
    ;; A callback pointer of docs/FFI.md section 9.3 maps to its emitted C function pointer
    ;; typedef when declared in this module, or int32_t otherwise.
    ((ir-callback-type-p type-text)
     (let ((cb (c99-callback-record (ir-callback-type-name type-text))))
       (if cb (c99-callback-typedef-name (fifth cb)) "int32_t")))
    ;; A C-compatible struct passed by value crosses as an int32_t linear memory offset
    ;; (docs/ABI.md section 6.5 and docs/FFI.md section 9.1).
    ((and *c99-types* (ir-c-abi-struct-p type-text *c99-types*)) "int32_t")
    ;; A function reference of issue #70 is the int32_t slot of one entry of the module
    ;; function table, and a call-indirect dispatches through the matching typed
    ;; dispatch function, so a (fn ...) value carries an int32_t slot index.
    ((nth-value 3 (ir-fn-type-parts type-text)) "int32_t")
    ;; A dynamic trait object (dyn T) of issue #174 is the int32_t byte offset of its
    ;; eight byte fat pointer descriptor {data_ptr, vtable_ptr}.
    ((ir-dyn-type-p type-text) "int32_t")
    ;; Channel endpoint handles (chan-tx T) and (chan-rx T) of issue #187 are int32_t words.
    ((ir-chan-endpoint-type-p type-text) "int32_t")
    (t nil)))

;;; -------------------------------------------------------------------------------------
;;; Deterministic identifiers
;;; -------------------------------------------------------------------------------------

(defparameter *c99-hex-digits* "0123456789abcdef"
  "The lower case hexadecimal digits used by c99-escape-character.")

(defun c99-escape-character (character)
  "A deterministic C identifier escape for one non alphanumeric character."
  (let ((code (char-code character)))
    (format nil "_x~C~C~C~C"
            (char *c99-hex-digits* (ldb (byte 4 12) code))
            (char *c99-hex-digits* (ldb (byte 4 8) code))
            (char *c99-hex-digits* (ldb (byte 4 4) code))
            (char *c99-hex-digits* (ldb (byte 4 0) code)))))

(defun c99-safe-name (name)
  "Map a Core IR name onto a deterministic C identifier fragment.
   Letters and digits are kept in lower case. Hyphens, dots, slashes, question marks,
   exclamation marks, and every other character become a fixed _xNNNN escape, so the
   result is always a valid C identifier fragment and no name can spell a C keyword or a
   C operator. The drg_fn_ and drg_v_ prefixes keep the result unambiguous."
  (with-output-to-string (out)
    (loop for character across (string name)
          do (if (or (alpha-char-p character) (digit-char-p character))
                 (write-char (char-downcase character) out)
                 (write-string (c99-escape-character character) out)))))

(defun c99-function-id (name)
  "The C99 identifier of the function called name."
  (format nil "drg_fn_~A" (c99-safe-name name)))

(defun c99-variable (name)
  "The C99 identifier of the parameter, local, or temporary called name."
  (format nil "drg_v_~A" (c99-safe-name name)))

;;; -------------------------------------------------------------------------------------
;;; Literals
;;; -------------------------------------------------------------------------------------

(defun c99-wrap-signed (value bits)
  "The two's complement signed value of value in bits bits."
  (let* ((modulus (expt 2 bits))
         (wrapped (mod value modulus)))
    (if (>= wrapped (expt 2 (1- bits))) (- wrapped modulus) wrapped)))

(defun c99-integer-text (value type)
  "C99 constant text for an integer literal of Core IR type type."
  (let* ((bits (if (member type '("i32" "u32") :test #'string=) 32 64))
         (unsigned-p (and (member type '("u32" "u64") :test #'string=) t))
         (wrapped (if unsigned-p (mod value (expt 2 bits)) (c99-wrap-signed value bits))))
    (cond
      ((and (not unsigned-p) (= bits 32) (= wrapped (- (expt 2 31)))) "INT32_MIN")
      ((and (not unsigned-p) (= bits 64) (= wrapped (- (expt 2 63)))) "INT64_MIN")
      (unsigned-p (format nil "((uint~D_t)~DU)" bits wrapped))
      (t (format nil "((int~D_t)~D)" bits wrapped)))))

(defun c99-float-text (node type)
  "C99 constant text for a float literal node of Core IR type type, or nil."
  (let ((raw (getf (ast-node-value node) :raw)))
    (when (stringp raw)
      (let ((value (let ((*read-default-float-format* 'double-float))
                     (ignore-errors (read-from-string raw)))))
        (when (realp value)
          (cond
            ((equal type "f32") (format nil "((float)(~A))" raw))
            ((equal type "f64") (format nil "((double)(~A))" raw))
            (t nil)))))))

(defun c99-literal-expression (node)
  "C99 expression text for a scalar literal node, or nil when node is not one."
  (case (ast-node-kind node)
    (:int
     (let ((value (getf (ast-node-value node) :value))
           (type (getf (ast-node-value node) :type)))
       (and (integerp value)
            (stringp type)
            (member type '("i32" "i64" "u32" "u64") :test #'string=)
            (c99-integer-text value type))))
    (:bool (if (ast-node-value node) "1" "0"))
    (:float (c99-float-text node (getf (ast-node-value node) :type)))
    (:string (let ((address (ir-data-descriptor node *c99-data-entries*)))
               (and address (format nil "((int32_t)~D)" address))))
    (:bytes (let ((address (ir-data-descriptor node *c99-data-entries*)))
              (and address (format nil "((int32_t)~D)" address))))
    (otherwise nil)))

;;; -------------------------------------------------------------------------------------
;;; Expressions
;;; -------------------------------------------------------------------------------------

(defun c99-expression (node)
  "C99 expression text for an atom or a value producing instruction node."
  (cond
    ((null node)
     (c99-fail nil "a missing operand")
     "0")
    ((ir-symbol-name node)
     (c99-variable (ir-symbol-name node)))
    ((ir-node-list-p node)
     (c99-instruction-expression node))
    ((member (ast-node-kind node) '(:int :bool :float :string :bytes) :test #'eq)
     (or (c99-literal-expression node)
         (progn
           (c99-fail (ir-span node)
                     (format nil "a ~(~A~) literal" (ast-node-kind node)))
           "0")))
    ((eq :unit (ast-node-kind node)) "0")
    (t
     (c99-fail (ir-span node) (format nil "a ~(~A~) atom" (ast-node-kind node)))
     "0")))

(defun c99-instruction-expression (node)
  "C99 expression text for a value producing instruction node."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((null head)
       (c99-fail (ir-span node) "an instruction without a head symbol")
       "0")
      ((string= head "binop") (c99-operator-expression (ir-symbol-name (second kids)) (cddr kids) node))
      ((string= head "unop") (c99-operator-expression (ir-symbol-name (second kids)) (cddr kids) node))
      ((string= head "call") (c99-call-expression node))
      ((string= head "fn-ref") (c99-fn-ref-text node))
      ((string= head "callback-ref") (c99-callback-ref-text node))
      ((string= head "call-indirect") (c99-call-indirect-expression node))
      ((string= head "closure-make") (c99-closure-make-expression node))
      ((string= head "vtable-ref") (c99-vtable-ref-text node))
      ((string= head "dyn-make") (c99-dyn-make-expression node))
      ((string= head "dyn-call") (c99-dyn-call-expression node))
      ((c99-io-builtin-p head) (c99-io-expression head (rest kids) node))
      ((c99-host-builtin-p head) (c99-host-expression head (rest kids) node))
      ((c99-memory-builtin-p head) (c99-memory-expression head (rest kids) node))
      ((string= head "field-get") (c99-field-access-expression node :load))
      ((string= head "struct-size") (c99-struct-size-text node))
      ((string= head "array-get") (c99-array-access-expression node :load))
      ((string= head "stack-alloc") (c99-stack-alloc-expression node))
      ((string= head "stack-field-get") (c99-field-access-expression node :load))
      ((string= head "stack-array-get") (c99-array-access-expression node :load))
      ((member head '("array-size" "array-len") :test #'string=)
       (c99-array-const-text node head))
      ((member head '("enum-size" "enum-tag") :test #'string=)
       (c99-enum-const-text node head))
      ((string= head "enum-is") (c99-enum-access-expression node :is))
      ((string= head "enum-payload") (c99-enum-access-expression node :payload))
      ((member head '("str-len" "bytes-len" "slice-len" "bytes-get" "slice-get")
               :test #'string=)
       (c99-view-expression node))
      ((string= head "addr-of") (c99-addr-of-expression node))
      ((string= head "ptr-read") (c99-ptr-read-expression node))
      ((string= head "ptr-write") (c99-ptr-write-expression node))
      ((member head '("ptr-offset" "ptr-sub" "ptr-diff" "slice-sub") :test #'string=)
       (c99-pointer-arith-expression node))
      ((string= head "raw-cast") (c99-raw-cast-expression node))
      ((member head '("borrow" "borrow-mut") :test #'string=)
       (c99-expression (second kids)))
      ((c99-opt-res-constructor-p head) (c99-opt-res-constructor-text node))
      ((c99-arena-builtin-p head) (c99-arena-expression head (rest kids) node))
      ((string= head "const") (c99-const-expression node))
      ((string= head "fuel-tick")
       (let ((test (c99-fuel-tick-text node)))
         (if test
             (format nil "(~A ? (drg_trap(\"fuel exhausted\"), 0) : 0)" test)
             "0")))
      ((string= head "global-get") (c99-global-expression node))
      ((string= head "global-set") (c99-global-set-expression node))
      ((string= head "if") (c99-if-expression node))
      ((find #\. head) (c99-operator-expression head (rest kids) node))
      (t
       (c99-fail (ir-span node) (format nil "the instruction ~A in value position" head))
       "0"))))

(defun c99-fn-table-slot (name)
  "The function reference table slot of the function called NAME, or nil."
  (cdr (assoc name *c99-fn-table* :test #'string=)))

(defun c99-fn-ref-text (node)
  "The C99 int32_t constant of the table slot of a (fn-ref name) node."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (slot (and name (c99-fn-table-slot name))))
    (cond
      ((null name)
       (c99-fail (ir-span node) "a function reference without a name")
       "0")
      ((null slot)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a function referenced by the module"
                 :found name
                 :message (format nil "The function ~A has no function reference slot." name)
                 :repair-hint "reference a function declared in (fns ...)")
       "0")
      (t (format nil "~D" slot)))))

(defun c99-call-indirect-signature (node)
  "The (params ret) signature key of the callee NODE of a call-indirect, or nil.
   A callee of closure type of issue #88 calls a lifted trampoline, whose parameters are
   the environment pointer followed by the declared ones, so its key carries the leading
   i32 of that environment argument."
  (let ((type (cond
                ((ir-symbol-name node) (c99-atom-type-text node))
                ((and (ir-node-list-p node) (equal "fn-ref" (ir-head node)))
                 (let* ((name (ir-symbol-name (second (ir-children node))))
                        (fn (and name (c99-find-function name))))
                   (and fn (ir-fn-type-text (mapcar #'cdr (c99-function-params fn))
                                            (c99-function-return-type fn)
                                            '("pure"))))))))
    (multiple-value-bind (params ret effects ok) (ir-fn-type-parts type)
      (declare (ignore effects))
      (when ok
        (list (if (ir-closure-type-p type) (cons "i32" params) params) ret)))))

(defun c99-call-indirect-group (node)
  "The dispatch record of the callee signature of the call-indirect NODE, or nil."
  (let ((key (c99-call-indirect-signature (second (ir-children node)))))
    (and key (find key *c99-dispatch-groups* :key #'second :test #'equal))))

(defun c99-vtable-ref-text (node)
  "The C99 int32_t constant byte offset of a (vtable-ref Name) node."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (offset (and name (cdr (assoc name *c99-vtable-offsets* :test #'string=)))))
    (cond
      ((null name)
       (c99-fail (ir-span node) "a vtable-ref without a name")
       "0")
      ((null offset)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a vtable emitted in the static data region"
                 :found name
                 :message (format nil "The vtable ~A has no static data offset." name)
                 :repair-hint "emit the vtable in (vtables ...)")
       "0")
      (t (format nil "~D" offset)))))

(defun c99-dyn-make-expression (node)
  "C99 expression text for (dyn-make (dyn T) %data %vtable)."
  (let* ((kids (ir-children node))
         (data-node (third kids))
         (vt-node (fourth kids)))
    (setf *c99-dyn-make-used* t)
    (format nil "drg_dyn_make(~A, ~A)"
            (c99-expression data-node)
            (c99-expression vt-node))))

(defun c99-dyn-method-info (tname mname)
  "Return (values method-entry method-index) for method MNAME of trait TNAME."
  (let* ((trait-entry (assoc tname *c99-dyn-traits* :test #'string=))
         (methods (cdr trait-entry))
         (idx (and methods (position mname methods :key #'first :test #'string=))))
    (when idx
      (values (nth idx methods) idx))))

(defun c99-dyn-call-group (method-entry)
  "Return the dispatch group matching METHOD-ENTRY's wrapper signature (i32 params...) -> ret."
  (let ((key (list (cons "i32" (second method-entry))
                   (third method-entry))))
    (find key *c99-dispatch-groups* :key #'second :test #'equal)))

(defun c99-dyn-call-expression (node)
  "Fallback inline C99 expression text for (dyn-call Trait method %obj %arg ...)."
  (let* ((kids (ir-children node))
         (tname (ir-symbol-name (second kids)))
         (mname (ir-symbol-name (third kids)))
         (obj-node (fourth kids))
         (args (cddddr kids)))
    (multiple-value-bind (method-entry method-index) (c99-dyn-method-info tname mname)
      (let ((group (and method-entry (c99-dyn-call-group method-entry))))
        (if (null group)
            (progn
              (c99-diag "DRG-E4001" (ir-span node)
                        :expected "a dyn-call signature with a dispatch table"
                        :found (format nil "~A/~A" (or tname "?") (or mname "?"))
                        :message "The signature of dyn-call has no dispatch table."
                        :repair-hint "ensure a vtable wrapper is emitted for this trait method")
              "0")
            (let* ((obj-expr (c99-expression obj-node))
                   (arg-exprs (mapcar #'c99-expression args))
                   (data-expr (format nil "drg_mem_load_i32(drg_i32_add(~A, 0))" obj-expr))
                   (vt-expr (format nil "drg_mem_load_i32(drg_i32_add(~A, 4))" obj-expr))
                   (slot-expr (format nil "drg_mem_load_i32(drg_i32_add(~A, ~D))"
                                      vt-expr (+ 8 (* 4 method-index)))))
              (format nil "drg_fnty_~D_apply(~{~A~^, ~})"
                      (first group)
                      (cons slot-expr (cons data-expr arg-exprs)))))))))

(defun c99-dyn-call-lines (node level target-var)
  "Emit the exact ordered 5-step sequence of docs/DYN_TRAITS.md section 4.4 in C99:
     1. load data_ptr at offset 0
     2. load vtable_ptr at offset 4
     3. load slot_i at offset 8 + 4 * i
     4. call typed dispatch function with (slot, data_ptr, args...)."
  (let* ((indent (c99-indent level))
         (inner (c99-indent (1+ level)))
         (kids (ir-children node))
         (tname (ir-symbol-name (second kids)))
         (mname (ir-symbol-name (third kids)))
         (obj-node (fourth kids))
         (args (cddddr kids)))
    (multiple-value-bind (method-entry method-index) (c99-dyn-method-info tname mname)
      (let ((group (and method-entry (c99-dyn-call-group method-entry))))
        (if (null group)
            (progn
              (c99-diag "DRG-E4001" (ir-span node)
                        :expected "a dyn-call signature with a dispatch table"
                        :found (format nil "~A/~A" (or tname "?") (or mname "?"))
                        :message "The signature of dyn-call has no dispatch table."
                        :repair-hint "ensure a vtable wrapper is emitted for this trait method")
              '())
            (let* ((ret (third method-entry))
                   (obj-expr (c99-expression obj-node))
                   (arg-exprs (mapcar #'c99-expression args))
                   (call (format nil "drg_fnty_~D_apply(~{~A~^, ~})"
                                 (first group)
                                 (cons "_drg_dyn_slot"
                                       (cons "_drg_dyn_data" arg-exprs)))))
              (list (format nil "~A{" indent)
                    (format nil "~Aint32_t _drg_dyn_obj = ~A;" inner obj-expr)
                    (format nil "~Aint32_t _drg_dyn_data = drg_mem_load_i32(drg_i32_add(_drg_dyn_obj, 0));" inner)
                    (format nil "~Aint32_t _drg_dyn_vt = drg_mem_load_i32(drg_i32_add(_drg_dyn_obj, 4));" inner)
                    (format nil "~Aint32_t _drg_dyn_slot = drg_mem_load_i32(drg_i32_add(_drg_dyn_vt, ~D));"
                            inner (+ 8 (* 4 method-index)))
                    (cond
                      (target-var
                       (format nil "~A~A = ~A;" inner target-var call))
                      ((string= ret "unit")
                       (format nil "~A~A;" inner call))
                      (t
                       (format nil "~A(void)(~A);" inner call)))
                    (format nil "~A}" indent))))))))

(defun c99-dyn-make-helper-lines ()
  "The C99 static inline helper that allocates an 8-byte {data_ptr, vtable_ptr} descriptor."
  (list "DRG_MAYBE_UNUSED static int32_t drg_dyn_make(int32_t data_ptr, int32_t vtable_ptr) {"
        "  int32_t ptr = drg_arena_alloc_bytes(8);"
        "  drg_mem_store_i32(ptr, data_ptr);"
        "  drg_mem_store_i32(drg_i32_add(ptr, 4), vtable_ptr);"
        "  return ptr;"
        "}"))

(defun c99-closure-record (node)
  "The (values name fields entries total) of the environment record type of one
   closure-make node, or nil when the record is not a declared struct type."
  (let* ((env-node (second (ir-children node)))
         (name (and env-node (ir-symbol-name env-node)))
         (fields (and name (cdr (assoc name *c99-types* :test #'string=)))))
    (when fields
      (multiple-value-bind (entries total align) (ir-struct-layout fields)
        (declare (ignore align))
        (when total
          (values name fields entries total))))))

(defun c99-closure-helper (node)
  "The constructor record of the environment record type of the closure-make NODE.
   The record is registered on first use, so one constructor is emitted per record type
   and the emitted unit stays a deterministic function of the module."
  (multiple-value-bind (name fields entries total) (c99-closure-record node)
    (cond
      ((null name)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a closure environment record type declared in the module"
                 :found (ir-describe (second (ir-children node)))
                 :message "The environment record type of a closure-make has no declared struct layout."
                 :repair-hint "declare the record in the (types ...) member")
       nil)
      (t
       (or (find name *c99-closure-helpers* :key #'first :test #'string=)
           (let ((record (list name fields entries total)))
             (push record *c99-closure-helpers*)
             record))))))

(defun c99-closure-make-expression (node)
  "C99 expression text for (closure-make EnvType ClosureType slot capture ...).
   The environment record of docs/ABI.md section 6.7 is allocated out of the arena of
   issue #66 by the emitted constructor, which stores the table slot of the trampoline at
   offset 0 and every captured value at the offset the shared ir-struct-layout helper
   fixes. The value of the expression is the int32_t address of that record."
  (let* ((kids (ir-children node))
         (slot (fourth kids))
         (captures (cddddr kids))
         (record (c99-closure-helper node)))
    (cond
      ((null record)
       (c99-fail (ir-span node) "a closure environment record with no declared layout")
       "0")
      (t
       (format nil "~A(~{~A~^, ~})"
               (c99-closure-helper-id (first record))
               (cons (c99-expression slot) (mapcar #'c99-expression captures)))))))

(defun c99-closure-helper-id (name)
  "The C99 identifier of the constructor of the closure record called NAME."
  (format nil "drg_closure_~A" (c99-safe-name name)))

(defun c99-closure-helper-lines (record)
  "The C99 constructor function of one closure environment record RECORD."
  (destructuring-bind (name fields entries total) record
    (declare (ignore fields))
    (let* ((params (mapcar (lambda (entry)
                             (format nil "~A ~A"
                                     (or (c99-type-name (second entry)) "int32_t")
                                     (c99-variable (first entry))))
                           entries))
           (lines (list (format nil "DRG_MAYBE_UNUSED static int32_t ~A(~{~A~^, ~}) {"
                                (c99-closure-helper-id name) params)
                        (format nil "  int32_t record = drg_arena_alloc_bytes(~D);" total))))
      (dolist (entry entries)
        (let ((carrier (or (ir-field-carrier-type (second entry)) "i32")))
          (setf lines
                (append lines
                        (list (format nil "  ~A(drg_i32_add(record, ~D), ~A);"
                                      (c99-memory-helper-name (format nil "mem-store-~A" carrier))
                                      (third entry)
                                      (c99-variable (first entry))))))))
      (append lines (list "  return record;" "}")))))

(defun c99-closure-helper-lines-all ()
  "The C99 constructors of every closure environment record type the module uses."
  (let ((lines '()))
    (dolist (record (reverse *c99-closure-helpers*))
      (dolist (line (c99-closure-helper-lines record))
        (push line lines)))
    (nreverse lines)))

(defun c99-call-indirect-expression (node)
  "C99 expression text for (call-indirect callee arg ...)."
  (let* ((kids (ir-children node))
         (callee (second kids))
         (args (cddr kids))
         (group (c99-call-indirect-group node)))
    (cond
      ((null callee)
       (c99-fail (ir-span node) "a call-indirect without a callee operand")
       "0")
      ((null group)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a call_indirect signature with a dispatch table"
                 :found "an unregistered callback signature"
                 :message "The signature of the indirect callee has no dispatch table."
                 :repair-hint "reference a function of the same signature with fn-ref")
       "0")
      ((ir-closure-type-p (c99-callee-type-text callee))
       ;; A closure of issue #88 is the i32 pointer of one environment record of
       ;; docs/ABI.md section 6.7: the trampoline takes that pointer as its first argument
       ;; and the table slot is the i32 word at offset 0 of the record.
       (format nil "drg_fnty_~D_apply(~{~A~^, ~})"
               (first group)
               (cons (format nil "drg_mem_load_i32(~A)" (c99-expression callee))
                     (cons (c99-expression callee) (mapcar #'c99-expression args)))))
      (t
       (format nil "drg_fnty_~D_apply(~{~A~^, ~})"
               (first group)
               (cons (c99-expression callee) (mapcar #'c99-expression args)))))))

(defun c99-callee-type-text (node)
  "The Core IR type text of the callee atom NODE of a call-indirect, or nil."
  (cond
    ((null node) nil)
    ((ir-symbol-name node) (c99-atom-type-text node))
    (t nil)))

(defun c99-call-expression (node)
  "C99 expression text for (call name arg ...)."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (args (cddr kids))
         (callee (and name (c99-find-function name))))
    (cond
      ((null name)
       (c99-fail (ir-span node) "a call without a callee name")
       "0")
      ((c99-io-builtin-p name) (c99-io-expression name args node))
      ((c99-host-builtin-p name) (c99-host-expression name args node))
      ((c99-memory-builtin-p name) (c99-memory-expression name args node))
      ((c99-arena-builtin-p name) (c99-arena-expression name args node))
      ((null callee)
       (let ((record (c99-extern-record name)))
         (if record
             (format nil "~A(~{~A~^, ~})"
                     (fifth record)
                     (mapcar #'c99-expression args))
             (progn
               (c99-diag "DRG-E4001" (ir-span node)
                         :expected "a function declared in this module"
                         :found name
                         :message (format nil "Call target ~A is not available to the C99 emitter." name)
                         :repair-hint "declare the callee in (fns ...); imported functions are not supported")
               "0"))))
      (t
       (format nil "~A(~{~A~^, ~})"
               (c99-function-id name)
               (mapcar #'c99-expression args))))))

(defun c99-const-expression (node)
  "C99 expression text for (const type value) in value position."
  (let ((rest (rest (ir-children node))))
    (if (= (length rest) 2)
        (c99-expression (second rest))
        (progn
          (c99-fail (ir-span node) "a malformed const form")
          "0"))))

(defun c99-global-id (name)
  "The C99 identifier of the module level global called name."
  (format nil "drg_g_~A" (c99-safe-name name)))

(defun c99-global-record (node)
  "The c99-global record the global named by instruction NODE refers to, or nil after a
   DRG-E4001 diagnostic at stage backend-native."
  (let* ((name (ir-symbol-name (second (ir-children node))))
         (entry (and name (assoc name *c99-globals* :test #'string=))))
    (cond
      ((null entry)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a declared global"
                 :found (or name "nothing")
                 :message (format nil "Global ~A is not available to the C99 emitter."
                                  (or name "nothing"))
                 :repair-hint "declare the global in (globals ...)")
       nil)
      (t (cdr entry)))))

(defun c99-fuel-tick-text (node)
  "The C99 expression text of one (fuel-tick) instruction of issue #96, or NIL after a
   DRG-E4001 diagnostic.
   The tick charges the fuel global of the module and reports whether the budget is spent,
   so the caller can turn it into a statement or into a comma expression."
  (let* ((name *fuel-global-name*)
         (entry (and name (assoc name *c99-globals* :test #'string=))))
    (cond
      ((null entry)
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a declared fuel global"
                 :found (or name "nothing")
                 :message "The fuel global is not available to the C99 emitter."
                 :repair-hint "instrument the module with instrument-ir-fuel")
       nil)
      (t (format nil "((--~A) < 0)" (c99-global-id (c99-global-name (cdr entry))))))))

(defun c99-fuel-tick-lines (node level)
  "The C99 statements of one (fuel-tick) instruction: charge one unit of the deterministic
   fuel budget and trap through drg_trap when the budget is spent."
  (let ((test (c99-fuel-tick-text node)))
    (if test
        (list (format nil "~Aif (~A) drg_trap(\"fuel exhausted\");" (c99-indent level) test))
        '())))

(defun c99-global-expression (node)
  "C99 expression text for (global-get Name): the module level variable of the global."
  (let ((entry (c99-global-record node)))
    (if entry
        (c99-global-id (c99-global-name entry))
        "0")))

(defun c99-global-set-expression (node)
  "C99 expression text for (global-set Name value): the assignment to the module level
   variable of the mutable global."
  (let ((entry (c99-global-record node)))
    (cond
      ((null entry) "0")
      ((not (c99-global-mutable entry))
       (c99-diag "DRG-E4001" (ir-span node)
                 :expected "a mutable global"
                 :found (c99-global-name entry)
                 :message (format nil "Global ~A is immutable, so the C99 backend cannot write it."
                                  (c99-global-name entry))
                 :repair-hint "declare the global with the (mut) marker")
       "0")
      (t
       ;; The assignment is not wrapped in parentheses: a global-set has type unit, so it
       ;; is either a statement of its own or the initializer of a unit binding, and the
       ;; statement path appends the semicolon directly.
       (format nil "~A = ~A"
               (c99-global-id (c99-global-name entry))
               (c99-expression (third (ir-children node))))))))

(defparameter *c99-comparison-ops*
  '(("eq" . "==") ("ne" . "!=")
    ("lt" . "<") ("lt-s" . "<") ("lt-u" . "<")
    ("gt" . ">") ("gt-s" . ">") ("gt-u" . ">")
    ("le" . "<=") ("le-s" . "<=") ("le-u" . "<=")
    ("ge" . ">=") ("ge-s" . ">=") ("ge-u" . ">="))
  "The C99 comparison operator of each Core IR comparison opcode.")

(defparameter *c99-integer-helpers*
  '(("add" . "add") ("sub" . "sub") ("mul" . "mul")
    ("div" . "div_s") ("div-s" . "div_s") ("div-u" . "div_u")
    ("rem" . "rem_s") ("rem-s" . "rem_s") ("rem-u" . "rem_u"))
  "The drg_i32_* and drg_i64_* helper of each wrapping integer opcode.")

(defun c99-comparison-text (op left right)
  "C99 comparison text for a comparison opcode applied to two rendered operands, or nil."
  (let ((comparison (cdr (assoc op *c99-comparison-ops* :test #'string=))))
    (and comparison
         (format nil "((~A) ~A (~A))" left comparison right))))

(defun c99-comparison-unsigned-p (prefix op)
  "True when a comparison of opcode op on the type prefix prefix is unsigned."
  (let ((suffix (and (>= (length op) 2) (subseq op (- (length op) 2)))))
    (cond
      ((equal suffix "-u") t)
      ((equal suffix "-s") nil)
      (t (and (member prefix '("u32" "u64") :test #'string=) t)))))

(defun c99-operator-expression (opcode args node)
  "C99 expression text for a typed opcode applied to one or two atoms."
  (cond
    ((null opcode)
     (c99-fail (ir-span node) "an operator without a name")
     "0")
    ((= (length args) 2)
     (c99-binary-expression opcode (first args) (second args) node))
    ((= (length args) 1)
     (c99-unary-expression opcode (first args) node))
    (t
     (c99-fail (ir-span node)
               (format nil "the operator ~A applied to ~D operands" opcode (length args)))
     "0")))

(defun c99-binary-expression (opcode left-node right-node node)
  "C99 expression text for one typed binary operation."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (cond
      ((or (null prefix) (null op))
       (c99-fail (ir-span node) (format nil "the operator ~A" opcode))
       "0")
      (t
       (let* ((left (c99-expression left-node))
              (right (c99-expression right-node))
              (carrier (cond
                         ((member prefix '("i32" "u32") :test #'string=) "i32")
                         ((member prefix '("i64" "u64") :test #'string=) "i64")
                         ((member prefix '("f32" "f64") :test #'string=) prefix)
                         ((string= prefix "bool") "bool")
                         (t nil))))
         (or (cond
               ((null carrier) nil)
               ((string= carrier "bool") (c99-bool-binary-text op left right))
               ((member carrier '("f32" "f64") :test #'string=)
                (c99-float-binary-text op left right))
               (t (c99-integer-binary-text prefix carrier op left right)))
             (progn
               (c99-fail (ir-span node) (format nil "the operator ~A" opcode))
               "0")))))))

(defun c99-integer-binary-text (prefix carrier op left right)
  "C99 expression text for one wrapping integer binary operation, or nil."
  (let* ((bits (if (string= carrier "i32") 32 64))
         (signed-cast (format nil "int~D_t" bits))
         (unsigned-cast (format nil "uint~D_t" bits))
         (helper (cdr (assoc op *c99-integer-helpers* :test #'string=)))
         (comparison (cdr (assoc op *c99-comparison-ops* :test #'string=))))
    (cond
      (comparison
       (let ((cast (if (c99-comparison-unsigned-p prefix op) unsigned-cast signed-cast)))
         (format nil "((~A)(~A) ~A (~A)(~A))" cast left comparison cast right)))
      (helper
       (format nil "drg_~A_~A((~A), (~A))" carrier helper left right))
      ((string= op "and") (format nil "((~A) & (~A))" left right))
      ((string= op "or") (format nil "((~A) | (~A))" left right))
      ((string= op "xor") (format nil "((~A) ^ (~A))" left right))
      ((string= op "shl")
       (format nil "((~A)((~A)(~A) << ((~A)(~A) & ~Du)))"
               signed-cast unsigned-cast left unsigned-cast right (1- bits)))
      ((member op '("shr" "shr-s") :test #'string=)
       (format nil "drg_~A_shr_s((~A), (~A))" carrier left right))
      ((string= op "shr-u")
       (let ((result-cast (if (member prefix '("u32" "u64") :test #'string=)
                              unsigned-cast
                              signed-cast)))
         (format nil "((~A)((~A)(~A) >> ((~A)(~A) & ~Du)))"
                 result-cast unsigned-cast left unsigned-cast right (1- bits))))
      (t nil))))

(defun c99-float-binary-text (op left right)
  "C99 expression text for one float binary operation, or nil."
  (let ((comparison (cdr (assoc op *c99-comparison-ops* :test #'string=)))
        (arithmetic (cdr (assoc op '(("add" . "+") ("sub" . "-")
                                     ("mul" . "*") ("div" . "/"))
                                  :test #'string=))))
    (cond
      (comparison (format nil "((~A) ~A (~A))" left comparison right))
      (arithmetic (format nil "((~A) ~A (~A))" left arithmetic right))
      (t nil))))

(defun c99-bool-binary-text (op left right)
  "C99 expression text for one bool binary operation, or nil."
  (cond
    ((string= op "and") (format nil "((~A) && (~A))" left right))
    ((string= op "or") (format nil "((~A) || (~A))" left right))
    ((string= op "xor") (format nil "((((~A) != 0) != ((~A) != 0)))" left right))
    (t (c99-comparison-text op left right))))

(defparameter *c99-conversion-templates*
  '(("i32.to-i64-s" . "((int64_t)(~A))")
    ("i32.to-i64-u" . "((int64_t)(uint64_t)(uint32_t)(~A))")
    ("u32.to-u64" . "((uint64_t)(uint32_t)(~A))")
    ("i64.to-i32-wrap" . "((int32_t)((uint32_t)(uint64_t)(~A)))")
    ("u64.to-u32-wrap" . "((uint32_t)(uint64_t)(~A))")
    ("i32.to-u32" . "((uint32_t)(~A))")
    ("u32.to-i32" . "((int32_t)(~A))")
    ("i64.to-u64" . "((uint64_t)(~A))")
    ("u64.to-i64" . "((int64_t)(~A))")
    ("i32.to-f32-s" . "((float)(int32_t)(~A))")
    ("u32.to-f32-u" . "((float)(uint32_t)(~A))")
    ("i32.to-f64-s" . "((double)(int32_t)(~A))")
    ("u32.to-f64-u" . "((double)(uint32_t)(~A))")
    ("i64.to-f32-s" . "((float)(int64_t)(~A))")
    ("u64.to-f32-u" . "((float)(uint64_t)(~A))")
    ("i64.to-f64-s" . "((double)(int64_t)(~A))")
    ("u64.to-f64-u" . "((double)(uint64_t)(~A))")
    ("f32.to-f64" . "((double)(~A))")
    ("f64.to-f32" . "((float)(~A))")
    ("f32.to-i32-trunc-s" . "drg_f32_to_i32_trunc_s((~A))")
    ("f32.to-u32-trunc-u" . "drg_f32_to_u32_trunc_u((~A))")
    ("f32.to-i64-trunc-s" . "drg_f32_to_i64_trunc_s((~A))")
    ("f32.to-u64-trunc-u" . "drg_f32_to_u64_trunc_u((~A))")
    ("f64.to-i32-trunc-s" . "drg_f64_to_i32_trunc_s((~A))")
    ("f64.to-u32-trunc-u" . "drg_f64_to_u32_trunc_u((~A))")
    ("f64.to-i64-trunc-s" . "drg_f64_to_i64_trunc_s((~A))")
    ("f64.to-u64-trunc-u" . "drg_f64_to_u64_trunc_u((~A))"))
  "The C99 expression template of every explicit numeric conversion, keyed by Core IR
   opcode. Every widening or narrowing conversion is a chain of explicit casts, so the
   emitted text never relies on an implicit conversion. Every trapping truncation calls a
   bounds checked runtime helper.")

(defun c99-conversion-text (opcode value)
  "C99 expression text for one explicit numeric conversion applied to value, or nil."
  (let ((template (cdr (assoc opcode *c99-conversion-templates* :test #'string=))))
    (and template (format nil template value))))

(defun c99-unary-expression (opcode argument-node node)
  "C99 expression text for one typed unary operation."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (cond
      ((or (null prefix) (null op))
       (c99-fail (ir-span node) (format nil "the operator ~A" opcode))
       "0")
      ((ir-conversion-spec opcode)
       (or (c99-conversion-text opcode (c99-expression argument-node))
           (progn
             (c99-fail (ir-span node) (format nil "the conversion ~A" opcode))
             "0")))
      (t
       (let ((value (c99-expression argument-node)))
         (or (cond
               ((and (member prefix '("i32" "i64" "u32" "u64") :test #'string=)
                     (string= op "eqz"))
                (format nil "((~A) == 0)" value))
               ((and (string= prefix "bool") (string= op "not"))
                (format nil "((~A) == 0)" value))
               ((and (member prefix '("f32" "f64") :test #'string=) (string= op "neg"))
                (format nil "(-(~A))" value))
               ((and (member prefix '("f32" "f64") :test #'string=) (string= op "abs"))
                (format nil "(((~A) < 0) ? (-(~A)) : (~A))" value value value))
               (t nil))
             (progn
               (c99-fail (ir-span node) (format nil "the unary operator ~A" opcode))
               "0")))))))

(defun c99-arm-expression (node)
  "The single expression of one arm of a value producing if form, or nil."
  (cond
    ((null node) nil)
    ((and (ir-node-list-p node)
          (member (ir-head node) '("then" "else") :test #'string=))
     (let ((body (rest (ir-children node))))
       (and (= (length body) 1) (c99-expression (first body)))))
    ((ir-node-list-p node)
     (let ((head (ir-head node)))
       (if (and head (member head '("let" "return" "if" "unreachable" "trap")
                            :test #'string=))
           nil
           (c99-expression node))))
    (t (c99-expression node))))

(defun c99-if-expression (node)
  "C99 ternary text for a value producing if form, or a diagnostic."
  (let* ((kids (ir-children node))
         (condition-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (cond
      ((null condition-node)
       (c99-fail (ir-span node) "an if form without a condition")
       "0")
      ((null else-node)
       (c99-fail (ir-span node) "an if form without an else arm")
       "0")
      (t
       (let ((then-text (c99-arm-expression then-node))
             (else-text (c99-arm-expression else-node)))
         (if (and then-text else-text)
             (format nil "((~A) ? (~A) : (~A))"
                     (c99-expression condition-node) then-text else-text)
             (progn
               (c99-fail (ir-span node) "a value producing if form with a multi statement arm")
               "0")))))))

;;; -------------------------------------------------------------------------------------
;;; Statements
;;; -------------------------------------------------------------------------------------

(defun c99-indent (level)
  "The indentation text of one statement level."
  (make-string (* 2 level) :initial-element #\Space))

(defparameter *c99-io-builtins*
  '(;; Core IR name, include/drogen_rt.h hook, argument shape (issue #74)
    ("print-i32" "drg_io_print_i32" :i32)
    ("print-str" "drg_print_str" :str)
    ("print-i64" "drg_print_i64" :i64)
    ("print-f64" "drg_print_f64" :f64)
    ("proc-exit" "drg_proc_exit" :i32))
  "The capability gated io primitives of issue #74: the Core IR name, the
  include/drogen_rt.h hook each one reaches, and the shape of its single argument.")

(defun c99-io-entry (name)
  "The *c99-io-builtins* entry of name, or nil."
  (and (stringp name) (assoc name *c99-io-builtins* :test #'string=)))

(defun c99-io-builtin-p (name)
  "True when name is one of the capability gated io primitives of issue #74."
  (not (null (c99-io-entry name))))

(defparameter *c99-host-builtins*
  '(;; Core IR name, include/drogen_rt.h helper, argument count (issues #75 and #184)
    ("fs-read-file" "drg_fs_read_file" 4)
    ("fs-write-file" "drg_fs_write_file" 4)
    ("fs-open" "drg_fs_open" 4)
    ("fs-read" "drg_fs_read" 4)
    ("fs-write" "drg_fs_write" 4)
    ("fs-seek" "drg_fs_seek" 4)
    ("fs-flush" "drg_fs_flush" 1)
    ("fs-close" "drg_fs_close" 1)
    ("fs-stat" "drg_fs_stat" 3)
    ("fs-mkdir" "drg_fs_mkdir" 3)
    ("fs-readdir" "drg_fs_readdir" 4)
    ("fs-rename" "drg_fs_rename" 4)
    ("fs-remove" "drg_fs_remove" 3)
    ("env-argc" "drg_env_argc" 0)
    ("env-get-arg" "drg_env_get_arg" 3)
    ("env-get-var" "drg_env_get_var" 4)
    ;; capability gated TCP/UDP sockets and polling (issue #185, docs/NET_IO.md)
    ("tcp-listen" "drg_net_tcp_listen" 3)
    ("tcp-accept" "drg_net_tcp_accept" 3)
    ("tcp-connect" "drg_net_tcp_connect" 2)
    ("sock-read" "drg_net_sock_read" 4)
    ("sock-write" "drg_net_sock_write" 4)
    ("udp-bind" "drg_net_udp_bind" 2)
    ("udp-send" "drg_net_udp_send" 5)
    ("udp-recv" "drg_net_udp_recv" 5)
    ("sock-close" "drg_net_sock_close" 1)
    ("poll" "drg_net_poll" 5)
    ;; capability gated clocks, timers, processes, and signals (issue #186, docs/OS_RUNTIME.md)
    ("clock-monotonic-ns" "drg_clock_monotonic_ns" 1)
    ("clock-wall-utc" "drg_clock_wall_utc" 1)
    ("sleep-ns" "drg_sleep_ns" 1)
    ("proc-spawn" "drg_proc_spawn" 8)
    ("proc-wait" "drg_proc_wait" 3)
    ("proc-kill" "drg_proc_kill" 2)
    ("proc-close" "drg_proc_close" 1)
    ("proc-stdin" "drg_proc_stdin" 2)
    ("proc-stdout" "drg_proc_stdout" 2)
    ("proc-stderr" "drg_proc_stderr" 2)
    ("signal-watch" "drg_signal_watch" 1)
    ("signal-poll" "drg_signal_poll" 3)
    ("signal-unwatch" "drg_signal_unwatch" 1)
    ;; capability gated OS threads, atomics, mutexes, and condvars (issue #188, docs/THREADS.md)
    ("atomic-i32-new" "drg_atomic_i32_new" 2)
    ("atomic-i32-load" "drg_atomic_i32_load" 3)
    ("atomic-i32-store" "drg_atomic_i32_store" 3)
    ("atomic-i32-add" "drg_atomic_i32_add" 4)
    ("atomic-i32-cas" "drg_atomic_i32_cas" 6)
    ("atomic-i64-new" "drg_atomic_i64_new" 2)
    ("atomic-i64-load" "drg_atomic_i64_load" 3)
    ("atomic-i64-store" "drg_atomic_i64_store" 3)
    ("atomic-i64-add" "drg_atomic_i64_add" 4)
    ("atomic-i64-cas" "drg_atomic_i64_cas" 6)
    ("mutex-new" "drg_mutex_new" 1)
    ("mutex-lock" "drg_mutex_lock" 1)
    ("mutex-try-lock" "drg_mutex_try_lock" 2)
    ("mutex-unlock" "drg_mutex_unlock" 1)
    ("mutex-close" "drg_mutex_close" 1)
    ("condvar-new" "drg_condvar_new" 1)
    ("condvar-wait" "drg_condvar_wait" 3)
    ("condvar-wait-timeout-ns" "drg_condvar_wait_timeout_ns" 4)
    ("condvar-signal" "drg_condvar_signal" 1)
    ("condvar-broadcast" "drg_condvar_broadcast" 1)
    ("condvar-close" "drg_condvar_close" 1)
    ("thread-spawn" "drg_thread_spawn" 3)
    ("thread-join" "drg_thread_join" 2)
    ("thread-yield" "drg_thread_yield" 0)
    ;; isolated-arena actors, typed channels, and deterministic scheduler (issue #187, docs/ACTORS.md)
    ("chan-new" "drg_chan_new" 3)
    ("chan-send" "drg_chan_send" 2)
    ("chan-try-send" "drg_chan_try_send" 3)
    ("chan-recv" "drg_chan_recv" 2)
    ("chan-try-recv" "drg_chan_try_recv" 3)
    ("chan-len" "drg_chan_len" 2)
    ("actor-spawn" "drg_actor_spawn_mod" 4)
    ("actor-self" "drg_actor_self" 1)
    ("actor-join" "drg_actor_join" 2)
    ("sched-fuel" "drg_sched_fuel" 1)
    ("chan-close-tx" "drg_chan_close_tx" 1)
    ("chan-close-rx" "drg_chan_close_rx" 1)
    ("actor-stop" "drg_actor_stop" 1)
    ("actor-yield" "drg_actor_yield" 0))
  "The capability gated fs, env, net, clock, proc, and threads host shims of issues #75,
  #184, #185, #186, and #188: the Core IR name, the include/drogen_rt.h helper each one
  reaches, and the number of word arguments it takes.")

(defun c99-host-entry (name)
  "The *c99-host-builtins* entry of name, or nil."
  (and (stringp name) (assoc name *c99-host-builtins* :test #'string=)))

(defun c99-host-builtin-p (name)
  "True when name is one of the capability gated fs or env host shims of issue #75."
  (not (null (c99-host-entry name))))

(defun c99-host-expression (name args node)
  "The C99 expression text of one capability gated fs or env host shim of issue #75.
   Every argument of a shim is one i32 word, so the call is the helper of the table with
   the emitted arguments in source order, and a wrong argument count is a diagnostic rather
   than a partially emitted call."
  (let ((entry (c99-host-entry name)))
    (cond
      ((null entry) "0")
      ((/= (length args) (third entry))
       (c99-fail (ir-span node) (format nil "~A with ~D arguments" name (length args)))
       "0")
      (t
       (format nil "~A(~{~A~^, ~})" (second entry) (mapcar #'c99-expression args))))))

(defun c99-memory-builtin-p (name)
  "True when name is one of the linear memory primitives of *ir-memory-ops*."
  (and (stringp name) (not (null (ir-memory-op-spec name)))))

(defun c99-memory-store-p (name)
  "True when name is a linear memory store primitive of *ir-memory-ops*."
  (ir-memory-op-store-p (ir-memory-op-spec name)))

(defun c99-memory-helper-name (name)
  "The include/drogen_rt.h helper of one linear memory primitive. mem-load-u8 becomes
   drg_mem_load_u8 and mem-store-f64 becomes drg_mem_store_f64, so the helper of every
   primitive of *ir-memory-ops* is named by the suffix of its Core IR name."
  (format nil "drg_mem_~A" (substitute #\_ #\- (subseq name 4))))

(defun c99-memory-expression (name args node)
  "The C99 expression text of one linear memory primitive call.
   A store reaches the drg_mem_store_<suffix> helper of include/drogen_rt.h and a load
   reaches drg_mem_load_<suffix>. Every helper bounds checks the address against the 64 KiB
   page and transfers through memcpy, so the generated unit never performs an unaligned
   access."
  (let ((head (c99-memory-helper-name name))
        (expected (if (c99-memory-store-p name) 2 1)))
    (cond
      ((/= (length args) expected)
       (c99-fail (ir-span node)
                 (format nil "~A with ~D arguments" name (length args)))
       "0")
      (t
       (format nil "~A(~{~A~^, ~})" head (mapcar #'c99-expression args))))))

(defun c99-atom-type-text (node)
  "The Core IR type text of the atom NODE in the function being emitted, or nil."
  (cond
    ((null node) nil)
    ((ir-symbol-name node)
     (let ((entry (assoc (ir-symbol-name node) *c99-local-types* :test #'string=)))
       (and entry (cdr entry))))
    ((eq :string (ast-node-kind node)) "str")
    ((eq :bytes (ast-node-kind node)) "bytes")
    (t nil)))

(defun c99-view-expression (node)
  "The C99 expression text of one view primitive of issue #67."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((member head '("str-len" "bytes-len" "slice-len") :test #'string=)
       (format nil "drg_fat_len(~A)" (c99-expression (second kids))))
      ((string= head "bytes-get")
       (format nil "drg_bytes_get(~A, ~A)"
               (c99-expression (second kids))
               (c99-expression (third kids))))
      ((string= head "slice-get")
       (let* ((view (second kids))
              (index (third kids))
              (view-type (c99-atom-type-text view))
              (element (and view-type (ir-slice-element-type view-type))))
         (multiple-value-bind (size align) (ir-scalar-size-align element)
           (let* ((spec (and size (ir-field-memory-op element :load)))
                  (helper (and spec (c99-memory-helper-name (first spec))))
                  (stride (and size (ir-align-up size (min align *ir-max-align*)))))
             (cond
               ((or (null helper) (null stride))
                (c99-fail (ir-span node)
                          (format nil "a slice-get of element type ~A"
                                  (or element "unknown")))
                "0")
               (t
                (format nil "~A(drg_slice_addr(~A, ~A, ~Du))"
                        helper (c99-expression view) (c99-expression index) stride)))))))
      (t
       (c99-fail (ir-span node) (format nil "the view primitive ~A" head))
       "0"))))

(defun c99-ptr-carrier (pointer node)
  "The (values pointee carrier align) of the typed pointer atom POINTER in NODE, or nil.
   POINTEE is the type the pointer addresses, CARRIER is the scalar carrier type that the
   drg_mem_load_ and drg_mem_store_ helpers of include/drogen_rt.h transfer it with, and
   ALIGN is the alignment of the pointee capped at *ir-max-align*, which is the alignment
   the drg_ptr_addr helper checks the address against. Reports DRG-E4001 and returns nil
   when the operand is not a typed pointer the backend can address."
  (let* ((pointer-type (c99-atom-type-text pointer))
         (pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
    (multiple-value-bind (size align) (ir-scalar-size-align pointee)
      (let ((carrier (and size (ir-field-carrier-type pointee))))
        (cond
          ((null carrier)
           (c99-fail (ir-span node)
                     (format nil "a typed pointer access of ~A"
                             (or pointer-type "an unknown type")))
           nil)
          (t (values pointee carrier (min align *ir-max-align*))))))))

(defun c99-ptr-read-expression (node)
  "The C99 expression text of one (ptr-read p) access.
   The address is checked against the alignment of the pointee by drg_ptr_addr of
   include/drogen_rt.h first, then the drg_mem_load_ helper of the carrier type transfers
   the value and traps when the extent runs past the end of linear memory."
  (let ((pointer (second (ir-children node))))
    (multiple-value-bind (pointee carrier align) (c99-ptr-carrier pointer node)
      (declare (ignore pointee))
      (if (null carrier)
          "0"
          (format nil "drg_mem_load_~A(drg_ptr_addr(~A, ~Du))"
                  carrier (c99-expression pointer) align)))))

(defun c99-ptr-write-expression (node)
  "The C99 expression text of one (ptr-write p value) access."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (value (third kids)))
    (multiple-value-bind (pointee carrier align) (c99-ptr-carrier pointer node)
      (declare (ignore pointee))
      (if (null carrier)
          "0"
          (format nil "drg_mem_store_~A(drg_ptr_addr(~A, ~Du), ~A)"
                  carrier (c99-expression pointer) align (c99-expression value))))))

;;; -------------------------------------------------------------------------------------
;;; Pointer arithmetic and slice sub-ranging (issue #172)
;;; -------------------------------------------------------------------------------------
;;;
;;; The four checked primitives of docs/POINTER_ARITH.md sections 2 and 4 lower onto the
;;; helpers of include/drogen_rt.h, so a unit that uses none of them is the unit it was.
;;; The element step step(T) is size-of(T) read from the shared ir-scalar-size-align
;;; helper of the checker, and each helper computes the address in 64 bit signed
;;; arithmetic and narrows it through the unsigned carrier after the range check, which
;;; is the no signed overflow rule of docs/POINTER_ARITH.md section 3.3.

(defun c99-ptr-arith-step (pointer node)
  "The element step step(T) of the typed pointer atom POINTER, or nil.
   Reports DRG-E4001 and returns nil when the operand is not a typed pointer whose element
   type has a byte size, which is the rule of docs/POINTER_ARITH.md section 2.2."
  (let* ((pointer-type (c99-atom-type-text pointer))
         (pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
    (multiple-value-bind (size align) (ir-scalar-size-align pointee)
      (declare (ignore align))
      (cond
        ((or (null size) (< size 1))
         (c99-fail (ir-span node)
                   (format nil "pointer arithmetic on ~A"
                           (or pointer-type "an unknown type")))
         nil)
        (t size)))))

(defun c99-slice-sub-step (view node)
  "The element step step(T) of the slice atom VIEW, or nil.
   Reports DRG-E4001 and returns nil when VIEW is not a slice whose element type has a
   byte size."
  (let* ((view-type (c99-atom-type-text view))
         (element (and view-type (ir-slice-element-type view-type))))
    (multiple-value-bind (size align) (ir-scalar-size-align element)
      (declare (ignore align))
      (cond
        ((or (null size) (< size 1))
         (c99-fail (ir-span node)
                   (format nil "a slice-sub of ~A" (or view-type "an unknown type")))
         nil)
        (t size)))))

(defun c99-pointer-arith-expression (node)
  "The C99 expression text of one pointer arithmetic or slice sub-ranging primitive.
   The helper each head reaches names the trap message of docs/POINTER_ARITH.md section
   3.2, so no check of this backend duplicates a range rule of the runtime."
  (let* ((head (ir-head node))
         (kids (ir-children node))
         (pointer (second kids)))
    (cond
      ((member head '("ptr-offset" "ptr-sub") :test #'string=)
       (let ((step (c99-ptr-arith-step pointer node)))
         (cond
           ((null step) "0")
           (t (format nil "~A(~A, ~A, ~Du)"
                      (if (string= head "ptr-sub") "drg_ptr_sub" "drg_ptr_offset")
                      (c99-expression pointer)
                      (c99-expression (third kids))
                      step)))))
      ((string= head "ptr-diff")
       (let ((step (c99-ptr-arith-step pointer node)))
         (cond
           ((null step) "0")
           (t (format nil "drg_ptr_diff(~A, ~A, ~Du)"
                      (c99-expression pointer)
                      (c99-expression (third kids))
                      step)))))
      ((string= head "slice-sub")
       (let ((step (c99-slice-sub-step pointer node)))
         (cond
           ((null step) "0")
           (t (format nil "drg_slice_sub(~A, ~A, ~A, ~Du)"
                      (c99-expression pointer)
                      (c99-expression (third kids))
                      (c99-expression (fourth kids))
                      step)))))
      (t
       (c99-fail (ir-span node)
                 (format nil "the pointer arithmetic primitive ~A" head))
       "0"))))

(defun c99-raw-cast-expression (node)
  "The C99 expression text of one (raw-cast T x) form of issue #181.
   A raw pointer cast of docs/CAPABILITIES.md section 8.2 reinterprets one i32 address word
   between an integer address and a typed pointer, and both are the int32_t rep of
   docs/ABI.md section 5.1 on this backend, so a cast to i32 or to a pointer type emits the
   operand itself and only a cast to u32 spells a C conversion. The translation unit stays
   strict C99: the cast is a value cast between two integer types, never a function pointer
   cast."
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (value (third kids))
         (target (ir-canonical-type type-node))
         (c-type (and target (c99-type-name target))))
    (cond
      ((null c-type)
       (c99-fail (ir-span node)
                 (format nil "a raw-cast to ~A" (or target "an unknown type")))
       "0")
      ((string= c-type "int32_t") (c99-expression value))
      (t (format nil "((~A)(~A))" c-type (c99-expression value))))))

(defun c99-addr-of-expression (node)
  "The C99 expression text of one (addr-of place) form.
   The drg_ptr_make_ helper of the carrier type allocates one arena slot of the size of
   the place type, stores the value of the place at offset 0 of it, and hands back the
   int32_t address of the slot, which is the same rep the WebAssembly backend builds."
  (let* ((kids (ir-children node))
         (place (second kids))
         (place-type (c99-atom-type-text place)))
    (multiple-value-bind (size align) (ir-scalar-size-align place-type)
      (declare (ignore align))
      (let ((carrier (and size (ir-field-carrier-type place-type))))
        (cond
          ((null carrier)
           (c99-fail (ir-span node)
                     (format nil "an addr-of of a place of type ~A"
                             (or place-type "unknown")))
           "0")
          (t (format nil "drg_ptr_make_~A(~A)" carrier (c99-expression place))))))))

(defparameter *c99-arena-builtins*
  '(("alloc-bytes" "drg_arena_alloc_bytes" 1 "i32")
    ("arena-mark" "drg_arena_mark" 0 "i32")
    ("arena-reset" "drg_arena_reset" 1 "unit")
    ;; dynamic linear memory primitives (issue #107)
    ("mem-pages" "drg_mem_size_pages" 0 "i32")
    ("mem-grow" "drg_mem_grow" 1 "i32"))
  "The arena primitives of issue #66 and the dynamic linear memory primitives of
  issue #107: the Core IR name, the include/drogen_rt.h helper, the argument count, and the
  Core IR return type of each one.")

(defun c99-arena-builtin-p (name)
  "True when name is one of the arena primitives of issue #66 or one of the dynamic linear
   memory primitives of issue #107."
  (and (stringp name)
       (not (null (assoc name *c99-arena-builtins* :test #'string=)))))

(defun c99-arena-entry (name)
  "The *c99-arena-builtins* entry of name, or nil."
  (assoc name *c99-arena-builtins* :test #'string=))

(defun c99-arena-expression (name args node)
  "The C99 expression text of one arena primitive call.
   alloc-bytes reaches drg_arena_alloc_bytes, arena-mark reaches drg_arena_mark, and
   arena-reset reaches drg_arena_reset. Every one of them bumps or rewinds the same heap
   pointer inside the linear memory of include/drogen_rt.h and traps through drg_trap on a
   negative size, an exhausted memory, or an out of range mark. mem-pages reaches
   drg_mem_size_pages and mem-grow reaches drg_mem_grow, which returns the previous page
   count or -1 when the request would pass the configured ceiling."
  (let ((entry (c99-arena-entry name)))
    (cond
      ((null entry) "0")
      ((/= (length args) (third entry))
       (c99-fail (ir-span node)
                 (format nil "~A with ~D arguments" name (length args)))
       "0")
      (t
       (let ((helper (if (and *c99-actor-used* (string= name "alloc-bytes"))
                         "drg_actor_arena_alloc"
                         (second entry))))
         (format nil "~A(~{~A~^, ~})" helper (mapcar #'c99-expression args)))))))

(defun c99-arena-statement-lines (name args node level)
  "The C99 statement line of one arena primitive used as an instruction.
   arena-reset returns unit and becomes a bare call, while alloc-bytes and arena-mark return
   an i32 and are discarded by a void cast, which keeps the -Wall -Wextra -Werror build
   clean."
  (let ((text (c99-arena-expression name args node)))
    (if (equal (fourth (c99-arena-entry name)) "unit")
        (list (format nil "~A~A;" (c99-indent level) text))
        (list (format nil "~A(void)(~A);" (c99-indent level) text)))))

(defun c99-field-access-expression (node kind)
  "The C99 expression text of (field-get pointer type field) or (field-set ...).
   A field access is one linear memory access at the deterministic offset of docs/ABI.md
   section 4.1: the address is drg_i32_add(pointer, offset) and the transfer reaches the
   very same drg_mem_load_<suffix> or drg_mem_store_<suffix> helper a mem-load or a
   mem-store primitive reaches, so an unaligned field is still never accessed unaligned."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (field (ir-symbol-name (fourth kids)))
         (value (fifth kids)))
    (multiple-value-bind (field-type offset size)
        (ir-struct-field-info type-node field *c99-types*)
      (declare (ignore size))
      (let* ((spec (and field-type (ir-field-memory-op field-type kind)))
             (helper (and spec (c99-memory-helper-name (first spec)))))
        (cond
          ((null helper)
           (c99-fail (ir-span node)
                     (format nil "a field access of ~A.~A"
                             (or (ir-symbol-name type-node) "a struct") field))
           "0")
          (t
           (let ((address (format nil "drg_i32_add(~A, ~D)"
                                  (c99-expression pointer) offset)))
             (if (eq kind :store)
                 (format nil "~A(~A, ~A)" helper address (c99-expression value))
                 (format nil "~A(~A)" helper address)))))))))

(defun c99-struct-size-text (node)
  "The C99 integer text of (struct-size type), the byte size of its layout."
  (let* ((type-node (second (ir-children node)))
         (size (and type-node (ir-struct-size-of type-node *c99-types*))))
    (cond
      ((null size)
       (c99-fail (ir-span node)
                 (format nil "the struct type ~A"
                         (or (ir-symbol-name type-node) "in this position")))
       "0")
      (t (format nil "~D" size)))))

(defun c99-array-access-expression (node kind)
  "The C99 expression text of (array-get pointer name index) or (array-set ...).
   An array access is one bounds checked linear memory access: the address comes from
   drg_array_addr(pointer, index, len, stride) of include/drogen_rt.h, which traps when
   the index is outside 0 <= index < len before any address arithmetic reaches memory,
   and the transfer reaches the very same drg_mem_load_<suffix> or drg_mem_store_<suffix>
   helper a mem-load or a mem-store primitive reaches."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (index (fourth kids))
         (value (fifth kids)))
    (multiple-value-bind (element length stride align total)
        (ir-array-info type-node *c99-arrays*)
      (declare (ignore align total))
      (let* ((spec (and element (ir-array-memory-op element kind)))
             (helper (and spec (c99-memory-helper-name (first spec)))))
        (cond
          ((null helper)
           (c99-fail (ir-span node)
                     (format nil "an array access of ~A"
                             (or (ir-symbol-name type-node) "an array")))
           "0")
          (t
           (let ((address (format nil "drg_array_addr(~A, ~A, ~Du, ~Du)"
                                  (c99-expression pointer)
                                  (c99-expression index)
                                  length stride)))
             (if (eq kind :store)
                 (format nil "~A(~A, ~A)" helper address (c99-expression value))
                 (format nil "~A(~A)" helper address)))))))))

(defun c99-array-const-text (node head)
  "The C99 integer text of (array-size name) or (array-len name)."
  (let ((type-node (second (ir-children node))))
    (multiple-value-bind (element length stride align total)
        (and type-node (ir-array-info type-node *c99-arrays*))
      (declare (ignore element stride align))
      (cond
        ((null total)
         (c99-fail (ir-span node)
                   (format nil "the array type ~A"
                           (or (ir-symbol-name type-node) "in this position")))
         "0")
        (t (format nil "~D" (if (string= head "array-len") length total)))))))

;;; -------------------------------------------------------------------------------------
;;; Stack aggregate lowering (issue #170)
;;; -------------------------------------------------------------------------------------
;;;
;;; A stack aggregate lives in the shadow stack frame of docs/ABI.md section 5.2, which the
;;; runtime header keeps in the drg_stack_pointer of include/drogen_rt.h. The frame
;;; reservation of the function prologue subtracts the frame size from that pointer and
;;; rounds it down to eight, so the pointer itself is the frame base and a stack-alloc site
;;; is one drg_i32_add of its deterministic offset. No C aggregate type is declared
;;; anywhere: the generated unit keeps the byte oriented model of docs/ABI.md invariant 5
;;; and transfers a field, an element, or a whole value through the very same
;;; drg_mem_load_<suffix> and drg_mem_store_<suffix> helpers the arena reaches, so the two
;;; backends agree about every byte of the shadow stack.

(defun c99-stack-alloc-expression (node)
  "The C99 expression text of (stack-alloc Type): the frame address of its slot."
  (let ((offset (and *c99-stack-offsets* (gethash node *c99-stack-offsets*))))
    (cond
      ((null offset)
       (c99-fail (ir-span node)
                 (format nil "the stack aggregate ~A"
                         (or (ir-symbol-name (second (ir-children node))) "in this position")))
       "0")
      (t (format nil "drg_stack_addr(~D)" offset)))))

(defun c99-stack-copy-line (entry destination source indent)
  "The C99 line of one field or element transfer of a stack copy, or nil."
  (let* ((field-type (second entry))
         (offset (third entry))
         (load (ir-field-memory-op field-type :load))
         (store (ir-field-memory-op field-type :store)))
    (when (and load store)
      (let ((source-address (format nil "drg_i32_add(~A, ~D)"
                                    (c99-expression source) offset))
            (destination-address (format nil "drg_i32_add(~A, ~D)"
                                         (c99-expression destination) offset)))
        (format nil "~A~A(~A, ~A(~A));"
                indent
                (c99-memory-helper-name (first store))
                destination-address
                (c99-memory-helper-name (first load))
                source-address)))))

(defun c99-stack-copy-lines (node level)
  "The C99 statement lines of (stack-copy dst src type).
   The copy walks the scalar layout of the type: one field per field of a struct, one
   element per element of a fixed-size array. Both slots start zero filled, so the padding
   bytes of the source are zero and the destination keeps the same padding, which is the
   value semantics of docs/ABI.md section 5.2."
  (let* ((kids (ir-children node))
         (destination (second kids))
         (source (third kids))
         (type-node (fourth kids))
         (indent (c99-indent level))
         (fields (ir-struct-fields-for type-node *c99-types*))
         (lines '()))
    (cond
      (fields
       (multiple-value-bind (entries total align) (ir-struct-layout fields)
         (declare (ignore total align))
         (dolist (entry entries)
           (let ((line (c99-stack-copy-line entry destination source indent)))
             (when line (push line lines))))))
      (t
       (multiple-value-bind (element length stride align total)
           (ir-array-info type-node *c99-arrays*)
         (declare (ignore align))
         (if (null total)
             (c99-fail (ir-span node)
                       (format nil "the stack aggregate ~A"
                               (or (ir-symbol-name type-node) "in this position")))
             (dotimes (index length)
               (let ((line (c99-stack-copy-line (list nil element (* index stride))
                                                destination source indent)))
                 (when line (push line lines))))))))
    (nreverse lines)))

;;; -------------------------------------------------------------------------------------
;;; Enum lowering (issue #63)
;;; -------------------------------------------------------------------------------------
;;;
;;; An enum of docs/ABI.md section 4.3 is addressed through the very same linear memory
;;; helpers a struct or an array reaches: the tag is an i32 at offset 0 and the payload is
;;; one drg_mem_load_<T> or drg_mem_store_<T> call at the payload offset the shared
;;; ir-enum-info helper computes. No new runtime helper is introduced.

(defun c99-enum-transfer (type-name kind)
  "The include/drogen_rt.h helper that transfers one scalar of TYPE-NAME in linear memory."
  (let ((spec (ir-field-memory-op type-name kind)))
    (and spec (c99-memory-helper-name (first spec)))))

(defun c99-enum-tag-text (pointer)
  "The C99 expression text of the i32 discriminant tag at offset 0 of the enum POINTER."
  (format nil "~A(drg_i32_add(~A, 0))"
          (c99-enum-transfer "i32" :load)
          (c99-expression pointer)))

(defun c99-enum-const-text (node head)
  "The C99 integer text of (enum-size name) or (enum-tag name variant)."
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (variant (ir-symbol-name (third kids))))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *c99-enums*))
      (declare (ignore offset align))
      (cond
        ((null entries)
         (c99-fail (ir-span node)
                   (format nil "the enum type ~A"
                           (or (ir-symbol-name type-node) "in this position")))
         "0")
        ((string= head "enum-size") (format nil "~D" total))
        (t
         (let ((entry (find variant entries :key #'first :test #'string=)))
           (if entry
               (format nil "~D" (second entry))
               (progn
                 (c99-fail (ir-span node)
                           (format nil "the variant ~A" (or variant "in this position")))
                 "0"))))))))

(defun c99-enum-access-expression (node kind)
  "The C99 expression text of (enum-is ptr name variant) or (enum-payload ptr name variant).
   enum-is compares the tag at offset 0 with the zero based discriminant, and enum-payload
   traps through drg_trap on a tag that disagrees before the payload is read, so an enum of
   docs/ABI.md section 4.3 can never be read through the wrong variant."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (variant (ir-symbol-name (fourth kids))))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *c99-enums*))
      (declare (ignore total align))
      (let ((entry (and entries (find variant entries :key #'first :test #'string=))))
        (cond
          ((null entry)
           (c99-fail (ir-span node)
                     (format nil "an enum access of ~A.~A"
                             (or (ir-symbol-name type-node) "an enum")
                             (or variant "in this position")))
           "0")
          ((eq kind :is)
           (format nil "(~A == ~D)" (c99-enum-tag-text pointer) (second entry)))
          (t
           (let* ((payload (third entry))
                  (transfer (c99-enum-transfer payload :load))
                  (address (format nil "drg_i32_add(~A, ~D)" (c99-expression pointer) offset))
                  (ctype (or (c99-type-name payload) "int32_t")))
             (cond
               ((null transfer)
                (c99-fail (ir-span node)
                          (format nil "an enum payload access of ~A.~A"
                                  (or (ir-symbol-name type-node) "an enum")
                                  (or variant "in this position")))
                "0")
               (t
                (format nil "((~A == ~D) ? ~A(~A) : (drg_trap(\"enum-payload tag mismatch\"), (~A)0))"
                        (c99-enum-tag-text pointer)
                        (second entry)
                        transfer
                        address
                        ctype))))))))))

(defun c99-enum-set-lines (node level)
  "The C99 statements of one (enum-set ptr name variant [value]) form.
   The tag is written at offset 0 and, when the variant carries a payload, the payload is
   written at the payload offset of docs/ABI.md section 4.3."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (variant (ir-symbol-name (fourth kids)))
         (value (fifth kids)))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *c99-enums*))
      (declare (ignore total align))
      (let ((entry (and entries (find variant entries :key #'first :test #'string=))))
        (cond
          ((null entry)
           (c99-fail (ir-span node)
                     (format nil "an enum access of ~A.~A"
                             (or (ir-symbol-name type-node) "an enum")
                             (or variant "in this position")))
           '())
          (t
           (let ((payload (third entry))
                 (lines '()))
             (push (format nil "~A~A(drg_i32_add(~A, 0), ~D);"
                           indent
                           (c99-enum-transfer "i32" :store)
                           (c99-expression pointer)
                           (second entry))
                   lines)
             (unless (string= payload "unit")
               (push (format nil "~A~A(drg_i32_add(~A, ~D), ~A);"
                             indent
                             (c99-enum-transfer payload :store)
                             (c99-expression pointer)
                             offset
                             (c99-expression value))
                     lines))
             (nreverse lines))))))))

(defun c99-match-arm-lines (arm pointer entries offset level)
  "The C99 statements of the body of one match arm, including the payload load that binds
   the payload to the local the arm names."
  (let* ((indent (c99-indent level))
         (kids (ir-children arm))
         (variant (ir-symbol-name (first kids)))
         (bind (ir-symbol-name (second kids)))
         (body (cddr kids))
         (entry (find variant entries :key #'first :test #'string=))
         (lines '()))
    (when (and entry bind (not (string= bind "_")) (not (string= (third entry) "unit")))
      (let ((transfer (c99-enum-transfer (third entry) :load)))
        (when transfer
          (push (format nil "~A~A = ~A(drg_i32_add(~A, ~D));"
                        indent
                        (c99-variable bind)
                        transfer
                        (c99-expression pointer)
                        offset)
                lines))))
    (append (nreverse lines) (c99-body-lines body level))))

(defun c99-match-lines (node level)
  "The C99 statements of one exhaustive (match ptr name arm ...) form.
   Every arm becomes one tag comparison and one guarded block, and a match without a
   wildcard arm traps through drg_trap on the tag that no arm covers, exactly as reading a
   tag outside the declared range is a trap in docs/ABI.md section 4.3."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (arms (cdddr kids)))
    (multiple-value-bind (entries offset total align)
        (and type-node (ir-enum-info type-node *c99-enums*))
      (declare (ignore total align))
      (cond
        ((null entries)
         (c99-fail (ir-span node)
                   (format nil "the enum type ~A"
                           (or (ir-symbol-name type-node) "in this position")))
         '())
        (t
         (let ((lines '())
               (terminated nil)
               (first t))
           (dolist (arm arms)
             (unless terminated
               (let* ((variant (ir-symbol-name (first (ir-children arm))))
                      (entry (find variant entries :key #'first :test #'string=)))
                 (cond
                   ((equal variant "_")
                    ;; A wildcard arm covers every remaining variant at once, so the chain
                    ;; ends here rather than with a trap.
                    (cond
                      (first
                       (setf lines (append lines
                                           (c99-match-arm-lines arm pointer entries offset level))))
                      (t
                       (setf lines (append lines (list (format nil "~A} else {" indent))))
                       (setf lines (append lines
                                           (c99-match-arm-lines arm pointer entries offset (1+ level))))
                       (setf lines (append lines (list (format nil "~A}" indent))))))
                    (setf terminated t))
                   ((null entry) nil)
                   (t
                    (setf lines
                          (append lines
                                  (list (format nil "~A~A (~A == ~D) {"
                                                indent
                                                (if first "if" "} else if")
                                                (c99-enum-tag-text pointer)
                                                (second entry)))))
                    (setf first nil)
                    (setf lines
                          (append lines
                                  (c99-match-arm-lines arm pointer entries offset (1+ level)))))))))
           (append lines
                   (if terminated
                       '()
                       (list (format nil "~A} else {" indent)
                             (format nil "~A  drg_trap(\"match tag\");" indent)
                             (format nil "~A}" indent))))))))))

;;; -------------------------------------------------------------------------------------
;;; Optional and result lowering (issue #64)
;;; -------------------------------------------------------------------------------------
;;;
;;; Every instruction of issue #64 reaches the helpers of include/drogen_rt.h that a struct
;;; or an enum already reaches: drg_tagged_make_* allocates one tagged union of
;;; docs/ABI.md section 4.3, writes the tag at offset 0 and the payload at the
;;; deterministic payload offset, and a try form reads that tag with drg_mem_load_i32 and
;;; returns the value the enclosing function was handed when the tag names the failing
;;; variant. Nothing is thrown and no setjmp or longjmp exists, so the propagation is the
;;; ordinary early return the emitted body states.

(defparameter *c99-opt-res-constructors* '("opt/none" "opt/some" "res/ok" "res/err")
  "The four opt and res constructor instructions of issue #64.")

(defun c99-opt-res-constructor-p (name)
  "True when NAME is one of the four opt or res constructors of issue #64."
  (and (stringp name)
       (not (null (member name *c99-opt-res-constructors* :test #'string=)))))

(defun c99-opt-res-constructor-variant (head)
  "The variant name an opt or res constructor HEAD builds, or nil."
  (cond
    ((string= head "opt/none") *ir-opt-none-variant*)
    ((string= head "opt/some") *ir-opt-some-variant*)
    ((string= head "res/ok") *ir-res-ok-variant*)
    ((string= head "res/err") *ir-res-err-variant*)
    (t nil)))

(defun c99-opt-res-constructor-type (node)
  "The canonical type text of the value an opt or res constructor NODE builds, or nil."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((member head '("opt/none" "opt/some") :test #'string=)
       (let ((payload (c99-type-text (second kids))))
         (and payload (format nil "(opt ~A)" payload))))
      ((member head '("res/ok" "res/err") :test #'string=)
       (let ((ok (c99-type-text (second kids)))
             (err (c99-type-text (third kids))))
         (and ok err (format nil "(res ~A ~A)" ok err))))
      (t nil))))

(defun c99-opt-res-constructor-value (node)
  "The payload value node of one opt or res constructor NODE, or nil when it carries none."
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((string= head "opt/some") (third kids))
      ((member head '("res/ok" "res/err") :test #'string=) (fourth kids))
      (t nil))))

(defun c99-tagged-make-helper (payload-type)
  "The include/drogen_rt.h constructor helper of one payload type, or nil."
  (let ((base (if (stringp payload-type) (ir-unwrap-ownership-type payload-type) payload-type)))
    (cond
      ((string= base "unit") "drg_tagged_make_unit")
      ((member base '("i32" "bool") :test #'string=) "drg_tagged_make_i32")
      ((string= base "u32") "drg_tagged_make_u32")
      ((string= base "i64") "drg_tagged_make_i64")
      ((string= base "u64") "drg_tagged_make_u64")
      ((string= base "f32") "drg_tagged_make_f32")
      ((string= base "f64") "drg_tagged_make_f64")
      (t nil))))

(defun c99-opt-res-constructor-text (node)
  "The C99 expression text of one opt or res constructor.
   The expression allocates one tagged union, writes its tag and its payload, and yields
   the int32_t address of the value, so a constructor composes with every atom position."
  (let* ((head (ir-head node))
         (type-text (c99-opt-res-constructor-type node))
         (value-node (c99-opt-res-constructor-value node)))
    (multiple-value-bind (entries offset total align)
        (and type-text (ir-enum-info type-text *c99-enums*))
      (declare (ignore align))
      (let* ((variant (c99-opt-res-constructor-variant head))
             (entry (and entries (find variant entries :key #'first :test #'string=)))
             (payload (third entry))
             (helper (and entry (c99-tagged-make-helper payload))))
        (cond
          ((null entry)
           (c99-fail (ir-span node) (format nil "an opt or res constructor ~A" head))
           "0")
          ((null helper)
           (c99-fail (ir-span node)
                     (format nil "a payload type the backend can construct in ~A" head))
           "0")
          ((string= payload "unit")
           (format nil "~A(~D, ~D)" helper total (second entry)))
          (t
           (format nil "~A(~D, ~D, ~D, ~A)"
                   helper total (second entry) offset
                   (c99-expression value-node))))))))

(defun c99-try-lines (node level)
  "The C99 statements of one (try expr (x T) (er E) body ...) form.
   The operand is evaluated once into a block scoped temporary, its tag at offset 0 is
   compared with the discriminant of the failing variant of the enclosing return type, and
   the address itself is returned when the comparison holds. The deferred cleanup of every
   lexical scope the early return exits, the flush section of issue #179, runs inside that
   branch before the return. Otherwise the payload of the carrying variant is loaded into
   the local the binding names and the body runs."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (expr (second kids))
         (ok-binding (third kids))
         (bind-kids (ir-children ok-binding))
         (bind (ir-symbol-name (first bind-kids)))
         (flush-nodes (ir-try-flush-nodes node))
         (body (ir-try-body-nodes node))
         (return-type *c99-current-return*))
    (multiple-value-bind (entries offset total align)
        (and return-type (ir-enum-info return-type *c99-enums*))
      (declare (ignore total align))
      (cond
        ((null entries)
         (c99-fail (ir-span node)
                   "a try inside a function that returns an opt or a res value")
         '())
        (t
         (let* ((fail-tag (second (first entries)))
                (hit (second entries))
                (temp (c99-fresh-temp))
                (lines (append
                   (list (format nil "~Aint32_t ~A = ~A;" indent temp (c99-expression expr))
                         (format nil "~Aif (drg_mem_load_i32(drg_i32_add(~A, 0)) == ~D) {"
                                 indent temp fail-tag))
                   (c99-body-lines flush-nodes (1+ level))
                   (list (format nil "~A  return ~A;" indent temp)
                         (format nil "~A}" indent)))))
           (when (and hit bind (not (string= bind "_")) (not (string= (third hit) "unit")))
             (let ((transfer (c99-enum-transfer (third hit) :load)))
               (when transfer
                 (setf lines
                       (append lines
                               (list (format nil "~A~A = ~A(drg_i32_add(~A, ~D));"
                                             indent
                                             (c99-variable bind)
                                             transfer
                                             temp
                                             offset)))))))
           (append lines (c99-body-lines body level))))))))

(defun c99-memory-statement-lines (name args node level)
  "The C99 statement line of one linear memory primitive used as an instruction.
   A store becomes the helper call with a semicolon, and a load becomes the same helper
   call discarded by a void cast, which keeps the -Wall -Wextra -Werror build clean."
  (let ((text (c99-memory-expression name args node)))
    (if (c99-memory-store-p name)
        (list (format nil "~A~A;" (c99-indent level) text))
        (list (format nil "~A(void)(~A);" (c99-indent level) text)))))

(defun c99-io-expression (name args node)
  "The C99 expression text of one capability gated io primitive of issue #74.
   print-i32 reaches drg_io_print_i32, print-i64 reaches drg_print_i64, print-f64 reaches
   drg_print_f64, and proc-exit reaches drg_proc_exit with its single argument. print-str
   takes a str fat pointer, so it loads the payload offset at byte 0 and the byte length at
   byte 4 of the descriptor and hands both words to drg_print_str, the exact pair the
   WebAssembly backend passes to env.print_str."
  (let ((entry (c99-io-entry name)))
    (cond
      ((null entry) "0")
      ((/= (length args) 1)
       (c99-fail (ir-span node) (format nil "~A with ~D arguments" name (length args)))
       "0")
      ((eq (third entry) :str)
       (format nil "drg_print_str(drg_mem_load_i32(~A), (int32_t)drg_fat_len(~A))"
               (c99-expression (first args))
               (c99-expression (first args))))
      (t
       (format nil "~A(~A)" (second entry) (c99-expression (first args)))))))

(defun c99-io-statement-line (name args node level)
  "The C99 statement line of one capability gated io primitive call.
   The line is the only place a generated unit reaches the io hooks of
   include/drogen_rt.h, so the io surface of a translation unit can be enumerated by
   scanning for those helper names."
  (format nil "~A~A;" (c99-indent level) (c99-io-expression name args node)))

(defun c99-body-lines (nodes level)
  "The C99 statement lines of the instruction sequence nodes."
  (let ((lines '()))
    (dolist (node nodes)
      (setf lines (append lines (c99-statement-lines node level))))
    lines))

(defun c99-statement-lines (node level)
  "The C99 statement lines for one body node."
  (let ((indent (c99-indent level)))
    (cond
      ((null node) '())
      ((not (ir-node-list-p node))
       (list (format nil "~A(void)(~A);" indent (c99-expression node))))
      (t
       (let ((head (ir-head node))
             (kids (ir-children node)))
         (cond
           ((null head)
            (c99-fail (ir-span node) "an instruction without a head symbol")
            '())
           ((member head '("let" "const") :test #'string=)
            (c99-let-lines node level))
           ((string= head "return") (c99-return-lines node level))
           ((string= head "if") (c99-if-lines node level))
           ((string= head "loop")
            (if (c99-loop-header-p node)
                (c99-loop-lines node level)
                (progn
                  (c99-fail (ir-span node) "a loop form without recur bindings")
                  '())))
           ((string= head "recur") (c99-recur-lines node level))
           ((member head '("unreachable" "trap") :test #'string=)
            (list (format nil "~Adrg_trap(\"unreachable\");" indent)))
           ((string= head "fuel-tick") (c99-fuel-tick-lines node level))
           ((member head '("scope-enter" "scope-exit") :test #'string=) '())
           ((member head '("then" "else") :test #'string=)
            (c99-body-lines (rest kids) level))
           ((string= head "call")
            (let ((callee (ir-symbol-name (second kids))))
              (cond
                ((c99-io-builtin-p callee)
                 (list (c99-io-statement-line callee (cddr kids) node level)))
                ((c99-host-builtin-p callee)
                 (list (format nil "~A(void)(~A);" indent
                               (c99-host-expression callee (cddr kids) node))))
                ((c99-memory-builtin-p callee)
                 (c99-memory-statement-lines callee (cddr kids) node level))
                ((c99-arena-builtin-p callee)
                 (c99-arena-statement-lines callee (cddr kids) node level))
                (t (list (format nil "~A(void)(~A);" indent (c99-call-expression node)))))))
           ((string= head "call-indirect")
            (let ((text (c99-instruction-expression node))
                  (group (c99-call-indirect-group node)))
              (if (or (null group) (string= (second (second group)) "unit"))
                  (list (format nil "~A~A;" indent text))
                  (list (format nil "~A(void)(~A);" indent text)))))
           ((string= head "fn-ref")
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           ((string= head "callback-ref")
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           ((string= head "closure-make")
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           ((string= head "vtable-ref")
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           ((string= head "dyn-make")
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           ((string= head "dyn-call")
            (c99-dyn-call-lines node level nil))
           ((c99-io-builtin-p head)
            (list (c99-io-statement-line head (rest kids) node level)))
           ((c99-host-builtin-p head)
            ;; A host shim returns an i32 byte count, which a statement position discards
            ;; with a void cast, the same shape the memory loads of issue #54 use.
            (list (format nil "~A(void)(~A);" indent
                          (c99-host-expression head (rest kids) node))))
           ((c99-memory-builtin-p head)
            (c99-memory-statement-lines head (rest kids) node level))
           ((string= head "global-set")
            (list (format nil "~A~A;" indent (c99-global-set-expression node))))
           ((string= head "field-set")
            (list (format nil "~A~A;" indent (c99-field-access-expression node :store))))
           ((string= head "field-get")
            (list (format nil "~A(void)(~A);" indent (c99-field-access-expression node :load))))
           ((string= head "struct-size")
            (list (format nil "~A(void)(~A);" indent (c99-struct-size-text node))))
           ((string= head "array-set")
            (list (format nil "~A~A;" indent (c99-array-access-expression node :store))))
           ((string= head "array-get")
            (list (format nil "~A(void)(~A);" indent (c99-array-access-expression node :load))))
           ((string= head "stack-field-set")
            (list (format nil "~A~A;" indent (c99-field-access-expression node :store))))
           ((string= head "stack-field-get")
            (list (format nil "~A(void)(~A);" indent (c99-field-access-expression node :load))))
           ((string= head "stack-array-set")
            (list (format nil "~A~A;" indent (c99-array-access-expression node :store))))
           ((string= head "stack-array-get")
            (list (format nil "~A(void)(~A);" indent (c99-array-access-expression node :load))))
           ((string= head "stack-alloc")
            (list (format nil "~A(void)(~A);" indent (c99-stack-alloc-expression node))))
           ((string= head "stack-copy") (c99-stack-copy-lines node level))
           ((member head '("array-size" "array-len") :test #'string=)
            (list (format nil "~A(void)(~A);" indent (c99-array-const-text node head))))
           ((member head '("enum-size" "enum-tag") :test #'string=)
            (list (format nil "~A(void)(~A);" indent (c99-enum-const-text node head))))
           ((string= head "enum-is")
            (list (format nil "~A(void)(~A);" indent (c99-enum-access-expression node :is))))
           ((member head '("str-len" "bytes-len" "slice-len" "bytes-get" "slice-get")
                    :test #'string=)
            (list (format nil "~A(void)(~A);" indent (c99-view-expression node))))
           ((string= head "enum-payload")
            (list (format nil "~A(void)(~A);" indent (c99-enum-access-expression node :payload))))
           ((string= head "addr-of")
            (list (format nil "~A(void)(~A);" indent (c99-addr-of-expression node))))
           ((string= head "ptr-read")
            (list (format nil "~A(void)(~A);" indent (c99-ptr-read-expression node))))
           ((string= head "ptr-write")
            (list (format nil "~A~A;" indent (c99-ptr-write-expression node))))
           ((member head '("ptr-offset" "ptr-sub" "ptr-diff" "slice-sub")
                    :test #'string=)
            (list (format nil "~A(void)(~A);" indent (c99-pointer-arith-expression node))))
           ((string= head "raw-cast")
            (list (format nil "~A(void)(~A);" indent (c99-raw-cast-expression node))))
           ((string= head "enum-set") (c99-enum-set-lines node level))
           ((string= head "match") (c99-match-lines node level))
           ((c99-opt-res-constructor-p head)
            (list (format nil "~A(void)(~A);" indent (c99-opt-res-constructor-text node))))
           ((string= head "try") (c99-try-lines node level))
           ((string= head "with-lock") (c99-with-lock-lines node level))
           ((c99-arena-builtin-p head)
            (c99-arena-statement-lines head (rest kids) node level))
           ((or (string= head "binop") (string= head "unop")
                (string= head "global-get") (find #\. head))
            (list (format nil "~A(void)(~A);" indent (c99-instruction-expression node))))
           (t
            (c99-fail (ir-span node) (format nil "the instruction ~A" head))
            '())))))))

(defun c99-unit-binding-lines (value-node level)
  "The C99 statement lines of one binding whose declared type is unit.
   C99 has no variable that can hold a unit, so the binding declares nothing and only the
   side effects of its initializer remain, exactly like the same expression used as a bare
   instruction. A unit literal on its own emits no line at all."
  (cond
    ((null value-node) '())
    ((and (not (ir-node-list-p value-node))
          (eq :unit (ast-node-kind value-node)))
     '())
    (t (c99-statement-lines value-node level))))

(defun c99-collect-actor-entries (members)
  "Ordered list of function names declared in (actor-entries (Name ...)) (#187)."
  (let ((node (ir-member members "actor-entries"))
        (names '()))
    (when node
      (let ((kids (rest (ir-children node))))
        (when (and (= (length kids) 1) (ir-node-list-p (first kids)))
          (dolist (entry (ir-children (first kids)))
            (let ((name (ir-symbol-name entry)))
              (when name (push name names)))))))
    (nreverse names)))

(defun c99-node-references-actor-p (node)
  "True when NODE contains a reference to any actor built-in of issue #187."
  (cond
    ((null node) nil)
    ((ir-node-list-p node)
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((and head (ir-actor-builtin-p head)) t)
         ((and head (string= head "call") (second kids)
               (ir-actor-builtin-p (ir-symbol-name (second kids))))
          t)
         (t (some #'c99-node-references-actor-p (rest kids))))))
    (t nil)))

(defun c99-suspend-call-spec (node)
  "If NODE is a suspending actor statement (chan-send/chan-recv/actor-join/actor-yield),
   return (values target-var op args), else nil."
  (labels ((call-parts (expr)
             (when (and expr (ir-node-list-p expr))
               (let ((head (ir-head expr))
                     (kids (ir-children expr)))
                 (cond
                   ((and head (member head '("chan-send" "chan-recv" "actor-join" "actor-yield")
                                      :test #'string=))
                    (cons head (rest kids)))
                   ((and head (string= head "call") (second kids))
                    (let ((callee (ir-symbol-name (second kids))))
                      (when (and callee (member callee '("chan-send" "chan-recv" "actor-join" "actor-yield")
                                                :test #'string=))
                        (cons callee (cddr kids)))))
                   (t nil))))))
    (when (and node (ir-node-list-p node))
      (let ((head (ir-head node))
            (kids (ir-children node)))
        (cond
          ((and head (member head '("let" "const") :test #'string=))
           (let* ((rest-k (rest kids))
                  (var (ir-symbol-name (first rest-k)))
                  (val (cond ((= (length rest-k) 3) (third rest-k))
                             ((= (length rest-k) 2) (second rest-k))
                             (t nil)))
                  (parts (call-parts val)))
             (when parts (values var (car parts) (cdr parts)))))
          (t
           (let ((parts (call-parts node)))
             (when parts (values nil (car parts) (cdr parts))))))))))

(defun c99-actor-save-frame-lines (bindings indent)
  "Emit C99 lines saving BINDINGS (list of (name . type)) into the current actor frame."
  (loop for b in bindings
        for idx from 0
        collect (format nil "~Adrg_actor_write_i32((int32_t)(_abase + DRG_ACTOR_FRAME_OFF + ~Du), (int32_t)~A);"
                        indent (* idx 4) (c99-variable (car b)))))

(defun c99-actor-load-frame-lines (bindings indent)
  "Emit C99 lines loading BINDINGS from the current actor frame."
  (loop for b in bindings
        for idx from 0
        collect (format nil "~A~A = (~A)drg_actor_read_i32((int32_t)(_abase + DRG_ACTOR_FRAME_OFF + ~Du));"
                        indent (c99-variable (car b))
                        (or (c99-type-name (cdr b)) "int32_t")
                        (* idx 4))))

(defun c99-actor-step-fn-lines (fn)
  "Emit explicit switch(act->pc) cooperative step function for actor entry FN (#187)."
  (let* ((fname (c99-function-id (c99-function-name fn)))
         (params (c99-function-params fn))
         (p0 (first params))
         (p1 (second params))
         (decls (remove-if (lambda (b) (c99-param-declared-p fn (car b)))
                           (c99-declaration-list fn)))
         (all-locals (append params decls))
         (pc 0)
         (lines '())
         (*c99-temp-index* 0)
         (*c99-local-types* (append params (c99-function-locals fn)))
         (*c99-current-return* (c99-function-return-type fn))
         (*c99-actor-step-mode* t)
         (*c99-active-locks* nil))
    (push (format nil "DRG_MAYBE_UNUSED static int32_t drg_actor_step_~A(drg_actor_slot *act) {" fname) lines)
    (push "  uint32_t _abase = drg_actor_arena_base_of_slot(drg_actor_lookup_slot(drg_actor_state_g.current_actor));" lines)
    (when p0
      (push (format nil "  int32_t ~A = act->mbox_rx;" (c99-variable (car p0))) lines))
    (when p1
      (push (format nil "  int32_t ~A = act->arg;" (c99-variable (car p1))) lines))
    (dolist (b decls)
      (push (format nil "  ~A ~A = 0;"
                    (or (c99-type-name (cdr b)) "int32_t")
                    (c99-variable (car b)))
            lines))
    (dolist (b all-locals)
      (push (format nil "  (void)~A;" (c99-variable (car b))) lines))
    (when all-locals
      (push "  if (act->pc > 0) {" lines)
      (dolist (l (c99-actor-load-frame-lines all-locals "    "))
        (push l lines))
      (push "  }" lines))
    (push "  switch (act->pc) {" lines)
    (push "    case 0:" lines)
    (dolist (stmt (c99-function-body-nodes fn))
      (multiple-value-bind (tvar op args) (c99-suspend-call-spec stmt)
        (if op
            (let ((next-pc (incf pc)))
              (cond
                ((string= op "actor-yield")
                 (dolist (l (c99-actor-save-frame-lines all-locals "      "))
                   (push l lines))
                 (push (format nil "      act->pc = ~D;" next-pc) lines)
                 (push "      return DRG_STEP_YIELD;" lines)
                 (push (format nil "    case ~D:" next-pc) lines)
                 (push "      if (act->stop_req) { return DRG_STEP_STOPPED; }" lines)
                 (when tvar
                   (push (format nil "      ~A = DRG_AC_OK;" (c99-variable tvar)) lines)))
                (t
                 (let* ((nb-fn (cond ((string= op "chan-send") "drg_chan_send_nonblock")
                                     ((string= op "chan-recv") "drg_chan_recv_nonblock")
                                     (t "drg_actor_join_nonblock")))
                        (wkind (cond ((string= op "chan-send") "DRG_WAIT_SEND")
                                     ((string= op "chan-recv") "DRG_WAIT_RECV")
                                     (t "DRG_WAIT_JOIN")))
                        (a0 (c99-expression (first args)))
                        (a1 (c99-expression (second args)))
                        (wtarget (cond ((string= op "chan-send") (format nil "drg_chan_lookup_tx(~A)" a0))
                                       ((string= op "chan-recv") (format nil "drg_chan_lookup_rx(~A)" a0))
                                       (t a0))))
                   (push "      {" lines)
                   (push (format nil "        int32_t _rc = ~A(~A, ~A);" nb-fn a0 a1) lines)
                   (push "        if (_rc == DRG_AC_AGAIN) {" lines)
                   (dolist (l (c99-actor-save-frame-lines all-locals "          "))
                     (push l lines))
                   (push (format nil "          act->wait_kind = ~A;" wkind) lines)
                   (push (format nil "          act->wait_target = ~A;" wtarget) lines)
                   (push (format nil "          act->wait_ptr = ~A;" a1) lines)
                   (push (format nil "          act->pc = ~D;" next-pc) lines)
                   (push "          return DRG_STEP_BLOCKED;" lines)
                   (push "        }" lines)
                   (if tvar
                       (push (format nil "        ~A = _rc;" (c99-variable tvar)) lines)
                       (push "        (void)_rc;" lines))
                   (push "      }" lines)
                   (push (format nil "      act->pc = ~D;" next-pc) lines)
                   (push (format nil "      goto _drg_cont_~D;" next-pc) lines)
                   (push (format nil "    case ~D:" next-pc) lines)
                   (push "      if (act->stop_req) { return DRG_STEP_STOPPED; }" lines)
                   (push "      {" lines)
                   (push (format nil "        int32_t _rc = ~A(~A, ~A);" nb-fn a0 a1) lines)
                   (push "        if (_rc == DRG_AC_AGAIN) { return DRG_STEP_BLOCKED; }" lines)
                   (if tvar
                       (push (format nil "        ~A = _rc;" (c99-variable tvar)) lines)
                       (push "        (void)_rc;" lines))
                   (push "        act->wait_kind = DRG_WAIT_NONE;" lines)
                   (push "      }" lines)
                   (push (format nil "    _drg_cont_~D:;" next-pc) lines)))))
            (dolist (l (c99-statement-lines stmt 3))
              (push l lines)))))
    (push "    default: break;" lines)
    (push "  }" lines)
    (push "  act->result = 0;" lines)
    (push "  return DRG_STEP_DONE;" lines)
    (push "}" lines)
    (nreverse lines)))

(defun c99-actor-dispatch-lines (entries functions)
  "Emit the explicit single-threaded actor step dispatcher and spawn wrapper (#187)."
  (let ((lines '()))
    (push "/* Isolated-arena actor state machine executor of issue #187 (docs/ACTORS.md). */" lines)
    (dolist (name entries)
      (let ((fn (find name functions :key #'c99-function-name :test #'string=)))
        (when fn
          (dolist (line (c99-actor-step-fn-lines fn))
            (push line lines))
          (push "" lines))))
    (push "DRG_MAYBE_UNUSED static int32_t drg_actor_dispatch(drg_actor_slot *act) {" lines)
    (push "  switch (act->entry) {" lines)
    (loop for name in entries
          for idx from 0
          do (push (format nil "    case ~D: return drg_actor_step_~A(act);" idx (c99-function-id name)) lines))
    (push "    default: act->result = 0; return DRG_STEP_DONE;" lines)
    (push "  }" lines)
    (push "}" lines)
    (push "DRG_MAYBE_UNUSED static void drg_actor_bind_module(void) {" lines)
    (push (format nil "  drg_actor_state_g.entry_count = ~D;" (length entries)) lines)
    (push "  drg_actor_step_fn = drg_actor_dispatch;" lines)
    (push "}" lines)
    (push "DRG_MAYBE_UNUSED static int32_t drg_actor_spawn_mod(int32_t entry, int32_t cap, int32_t arg_ptr, int32_t res_ptr) {" lines)
    (push "  drg_actor_init();" lines)
    (push "  drg_actor_bind_module();" lines)
    (push "  return drg_actor_spawn(entry, cap, arg_ptr, res_ptr);" lines)
    (push "}" lines)
    (nreverse lines)))

(defun c99-collect-thread-entries (members)
  "Ordered list of function names declared in (thread-entries (Name ...)) (#188)."
  (let ((node (ir-member members "thread-entries"))
        (names '()))
    (when node
      (let ((kids (rest (ir-children node))))
        (when (and (= (length kids) 1) (ir-node-list-p (first kids)))
          (dolist (entry (ir-children (first kids)))
            (let ((name (ir-symbol-name entry)))
              (when name (push name names)))))))
    (nreverse names)))

(defun c99-thread-dispatch-lines (entries)
  "Emit the static thread entry dispatch helper for *c99-thread-entries* (#188)."
  (let ((lines '()))
    (push "/* Thread entry dispatch table of issue #188 (docs/THREADS.md section 4.2). */" lines)
    (push "DRG_MAYBE_UNUSED static int32_t drg_thread_dispatch(int32_t entry, int32_t arg) {" lines)
    (push "  switch (entry) {" lines)
    (loop for name in entries
          for idx from 0
          do (push (format nil "    case ~D: return ~A(arg);" idx (c99-function-id name)) lines))
    (push "    default: return 0;" lines)
    (push "  }" lines)
    (push "}" lines)
    (nreverse lines)))

(defun c99-with-lock-lines (node level &optional target-var)
  "Emit a C99 block for (with-lock M expr ...) releasing the mutex on fallthrough and early returns (#188)."
  (let* ((indent (c99-indent level))
         (inner-indent (c99-indent (1+ level)))
         (kids (ir-children node))
         (lock-node (second kids))
         (body (cddr kids))
         (lock-var (c99-fresh-temp))
         (lock-sym (ir-symbol-name lock-node))
         (lock-expr (if (and lock-sym
                             (not (assoc lock-sym *c99-local-types* :test #'string=))
                             (assoc lock-sym *c99-globals* :test #'string=))
                        (c99-global-id lock-sym)
                        (c99-expression lock-node)))
         (lines '()))
    (push (format nil "~A{" indent) lines)
    (push (format nil "~Aint32_t ~A = ~A;" inner-indent lock-var lock-expr) lines)
    (push (format nil "~A(void)drg_mutex_lock(~A);" inner-indent lock-var) lines)
    (let ((*c99-active-locks* (cons lock-var *c99-active-locks*)))
      (when body
        (dolist (stmt (butlast body))
          (dolist (line (c99-statement-lines stmt (1+ level)))
            (push line lines)))
        (let ((last-expr (car (last body))))
          (if target-var
              (push (format nil "~A~A = ~A;" inner-indent target-var (c99-expression last-expr)) lines)
              (dolist (line (c99-statement-lines last-expr (1+ level)))
                (push line lines))))))
    (push (format nil "~A(void)drg_mutex_unlock(~A);" inner-indent lock-var) lines)
    (push (format nil "~A}" indent) lines)
    (nreverse lines)))

(defun c99-binding-lines (node level)
  "The C99 assignment line of one (let name type expr) or (name type expr) binding."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (rest (cond ((member (ir-head node) '("let" "const") :test #'string=) (rest kids))
                     (t kids)))
         (name (ir-symbol-name (first rest)))
         (tail (rest rest))
         (type (and (= (length tail) 2) (c99-type-text (first tail))))
         (value-node (cond ((= (length tail) 2) (second tail))
                           ((= (length tail) 1) (first tail))
                           (t nil))))
    (cond
      ((null name)
       (c99-fail (ir-span node) "a binding without a name")
       '())
      ((null value-node)
       (c99-fail (ir-span node) "a binding without a value")
       '())
      ((equal type "unit") (c99-unit-binding-lines value-node level))
      ((and (ir-node-list-p value-node) (string= (ir-head value-node) "dyn-call"))
       (c99-dyn-call-lines value-node level (c99-variable name)))
      ((and (ir-node-list-p value-node) (string= (ir-head value-node) "with-lock"))
       (c99-with-lock-lines value-node level (c99-variable name)))
      (t
       (list (format nil "~A~A = ~A;" indent (c99-variable name)
                     (c99-expression value-node)))))))

(defun c99-let-lines (node level)
  "The C99 assignment lines of one let or const binding form."
  (let ((rest (rest (ir-children node))))
    (cond
      ((null rest)
       (c99-fail (ir-span node) "an empty let form")
       '())
      ((ir-node-list-p (first rest))
       (append (let ((lines '()))
                 (dolist (binding (ir-children (first rest)))
                   (setf lines (append lines (c99-binding-lines binding level))))
                 lines)
               (c99-body-lines (rest rest) level)))
      (t (c99-binding-lines node level)))))

(defun c99-stack-leave-lines (level)
  "The frame release of one function exit, or no line when the frame is empty.
   A trap ends the whole computation through drg_trap, so every other exit releases the
   frame here and a caller always finds the stack pointer where it left it."
  (if (> *c99-stack-frame-size* 0)
      (list (format nil "~Adrg_stack_leave(~D);" (c99-indent level) *c99-stack-frame-size*))
      '()))

(defun c99-unlock-active-lines (level)
  "Emit LIFO unlock calls for every enclosing (with-lock ...) region before a return."
  (let ((indent (c99-indent level)))
    (mapcar (lambda (lock-var)
              (format nil "~A(void)drg_mutex_unlock(~A);" indent lock-var))
            *c99-active-locks*)))

(defun c99-return-lines (node level)
  "The C99 return statement of one return instruction."
  (let ((indent (c99-indent level))
        (value-node (second (ir-children node)))
        (unit-p (string= *c99-current-return* "unit")))
    (cond
      ((null value-node)
       (if unit-p
           (append (c99-unlock-active-lines level)
                   (c99-stack-leave-lines level)
                   (list (format nil "~Areturn;" indent)))
           (progn
             (c99-fail (ir-span node) "a return without a value")
             '())))
      (unit-p
       (append (list (format nil "~A(void)(~A);" indent (c99-expression value-node)))
               (c99-unlock-active-lines level)
               (c99-stack-leave-lines level)
               (list (format nil "~Areturn;" indent))))
      (*c99-actor-step-mode*
       (list (format nil "~Aact->result = ~A;" indent (c99-expression value-node))
             (format nil "~Areturn DRG_STEP_DONE;" indent)))
      (*c99-active-locks*
       (let ((ret-temp (c99-fresh-temp))
             (ret-ctype (or (c99-type-name *c99-current-return*) "int32_t")))
         (append (list (format nil "~A{" indent)
                       (format nil "~A~A ~A = ~A;" (c99-indent (1+ level))
                               ret-ctype ret-temp (c99-expression value-node)))
                 (c99-unlock-active-lines (1+ level))
                 (c99-stack-leave-lines (1+ level))
                 (list (format nil "~Areturn ~A;" (c99-indent (1+ level)) ret-temp)
                       (format nil "~A}" indent)))))
      (t
       (append (c99-stack-leave-lines level)
               (list (format nil "~Areturn ~A;" indent (c99-expression value-node))))))))

(defun c99-arm-lines (node level)
  "The C99 statement lines of one arm of an if form."
  (cond
    ((null node) '())
    ((and (ir-node-list-p node)
          (member (ir-head node) '("then" "else") :test #'string=))
     (c99-body-lines (rest (ir-children node)) level))
    (t (c99-body-lines (list node) level))))

(defun c99-if-lines (node level)
  "The C99 if statement of one if form."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (condition-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (cond
      ((null condition-node)
       (c99-fail (ir-span node) "an if form without a condition")
       '())
      ((null else-node)
       (c99-fail (ir-span node) "an if form without an else arm")
       '())
      (t
       (append
        (list (format nil "~Aif (~A) {" indent (c99-expression condition-node)))
        (c99-arm-lines then-node (1+ level))
        (list (format nil "~A} else {" indent))
        (c99-arm-lines else-node (1+ level))
        (list (format nil "~A}" indent)))))))

(defun c99-loop-header-p (node)
  "True when node is the binding list of a (loop [(var T init) ...] body ...) form."
  (ir-node-list-p (second (ir-children node))))

(defun c99-loop-bindings (node)
  "The (name type init-node) entries of a loop header, in declaration order."
  (let ((result '()))
    (dolist (entry (ir-children node))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (c99-type-text type-node)))
             (init (third kids)))
        (when (and name type init)
          (push (list name type init) result))))
    (nreverse result)))

(defun c99-loop-lines (node level)
  "The C99 statements of one (loop [(var T init) ...] body ...) form.
   Every loop variable is assigned its initializer before the infinite loop is entered,
   and the body is followed by a break that ends the loop when no recur ran."
  (let* ((indent (c99-indent level))
         (kids (ir-children node))
         (bindings-node (second kids))
         (body (cddr kids))
         (bindings (c99-loop-bindings bindings-node))
         (init-lines '()))
    (cond
      ((null bindings)
       (c99-fail (ir-span node) "a loop without bindings")
       '())
      ((some (lambda (binding) (equal (second binding) "unit")) bindings)
       (c99-fail (ir-span node) "a loop variable of type unit")
       '())
      (t
       (dolist (binding bindings)
         (push (format nil "~A~A = ~A;" indent
                       (c99-variable (first binding))
                       (c99-expression (third binding)))
               init-lines))
       (append (nreverse init-lines)
               (list (format nil "~Afor (;;) {" indent))
               (let ((*c99-loop-context* (cons (mapcar (lambda (binding)
                                                        (cons (first binding) (second binding)))
                                                      bindings)
                                               *c99-loop-context*)))
                 (c99-body-lines body (1+ level)))
               (list (format nil "~A  break;" indent))
               (list (format nil "~A}" indent)))))))

(defun c99-recur-lines (node level)
  "The C99 statements of one (recur atom ...) form.
   The new values are evaluated into block scoped temporaries first and only then assigned
   to the loop variables, so a simultaneous update can never clobber a value that the
   following argument still reads."
  (let ((indent (c99-indent level))
        (args (rest (ir-children node)))
        (bindings (first *c99-loop-context*)))
    (cond
      ((null *c99-loop-context*)
       (c99-fail (ir-span node) "a recur outside any loop")
       '())
      ((/= (length args) (length bindings))
       (c99-fail (ir-span node)
                 (format nil "a recur with ~D arguments for a loop of ~D variables"
                         (length args) (length bindings)))
       '())
      (t
       (let ((declarations '())
             (assignments '())
             (index 0))
         (loop for arg in args
               for binding in bindings
               do (push (format nil "~A  ~A _drg_next_~D = ~A;" indent
                                (or (c99-type-name (cdr binding)) "int32_t")
                                index
                                (c99-expression arg))
                        declarations)
                  (push (format nil "~A  ~A = _drg_next_~D;" indent
                                (c99-variable (car binding))
                                index)
                        assignments)
                  (setf index (1+ index)))
         (append (list (format nil "~A{" indent))
                 (nreverse declarations)
                 (nreverse assignments)
                 (list (format nil "~A  continue;" indent))
                 (list (format nil "~A}" indent))))))))

;;; -------------------------------------------------------------------------------------
;;; Function and module records
;;; -------------------------------------------------------------------------------------

(defun c99-find-function (name)
  "The c99-function record called name, or nil."
  (find name *c99-functions* :key #'c99-function-name :test #'string=))

(defun c99-parse-bindings (node)
  "The ((name . type) ...) alist of a params or locals member."
  (let ((result '()))
    (dolist (entry (rest (ir-children node)))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (c99-type-text type-node))))
        (when name
          (push (cons name type) result))))
    (nreverse result)))

(defun c99-collect-globals (members)
  "An alist of global name to its c99-global record, in declaration order.
   An immutable def-const of issue #89 is emitted as a static const variable and a mutable
   def-global carries the (mut) marker that turns its declaration into a plain static."
  (let ((result '())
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
            (push (cons name (make-c99-global :name name
                                              :type (or type "i32")
                                              :mutable mutable
                                              :value value))
                  result)))))
    (nreverse result)))

(defun c99-collect-externs (members)
  "An alist of extern name to its (name params ret effects symbol) record, in
   declaration order."
  (let ((result '())
        (externs-node (ir-member members "externs")))
    (when externs-node
      (dolist (entry (rest (ir-children externs-node)))
        (let ((record (ir-extern-record entry)))
          (when record
            (push (cons (first record) record) result)))))
    (nreverse result)))

(defun c99-extern-record (name)
  "The extern record named NAME, or nil."
  (cdr (assoc name *c99-externs* :test #'string=)))

(defun c99-extern-struct-return-p (record)
  "True when extern RECORD returns a C-compatible struct by value (sret convention)."
  (and *c99-types* (ir-c-abi-struct-p (third record) *c99-types*)))

(defun c99-extern-prototype (record)
  "The C99 extern prototype line of one extern record.
   For a struct return (sret), emits void return and prepends int32_t _drg_sret
   (docs/ABI.md section 6.5 and docs/FFI.md section 9.1)."
  (destructuring-bind (name params ret effects symbol) record
    (declare (ignore name effects))
    (let* ((sret-p (c99-extern-struct-return-p record))
           (rendered-params
             (mapcar (lambda (param)
                       (format nil "~A ~A"
                               (or (c99-type-name (cdr param)) "int32_t")
                               (c99-variable (car param))))
                     params))
           (all-params (if sret-p
                           (cons "int32_t _drg_sret" rendered-params)
                           rendered-params))
           (param-text (if all-params
                           (format nil "~{~A~^, ~}" all-params)
                           "void"))
           (ret-text (if sret-p
                         "void"
                         (or (c99-type-name ret) "void"))))
      (format nil "extern ~A ~A(~A);" ret-text symbol param-text))))

(defun c99-collect-callbacks (members)
  "An alist of callback name to its (name params ret effects symbol) record, in
   declaration order."
  (let ((result '())
        (cb-node (ir-member members "callbacks")))
    (when cb-node
      (dolist (entry (rest (ir-children cb-node)))
        (let ((record (ir-callback-record entry)))
          (when record
            (push (cons (first record) record) result)))))
    (nreverse result)))

(defun c99-callback-record (name)
  "The callback record named NAME, or nil."
  (cdr (assoc name *c99-callbacks* :test #'string=)))

(defun c99-callback-typedef-name (symbol)
  "The deterministic C99 function pointer typedef name for a callback C symbol."
  (format nil "drg_cb_~A_t" (c99-safe-name symbol)))

(defun c99-callback-trampoline-name (cb-name fn-name)
  "The deterministic static C99 trampoline identifier for (CB-NAME, FN-NAME)."
  (format nil "drg_cb_tramp_~A_~A" (c99-safe-name cb-name) (c99-safe-name fn-name)))

(defun c99-callback-typedef-line (record)
  "The C99 typedef line for one callback declaration."
  (destructuring-bind (name params ret effects symbol) record
    (declare (ignore name effects))
    (let* ((sret-p (and *c99-types* (ir-c-abi-struct-p ret *c99-types*)))
           (rendered-params
             (mapcar (lambda (param)
                       (format nil "~A ~A"
                               (or (c99-type-name (cdr param)) "int32_t")
                               (c99-variable (car param))))
                     params))
           (all-params (if sret-p
                           (cons "int32_t _drg_sret" rendered-params)
                           rendered-params))
           (param-text (if all-params
                           (format nil "~{~A~^, ~}" all-params)
                           "void"))
           (ret-text (if sret-p
                         "void"
                         (or (c99-type-name ret) "void"))))
      (format nil "typedef ~A (*~A)(~A);"
              ret-text
              (c99-callback-typedef-name symbol)
              param-text))))

(defun c99-collect-callback-refs (node)
  "Deduplicated list of (cb-name fn-name tramp-c-name) for every (callback-ref ...)
   in NODE, in first-occurrence order."
  (let ((seen '())
        (result '()))
    (labels ((walk (item)
               (when (and item (ast-node-p item) (ir-node-list-p item))
                 (when (equal "callback-ref" (ir-head item))
                   (let* ((kids (ir-children item))
                          (cb-name (ir-symbol-name (second kids)))
                          (fn-name (ir-symbol-name (third kids)))
                          (key (and cb-name fn-name (cons cb-name fn-name))))
                     (when (and key (not (member key seen :test #'equal)))
                       (push key seen)
                       (push (list cb-name fn-name
                                   (c99-callback-trampoline-name cb-name fn-name))
                             result))))
                 (dolist (child (ir-children item)) (walk child)))))
      (walk node))
    (nreverse result)))

(defun c99-callback-ref-text (node)
  "The C99 static trampoline function name for a (callback-ref cb-name fn-name) node."
  (let* ((kids (ir-children node))
         (cb-name (ir-symbol-name (second kids)))
         (fn-name (ir-symbol-name (third kids))))
    (if (and cb-name fn-name)
        (c99-callback-trampoline-name cb-name fn-name)
        (progn
          (c99-fail (ir-span node) "a malformed callback-ref")
          "NULL"))))

(defun c99-callback-trampoline-decl-lines ()
  "Forward declarations for static C99 callback trampolines so function bodies can take
   their address under strict ISO C99."
  (let ((lines '()))
    (dolist (entry *c99-callback-trampolines*)
      (destructuring-bind (cb-name fn-name tramp-name) entry
        (declare (ignore fn-name))
        (let ((cb (c99-callback-record cb-name)))
          (when cb
            (destructuring-bind (name params ret effects symbol) cb
              (declare (ignore name effects symbol))
              (let* ((sret-p (and *c99-types* (ir-c-abi-struct-p ret *c99-types*)))
                     (rendered-params
                       (mapcar (lambda (param)
                                 (format nil "~A ~A"
                                         (or (c99-type-name (cdr param)) "int32_t")
                                         (c99-variable (car param))))
                               params))
                     (all-params (if sret-p
                                     (cons "int32_t _drg_sret" rendered-params)
                                     rendered-params))
                     (param-text (if all-params
                                     (format nil "~{~A~^, ~}" all-params)
                                     "void"))
                     (ret-text (if sret-p
                                   "void"
                                   (or (c99-type-name ret) "void"))))
                (push (format nil "DRG_MAYBE_UNUSED static ~A ~A(~A);"
                              ret-text tramp-name param-text)
                      lines)))))))
    (nreverse lines)))

(defun c99-callback-trampoline-lines ()
  "The static C99 trampoline definitions for every referenced (callback-ref ...)."
  (let ((lines '()))
    (dolist (entry *c99-callback-trampolines*)
      (destructuring-bind (cb-name fn-name tramp-name) entry
        (let ((cb (c99-callback-record cb-name)))
          (when cb
            (destructuring-bind (name params ret effects symbol) cb
              (declare (ignore name effects symbol))
              (let* ((sret-p (and *c99-types* (ir-c-abi-struct-p ret *c99-types*)))
                     (rendered-params
                       (mapcar (lambda (param)
                                 (format nil "~A ~A"
                                         (or (c99-type-name (cdr param)) "int32_t")
                                         (c99-variable (car param))))
                               params))
                     (arg-names (mapcar (lambda (param) (c99-variable (car param))) params))
                     (all-params (if sret-p
                                     (cons "int32_t _drg_sret" rendered-params)
                                     rendered-params))
                     (all-args (if sret-p (cons "_drg_sret" arg-names) arg-names))
                     (param-text (if all-params
                                     (format nil "~{~A~^, ~}" all-params)
                                     "void"))
                     (ret-text (if sret-p
                                   "void"
                                   (or (c99-type-name ret) "void")))
                     (call-text (format nil "~A(~{~A~^, ~})"
                                        (c99-function-id fn-name)
                                        all-args)))
                (push (format nil "DRG_MAYBE_UNUSED static ~A ~A(~A) {" ret-text tramp-name param-text) lines)
                (if (string= ret-text "void")
                    (push (format nil "  ~A;" call-text) lines)
                    (push (format nil "  return ~A;" call-text) lines))
                (push "}" lines)))))))
    (nreverse lines)))

(defun c99-collect-types (members)
  "An alist of struct type name to its ((field-name . field-type) ...) field alist.
   The layout of each one is recomputed by the shared ir-struct-layout helper of the
   checker, so the byte offset an emitted access reaches is the one docs/ABI.md
   section 4.1 fixes and never a number read back out of the source."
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

(defun c99-collect-enums (members)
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

(defun c99-collect-arrays (members)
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

(defun c99-collect-functions (members)
  "The c99-function records of a module, in declaration order."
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
               (params (if params-node (c99-parse-bindings params-node) '()))
               (locals (if locals-node (c99-parse-bindings locals-node) '()))
               (ret (if ret-node
                        (or (c99-type-text (second (ir-children ret-node))) "unit")
                        "unit"))
               (body (if body-node (rest (ir-children body-node)) '())))
          (when name
            (push (make-c99-function :name name
                                     :node fn-node
                                     :params params
                                     :locals locals
                                     :return-type ret
                                     :body-nodes body)
                  result)))))
    (nreverse result)))

(defun c99-collect-fn-refs (node functions &optional vtables)
  "An alist of function name to its function reference table slot for the module NODE.
   Every function of FUNCTIONS that some (fn-ref name) node of the module mentions, or
   that appears as a vtable wrapper in VTABLES (issue #174), takes one slot numbered
   from zero in declaration order, exactly like the WebAssembly table slots of issue #70,
   so the two backends assign the same reference numbers."
  (let ((referenced '())
        (result '())
        (slot 0))
    (labels ((walk (item)
               (cond
                 ((null item) nil)
                 ((not (ast-node-p item)) nil)
                 ((ir-node-list-p item)
                  (when (equal "fn-ref" (ir-head item))
                    (let ((name (ir-symbol-name (second (ir-children item)))))
                      (when name (push name referenced))))
                  (dolist (child (ir-children item)) (walk child))))))
      (walk node))
    (dolist (vt vtables)
      (dolist (wname (sixth vt))
        (when wname (push wname referenced))))
    (setf referenced (nreverse referenced))
    (dolist (fn functions)
      (let ((name (c99-function-name fn)))
        (when (member name referenced :test #'string=)
          (push (cons name slot) result)
          (setf slot (1+ slot)))))
    (nreverse result)))

(defun c99-build-dispatch-groups (table functions)
  "The dispatch records of issue #70 for the function reference table TABLE.
   One group is built per distinct indirect call signature, in first use order, so the
   emitted typedefs and dispatch functions are a deterministic function of the module."
  (let ((groups '())
        (index 0))
    (dolist (entry table)
      (let* ((fn (find (car entry) functions :key #'c99-function-name :test #'string=))
             (key (and fn (list (mapcar #'cdr (c99-function-params fn))
                                (c99-function-return-type fn))))
             (existing (and key (find key groups :key #'second :test #'equal))))
        (when fn
          (if existing
              (setf (third existing)
                    (append (third existing) (list (cons (cdr entry) fn))))
              (progn
                (push (list index key (list (cons (cdr entry) fn))) groups)
                (setf index (1+ index)))))))
    (nreverse groups)))

(defun c99-dispatch-lines ()
  "The C99 typedefs and dispatch functions of the function reference tables of issue #70.
   A call through a slot that holds no function of the matching signature reaches the
   default arm, which traps through drg_trap exactly like the WebAssembly trap."
  (let ((lines '()))
    (when *c99-dispatch-groups*
      (push "/* Function reference dispatch tables of issue #70. */" lines))
    (dolist (group *c99-dispatch-groups*)
      (let* ((index (first group))
             (key (second group))
             (params (first key))
             (ret (second key))
             (entries (third group))
             (cparams (mapcar (lambda (type) (or (c99-type-name type) "int32_t")) params))
             (cret (or (c99-type-name ret) "int32_t"))
             (args (loop for i from 0 below (length params)
                         collect (format nil "a~D" i))))
        (push (format nil "typedef ~A (*drg_fnty_~D)(~A);"
                      cret index
                      (if cparams (format nil "~{~A~^, ~}" cparams) "void"))
              lines)
        (push (format nil "DRG_MAYBE_UNUSED static ~A drg_fnty_~D_apply(int32_t slot~{~A~}) {"
                      cret index
                      (mapcar (lambda (type arg)
                                (format nil ", ~A ~A"
                                        (or (c99-type-name type) "int32_t") arg))
                              params args))
              lines)
        (push "  switch (slot) {" lines)
        (dolist (entry entries)
          (let ((call (format nil "~A(~{~A~^, ~})"
                              (c99-function-id (c99-function-name (cdr entry)))
                              args)))
            (if (string= ret "unit")
                (push (format nil "    case ~D: ~A; return;" (car entry) call) lines)
                (push (format nil "    case ~D: return ~A;" (car entry) call) lines))))
        (push "    default:" lines)
        (push "      drg_trap(\"call-indirect: invalid function reference\");" lines)
        (push (if (string= ret "unit") "      return;" "      return 0;") lines)
        (push "  }" lines)
        (push "}" lines)))
    (nreverse lines)))

(defun c99-let-binding-nodes (node)
  "The binding nodes of one let or const form."
  (let ((rest (rest (ir-children node))))
    (cond
      ((null rest) '())
      ((ir-node-list-p (first rest)) (ir-children (first rest)))
      (t (list node)))))

(defun c99-binding-parts (node)
  "The (values name type-text) of one let or const binding form."
  (let* ((kids (ir-children node))
         (rest (cond ((member (ir-head node) '("let" "const") :test #'string=) (rest kids))
                     (t kids)))
         (name (ir-symbol-name (first rest)))
         (tail (rest rest))
         (type (and (= (length tail) 2) (c99-type-text (first tail)))))
    (values name type)))

(defun c99-collect-bindings (node acc)
  "Collect every let or const binding of node into the ordered alist acc."
  (cond
    ((null node) acc)
    ((not (ir-node-list-p node)) acc)
    (t
     (let ((new acc))
       (when (and (ir-head node)
                  (member (ir-head node) '("let" "const") :test #'string=))
         (dolist (binding (c99-let-binding-nodes node))
           (multiple-value-bind (name type) (c99-binding-parts binding)
             (when (and name (not (assoc name new :test #'string=)))
               (setf new (append new (list (cons name type))))))))
       (dolist (kid (ir-children node))
         (setf new (c99-collect-bindings kid new)))
       new))))

(defun c99-collect-body-bindings (nodes)
  "Collect every let or const binding of the instruction sequence nodes."
  (let ((acc '()))
    (dolist (node nodes)
      (setf acc (c99-collect-bindings node acc)))
    acc))

(defun c99-declared-type (fn name)
  "The declared type text of name when it is a parameter or a local of fn, or nil."
  (let ((entry (or (assoc name (c99-function-params fn) :test #'string=)
                   (assoc name (c99-function-locals fn) :test #'string=))))
    (and entry (cdr entry))))

(defun c99-declaration-list (fn)
  "The ordered (name . type-text) list of every variable fn declares.
   A unit binding carries no value, so it declares no variable: C99 cannot store a unit in
   one, and the side effects of its initializer become plain statements instead."
  (let ((result (copy-list (c99-function-params fn))))
    (dolist (local (c99-function-locals fn))
      (unless (assoc (car local) result :test #'string=)
        (setf result (append result (list local)))))
    (dolist (binding (c99-function-bindings fn))
      (unless (assoc (car binding) result :test #'string=)
        (setf result (append result (list binding)))))
    (remove-if (lambda (binding) (equal (cdr binding) "unit")) result)))

(defun c99-type-fail (fn label type-text)
  "Report the unsupported type of one parameter, local, or return value."
  (c99-diag "DRG-E4001" (ir-span (c99-function-node fn))
            :expected "a Core IR type the C99 backend can represent"
            :found type-text
            :message (format nil "The ~A type ~A of function ~A is not supported by the C99 backend."
                             label (or type-text "nothing") (c99-function-name fn))
            :repair-hint "use unit, bool, i32, u32, i64, u64, f32, or f64")
  nil)

(defun c99-check-function-types (fn)
  "Report DRG-E4001 for every type of fn outside the C99 subset."
  (dolist (binding (c99-function-params fn))
    (cond
      ;; C99 has no parameter that can hold a unit, so the backend reports it instead of
      ;; writing a parameter of type void.
      ((equal (cdr binding) "unit")
       (c99-diag "DRG-E4001" (ir-span (c99-function-node fn))
                 :expected "a C99 parameter type"
                 :found "unit"
                 :message (format nil "The parameter ~A of function ~A is declared unit."
                                  (car binding) (c99-function-name fn))
                 :repair-hint "use bool, i32, u32, i64, u64, f32, or f64"))
      ((not (c99-type-name (cdr binding)))
       (c99-type-fail fn "parameter" (cdr binding)))))
  (dolist (local (c99-function-locals fn))
    (unless (c99-type-name (cdr local))
      (c99-type-fail fn "local" (cdr local))))
  (unless (c99-type-name (c99-function-return-type fn))
    (c99-type-fail fn "return" (c99-function-return-type fn)))
  nil)

(defun c99-parameter-list (fn)
  "The C99 parameter list text of fn."
  (let ((parts '()))
    (dolist (param (c99-function-params fn))
      (push (format nil "~A ~A"
                    (or (c99-type-name (cdr param)) "int32_t")
                    (c99-variable (car param)))
            parts))
    (if parts
        (format nil "~{~A~^, ~}" (nreverse parts))
        "void")))

(defun c99-function-linkage (fn)
  "The linkage text of the declaration and the definition of fn. A function the c-lib
  target exports carries DRG_EXPORT, so the C symbol of docs/BINDGEN.md section 4.3 is
  one a C or C++ caller links against, and every other function stays module private."
  (if (member (c99-function-name fn) *c99-exported-functions* :test #'string=)
      "DRG_EXPORT"
      "DRG_MAYBE_UNUSED static"))

(defun c99-function-signature (fn)
  "The C99 signature text of fn without a trailing semicolon."
  (format nil "~A ~A ~A(~A)"
          (c99-function-linkage fn)
          (or (c99-type-name (c99-function-return-type fn)) "int32_t")
          (c99-function-id (c99-function-name fn))
          (c99-parameter-list fn)))

(defun c99-param-declared-p (fn name)
  "True when name is already a parameter of fn."
  (and (assoc name (c99-function-params fn) :test #'string=) t))

(defun c99-function-body-lines (fn)
  "The C99 body lines of one function record, without the enclosing braces."
  (let ((lines '())
        (declarations (c99-declaration-list fn))
        (*c99-temp-index* 0)
        (*c99-local-types* (append (c99-function-params fn)
                                   (c99-function-locals fn)))
        (*c99-current-return* (c99-function-return-type fn)))
    (multiple-value-bind (frame-size offsets)
        (ir-stack-frame-layout (c99-function-body-nodes fn) *c99-types* *c99-arrays*)
      (setf *c99-stack-frame-size* frame-size)
      (setf *c99-stack-offsets* offsets))
    (when *c99-data-blob*
      (push "  drg_data_init();" lines))
    (when (> *c99-stack-frame-size* 0)
      (push (format nil "  drg_stack_enter(~D);" *c99-stack-frame-size*) lines))
    (dolist (binding declarations)
      (unless (c99-param-declared-p fn (car binding))
        (push (format nil "  ~A ~A = 0;"
                      (or (c99-type-name (cdr binding)) "int32_t")
                      (c99-variable (car binding)))
              lines)))
    (dolist (binding declarations)
      (push (format nil "  (void)~A;" (c99-variable (car binding))) lines))
    (when *c99-thread-entries*
      (push "  drg_thread_set_dispatch(drg_thread_dispatch);" lines))
    (dolist (line (c99-body-lines (c99-function-body-nodes fn) 1))
      (push line lines))
    (when (> *c99-stack-frame-size* 0)
      (push (format nil "  drg_stack_leave(~D);" *c99-stack-frame-size*) lines))
    (push (if (string= (c99-function-return-type fn) "unit")
              "  return;"
              "  return 0;")
          lines)
    (nreverse lines)))

(defun c99-data-lines (blob)
  "The C99 declarations of the static data region of issue #67 and its idempotent init
   helper. The helper copies the blob to byte offset 8 of drg_mem and raises the bump
   heap base above the region, so an arena allocation can never overwrite static data."
  (let ((lines '())
        (n (length blob))
        (hex '()))
    (loop for i from 0 below n
          do (push (format nil "0x~2,'0x" (aref blob i)) hex))
    (push "/* Deterministic static data region of issue #67, placed at byte offset 8. */" lines)
    (push (format nil "static const uint8_t drg_data_blob[~D] = { ~{~A~^, ~} };"
                  n (nreverse hex))
          lines)
    (push "static int drg_data_ready = 0;" lines)
    (push "DRG_MAYBE_UNUSED static void drg_data_init(void) {" lines)
    (push "  if (!drg_data_ready) {" lines)
    (push (format nil "    memcpy(&drg_mem[8], drg_data_blob, (size_t)~D);" n) lines)
    (push (format nil "    drg_heap_base = ~Du;" (+ 8 n)) lines)
    (push (format nil "    drg_heap_ptr = ~Du;" (+ 8 n)) lines)
    (push "    drg_data_ready = 1;" lines)
    (push "  }" lines)
    (push "}" lines)
    (nreverse lines)))

(defun c99-global-lines (globals)
  "The C99 declarations of the module level globals of issue #89.
   An immutable def-const is a static const variable and a mutable def-global is a plain
   static one, so the only code that can write a mutable global is the global-set the
   checker gated on the alloc effect. DRG_MAYBE_UNUSED keeps a module that declares a
   constant it never reads clean under -Wall -Wextra -Werror."
  (let ((lines '()))
    (push "/* Module level constants and globals of issue #89. */" lines)
    (dolist (entry globals)
      (push (format nil "DRG_MAYBE_UNUSED static ~A~A ~A = ~A;"
                    (if (c99-global-mutable entry) "" "const ")
                    (c99-type-name (c99-global-type entry))
                    (c99-global-id (c99-global-name entry))
                    (c99-expression (c99-global-value entry)))
            lines))
    (nreverse lines)))

(defparameter *c99-default-max-mem-pages* 16
  "The page ceiling include/drogen_rt.h declares when DRG_MEM_MAX_PAGES is not defined
  before it, sixteen pages or one MiB. It is the same default the WebAssembly Memory
  section declares, so both backends refuse the same growth requests.")

(defun c99-module-text (functions data-blob globals &optional (max-mem-pages *c99-default-max-mem-pages*)
                                                       externs callbacks)
  "The deterministic C99 translation unit of one lowered module.
   max-mem-pages is the page ceiling the runtime keeps unless it is the default one, which
   include/drogen_rt.h already carries, in which case no macro line is written and a unit
   built with the default stays byte identical."
  (let ((lines '()))
    (push "/* Generated by Drogen v0.1 (cleanroom C99 backend) */" lines)
    (push "" lines)
    (unless (= max-mem-pages *c99-default-max-mem-pages*)
      (push "/* Page ceiling requested with --max-mem; the header must be read after it. */"
            lines)
      (push "#undef DRG_MEM_MAX_PAGES" lines)
      (push (format nil "#define DRG_MEM_MAX_PAGES ~Du" max-mem-pages) lines))
    (when (and *c99-actor-used* *c99-actor-quantum*)
      (push (format nil "#define DRG_SCHED_QUANTUM_INIT ~Du" *c99-actor-quantum*) lines))
    (when (and *c99-actor-used* *c99-actor-seed*)
      (push (format nil "#define DRG_SCHED_SEED_INIT ~Du" *c99-actor-seed*) lines))
    (when (and *c99-actor-used* *c99-actor-trace*)
      (push "#define DRG_SCHED_TRACE_INIT 1" lines))
    (when (and *c99-actor-used* *c99-actor-max-fuel*)
      (push (format nil "#define DRG_SCHED_FUEL_INIT ~D" *c99-actor-max-fuel*) lines))
    (push "#include \"drogen_rt.h\"" lines)
    (push "" lines)
    (when callbacks
      (dolist (record callbacks)
        (push (c99-callback-typedef-line record) lines))
      (push "" lines))
    (when externs
      (dolist (record externs)
        (push (c99-extern-prototype record) lines))
      (push "" lines))
    (when data-blob
      (dolist (line (c99-data-lines data-blob))
        (push line lines))
      (push "" lines))
    (when globals
      (dolist (line (c99-global-lines globals))
        (push line lines))
      (push "" lines))
    (push "/* Forward declarations of every function of the module. */" lines)
    (dolist (fn functions)
      (push (format nil "~A;" (c99-function-signature fn)) lines))
    (when *c99-callback-trampolines*
      (dolist (line (c99-callback-trampoline-decl-lines))
        (push line lines)))
    (when *c99-thread-entries*
      (push "DRG_MAYBE_UNUSED static int32_t drg_thread_dispatch(int32_t entry, int32_t arg);" lines))
    (when *c99-actor-used*
      (push "DRG_MAYBE_UNUSED static int32_t drg_actor_dispatch(drg_actor_slot *act);" lines)
      (push "DRG_MAYBE_UNUSED static void drg_actor_bind_module(void);" lines)
      (push "DRG_MAYBE_UNUSED static int32_t drg_actor_spawn_mod(int32_t entry, int32_t cap, int32_t arg_ptr, int32_t res_ptr);" lines))
    (when *c99-dispatch-groups*
      (push "" lines)
      (dolist (line (c99-dispatch-lines))
        (push line lines)))
    (when *c99-closure-helpers*
      (push "" lines)
      (push "/* Closure environment constructors of issue #88. */" lines)
      (dolist (line (c99-closure-helper-lines-all))
        (push line lines)))
    (when *c99-dyn-make-used*
      (push "" lines)
      (push "/* Dynamic trait object constructor of issue #174. */" lines)
      (dolist (line (c99-dyn-make-helper-lines))
        (push line lines)))
    (dolist (fn functions)
      (push "" lines)
      (let ((debug-entry (and *c99-debug-lines*
                              (assoc (c99-function-name fn) *c99-debug-lines*
                                     :test #'string=))))
        (when debug-entry
          (push (format nil "#line ~D \"~A\"" (second debug-entry) (cddr debug-entry))
                lines)))
      (push (format nil "~A {" (c99-function-signature fn)) lines)
      (dolist (line (c99-function-lines fn))
        (push line lines))
      (push "}" lines))
    (when *c99-callback-trampolines*
      (push "" lines)
      (push "/* Static C callback trampolines (#182). */" lines)
      (dolist (line (c99-callback-trampoline-lines))
        (push line lines)))
    (when *c99-thread-entries*
      (push "" lines)
      (dolist (line (c99-thread-dispatch-lines *c99-thread-entries*))
        (push line lines)))
    (when *c99-actor-used*
      (push "" lines)
      (dolist (line (c99-actor-dispatch-lines *c99-actor-entries* functions))
        (push line lines)))
    (format nil "~{~A~%~}" (nreverse lines))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defvar *c99-actor-max-fuel* nil
  "Optional initial scheduler fuel budget for actor modules (#187).")

(defun emit-c99-module (node &key (max-mem-pages *c99-default-max-mem-pages*) max-fuel
                               exported actor-quantum actor-seed actor-trace debug-lines)
  "Emit the deterministic C99 source of one validated Core IR module node.
   Returns (values source diagnostics). source is nil when any diagnostic was recorded,
   so a failed emission never yields a partial translation unit. max-mem-pages is the page
   ceiling the emitted unit configures, sixteen pages unless --max-mem changes it. max-fuel
   meters the module with instrument-ir-fuel of issue #96 before emission, so a metered
   unit traps through drg_trap when its budget is spent; a NIL max-fuel emits the module
   exactly as it was handed in. exported is the list of function names the c-lib target
   of docs/BINDGEN.md section 4 links against, and nil keeps every function static.
   debug-lines is an optional alist of (fn-name line . posix-rel-path) for #line emission
   under --debug (#192); nil keeps default output byte-identical."
  (let ((*c99-exported-functions* exported)
        (*c99-debug-lines* debug-lines)
        (node (if max-fuel (instrument-ir-fuel node max-fuel) node))
        (*c99-diagnostics* nil)
        (*c99-functions* nil)
        (*c99-globals* nil)
        (*c99-externs* nil)
        (*c99-callbacks* nil)
        (*c99-callback-trampolines* nil)
        (*c99-types* nil)
        (*c99-arrays* nil)
        (*c99-enums* nil)
        (*c99-data-entries* nil)
        (*c99-data-blob* nil)
        (*c99-local-types* nil)
        (*c99-loop-context* nil)
        (*c99-fn-table* nil)
        (*c99-dispatch-groups* nil)
        (*c99-closure-helpers* nil)
        (*c99-dyn-traits* nil)
        (*c99-dyn-vtables* nil)
        (*c99-vtable-offsets* nil)
        (*c99-dyn-make-used* nil)
        (*c99-current-return* "unit")
        (*c99-thread-entries* nil)
        (*c99-actor-entries* nil)
        (*c99-actor-used* nil)
        (*c99-actor-quantum* actor-quantum)
        (*c99-actor-seed* actor-seed)
        (*c99-actor-trace* actor-trace)
        (*c99-actor-max-fuel* max-fuel)
        (*c99-actor-step-mode* nil)
        (*c99-active-locks* nil))
    (multiple-value-bind (ok check-diagnostics) (check-ir-module node)
      (unless ok
        (return-from emit-c99-module (values nil check-diagnostics))))
    (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
           (functions (c99-collect-functions members)))
      (setf *c99-functions* functions)
      (setf *c99-actor-entries* (c99-collect-actor-entries members))
      (setf *c99-actor-used* (or (not (null *c99-actor-entries*))
                                 (c99-node-references-actor-p (ir-member members "fns"))))
      (setf *c99-thread-entries* (c99-collect-thread-entries members))
      (setf *c99-dyn-traits* (ir-collect-traits-from-module node))
      (setf *c99-dyn-vtables* (ir-collect-vtables-from-module node))
      (setf *c99-fn-table* (c99-collect-fn-refs node functions *c99-dyn-vtables*))
      (setf *c99-dispatch-groups* (c99-build-dispatch-groups *c99-fn-table* functions))
      (setf *c99-globals* (c99-collect-globals members))
      (setf *c99-externs* (c99-collect-externs members))
      (setf *c99-callbacks* (c99-collect-callbacks members))
      (setf *c99-callback-trampolines* (c99-collect-callback-refs node))
      (setf *c99-types* (c99-collect-types members))
      (setf *c99-arrays* (c99-collect-arrays members))
      (setf *c99-enums* (c99-collect-enums members))
      (let* ((fns-node (ir-member members "fns"))
             (literals (if fns-node (ir-collect-data-literals fns-node) '())))
        (multiple-value-bind (entries blob heap-base vtable-offsets)
            (ir-data-layout literals *c99-dyn-vtables* *c99-fn-table*)
          (declare (ignore heap-base))
          (setf *c99-data-entries* entries)
          (setf *c99-vtable-offsets* vtable-offsets)
          (setf *c99-data-blob* (if (plusp (length blob)) blob nil))))
      (dolist (fn functions)
        (c99-check-function-types fn)
        (setf (c99-function-bindings fn)
              (c99-collect-body-bindings (c99-function-body-nodes fn)))
        (dolist (binding (c99-function-bindings fn))
          (unless (or (c99-type-name (cdr binding))
                      (c99-type-name (c99-declared-type fn (car binding))))
            (c99-fail (ir-span (c99-function-node fn))
                      (format nil "the untyped let binding ~A" (car binding)))))
        (setf (c99-function-lines fn) (c99-function-body-lines fn)))
      (if *c99-diagnostics*
          (values nil (ir-sort-diagnostics *c99-diagnostics*))
          (values (c99-module-text functions *c99-data-blob*
                                    (mapcar #'cdr *c99-globals*)
                                    max-mem-pages
                                    (mapcar #'cdr *c99-externs*)
                                    (mapcar #'cdr *c99-callbacks*))
                  nil)))))

(defun emit-c99-source (source &key (file "<input>") (max-mem-pages
                                                   *c99-default-max-mem-pages*)
                                  max-fuel actor-quantum actor-seed actor-trace debug-lines)
  "Read, validate, and emit C99 source for Core IR source text.
   Returns (values text diagnostics). max-mem-pages is the page ceiling the emitted unit
   configures, and max-fuel meters the module as emit-c99-module does."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (cond
      (reader-diagnostics (values nil reader-diagnostics))
      ((/= (length nodes) 1)
       (values nil
               (list (make-diagnostic
                      :severity :error
                      :code "DRG-E4001"
                      :stage "backend-native"
                      :expected "exactly one ir-module form"
                      :found (format nil "~D top level forms" (length nodes))
                      :message "The C99 backend emits exactly one ir-module per source unit."
                      :repair-hint "write exactly one ir-module in the source text"))))
      (t (emit-c99-module (first nodes) :max-mem-pages max-mem-pages
                                        :max-fuel max-fuel
                                        :actor-quantum actor-quantum
                                        :actor-seed actor-seed
                                        :actor-trace actor-trace
                                        :debug-lines debug-lines)))))

(defun write-c99-file (c-source path)
  "Write the C99 text c-source to path as a UTF-8 file and return path."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string c-source stream))
  path)
