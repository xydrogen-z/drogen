;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Cleanroom Machine IR, deterministic linear-scan register allocation, frame layout,
;;; and text dumper for the direct native machine-code backend (issue #191,
;;; docs/NATIVE_CODEGEN.md stages S1, S3, S4).
;;;
;;; Zero external dependencies, zero FFI, zero host clock/path/hash-order consultation.
;;; Every virtual register, block label, interval tie-break, physical register choice,
;;; and frame offset is a pure function of the validated Core IR module.

;;; -------------------------------------------------------------------------------------
;;; Diagnostics
;;; -------------------------------------------------------------------------------------

(defvar *native-diagnostics* nil
  "Diagnostics accumulated during the current direct native compilation run.")

(defun native-diag (code span &key expected found message repair-hint)
  "Record one structured backend-native diagnostic and return nil."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "backend-native"
                         :span span
                         :expected expected
                         :found found
                         :message (or message "")
                         :repair-hint repair-hint)
        *native-diagnostics*)
  nil)

(defun native-fail (span what &optional repair-hint)
  "Report DRG-E4001 for an IR construct the direct native backend cannot lower."
  (native-diag "DRG-E4001" span
               :expected "a Core IR construct supported by the direct native backend"
               :found what
               :message (format nil "~A is not supported by the direct native backend." what)
               :repair-hint (or repair-hint
                                "use --target c for features not yet lowered by the direct native backend"))
  nil)

(defun native-determinism-fail (span message)
  "Report DRG-E4003 for a determinism or self-reader verification failure."
  (native-diag "DRG-E4003" span
               :expected "byte-identical and structurally verified native output"
               :found message
               :message message
               :repair-hint "ensure all lowering, regalloc, and object-writing passes are pure functions of the IR")
  nil)

;;; -------------------------------------------------------------------------------------
;;; Data structures
;;; -------------------------------------------------------------------------------------

(defstruct mir-module
  (name "" :type string)
  (triple "x86_64-unknown-linux-gnu" :type string)
  (container "elf64" :type string)
  (functions '())
  (globals '())
  (types '())
  (arrays '())
  (enums '())
  (data-entries '())
  (data-blob nil)
  (fn-table '())
  (dispatch-groups '())
  (fuel-global nil))

(defstruct mir-global
  (name "" :type string)
  (symbol-name "" :type string)
  (type "i32" :type string)
  (mutable nil)
  (init-bits 0 :type integer)
  (init-width 32 :type integer)
  (fuel-p nil))

(defstruct mir-inst
  (id 0 :type integer)
  (opcode :nop :type symbol)
  (width 0 :type integer)
  (signedness nil)
  (dst nil)
  (operands '())
  (effects '())
  (span nil)
  (meta '()))

(defstruct mir-block
  (id 0 :type integer)
  (name "" :type string)
  (instructions '()))

(defstruct mir-interval
  (vreg 0 :type integer)
  (reg-class :int :type symbol)
  (width 32 :type integer)
  (start 0 :type integer)
  (end 0 :type integer)
  (crosses-call-p nil)
  (assignment nil))

(defstruct mir-frame-layout
  (incoming-stack-bytes 0 :type integer)
  (callee-saved '())
  (spill-count 0 :type integer)
  (spill-offsets '())
  (body-bytes 0 :type integer)
  (total-stack-bytes 0 :type integer)
  (stack-align 16 :type integer))

(defstruct mir-fn
  (name "" :type string)
  (symbol-name "" :type string)
  (node nil)
  (params '())
  (param-vregs '())
  (locals '())
  (return-type "unit" :type string)
  (return-class :unit :type symbol)
  (blocks '())
  (next-vreg 0 :type integer)
  (next-block 0 :type integer)
  (next-inst 0 :type integer)
  (vreg-types '())
  (vreg-classes '())
  (intervals '())
  (regalloc '())
  (frame nil)
  (loop-ranges '())
  (epilogue-label 0 :type integer)
  (span nil))

;;; -------------------------------------------------------------------------------------
;;; Types and exact IEEE-754 bit encoding (pure ANSI Common Lisp)
;;; -------------------------------------------------------------------------------------

(defun mir-type-text (node)
  "Canonical Core IR type string for NODE, or nil."
  (or (ir-canonical-type node) (ir-symbol-name node)))

(defun mir-type-supported-p (type-text)
  "True when TYPE-TEXT is representable in a single v0.1 direct native machine word."
  (cond
    ((null type-text) nil)
    ((member type-text '("unit" "bool" "i32" "u32" "i64" "u64" "f32" "f64" "str" "bytes")
             :test #'string=)
     t)
    ((not (null (ir-slice-element-type type-text))) t)
    ((not (null (nth-value 0 (ir-opt-res-parts type-text)))) t)
    ((ir-ownership-type-p type-text)
     (mir-type-supported-p (ir-ownership-inner-type type-text)))
    ((ir-ptr-type-p type-text) t)
    ((nth-value 3 (ir-fn-type-parts type-text)) t)
    ((ir-dyn-type-p type-text) t)
    (t nil)))

(defun mir-type-class (type-text)
  "Machine register class of TYPE-TEXT: :unit, :float, or :int."
  (cond
    ((null type-text) nil)
    ((ir-ownership-type-p type-text)
     (mir-type-class (ir-ownership-inner-type type-text)))
    ((string= type-text "unit") :unit)
    ((member type-text '("f32" "f64") :test #'string=) :float)
    ((mir-type-supported-p type-text) :int)
    (t nil)))

(defun mir-type-width (type-text)
  "Bit width of TYPE-TEXT in machine registers."
  (cond
    ((null type-text) 0)
    ((ir-ownership-type-p type-text)
     (mir-type-width (ir-ownership-inner-type type-text)))
    ((string= type-text "unit") 0)
    ((member type-text '("i64" "u64" "f64") :test #'string=) 64)
    (t 32)))

(defun mir-wrap-bits (value bits)
  "Unsigned BITS-wide bit pattern of integer VALUE."
  (ldb (byte bits 0) value))

(defun mir-wrap-signed (value bits)
  "Two's complement signed value of VALUE in BITS bits."
  (let* ((modulus (ash 1 bits))
         (wrapped (mod value modulus)))
    (if (>= wrapped (ash 1 (1- bits)))
        (- wrapped modulus)
        wrapped)))

(defun mir-ieee-bits (value exp-bits mant-bits)
  "Pure portable ANSI CL encoding of real VALUE into IEEE-754 bit pattern."
  (let* ((bias (1- (ash 1 (1- exp-bits))))
         (max-exp (1- (ash 1 exp-bits)))
         (min-normal-exp (- 1 bias))
         (sign-pos (+ exp-bits mant-bits))
         (sign (if (and (floatp value) (< (float-sign value 1.0d0) 0.0d0)) 1 0)))
    (cond
      ((zerop value)
       (ash sign sign-pos))
      (t
       (multiple-value-bind (sig exp s) (integer-decode-float (abs (float value 1.0d0)))
         (declare (ignore s))
         (let* ((sig-len (integer-length sig))
                (unbiased (+ exp (1- sig-len))))
           (cond
             ((> unbiased bias)
              ;; Infinity
              (logior (ash sign sign-pos) (ash max-exp mant-bits)))
             ((>= unbiased min-normal-exp)
              ;; Normalized number: round significand to (1 + mant-bits) bits
              (let* ((shift (- sig-len (1+ mant-bits)))
                     (rounded (if (<= shift 0)
                                  (ash sig (- shift))
                                  (let* ((q (ash sig (- shift)))
                                         (rem-mask (1- (ash 1 shift)))
                                         (rem (logand sig rem-mask))
                                         (half (ash 1 (1- shift))))
                                    (if (or (> rem half)
                                            (and (= rem half) (oddp q)))
                                        (1+ q)
                                        q))))
                     (carry (>= (integer-length rounded) (+ 2 mant-bits)))
                     (final-exp (+ unbiased (if carry 1 0)))
                     (final-sig (if carry (ash rounded -1) rounded)))
                (if (> final-exp bias)
                    (logior (ash sign sign-pos) (ash max-exp mant-bits))
                    (logior (ash sign sign-pos)
                            (ash (+ final-exp bias) mant-bits)
                            (logand final-sig (1- (ash 1 mant-bits)))))))
             (t
              ;; Subnormal or underflow to zero
              (let* ((target-exp (- min-normal-exp mant-bits))
                     (shift (- target-exp exp)))
                (cond
                  ((<= shift 0)
                   (logior (ash sign sign-pos)
                           (ash sig (- shift))))
                  ((> shift (1+ sig-len))
                   (ash sign sign-pos))
                  (t
                   (let* ((q (ash sig (- shift)))
                          (rem-mask (1- (ash 1 shift)))
                          (rem (logand sig rem-mask))
                          (half (ash 1 (1- shift)))
                          (rounded (if (or (> rem half)
                                           (and (= rem half) (oddp q)))
                                       (1+ q)
                                       q)))
                     (logior (ash sign sign-pos) rounded)))))))))))))

(defun mir-parse-float-bits (raw type-text)
  "Parse raw decimal float string RAW into exact IEEE-754 integer bits for TYPE-TEXT."
  (when (stringp raw)
    (let* ((clean (substitute #\d #\e (substitute #\d #\E raw)))
           (parsed (let ((*read-default-float-format* 'double-float))
                     (ignore-errors (read-from-string clean)))))
      (when (realp parsed)
        (if (string= type-text "f32")
            (let ((f (coerce parsed 'single-float)))
              (mir-ieee-bits f 8 23))
            (let ((d (coerce parsed 'double-float)))
              (mir-ieee-bits d 11 52)))))))

(defun mir-global-symbol (name)
  "Deterministic object symbol name for a module global NAME."
  (if (and *fuel-global-name* (string= name *fuel-global-name*))
      "__drg_fuel"
      (format nil "drg_g_~A" (c99-safe-name name))))

;;; -------------------------------------------------------------------------------------
;;; Machine IR builder state and helpers
;;; -------------------------------------------------------------------------------------

(defvar *mir-module* nil)
(defvar *mir-fn* nil)
(defvar *mir-block* nil)
(defvar *mir-blocks* nil)
(defvar *mir-env* nil
  "Alist mapping Core IR variable name to (:vreg n . type-text).")
(defvar *mir-loop-stack* nil
  "Stack of (label bindings-with-vregs start-inst-id) for enclosing loops.")

(defun mir-fresh-vreg (type-text)
  "Allocate a new virtual register numbered in instruction order."
  (let* ((v (mir-fn-next-vreg *mir-fn*))
         (cls (or (mir-type-class type-text) :int))
         (w (mir-type-width type-text)))
    (setf (mir-fn-next-vreg *mir-fn*) (1+ v))
    (push (cons v (or type-text "i32")) (mir-fn-vreg-types *mir-fn*))
    (push (cons v (cons cls (max 32 w))) (mir-fn-vreg-classes *mir-fn*))
    v))

(defun mir-new-block (name)
  "Create a new machine block numbered in creation order."
  (let* ((id (mir-fn-next-block *mir-fn*))
         (blk (make-mir-block :id id
                              :name (format nil "~A_~D" name id)
                              :instructions '())))
    (setf (mir-fn-next-block *mir-fn*) (1+ id))
    (push blk *mir-blocks*)
    blk))

(defun mir-switch-block (blk)
  "Make BLK the current insertion block."
  (setf *mir-block* blk))

(defun mir-block-terminated-p (blk)
  "True when BLK already ends with a control-transfer terminator instruction."
  (let ((last (first (mir-block-instructions blk))))
    (and last (member (mir-inst-opcode last) '(:jmp :ret :trap) :test #'eq))))

(defun mir-emit (opcode &key (width 0) signedness dst operands effects span meta)
  "Append one machine instruction to the current block and return it."
  (let* ((id (mir-fn-next-inst *mir-fn*))
         (inst (make-mir-inst :id id
                              :opcode opcode
                              :width width
                              :signedness signedness
                              :dst dst
                              :operands operands
                              :effects effects
                              :span span
                              :meta meta)))
    (setf (mir-fn-next-inst *mir-fn*) (1+ id))
    (push inst (mir-block-instructions *mir-block*))
    inst))

(defun mir-env-lookup (name)
  "Return (values vreg type-text) for local/param NAME, or nil."
  (let ((entry (assoc name *mir-env* :test #'string=)))
    (when entry
      (values (cadr entry) (cddr entry)))))

(defun mir-env-bind (name vreg type-text)
  "Push a lexical binding of NAME to VREG and TYPE-TEXT onto *mir-env*."
  (push (cons name (cons vreg type-text)) *mir-env*))

(defun mir-find-fn (name)
  "Find a mir-fn by Core IR name in *mir-module*."
  (find name (mir-module-functions *mir-module*) :key #'mir-fn-name :test #'string=))

(defun mir-find-global (name)
  "Find a mir-global by Core IR name in *mir-module*."
  (find name (mir-module-globals *mir-module*) :key #'mir-global-name :test #'string=))

;;; -------------------------------------------------------------------------------------
;;; Core IR -> Machine IR lowering (stage S1)
;;; -------------------------------------------------------------------------------------

(defun mir-emit-const-int (val type-text span)
  (let* ((w (if (member type-text '("i64" "u64") :test #'string=) 64 32))
         (v (mir-fresh-vreg type-text)))
    (mir-emit :const-int :width w :dst v
              :operands (list (list :imm-int (mir-wrap-bits val w) w))
              :span span)
    (values v type-text)))

(defun mir-emit-const-float (raw type-text span)
  (let* ((bits (mir-parse-float-bits raw type-text))
         (w (if (string= type-text "f64") 64 32))
         (tag (if (string= type-text "f64") :imm-f64 :imm-f32)))
    (if (null bits)
        (progn
          (native-fail span (format nil "malformed float literal ~S" raw))
          (values nil type-text))
        (let ((v (mir-fresh-vreg type-text)))
          (mir-emit :const-float :width w :dst v
                    :operands (list (list tag bits))
                    :span span)
          (values v type-text)))))

(defun mir-lower-binop (opcode left-node right-node span)
  "Lower one typed binary operator node, returning (values dst-vreg result-type)."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (when (or (null prefix) (null op))
      (native-fail span (format nil "operator ~A" opcode))
      (return-from mir-lower-binop (values nil nil)))
    (multiple-value-bind (lv lt) (mir-lower-expr left-node)
      (declare (ignore lt))
      (multiple-value-bind (rv rt) (mir-lower-expr right-node)
        (declare (ignore rt))
        (when (or (null lv) (null rv))
          (return-from mir-lower-binop (values nil nil)))
        (let* ((w (if (member prefix '("i64" "u64" "f64") :test #'string=) 64 32))
               (cmp-unsigned (c99-comparison-unsigned-p prefix op))
               (res-type nil)
               (mir-op nil)
               (signedness nil)
               (effects '()))
          (cond
            ((string= prefix "bool")
             (setf res-type "bool")
             (cond
               ((string= op "and") (setf mir-op :bool-and))
               ((string= op "or")  (setf mir-op :bool-or))
               ((string= op "xor") (setf mir-op :bool-xor))
               ((string= op "eq")  (setf mir-op :cmp-eq))
               ((string= op "ne")  (setf mir-op :cmp-ne))
               (t (native-fail span (format nil "bool operator ~A" opcode))
                  (return-from mir-lower-binop (values nil nil)))))
            ((member prefix '("f32" "f64") :test #'string=)
             (cond
               ((string= op "add") (setf mir-op :fadd res-type prefix))
               ((string= op "sub") (setf mir-op :fsub res-type prefix))
               ((string= op "mul") (setf mir-op :fmul res-type prefix))
               ((string= op "div") (setf mir-op :fdiv res-type prefix))
               ((string= op "eq")  (setf mir-op :fcmp-eq res-type "bool"))
               ((string= op "ne")  (setf mir-op :fcmp-ne res-type "bool"))
               ((string= op "lt")  (setf mir-op :fcmp-lt res-type "bool"))
               ((string= op "gt")  (setf mir-op :fcmp-gt res-type "bool"))
               ((string= op "le")  (setf mir-op :fcmp-le res-type "bool"))
               ((string= op "ge")  (setf mir-op :fcmp-ge res-type "bool"))
               (t (native-fail span (format nil "float operator ~A" opcode))
                  (return-from mir-lower-binop (values nil nil)))))
            ((member prefix '("i32" "u32" "i64" "u64") :test #'string=)
             (cond
               ((string= op "add") (setf mir-op :add res-type prefix))
               ((string= op "sub") (setf mir-op :sub res-type prefix))
               ((string= op "mul") (setf mir-op :mul res-type prefix))
               ((member op '("div" "div-s") :test #'string=)
                (setf mir-op :div-s res-type prefix signedness :signed effects '(:trap)))
               ((string= op "div-u")
                (setf mir-op :div-u res-type prefix signedness :unsigned effects '(:trap)))
               ((member op '("rem" "rem-s") :test #'string=)
                (setf mir-op :rem-s res-type prefix signedness :signed effects '(:trap)))
               ((string= op "rem-u")
                (setf mir-op :rem-u res-type prefix signedness :unsigned effects '(:trap)))
               ((string= op "and") (setf mir-op :and res-type prefix))
               ((string= op "or")  (setf mir-op :or res-type prefix))
               ((string= op "xor") (setf mir-op :xor res-type prefix))
               ((string= op "shl") (setf mir-op :shl res-type prefix))
               ((member op '("shr" "shr-s") :test #'string=)
                (setf mir-op :shr-s res-type prefix signedness :signed))
               ((string= op "shr-u")
                (setf mir-op :shr-u res-type prefix signedness :unsigned))
               ((string= op "eq") (setf mir-op :cmp-eq res-type "bool"))
               ((string= op "ne") (setf mir-op :cmp-ne res-type "bool"))
               ((member op '("lt" "lt-s" "lt-u") :test #'string=)
                (setf mir-op :cmp-lt res-type "bool"
                      signedness (if cmp-unsigned :unsigned :signed)))
               ((member op '("gt" "gt-s" "gt-u") :test #'string=)
                (setf mir-op :cmp-gt res-type "bool"
                      signedness (if cmp-unsigned :unsigned :signed)))
               ((member op '("le" "le-s" "le-u") :test #'string=)
                (setf mir-op :cmp-le res-type "bool"
                      signedness (if cmp-unsigned :unsigned :signed)))
               ((member op '("ge" "ge-s" "ge-u") :test #'string=)
                (setf mir-op :cmp-ge res-type "bool"
                      signedness (if cmp-unsigned :unsigned :signed)))
               (t (native-fail span (format nil "integer operator ~A" opcode))
                  (return-from mir-lower-binop (values nil nil)))))
            (t
             (native-fail span (format nil "operator ~A" opcode))
             (return-from mir-lower-binop (values nil nil))))
          (let ((dst (mir-fresh-vreg res-type)))
            (mir-emit mir-op :width w :signedness signedness :dst dst
                      :operands (list (list :vreg lv) (list :vreg rv))
                      :effects effects :span span)
            (values dst res-type)))))))

(defparameter *mir-conversion-table*
  '(("i32.to-i64-s"  :sext-32-64  64 :signed   "i64")
    ("i32.to-i64-u"  :zext-32-64  64 :unsigned "i64")
    ("u32.to-u64"    :zext-32-64  64 :unsigned "u64")
    ("i64.to-i32-wrap" :trunc-64-32 32 nil     "i32")
    ("u64.to-u32-wrap" :trunc-64-32 32 nil     "u32")
    ("i32.to-u32"    :bitcast-32  32 nil       "u32")
    ("u32.to-i32"    :bitcast-32  32 nil       "i32")
    ("i64.to-u64"    :bitcast-64  64 nil       "u64")
    ("u64.to-i64"    :bitcast-64  64 nil       "i64")
    ("i32.to-f32-s"  :i32-to-f32  32 :signed   "f32")
    ("i32.to-f64-s"  :i32-to-f64  64 :signed   "f64")
    ("i64.to-f32-s"  :i64-to-f32  32 :signed   "f32")
    ("i64.to-f64-s"  :i64-to-f64  64 :signed   "f64")
    ("f32.to-f64"    :f32-to-f64  64 nil       "f64")
    ("f64.to-f32"    :f64-to-f32  32 nil       "f32"))
  "Pure table of supported explicit numeric conversions for the direct native backend.")

(defun mir-lower-unop (opcode arg-node span)
  "Lower one typed unary operator or conversion node."
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (when (or (null prefix) (null op))
      (native-fail span (format nil "operator ~A" opcode))
      (return-from mir-lower-unop (values nil nil)))
    (multiple-value-bind (av at) (mir-lower-expr arg-node)
      (declare (ignore at))
      (when (null av)
        (return-from mir-lower-unop (values nil nil)))
      (let ((conv (assoc opcode *mir-conversion-table* :test #'string=)))
        (cond
          (conv
           (destructuring-bind (name mop width signedness res-type) conv
             (declare (ignore name))
             (let ((dst (mir-fresh-vreg res-type)))
               (mir-emit mop :width width :signedness signedness :dst dst
                         :operands (list (list :vreg av))
                         :span span)
               (values dst res-type))))
          ((and (member prefix '("i32" "u32" "i64" "u64") :test #'string=)
                (string= op "eqz"))
           (let ((dst (mir-fresh-vreg "bool"))
                 (w (if (member prefix '("i64" "u64") :test #'string=) 64 32)))
             (mir-emit :eqz :width w :dst dst
                       :operands (list (list :vreg av))
                       :span span)
             (values dst "bool")))
          ((and (string= prefix "bool") (string= op "not"))
           (let ((dst (mir-fresh-vreg "bool")))
             (mir-emit :eqz :width 32 :dst dst
                       :operands (list (list :vreg av))
                       :span span)
             (values dst "bool")))
          ((and (member prefix '("f32" "f64") :test #'string=) (string= op "neg"))
           (let ((dst (mir-fresh-vreg prefix))
                 (w (if (string= prefix "f64") 64 32)))
             (mir-emit :fneg :width w :dst dst
                       :operands (list (list :vreg av))
                       :span span)
             (values dst prefix)))
          ((and (member prefix '("f32" "f64") :test #'string=) (string= op "abs"))
           (let ((dst (mir-fresh-vreg prefix))
                 (w (if (string= prefix "f64") 64 32)))
             (mir-emit :fabs :width w :dst dst
                       :operands (list (list :vreg av))
                       :span span)
             (values dst prefix)))
          (t
           (native-fail span (format nil "unary operator or conversion ~A" opcode))
           (values nil nil)))))))

(defun mir-lower-mem-op (name args span)
  "Lower one linear memory primitive from *ir-memory-ops*."
  (let ((spec (ir-memory-op-spec name)))
    (when (null spec)
      (native-fail span (format nil "memory operation ~A" name))
      (return-from mir-lower-mem-op (values nil nil)))
    (let* ((store-p (ir-memory-op-store-p spec))
           (byte-width (ir-memory-op-byte-width spec))
           (val-type (ir-memory-op-value-type spec))
           (vclass (or (mir-type-class val-type) :int)))
      (if store-p
          (if (/= (length args) 2)
              (progn (native-fail span (format nil "~A arity" name))
                     (values nil nil))
              (multiple-value-bind (av at) (mir-lower-expr (first args))
                (declare (ignore at))
                (multiple-value-bind (vv vt) (mir-lower-expr (second args))
                  (declare (ignore vt))
                  (when (and av vv)
                    (mir-emit :mem-store :width (* byte-width 8)
                              :operands (list (list :vreg av) (list :vreg vv))
                              :effects '(:mem-write :trap)
                              :span span
                              :meta (list :byte-width byte-width :value-class vclass :op name)))
                  (values nil "unit"))))
          (if (/= (length args) 1)
              (progn (native-fail span (format nil "~A arity" name))
                     (values nil nil))
              (multiple-value-bind (av at) (mir-lower-expr (first args))
                (declare (ignore at))
                (if (null av)
                    (values nil nil)
                    (let ((dst (mir-fresh-vreg val-type)))
                      (mir-emit :mem-load :width (* byte-width 8) :dst dst
                                :operands (list (list :vreg av))
                                :effects '(:mem-read :trap)
                                :span span
                                :meta (list :byte-width byte-width :value-class vclass :op name))
                      (values dst val-type)))))))))

(defun mir-lower-field-access (node store-p)
  "Lower (field-get ptr Type field) or (field-set ptr Type field val)."
  (let* ((kids (ir-children node))
         (base-node (second kids))
         (type-node (third kids))
         (field-name (ir-symbol-name (fourth kids)))
         (val-node (fifth kids))
         (span (ir-span node)))
    (multiple-value-bind (ftype offset size)
        (ir-struct-field-info type-node field-name (mir-module-types *mir-module*))
      (declare (ignore size))
      (if (null ftype)
          (progn (native-fail span (format nil "struct field ~A" (or field-name "?")))
                 (values nil nil))
          (let* ((carrier (ir-field-carrier-type ftype))
                 (mem-spec (ir-field-memory-op ftype (if store-p :store :load)))
                 (mem-op (and mem-spec (first mem-spec))))
            (if (or (null carrier) (null mem-op))
                (progn (native-fail span (format nil "field type ~A" ftype))
                       (values nil nil))
                (multiple-value-bind (bv bt) (mir-lower-expr base-node)
                  (declare (ignore bt))
                  (if (null bv)
                      (values nil nil)
                      (let ((ov (mir-emit-const-int offset "i32" span))
                            (addr (mir-fresh-vreg "i32")))
                        (mir-emit :add :width 32 :dst addr
                                  :operands (list (list :vreg bv) (list :vreg ov))
                                  :span span)
                        (if store-p
                            (multiple-value-bind (vv vt) (mir-lower-expr val-node)
                              (declare (ignore vt))
                              (when vv
                                (mir-emit :mem-store :width (* (ir-memory-op-byte-width mem-spec) 8)
                                          :operands (list (list :vreg addr) (list :vreg vv))
                                          :effects '(:mem-write :trap)
                                          :span span
                                          :meta (list :byte-width (ir-memory-op-byte-width mem-spec)
                                                      :value-class (or (mir-type-class carrier) :int)
                                                      :op mem-op)))
                              (values nil "unit"))
                            (let ((dst (mir-fresh-vreg carrier)))
                              (mir-emit :mem-load :width (* (ir-memory-op-byte-width mem-spec) 8)
                                        :dst dst
                                        :operands (list (list :vreg addr))
                                        :effects '(:mem-read :trap)
                                        :span span
                                        :meta (list :byte-width (ir-memory-op-byte-width mem-spec)
                                                    :value-class (or (mir-type-class carrier) :int)
                                                    :op mem-op))
                              (values dst ftype))))))))))))

(defun mir-lower-array-access (node store-p)
  "Lower (array-get ptr Type idx) or (array-set ptr Type idx val) with bounds check."
  (let* ((kids (ir-children node))
         (base-node (second kids))
         (type-node (third kids))
         (idx-node (fourth kids))
         (val-node (fifth kids))
         (span (ir-span node)))
    (multiple-value-bind (elem-type length stride align total)
        (ir-array-info type-node (mir-module-arrays *mir-module*))
      (declare (ignore align total))
      (if (null elem-type)
          (progn (native-fail span "array access with unknown layout")
                 (values nil nil))
          (let* ((carrier (ir-field-carrier-type elem-type))
                 (mem-spec (ir-array-memory-op elem-type (if store-p :store :load)))
                 (mem-op (and mem-spec (first mem-spec))))
            (if (or (null carrier) (null mem-op))
                (progn (native-fail span (format nil "array element type ~A" elem-type))
                       (values nil nil))
                (multiple-value-bind (bv bt) (mir-lower-expr base-node)
                  (declare (ignore bt))
                  (multiple-value-bind (iv it) (mir-lower-expr idx-node)
                    (declare (ignore it))
                    (when (or (null bv) (null iv))
                      (return-from mir-lower-array-access (values nil nil)))
                    ;; Bounds check: unsigned(idx) >= length -> trap
                    (let ((lv (mir-emit-const-int length "i32" span))
                          (oob (mir-fresh-vreg "bool"))
                          (sv (mir-emit-const-int stride "i32" span))
                          (off (mir-fresh-vreg "i32"))
                          (addr (mir-fresh-vreg "i32")))
                      (mir-emit :cmp-ge :width 32 :signedness :unsigned :dst oob
                                :operands (list (list :vreg iv) (list :vreg lv))
                                :span span)
                      (mir-emit :trap-if-nz :width 32
                                :operands (list (list :vreg oob))
                                :effects '(:trap) :span span
                                :meta (list :reason "array index out of bounds"))
                      (mir-emit :mul :width 32 :dst off
                                :operands (list (list :vreg iv) (list :vreg sv))
                                :span span)
                      (mir-emit :add :width 32 :dst addr
                                :operands (list (list :vreg bv) (list :vreg off))
                                :span span)
                      (if store-p
                          (multiple-value-bind (vv vt) (mir-lower-expr val-node)
                            (declare (ignore vt))
                            (when vv
                              (mir-emit :mem-store :width (* (ir-memory-op-byte-width mem-spec) 8)
                                        :operands (list (list :vreg addr) (list :vreg vv))
                                        :effects '(:mem-write :trap)
                                        :span span
                                        :meta (list :byte-width (ir-memory-op-byte-width mem-spec)
                                                    :value-class (or (mir-type-class carrier) :int)
                                                    :op mem-op)))
                            (values nil "unit"))
                          (let ((dst (mir-fresh-vreg carrier)))
                            (mir-emit :mem-load :width (* (ir-memory-op-byte-width mem-spec) 8)
                                      :dst dst
                                      :operands (list (list :vreg addr))
                                      :effects '(:mem-read :trap)
                                      :span span
                                      :meta (list :byte-width (ir-memory-op-byte-width mem-spec)
                                                  :value-class (or (mir-type-class carrier) :int)
                                                  :op mem-op))
                            (values dst elem-type))))))))))))

(defun mir-lower-call-indirect (node)
  "Lower (call-indirect callee arg ...) through the module's deterministic dispatch table."
  (let* ((kids (ir-children node))
         (callee-node (second kids))
         (arg-nodes (cddr kids))
         (span (ir-span node))
         (callee-type (and callee-node (ir-symbol-name callee-node)
                           (nth-value 1 (mir-env-lookup (ir-symbol-name callee-node))))))
    (multiple-value-bind (params ret effects ok) (ir-fn-type-parts callee-type)
      (declare (ignore effects))
      (when (or (null ok) (ir-closure-type-p callee-type))
        (native-fail span "indirect call with unsupported or closure callee type")
        (return-from mir-lower-call-indirect (values nil nil)))
      (let* ((key (list params ret))
             (group (find key (mir-module-dispatch-groups *mir-module*)
                          :key #'second :test #'equal)))
        (when (null group)
          (native-fail span "indirect call signature with no dispatch table")
          (return-from mir-lower-call-indirect (values nil nil)))
        (multiple-value-bind (cv ct) (mir-lower-expr callee-node)
          (declare (ignore ct))
          (let ((arg-vregs '())
                (arg-types '()))
            (dolist (an arg-nodes)
              (multiple-value-bind (av at) (mir-lower-expr an)
                (push av arg-vregs)
                (push at arg-types)))
            (setf arg-vregs (nreverse arg-vregs)
                  arg-types (nreverse arg-types))
            (let* ((ret-class (mir-type-class ret))
                   (dst (unless (eq ret-class :unit) (mir-fresh-vreg ret))))
              (mir-emit :call-indirect :width (mir-type-width ret) :dst dst
                        :operands (cons (list :vreg cv)
                                        (mapcar (lambda (av) (list :vreg av)) arg-vregs))
                        :effects '(:call :trap)
                        :span span
                        :meta (list :dispatch-sym (format nil "drg_dispatch_~D" (first group))
                                    :arg-types arg-types
                                    :ret-type ret))
              (values dst ret))))))))

(defun mir-lower-call (node)
  "Lower (call name arg ...) to a direct call or memory builtin."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (args (cddr kids))
         (span (ir-span node)))
    (cond
      ((null name)
       (native-fail span "call without callee name")
       (values nil nil))
      ((ir-memory-op-spec name)
       (mir-lower-mem-op name args span))
      (t
       (let ((callee (mir-find-fn name)))
         (if (null callee)
             (progn
               (native-fail span (format nil "call target ~A (not a module function)" name))
               (values nil nil))
             (let ((arg-vregs '())
                   (arg-types '()))
               (dolist (an args)
                 (multiple-value-bind (av at) (mir-lower-expr an)
                   (push av arg-vregs)
                   (push at arg-types)))
               (setf arg-vregs (nreverse arg-vregs)
                     arg-types (nreverse arg-types))
               (let* ((ret (mir-fn-return-type callee))
                      (ret-class (mir-fn-return-class callee))
                      (dst (unless (eq ret-class :unit) (mir-fresh-vreg ret))))
                 (mir-emit :call :width (mir-type-width ret) :dst dst
                           :operands (cons (list :symbol (mir-fn-symbol-name callee))
                                           (mapcar (lambda (av) (list :vreg av)) arg-vregs))
                           :effects '(:call)
                           :span span
                           :meta (list :arg-types arg-types
                                       :ret-type ret
                                       :callee name))
                 (values dst ret)))))))))

(defun mir-lower-if (node value-p)
  "Lower (if cond then-arm else-arm) in statement or value position."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids))
         (span (ir-span node)))
    (when (or (null cond-node) (null then-node) (null else-node))
      (native-fail span "malformed if form")
      (return-from mir-lower-if (values nil nil)))
    (multiple-value-bind (cv ct) (mir-lower-expr cond-node)
      (declare (ignore ct))
      (when (null cv) (return-from mir-lower-if (values nil nil)))
      (let* ((then-blk (mir-new-block "then"))
             (else-blk (mir-new-block "else"))
             (join-blk (mir-new-block "join"))
             (result-vreg nil)
             (result-type nil))
        (mir-emit :br-zero :width 32
                  :operands (list (list :vreg cv) (list :label (mir-block-id else-blk)))
                  :span span)
        (mir-emit :jmp :operands (list (list :label (mir-block-id then-blk))) :span span)
        ;; Then arm
        (mir-switch-block then-blk)
        (multiple-value-bind (tv tt)
            (mir-lower-arm then-node value-p)
          (when (and value-p tv (not (mir-block-terminated-p *mir-block*))
                     (not (equal tt "unit")))
            (setf result-type tt)
            (setf result-vreg (mir-fresh-vreg tt))
            (mir-emit :mov :width (mir-type-width tt) :dst result-vreg
                      :operands (list (list :vreg tv)) :span span))
          (unless (mir-block-terminated-p *mir-block*)
            (mir-emit :jmp :operands (list (list :label (mir-block-id join-blk))) :span span)))
        ;; Else arm
        (mir-switch-block else-blk)
        (multiple-value-bind (ev et)
            (mir-lower-arm else-node value-p)
          (when (and value-p ev (not (mir-block-terminated-p *mir-block*))
                     (not (equal et "unit")))
            (when (null result-vreg)
              (setf result-type et)
              (setf result-vreg (mir-fresh-vreg et)))
            (mir-emit :mov :width (mir-type-width result-type) :dst result-vreg
                      :operands (list (list :vreg ev)) :span span))
          (unless (mir-block-terminated-p *mir-block*)
            (mir-emit :jmp :operands (list (list :label (mir-block-id join-blk))) :span span)))
        (mir-switch-block join-blk)
        (values result-vreg (or result-type "unit"))))))

(defun mir-lower-arm (node value-p)
  "Lower one (then ...) / (else ...) wrapper or bare arm."
  (let ((body (if (and (ir-node-list-p node)
                       (member (ir-head node) '("then" "else") :test #'string=))
                  (rest (ir-children node))
                  (list node))))
    (mir-lower-seq body value-p)))

(defun mir-lower-loop (node value-p)
  "Lower (loop [(var T init) ...] body ...)."
  (let* ((kids (ir-children node))
         (bindings-node (second kids))
         (body (cddr kids))
         (span (ir-span node)))
    (unless (ir-node-list-p bindings-node)
      (native-fail span "loop without binding header")
      (return-from mir-lower-loop (values nil nil)))
    (let ((saved-env *mir-env*)
          (loop-vars '()))
      (dolist (entry (ir-children bindings-node))
        (let* ((ek (ir-children entry))
               (name (ir-symbol-name (first ek)))
               (type (mir-type-text (second ek)))
               (init-node (third ek)))
          (when (or (null name) (null type) (null init-node) (string= type "unit"))
            (native-fail span "malformed loop binding")
            (return-from mir-lower-loop (values nil nil)))
          (multiple-value-bind (iv it) (mir-lower-expr init-node)
            (declare (ignore it))
            (let ((lv (mir-fresh-vreg type)))
              (when iv
                (mir-emit :mov :width (mir-type-width type) :dst lv
                          :operands (list (list :vreg iv)) :span span))
              (push (list name type lv) loop-vars)))))
      (setf loop-vars (nreverse loop-vars))
      (dolist (b loop-vars)
        (mir-env-bind (first b) (third b) (second b)))
      (let* ((head-blk (mir-new-block "loop"))
             (exit-blk (mir-new-block "loop_exit"))
             (start-id (mir-fn-next-inst *mir-fn*)))
        (mir-emit :jmp :operands (list (list :label (mir-block-id head-blk))) :span span)
        (mir-switch-block head-blk)
        (push (list (mir-block-id head-blk) loop-vars start-id) *mir-loop-stack*)
        (multiple-value-bind (rv rt) (mir-lower-seq body value-p)
          (pop *mir-loop-stack*)
          (let ((end-id (mir-fn-next-inst *mir-fn*)))
            (push (cons start-id end-id) (mir-fn-loop-ranges *mir-fn*)))
          (unless (mir-block-terminated-p *mir-block*)
            (mir-emit :jmp :operands (list (list :label (mir-block-id exit-blk))) :span span))
          (mir-switch-block exit-blk)
          (setf *mir-env* saved-env)
          (values rv rt))))))

(defun mir-lower-recur (node)
  "Lower (recur arg ...) with non-aliasing simultaneous temporary updates."
  (let* ((args (rest (ir-children node)))
         (span (ir-span node))
         (ctx (first *mir-loop-stack*)))
    (when (null ctx)
      (native-fail span "recur outside loop")
      (return-from mir-lower-recur (values nil nil)))
    (destructuring-bind (head-label loop-vars start-id) ctx
      (declare (ignore start-id))
      (when (/= (length args) (length loop-vars))
        (native-fail span "recur argument count mismatch")
        (return-from mir-lower-recur (values nil nil)))
      ;; Evaluate all new values into fresh temporaries first so updates never alias.
      (let ((temps '()))
        (dolist (pair (mapcar #'cons args loop-vars))
          (let* ((arg-node (car pair))
                 (lv-entry (cdr pair))
                 (type (second lv-entry)))
            (multiple-value-bind (av at) (mir-lower-expr arg-node)
              (declare (ignore at))
              (let ((tmp (mir-fresh-vreg type)))
                (when av
                  (mir-emit :mov :width (mir-type-width type) :dst tmp
                            :operands (list (list :vreg av)) :span span))
                (push (cons (third lv-entry) (cons tmp type)) temps)))))
        (dolist (assign (nreverse temps))
          (let ((dst (car assign))
                (tmp (cadr assign))
                (type (cddr assign)))
            (mir-emit :mov :width (mir-type-width type) :dst dst
                      :operands (list (list :vreg tmp)) :span span)))
        (mir-emit :jmp :operands (list (list :label head-label)) :span span)
        (values nil "unit")))))

(defun mir-lower-let (node value-p)
  "Lower (let name type expr) or (let [(name type expr) ...] body ...)."
  (let ((rest (rest (ir-children node)))
        (span (ir-span node)))
    (cond
      ((null rest)
       (native-fail span "empty let form")
       (values nil nil))
      ((ir-node-list-p (first rest))
       (let ((saved-env *mir-env*))
         (dolist (binding (ir-children (first rest)))
           (let* ((bk (ir-children binding))
                  (name (ir-symbol-name (first bk)))
                  (type (mir-type-text (second bk)))
                  (val-node (third bk)))
             (multiple-value-bind (vv vt) (mir-lower-expr val-node)
               (let ((eff-type (or type vt)))
                 (cond
                   ((string= eff-type "unit") nil)
                   ((and name vv)
                    (let ((slot (mir-fresh-vreg eff-type)))
                      (mir-emit :mov :width (mir-type-width eff-type) :dst slot
                                :operands (list (list :vreg vv)) :span (ir-span binding))
                      (mir-env-bind name slot eff-type))))))))
         (multiple-value-bind (rv rt) (mir-lower-seq (rest rest) value-p)
           (setf *mir-env* saved-env)
           (values rv rt))))
      (t
       (let* ((name (ir-symbol-name (first rest)))
              (type (mir-type-text (second rest)))
              (val-node (third rest)))
         (multiple-value-bind (vv vt) (mir-lower-expr val-node)
           (let ((eff-type (or type vt)))
             (cond
               ((string= eff-type "unit") (values nil "unit"))
               ((and name vv)
                (let ((slot (mir-fresh-vreg eff-type)))
                  (mir-emit :mov :width (mir-type-width eff-type) :dst slot
                            :operands (list (list :vreg vv)) :span span)
                  (mir-env-bind name slot eff-type)
                  (values slot eff-type)))
               (t (values nil eff-type))))))))))

(defun mir-lower-expr (node)
  "Lower one Core IR expression NODE, returning (values vreg type-text)."
  (cond
    ((null node)
     (native-fail nil "missing operand")
     (values nil nil))
    ((ir-symbol-name node)
     (let ((name (ir-symbol-name node)))
       (multiple-value-bind (v type) (mir-env-lookup name)
         (if v
             (values v type)
             (progn
               (native-fail (ir-span node) (format nil "unbound local ~A" name))
               (values nil nil))))))
    ((eq :int (ast-node-kind node))
     (mir-emit-const-int (getf (ast-node-value node) :value)
                         (getf (ast-node-value node) :type)
                         (ir-span node)))
    ((eq :bool (ast-node-kind node))
     (mir-emit-const-int (if (ast-node-value node) 1 0) "bool" (ir-span node)))
    ((eq :float (ast-node-kind node))
     (mir-emit-const-float (getf (ast-node-value node) :raw)
                           (getf (ast-node-value node) :type)
                           (ir-span node)))
    ((eq :unit (ast-node-kind node))
     (values nil "unit"))
    ((ir-node-list-p node)
     (let ((head (ir-head node))
           (kids (ir-children node))
           (span (ir-span node)))
       (cond
         ((null head)
          (native-fail span "instruction without head")
          (values nil nil))
         ((string= head "const")
          (if (= (length kids) 3)
              (mir-lower-expr (third kids))
              (progn (native-fail span "malformed const") (values nil nil))))
         ((string= head "binop")
          (mir-lower-binop (ir-symbol-name (second kids)) (third kids) (fourth kids) span))
         ((string= head "unop")
          (mir-lower-unop (ir-symbol-name (second kids)) (third kids) span))
         ((string= head "call")
          (mir-lower-call node))
         ((string= head "fn-ref")
          (let* ((fname (ir-symbol-name (second kids)))
                 (slot (cdr (assoc fname (mir-module-fn-table *mir-module*) :test #'string=))))
            (if slot
                (mir-emit-const-int slot "i32" span)
                (progn (native-fail span (format nil "unknown fn-ref ~A" fname))
                       (values nil nil)))))
         ((string= head "call-indirect")
          (mir-lower-call-indirect node))
         ((string= head "global-get")
          (let* ((gname (ir-symbol-name (second kids)))
                 (g (and gname (mir-find-global gname))))
            (if g
                (let ((dst (mir-fresh-vreg (mir-global-type g))))
                  (mir-emit :global-get :width (mir-global-init-width g) :dst dst
                            :operands (list (list :symbol (mir-global-symbol-name g)))
                            :span span)
                  (values dst (mir-global-type g)))
                (progn (native-fail span (format nil "unknown global ~A" gname))
                       (values nil nil)))))
         ((string= head "global-set")
          (let* ((gname (ir-symbol-name (second kids)))
                 (g (and gname (mir-find-global gname))))
            (if (and g (mir-global-mutable g))
                (multiple-value-bind (vv vt) (mir-lower-expr (third kids))
                  (declare (ignore vt))
                  (when vv
                    (mir-emit :global-set :width (mir-global-init-width g)
                              :operands (list (list :symbol (mir-global-symbol-name g))
                                              (list :vreg vv))
                              :effects '(:mem-write)
                              :span span))
                  (values nil "unit"))
                (progn (native-fail span (format nil "global-set on ~A" (or gname "?")))
                       (values nil nil)))))
         ((string= head "fuel-tick")
          (let ((fg (mir-module-fuel-global *mir-module*)))
            (if fg
                (progn
                  (mir-emit :fuel-tick :width 64
                            :operands (list (list :symbol (mir-global-symbol-name fg)))
                            :effects '(:fuel :trap)
                            :span span)
                  (values nil "unit"))
                (progn
                  (native-fail span "fuel-tick without fuel global")
                  (values nil nil)))))
         ((ir-memory-op-spec head)
          (mir-lower-mem-op head (rest kids) span))
         ((string= head "field-get") (mir-lower-field-access node nil))
         ((string= head "field-set") (mir-lower-field-access node t))
         ((string= head "struct-size")
          (let ((sz (ir-struct-size-of (second kids) (mir-module-types *mir-module*))))
            (if sz
                (mir-emit-const-int sz "i32" span)
                (progn (native-fail span "struct-size for unknown struct") (values nil nil)))))
         ((string= head "array-get") (mir-lower-array-access node nil))
         ((string= head "array-set") (mir-lower-array-access node t))
         ((member head '("array-size" "array-len") :test #'string=)
          (multiple-value-bind (elem len stride align total)
              (ir-array-info (second kids) (mir-module-arrays *mir-module*))
            (declare (ignore stride align))
            (if elem
                (mir-emit-const-int (if (string= head "array-size") total len) "i32" span)
                (progn (native-fail span (format nil "~A for unknown array" head))
                       (values nil nil)))))
         ((member head '("borrow" "borrow-mut") :test #'string=)
          (mir-lower-expr (second kids)))
         ((string= head "if")
          (mir-lower-if node t))
         ((string= head "loop")
          (mir-lower-loop node t))
         ((string= head "let")
          (mir-lower-let node t))
         ((string= head "recur")
          (mir-lower-recur node))
         ((string= head "return")
          (let ((val-node (second kids)))
            (if (or (null val-node) (eq (mir-fn-return-class *mir-fn*) :unit))
                (progn
                  (when val-node (mir-lower-expr val-node))
                  (mir-emit :ret :width 0 :operands '() :span span))
                (multiple-value-bind (vv vt) (mir-lower-expr val-node)
                  (declare (ignore vt))
                  (mir-emit :ret :width (mir-type-width (mir-fn-return-type *mir-fn*))
                            :operands (if vv (list (list :vreg vv)) '())
                            :span span)))
            (values nil "unit")))
         ((member head '("unreachable" "trap") :test #'string=)
          (mir-emit :trap :effects '(:trap) :span span
                    :meta (list :reason head))
          (values nil "unit"))
         ((find #\. head)
          (cond
            ((= (length (rest kids)) 2)
             (mir-lower-binop head (second kids) (third kids) span))
            ((= (length (rest kids)) 1)
             (mir-lower-unop head (second kids) span))
            (t (native-fail span (format nil "operator ~A arity" head))
               (values nil nil))))
         (t
          (native-fail span (format nil "instruction ~A" head))
          (values nil nil)))))
    (t
     (native-fail (ir-span node) (format nil "~(~A~) atom" (ast-node-kind node)))
     (values nil nil))))

(defun mir-lower-seq (nodes value-p)
  "Lower a sequence of Core IR body nodes."
  (let ((last-v nil)
        (last-t "unit")
        (n (length nodes)))
    (loop for node in nodes
          for i from 0
          for is-last = (= i (1- n))
          do (unless (mir-block-terminated-p *mir-block*)
               (multiple-value-bind (v ty)
                   (if (and (ir-node-list-p node) (string= (or (ir-head node) "") "if")
                            (not (and value-p is-last)))
                       (mir-lower-if node nil)
                       (if (and (ir-node-list-p node) (string= (or (ir-head node) "") "let"))
                           (mir-lower-let node (and value-p is-last))
                           (mir-lower-expr node)))
                 (setf last-v v
                       last-t (or ty "unit")))))
    (values last-v last-t)))

(defun mir-build-fn (mfn)
  "Build the Machine IR blocks and instructions for MFN."
  (let* ((*mir-fn* mfn)
         (*mir-blocks* '())
         (*mir-env* '())
         (*mir-loop-stack* '())
         (entry (mir-new-block "entry"))
         (epilogue (mir-new-block "epilogue"))
         (fn-node (mir-fn-node mfn))
         (body-node (ir-member (cddr (ir-children fn-node)) "body"))
         (body-nodes (if body-node (rest (ir-children body-node)) '())))
    (setf (mir-fn-epilogue-label mfn) (mir-block-id epilogue))
    (mir-switch-block entry)
    ;; Bind incoming ABI parameters in declaration order.
    (let ((int-idx 0)
          (flt-idx 0)
          (stack-idx 0)
          (p-vregs '()))
      (dolist (param (mir-fn-params mfn))
        (let* ((pname (car param))
               (ptype (cdr param))
               (cls (mir-type-class ptype))
               (w (mir-type-width ptype))
               (v (mir-fresh-vreg ptype)))
          (push v p-vregs)
          (mir-env-bind pname v ptype)
          (cond
            ((eq cls :float)
             (if (< flt-idx 8)
                 (progn
                   (mir-emit :arg-in :width w :dst v
                             :operands (list (list :abi-flt flt-idx))
                             :span (mir-fn-span mfn))
                   (incf flt-idx))
                 (progn
                   (mir-emit :arg-in :width w :dst v
                             :operands (list (list :abi-stack stack-idx))
                             :span (mir-fn-span mfn))
                   (incf stack-idx))))
            (t
             (if (< int-idx 6)
                 (progn
                   (mir-emit :arg-in :width w :dst v
                             :operands (list (list :abi-int int-idx))
                             :span (mir-fn-span mfn))
                   (incf int-idx))
                 (progn
                   (mir-emit :arg-in :width w :dst v
                             :operands (list (list :abi-stack stack-idx))
                             :span (mir-fn-span mfn))
                   (incf stack-idx)))))))
      (setf (mir-fn-param-vregs mfn) (nreverse p-vregs)))
    ;; Lower function body.
    (multiple-value-bind (rv rt) (mir-lower-seq body-nodes
                                                (not (eq (mir-fn-return-class mfn) :unit)))
      (declare (ignore rt))
      (unless (mir-block-terminated-p *mir-block*)
        (mir-emit :ret :width (mir-type-width (mir-fn-return-type mfn))
                  :operands (if (and (not (eq (mir-fn-return-class mfn) :unit)) rv)
                                (list (list :vreg rv))
                                '())
                  :span (mir-fn-span mfn))))
    ;; Epilogue placeholder block (encoded as the single return sequence).
    (mir-switch-block epilogue)
    (mir-emit :epilogue-ret :width (mir-type-width (mir-fn-return-type mfn))
              :span (mir-fn-span mfn))
    ;; Reverse instruction lists and block list to declaration/execution order.
    (let ((ordered (nreverse *mir-blocks*)))
      (dolist (blk ordered)
        (setf (mir-block-instructions blk) (nreverse (mir-block-instructions blk))))
      (setf (mir-fn-blocks mfn) ordered)
      (setf (mir-fn-vreg-types mfn) (nreverse (mir-fn-vreg-types mfn)))
      (setf (mir-fn-vreg-classes mfn) (nreverse (mir-fn-vreg-classes mfn))))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic linear-scan register allocation & frame layout (stages S3 & S4)
;;; -------------------------------------------------------------------------------------
;;; System V AMD64 register numbers:
;;;   rax=0, rcx=1, rdx=2, rbx=3, rsp=4, rbp=5, rsi=6, rdi=7,
;;;   r8=8, r9=9, r10=10, r11=11, r12=12, r13=13, r14=14, r15=15
;;; Reserved scratch (never allocated by linear scan): rax, rcx, rdx, r10, r11, xmm14, xmm15.
;;; Allocatable caller-saved int (ascending reg num): rsi(6), rdi(7), r8(8), r9(9).
;;; Allocatable callee-saved int (ascending reg num): rbx(3), r12(12), r13(13), r14(14), r15(15).
;;; Allocatable float (all caller-saved in SysV AMD64): xmm0..xmm13.

(defparameter *x64-caller-int-regs*
  '((:rsi . 6) (:rdi . 7) (:r8 . 8) (:r9 . 9))
  "Caller-saved allocatable integer registers ordered by ascending register number.")

(defparameter *x64-callee-int-regs*
  '((:rbx . 3) (:r12 . 12) (:r13 . 13) (:r14 . 14) (:r15 . 15))
  "Callee-saved allocatable integer registers ordered by ascending register number.")

(defparameter *x64-caller-flt-regs*
  '((:xmm0 . 0) (:xmm1 . 1) (:xmm2 . 2) (:xmm3 . 3)
    (:xmm4 . 4) (:xmm5 . 5) (:xmm6 . 6) (:xmm7 . 7)
    (:xmm8 . 8) (:xmm9 . 9) (:xmm10 . 10) (:xmm11 . 11)
    (:xmm12 . 12) (:xmm13 . 13))
  "Caller-saved allocatable SSE registers ordered by ascending register number.")

(defun mir-reg-number (reg-kw)
  "Hardware register number for REG-KW."
  (let ((entry (or (assoc reg-kw *x64-caller-int-regs*)
                   (assoc reg-kw *x64-callee-int-regs*)
                   (assoc reg-kw *x64-caller-flt-regs*))))
    (if entry (cdr entry) 99)))

(defun mir-callee-saved-p (reg-kw)
  (not (null (assoc reg-kw *x64-callee-int-regs*))))

(defun mir-collect-inst-vregs (inst)
  "Return list of virtual register integers read by INST."
  (let ((uses '()))
    (dolist (op (mir-inst-operands inst))
      (when (and (consp op) (eq (first op) :vreg))
        (push (second op) uses)))
    (nreverse uses)))

(defun mir-compute-intervals (mfn)
  "Compute deterministic live intervals ordered by (start, width, vreg)."
  (let ((defs (make-hash-table :test #'eql))
        (last-use (make-hash-table :test #'eql))
        (call-ids '()))
    (dolist (blk (mir-fn-blocks mfn))
      (dolist (inst (mir-block-instructions blk))
        (let ((id (mir-inst-id inst)))
          (when (member (mir-inst-opcode inst) '(:call :call-indirect) :test #'eq)
            (push id call-ids))
          (when (mir-inst-dst inst)
            (let ((v (mir-inst-dst inst)))
              (multiple-value-bind (cur found) (gethash v defs)
                (when (or (not found) (< id cur))
                  (setf (gethash v defs) id)))
              (multiple-value-bind (cur found) (gethash v last-use)
                (when (or (not found) (> id cur))
                  (setf (gethash v last-use) id)))))
          (dolist (u (mir-collect-inst-vregs inst))
            (multiple-value-bind (cur found) (gethash u last-use)
              (when (or (not found) (> id cur))
                (setf (gethash u last-use) id)))))))
    ;; Extend intervals that are live across any loop range (fixed point).
    (let ((ranges (mir-fn-loop-ranges mfn))
          (changed t))
      (loop while changed do
        (setf changed nil)
        (dolist (vc (mir-fn-vreg-classes mfn))
          (let* ((v (car vc))
                 (s (gethash v defs))
                 (e (gethash v last-use)))
            (when (and s e)
              (dolist (rng ranges)
                (let ((rs (car rng))
                      (re (cdr rng)))
                  (when (and (<= s rs) (>= e rs) (< e re))
                    (setf (gethash v last-use) re
                          e re
                          changed t)))))))))
    ;; Build intervals in vreg order, then sort strictly by (start, width, vreg).
    (let ((intervals '()))
      (dolist (vc (mir-fn-vreg-classes mfn))
        (let* ((v (car vc))
               (cls (cadr vc))
               (w (cddr vc))
               (s (gethash v defs 0))
               (e (gethash v last-use s))
               (crosses (some (lambda (cid) (and (< s cid) (> e cid))) call-ids)))
          (push (make-mir-interval :vreg v :reg-class cls :width w
                                   :start s :end e :crosses-call-p crosses)
                intervals)))
      (sort intervals
            (lambda (a b)
              (cond
                ((/= (mir-interval-start a) (mir-interval-start b))
                 (< (mir-interval-start a) (mir-interval-start b)))
                ((/= (mir-interval-width a) (mir-interval-width b))
                 (< (mir-interval-width a) (mir-interval-width b)))
                (t (< (mir-interval-vreg a) (mir-interval-vreg b)))))))))

(defun mir-lowest-free-reg (pool active)
  "Pick the lowest-numbered free register from POOL not used in ACTIVE."
  (let ((used (mapcar (lambda (iv) (second (mir-interval-assignment iv))) active)))
    (dolist (entry pool)
      (unless (member (car entry) used :test #'eq)
        (return-from mir-lowest-free-reg (car entry))))
    nil))

(defun mir-allocate-pool (intervals caller-pool callee-pool next-spill-fn)
  "Deterministic linear-scan over INTERVALS of one register class."
  (let ((active '()))
    (dolist (iv intervals)
      ;; Expire intervals ending strictly before iv starts.
      (setf active (remove-if (lambda (a) (<= (mir-interval-end a) (mir-interval-start iv)))
                              active))
      (let* ((crosses (mir-interval-crosses-call-p iv))
             ;; Values live across a call must use callee-saved regs (or spill).
             (reg (cond
                    (crosses
                     (and callee-pool (mir-lowest-free-reg callee-pool active)))
                    (t
                     (or (mir-lowest-free-reg caller-pool active)
                         (and callee-pool (mir-lowest-free-reg callee-pool active)))))))
        (cond
          (reg
           (setf (mir-interval-assignment iv) (list :reg reg))
           (push iv active))
          ((and crosses (null callee-pool))
           ;; Float live across call: must spill because SysV has no callee-saved XMM.
           (setf (mir-interval-assignment iv) (list :spill (funcall next-spill-fn))))
          (t
           ;; Spill the interval with the farthest end; tie-break by higher vreg number.
           (let ((eligible (if crosses
                               (remove-if-not (lambda (a)
                                                (and (eq (first (mir-interval-assignment a)) :reg)
                                                     (mir-callee-saved-p
                                                      (second (mir-interval-assignment a)))))
                                              active)
                               active))
                 (victim nil))
             (dolist (cand eligible)
               (when (or (null victim)
                         (> (mir-interval-end cand) (mir-interval-end victim))
                         (and (= (mir-interval-end cand) (mir-interval-end victim))
                              (> (mir-interval-vreg cand) (mir-interval-vreg victim))))
                 (setf victim cand)))
             (if (and victim
                      (or (> (mir-interval-end victim) (mir-interval-end iv))
                          (and (= (mir-interval-end victim) (mir-interval-end iv))
                               (> (mir-interval-vreg victim) (mir-interval-vreg iv)))))
                 (let ((stolen (second (mir-interval-assignment victim))))
                   (setf (mir-interval-assignment victim) (list :spill (funcall next-spill-fn)))
                   (setf active (remove victim active))
                   (setf (mir-interval-assignment iv) (list :reg stolen))
                   (push iv active))
                 (setf (mir-interval-assignment iv) (list :spill (funcall next-spill-fn)))))))))
    intervals))

(defun mir-allocate-registers (mfn)
  "Run deterministic linear-scan regalloc and compute frame layout for MFN."
  (let* ((intervals (mir-compute-intervals mfn))
         (int-ivs (remove-if-not (lambda (iv) (eq (mir-interval-reg-class iv) :int)) intervals))
         (flt-ivs (remove-if-not (lambda (iv) (eq (mir-interval-reg-class iv) :float)) intervals))
         (spill-idx 0)
         (next-spill (lambda ()
                       (prog1 spill-idx (incf spill-idx)))))
    (mir-allocate-pool int-ivs *x64-caller-int-regs* *x64-callee-int-regs* next-spill)
    (mir-allocate-pool flt-ivs *x64-caller-flt-regs* nil next-spill)
    ;; Compute used callee-saved registers in ascending hardware register number.
    (let ((callee-used '())
          (regalloc '()))
      (dolist (iv intervals)
        (let ((asn (mir-interval-assignment iv)))
          (push (cons (mir-interval-vreg iv) asn) regalloc)
          (when (and (eq (first asn) :reg)
                     (mir-callee-saved-p (second asn)))
            (pushnew (second asn) callee-used :test #'eq))))
      (setf callee-used (sort callee-used #'< :key #'mir-reg-number))
      (setf regalloc (sort regalloc #'< :key #'car))
      ;; Frame layout: pushed callee-saved regs at [rbp - 8*(i+1)],
      ;; spill slots at [rbp - 8*(K + s + 1)], total rounded so rsp is 16-byte aligned.
      (let* ((k (length callee-used))
             (spill-offsets (loop for s from 0 below spill-idx
                                  collect (cons s (* -8 (+ k s 1)))))
             (raw-body (* 8 spill-idx))
             ;; After push rbp (16-aligned) + K pushes: (8*K + body-bytes) must be 0 mod 16.
             (body-bytes (if (oddp (+ k spill-idx))
                             (+ raw-body 8)
                             raw-body))
             (incoming-stack (max 0 (- (length (mir-fn-params mfn)) 6)))
             (layout (make-mir-frame-layout
                      :incoming-stack-bytes (* 8 incoming-stack)
                      :callee-saved callee-used
                      :spill-count spill-idx
                      :spill-offsets spill-offsets
                      :body-bytes body-bytes
                      :total-stack-bytes (+ (* 8 k) body-bytes)
                      :stack-align 16)))
        ;; Rewrite (:spill idx) -> (:spill rbp-offset) for deterministic downstream encoding.
        (setf regalloc
              (mapcar (lambda (entry)
                        (let ((v (car entry))
                              (asn (cdr entry)))
                          (if (eq (first asn) :spill)
                              (cons v (list :spill (cdr (assoc (second asn) spill-offsets))))
                              entry)))
                      regalloc))
        (setf (mir-fn-intervals mfn) intervals
              (mir-fn-regalloc mfn) regalloc
              (mir-fn-frame mfn) layout)))))

;;; -------------------------------------------------------------------------------------
;;; Module entry point for Machine IR build (stage S1 + S3 + S4)
;;; -------------------------------------------------------------------------------------

(defun mir-collect-globals (members)
  (let ((result '())
        (gn (ir-member members "globals")))
    (when gn
      (dolist (entry (rest (ir-children gn)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type (mir-type-text (third kids)))
               (init-node (fourth kids))
               (val-node (and init-node (third (ir-children init-node))))
               (mut-p (not (null (some (lambda (k)
                                         (and (ir-node-list-p k)
                                              (equal (ir-head k) "mut")))
                                       (cddddr kids)))))
               (w (mir-type-width type))
               (bits 0))
          (cond
            ((or (null name) (null type) (not (mir-type-supported-p type)))
             (native-fail (ir-span entry) (format nil "global ~A of type ~A" name type)))
            ((and val-node (eq (ast-node-kind val-node) :int))
             (setf bits (mir-wrap-bits (getf (ast-node-value val-node) :value) w)))
            ((and val-node (eq (ast-node-kind val-node) :bool))
             (setf bits (if (ast-node-value val-node) 1 0)))
            ((and val-node (eq (ast-node-kind val-node) :float))
             (setf bits (or (mir-parse-float-bits (getf (ast-node-value val-node) :raw) type) 0)))
            (t
             (native-fail (ir-span entry) (format nil "global initializer for ~A" name))))
          (when name
            (push (make-mir-global :name name
                                   :symbol-name (mir-global-symbol name)
                                   :type type
                                   :mutable mut-p
                                   :init-bits bits
                                   :init-width (if (= w 64) 64 32)
                                   :fuel-p (and *fuel-global-name*
                                                (string= name *fuel-global-name*)))
                  result)))))
    (nreverse result)))

(defun mir-collect-functions (members)
  (let ((c99-fns (c99-collect-functions members))
        (result '()))
    (dolist (cfn c99-fns)
      (let* ((name (c99-function-name cfn))
             (params (c99-function-params cfn))
             (ret (c99-function-return-type cfn))
             (ret-cls (mir-type-class ret)))
        (dolist (p params)
          (cond
            ((string= (cdr p) "unit")
             (native-fail (ir-span (c99-function-node cfn))
                          (format nil "unit parameter ~A in ~A" (car p) name)))
            ((null (mir-type-class (cdr p)))
             (native-fail (ir-span (c99-function-node cfn))
                          (format nil "parameter type ~A in ~A" (cdr p) name)))))
        (when (null ret-cls)
          (native-fail (ir-span (c99-function-node cfn))
                       (format nil "return type ~A in ~A" ret name)))
        (push (make-mir-fn :name name
                           :symbol-name (c99-function-id name)
                           :node (c99-function-node cfn)
                           :params params
                           :locals (c99-function-locals cfn)
                           :return-type ret
                           :return-class (or ret-cls :unit)
                           :span (ir-span (c99-function-node cfn)))
              result)))
    (nreverse result)))

(defun build-machine-module (ir-node &key max-fuel)
  "Validate IR-NODE and build its complete Machine IR module with regalloc and frame layout.
   Returns (values mir-module diagnostics)."
  (let* ((*native-diagnostics* nil)
         (node (if max-fuel (instrument-ir-fuel ir-node max-fuel) ir-node)))
    (multiple-value-bind (ok check-diagnostics) (check-ir-module node)
      (unless ok
        (return-from build-machine-module (values nil check-diagnostics))))
    (let* ((kids (ir-children node))
           (mod-name (or (ir-symbol-name (second kids)) "module"))
           (members (cddr kids))
           (fns (mir-collect-functions members))
           (globals (mir-collect-globals members))
           (types (c99-collect-types members))
           (arrays (c99-collect-arrays members))
           (enums (c99-collect-enums members))
           (c99-fns (c99-collect-functions members))
           (fn-table (c99-collect-fn-refs node c99-fns nil))
           (dispatch-groups (c99-build-dispatch-groups fn-table c99-fns))
           (fuel-g (find-if #'mir-global-fuel-p globals))
           (mmod (make-mir-module :name mod-name
                                  :functions fns
                                  :globals globals
                                  :types types
                                  :arrays arrays
                                  :enums enums
                                  :fn-table fn-table
                                  :dispatch-groups dispatch-groups
                                  :fuel-global fuel-g)))
      ;; Collect static data literals deterministically via shared ir-data-layout.
      (let* ((fns-node (ir-member members "fns"))
             (literals (if fns-node (ir-collect-data-literals fns-node) '())))
        (when literals
          (multiple-value-bind (entries blob heap-base vtable-offsets)
              (ir-data-layout literals nil fn-table)
            (declare (ignore heap-base vtable-offsets))
            (setf (mir-module-data-entries mmod) entries
                  (mir-module-data-blob mmod) (if (plusp (length blob)) blob nil)))))
      (let ((*mir-module* mmod))
        (unless *native-diagnostics*
          (dolist (mfn fns)
            (mir-build-fn mfn)
            (unless *native-diagnostics*
              (mir-allocate-registers mfn)))))
      (if *native-diagnostics*
          (values nil (ir-sort-diagnostics *native-diagnostics*))
          (values mmod nil)))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic text dumper (docs/NATIVE_CODEGEN.md section 5.4 & 6.1)
;;; -------------------------------------------------------------------------------------

(defun mir-format-operand (op)
  (cond
    ((not (consp op)) (princ-to-string op))
    ((eq (first op) :vreg) (format nil "v~D" (second op)))
    ((eq (first op) :imm-int) (format nil "i~D(#x~X)" (third op) (second op)))
    ((eq (first op) :imm-f32) (format nil "f32(#x~8,'0X)" (second op)))
    ((eq (first op) :imm-f64) (format nil "f64(#x~16,'0X)" (second op)))
    ((eq (first op) :label) (format nil "L~D" (second op)))
    ((eq (first op) :symbol) (format nil "@~A" (second op)))
    ((eq (first op) :abi-int) (format nil "abi.int~D" (second op)))
    ((eq (first op) :abi-flt) (format nil "abi.flt~D" (second op)))
    ((eq (first op) :abi-stack) (format nil "abi.stack~D" (second op)))
    (t (format nil "~S" op))))

(defun dump-machine-module (mmod)
  "Render a deterministic text dump of MIR, register allocations, and frame layouts."
  (with-output-to-string (out)
    (format out "module ~A target=~A container=~A~%"
            (mir-module-name mmod)
            (mir-module-triple mmod)
            (mir-module-container mmod))
    (dolist (g (mir-module-globals mmod))
      (format out "global ~A sym=~A type=~A mut=~A init=i~D(#x~X)~%"
              (mir-global-name g)
              (mir-global-symbol-name g)
              (mir-global-type g)
              (if (mir-global-mutable g) "true" "false")
              (mir-global-init-width g)
              (mir-global-init-bits g)))
    (dolist (mfn (mir-module-functions mmod))
      (let ((fr (mir-fn-frame mfn)))
        (format out "fn ~A sym=~A ret=~A~%"
                (mir-fn-name mfn)
                (mir-fn-symbol-name mfn)
                (mir-fn-return-type mfn))
        (format out "  frame callee-saved=(~{~(~A~)~^ ~}) spills=~D body-bytes=~D total-bytes=~D align=~D~%"
                (mir-frame-layout-callee-saved fr)
                (mir-frame-layout-spill-count fr)
                (mir-frame-layout-body-bytes fr)
                (mir-frame-layout-total-stack-bytes fr)
                (mir-frame-layout-stack-align fr))
        (dolist (ra (mir-fn-regalloc mfn))
          (let ((v (car ra))
                (asn (cdr ra)))
            (if (eq (first asn) :reg)
                (format out "  alloc v~D -> ~(~A~)~%" v (second asn))
                (format out "  alloc v~D -> [rbp~@D]~%" v (second asn)))))
        (dolist (blk (mir-fn-blocks mfn))
          (format out "  block L~D (~A):~%" (mir-block-id blk) (mir-block-name blk))
          (dolist (inst (mir-block-instructions blk))
            (format out "    ~3D: " (mir-inst-id inst))
            (when (mir-inst-dst inst)
              (format out "v~D = " (mir-inst-dst inst)))
            (format out "~(~A~)" (mir-inst-opcode inst))
            (when (plusp (mir-inst-width inst))
              (format out ".~D" (mir-inst-width inst)))
            (when (mir-inst-signedness inst)
              (format out ".~(~A~)" (mir-inst-signedness inst)))
            (when (mir-inst-operands inst)
              (format out " ~{~A~^, ~}"
                      (mapcar #'mir-format-operand (mir-inst-operands inst))))
            (when (mir-inst-effects inst)
              (format out " [~{~(~A~)~^ ~}]" (mir-inst-effects inst)))
            (let ((sp (mir-inst-span inst)))
              (when (and sp (source-span-line-start sp))
                (format out " @~D:~D"
                        (source-span-line-start sp)
                        (or (source-span-col-start sp) 1))))
            (terpri out)))))))
