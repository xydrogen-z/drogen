;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Core IR validator and static type and effect checker (issue #8).
;;;
;;; The checker consumes the canonical AST that read-source produces for the Core IR
;;; surface of docs/CORE_IR.md. It never re-parses text and never signals: every problem
;;; becomes a structured diagnostic at stage "checker" with a stable code taken from
;;; docs/DIAGNOSTICS.md section 4.3.
;;;
;;;   DRG-E3001  unbound symbol
;;;   DRG-E3002  arity mismatch
;;;   DRG-E3003  type mismatch or malformed form
;;;   DRG-E3004  undeclared effect or malformed effect set
;;;   DRG-E3006  invalid branch label, including a recur outside any loop

;;; -------------------------------------------------------------------------------------
;;; Checker state
;;; -------------------------------------------------------------------------------------

(defvar *ir-diagnostics* nil
  "Diagnostics collected by the current check-ir-module run.")

(defvar *ir-module-env* nil
  "Registries for the module that is currently being checked.")

(defvar *ir-loop-context* nil
  "The stack of enclosing loop binding type lists, innermost first. Each entry is either
  the ordered list of Core IR types of one loop header or the keyword :error when the
  header of that loop could not be parsed.")

(defvar *ir-ownership-active-p* nil
  "True when the module being checked contains any (own ...), (borrow ...), or
  (borrow-mut ...) type or expression of issue #180. Nil for all other modules so they
  skip the ownership pass completely.")

(defvar *ir-current-thread-reachable-p* nil
  "True when checking a function reachable from (thread-entries ...) (#188).")

(defvar *ir-current-actor-reachable-p* nil
  "True when checking a function reachable from (actor-entries ...) (#187).")

(defvar *ir-actor-self-vars* nil
  "Binding names holding the handle returned by actor-self (#187).")

(defvar *ir-actor-tx-vars* nil
  "Binding names known to be channel send endpoints (#187).")

(defvar *ir-actor-rx-vars* nil
  "Binding names known to be channel receive endpoints (#187).")

(defvar *ir-actor-closed-tx-vars* nil
  "Binding names of send endpoints already closed in the current scope (#187).")

(defvar *ir-actor-closed-rx-vars* nil
  "Binding names of receive endpoints already closed in the current scope (#187).")

(defvar *ir-actor-tx-cells* nil
  "Binding names of memory cells holding a channel send endpoint from chan-new (#187).")

(defvar *ir-actor-rx-cells* nil
  "Binding names of memory cells holding a channel receive endpoint from chan-new (#187).")

(defvar *ir-actor-self-cells* nil
  "Binding names of memory cells holding an actor handle from actor-self (#187).")

(defvar *ir-held-guards* nil
  "List of mutex guard global names held by enclosing (with-lock ...) regions (#188).")

(defvar *ir-address-provenance* nil
  "List of binding names in scope whose provenance is a linear-memory address word (#188).")

(defstruct ir-signature
  (name "" :type string)
  (params '())
  (ret "unit" :type string)
  (effects '())
  (locals '())
  (body '())
  (import-p nil)
  (extern-p nil)
  (extern-symbol nil)
  (extern-raw-params nil)
  (extern-raw-ret nil)
  (extern-sret-p nil)
  (node nil))

(defstruct ir-module-env
  (fns '())
  (globals '())
  (mutable-globals '())
  (guarded-globals '())
  (global-guard-nodes '())
  (global-decl-nodes '())
  (thread-entries '())
  (thread-reachable '())
  (actor-entries '())
  (actor-reachable '())
  (types '())
  (fields '())
  (arrays '())
  (enums '())
  (callbacks '())
  (extern-sigs '())
  (callback-sigs '())
  (traits '())
  (vtables '()))

;;; -------------------------------------------------------------------------------------
;;; AST helpers
;;; -------------------------------------------------------------------------------------

(defun ir-symbol-name (node)
  "The name of node when it is a symbol node, otherwise nil."
  (and node
       (ast-node-p node)
       (eq :symbol (ast-node-kind node))
       (ast-node-value node)))

(defun ir-node-list-p (node)
  "True when node is a parenthesized or bracketed list node."
  (and node
       (ast-node-p node)
       (or (eq :list (ast-node-kind node))
           (eq :bracket-list (ast-node-kind node)))))

(defun ir-children (node)
  (if (ir-node-list-p node) (ast-node-value node) nil))

(defun ir-head (node)
  (let ((kids (ir-children node)))
    (and kids (ir-symbol-name (first kids)))))

(defun ir-span (node)
  (if (and node (ast-node-p node)) (ast-node-span node) nil))

(defun ir-describe (node)
  "A short deterministic description of node for diagnostic found fields."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((ir-symbol-name node) (format nil "symbol ~A" (ir-symbol-name node)))
    ((ir-node-list-p node)
     (format nil "list headed by ~A" (or (ir-head node) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun ir-member (members head)
  "The first member of members whose head symbol is head, or nil."
  (find-if (lambda (member) (equal head (ir-head member))) members))

(defun ir-diag (code span &key expected found message repair-hint)
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "checker"
                         :span span
                         :expected expected
                         :found found
                         :message (or message "")
                         :repair-hint repair-hint)
        *ir-diagnostics*)
  nil)

;;; -------------------------------------------------------------------------------------
;;; Core IR types
;;; -------------------------------------------------------------------------------------

(defparameter *ir-scalar-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes"))

(defparameter *ir-effect-tags*
  '("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "The effect tags of docs/CAPABILITIES.md. The table grows by appending, so the canonical
   order of the tags a program already names never changes. The unsafe tag of issue #181 is
   appended at rank 7, net of issue #185 at rank 8, clock and proc of issue #186 at ranks 9
   and 10, threads of issue #188 at rank 11, and conc of issue #187 at rank 12.")

(defparameter *ir-extern-abi-types*
  '("i32" "i64" "u32" "u64" "f32" "f64" "bool" "unit")
  "The C ABI types an extern declaration may name, specified in docs/FFI.md.")

(defun ir-sanitize-extern-symbol (name)
  "The sanitized C identifier fragment of the surface name NAME.
   Every character that is not an ASCII letter, digit, or underscore becomes an underscore,
   so the default C symbol of an extern is always a valid C identifier."
  (with-output-to-string (out)
    (loop for character across (string name)
          do (write-char (if (or (alphanumericp character)
                                (char= character #\_))
                             character
                             #\_)
                        out))))

(defun ir-default-extern-symbol (name)
  "The default C symbol of an extern named NAME: the drg_ext_ prefix plus the sanitized
   surface name of docs/FFI.md."
  (format nil "drg_ext_~A" (ir-sanitize-extern-symbol name)))

(defparameter *ir-integer-prefixes* '("i32" "i64" "u32" "u64"))
(defparameter *ir-float-prefixes* '("f32" "f64"))

(defparameter *ir-integer-binary-ops*
  '("add" "sub" "mul" "div" "rem" "div-s" "div-u" "rem-s" "rem-u"
    "and" "or" "xor" "shl" "shr" "shr-s" "shr-u"
    "eq" "ne" "lt" "gt" "le" "ge"
    "lt-s" "le-s" "gt-s" "ge-s" "lt-u" "le-u" "gt-u" "ge-u"))

(defparameter *ir-float-binary-ops*
  '("add" "sub" "mul" "div" "eq" "ne" "lt" "gt" "le" "ge"))

(defparameter *ir-bool-binary-ops* '("and" "or" "xor" "eq" "ne"))
(defparameter *ir-integer-unary-ops* '("eqz" "clz" "ctz"))
(defparameter *ir-float-unary-ops* '("neg" "abs"))
(defparameter *ir-bool-unary-ops* '("not"))

(defparameter *ir-conversion-ops*
  '(;; signed and unsigned integer widening and wrapping
    ("i32.to-i64-s" "i32" "i64" nil "i64.extend_i32_s")
    ("i32.to-i64-u" "i32" "i64" nil "i64.extend_i32_u")
    ("u32.to-u64" "u32" "u64" nil "i64.extend_i32_u")
    ("i64.to-i32-wrap" "i64" "i32" nil "i32.wrap_i64")
    ("u64.to-u32-wrap" "u64" "u32" nil "i32.wrap_i64")
    ;; same width signedness reinterpretations, which emit no WebAssembly byte at all
    ("i32.to-u32" "i32" "u32" nil :noop)
    ("u32.to-i32" "u32" "i32" nil :noop)
    ("i64.to-u64" "i64" "u64" nil :noop)
    ("u64.to-i64" "u64" "i64" nil :noop)
    ;; integer to float
    ("i32.to-f32-s" "i32" "f32" nil "f32.convert_i32_s")
    ("u32.to-f32-u" "u32" "f32" nil "f32.convert_i32_u")
    ("i32.to-f64-s" "i32" "f64" nil "f64.convert_i32_s")
    ("u32.to-f64-u" "u32" "f64" nil "f64.convert_i32_u")
    ("i64.to-f32-s" "i64" "f32" nil "f32.convert_i64_s")
    ("u64.to-f32-u" "u64" "f32" nil "f32.convert_i64_u")
    ("i64.to-f64-s" "i64" "f64" nil "f64.convert_i64_s")
    ("u64.to-f64-u" "u64" "f64" nil "f64.convert_i64_u")
    ;; float width conversions
    ("f32.to-f64" "f32" "f64" nil "f64.promote_f32")
    ("f64.to-f32" "f64" "f32" nil "f32.demote_f64")
    ;; trapping float to integer truncations
    ("f32.to-i32-trunc-s" "f32" "i32" t "i32.trunc_f32_s")
    ("f32.to-u32-trunc-u" "f32" "u32" t "i32.trunc_f32_u")
    ("f32.to-i64-trunc-s" "f32" "i64" t "i64.trunc_f32_s")
    ("f32.to-u64-trunc-u" "f32" "u64" t "i64.trunc_f32_u")
    ("f64.to-i32-trunc-s" "f64" "i32" t "i32.trunc_f64_s")
    ("f64.to-u32-trunc-u" "f64" "u32" t "i32.trunc_f64_u")
    ("f64.to-i64-trunc-s" "f64" "i64" t "i64.trunc_f64_s")
    ("f64.to-u64-trunc-u" "f64" "u64" t "i64.trunc_f64_u"))
  "The single normative table of explicit numeric conversions.

   Each entry is (opcode source-type result-type traps-p wasm-mnemonic). The opcode is
   spelled (source).(destination) so the prefix of the opcode always names the type of its
   single operand. traps-p is true only for the float to integer truncations, which report
   the panic effect and therefore require a function that declares it. A wasm-mnemonic of
   :noop means the conversion is a same width signedness reinterpretation that the
   WebAssembly backend emits as no bytes at all.")

(defun ir-conversion-spec (opcode)
  "The (values source result traps-p) of a conversion opcode, or nil when it is not one."
  (let ((entry (and (stringp opcode)
                    (assoc opcode *ir-conversion-ops* :test #'string=))))
    (when entry
      (values (second entry) (third entry) (fourth entry)))))

(defun ir-size-text (node)
  "Render an array length node, or nil when it is not a length."
  (cond
    ((and node (ast-node-p node) (eq :int (ast-node-kind node)))
     (format nil "~D" (getf (ast-node-value node) :value)))
    ((ir-symbol-name node) (ir-symbol-name node))
    (t nil)))

(defun ir-labelled-type (head entries)
  "Render a struct or enum entry list as canonical type text."
  (let ((parts '()))
    (dolist (entry entries)
      (let* ((pair (ir-children entry))
             (label (ir-symbol-name (first pair)))
             (payload (second pair)))
        (cond
          ((null label) (return-from ir-labelled-type nil))
          ((null payload) (push (format nil "(~A)" label) parts))
          (t
           (let ((text (or (ir-canonical-type payload)
                           (and (string= head "struct")
                                (ir-symbol-name payload)
                                *ir-module-env*
                                (assoc (ir-symbol-name payload)
                                       (ir-module-env-fields *ir-module-env*)
                                       :test #'string=)
                                (ir-symbol-name payload)))))
             (unless text (return-from ir-labelled-type nil))
             (push (format nil "(~A ~A)" label text) parts))))))
    (format nil "(~A~{ ~A~})" head (nreverse parts))))

;;; -------------------------------------------------------------------------------------
;;; Function types (issue #70)
;;; -------------------------------------------------------------------------------------
;;;
;;; A function type is written (fn [T...] -> R ! (eff...)) in the surface and
;;; (fn (T...) R (effects ...)) in the Core IR. Both spellings normalize to one canonical
;;; text, (fn (T...) R (effects ...)), so two function types are equal exactly when their
;;; canonical texts are equal and the diagnostics always print the same form.

(defparameter *ir-fn-effect-order*
  '("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "The canonical effect tag order inside one function type. The unsafe tag of issue #181
   is at rank 7, net of issue #185 at rank 8, clock and proc of issue #186 at ranks 9 and
   10, threads of issue #188 at rank 11, and conc of issue #187 at rank 12, so the rendered
   type of a set that names none of these tags is unchanged.")

(defun ir-split-type-tokens (text)
  "Split TEXT at spaces whose parenthesis depth is zero."
  (let ((tokens '())
        (current '())
        (depth 0))
    (loop for character across text do
      (cond
        ((char= character #\() (incf depth) (push character current))
        ((char= character #\)) (decf depth) (push character current))
        ((and (char= character #\Space) (zerop depth))
         (when current
           (push (coerce (nreverse current) 'string) tokens)
           (setf current '())))
        (t (push character current))))
    (when current
      (push (coerce (nreverse current) 'string) tokens))
    (nreverse tokens)))

(defun ir-unparen (text)
  "The text inside one enclosing pair of parentheses, or nil when TEXT has none."
  (and (stringp text)
       (>= (length text) 2)
       (char= #\( (char text 0))
       (char= #\) (char text (1- (length text))))
       (subseq text 1 (1- (length text)))))

(defun ir-fn-type-canonical-effects (tags)
  "The canonical effect tag list of TAGS, the pure only set when TAGS is empty."
  (let ((names (remove-duplicates tags :test #'string=)))
    (if (null names)
        '("pure")
        (remove-if-not (lambda (tag) (member tag names :test #'string=))
                       *ir-fn-effect-order*))))

(defun ir-fn-type-text (params ret effects)
  "The canonical text of a function type with parameter types PARAMS, result RET, and
   effect tags EFFECTS. The checker and the surface lowerer both build their function
   type texts with this helper, so the two spellings always agree."
  (format nil "(fn (~{~A~^ ~}) ~A (effects ~{~A~^ ~}))"
          params ret (ir-fn-type-canonical-effects effects)))

(defun ir-fn-type-token-effects (text)
  "The effect tag names written in the canonical effect list token TEXT, or nil."
  (let ((body (ir-unparen text)))
    (when body
      (let ((tokens (ir-split-type-tokens body)))
        (if (equal (first tokens) "effects")
            (rest tokens)
            tokens)))))

(defun ir-closure-type-text (params ret effects)
  "The canonical text of a closure type with parameter types PARAMS, result RET, and
   effect tags EFFECTS. A closure type of issue #88 names the same signature and effect
   set a function type of issue #70 names, and its value is the i32 pointer of the
   closure environment record of docs/ABI.md section 6.7, never a bare table slot."
  (format nil "(closure (~{~A~^ ~}) ~A (effects ~{~A~^ ~}))"
          params ret (ir-fn-type-canonical-effects effects)))

(defun ir-callable-type-parts (text head)
  "Parse the canonical text TEXT of a callable type headed by HEAD into
   (values params ret effects ok), or nil when TEXT is not one."
  (let* ((prefix (format nil "(~A " head)))
    (when (and (stringp text)
             (> (length text) (+ (length prefix) 1))
             (string= prefix (subseq text 0 (length prefix)))
             (char= #\) (char text (1- (length text)))))
    (let* ((body (subseq text (length prefix) (1- (length text))))
           (tokens (ir-split-type-tokens body))
           (params-text (ir-unparen (first tokens)))
           (ret (second tokens))
           (effects-token (third tokens)))
      (when (and params-text ret (string/= ret ""))
        (let* ((params (if (zerop (length params-text))
                           '()
                           (ir-split-type-tokens params-text)))
               (effect-tags (if effects-token
                                (ir-fn-type-token-effects effects-token)
                                '("pure"))))
          (when (and params effect-tags
                     (every (lambda (param) (and (stringp param) (plusp (length param)))) params)
                     (every (lambda (tag) (member tag *ir-effect-tags* :test #'string=))
                            effect-tags))
            (values params ret (ir-fn-type-canonical-effects effect-tags) t))))))))

(defun ir-fn-type-parts (text)
  "Parse the canonical text TEXT of a function type into (values params ret effects ok),
   or nil when TEXT is not a function type. ok is true exactly when TEXT describes one.
   A closure type of issue #88 describes the same signature and effect set, so it parses
   to the same four values; ir-closure-type-p tells the two apart."
  (multiple-value-bind (params ret effects ok) (ir-callable-type-parts text "fn")
    (if ok
        (values params ret effects ok)
        (ir-callable-type-parts text "closure"))))

(defun ir-closure-type-parts (text)
  "Parse the canonical text TEXT of a closure type into (values params ret effects ok)."
  (ir-callable-type-parts text "closure"))

(defun ir-closure-type-p (text)
  "True when TEXT is the canonical text of a closure type of issue #88."
  (and (nth-value 3 (ir-closure-type-parts text)) t))

(defun ir-dyn-type-text (trait-name)
  "Canonical text of a dynamic trait object type (dyn TRAIT-NAME) of issue #174."
  (format nil "(dyn ~A)" trait-name))

(defun ir-dyn-type-parts (text)
  "Parse canonical (dyn Trait) type text into (values trait-name ok)."
  (if (and (stringp text)
           (>= (length text) 7)
           (char= (char text 0) #\()
           (char= (char text (1- (length text))) #\))
           (string= text "(dyn " :end1 5))
      (let ((name (subseq text 5 (1- (length text)))))
        (if (and (plusp (length name))
                 (not (find #\Space name))
                 (not (find #\( name))
                 (not (find #\) name)))
            (values name t)
            (values nil nil)))
      (values nil nil)))

(defun ir-dyn-type-p (text)
  "True when TEXT is the canonical text of a dynamic trait object type of issue #174."
  (and (nth-value 1 (ir-dyn-type-parts text)) t))

(defun ir-fn-type-node-text (node)
  "The canonical text of the (fn ...) type node NODE, or nil when it is malformed."
  (let* ((kids (ir-children node))
         (rest-kids (rest kids))
         (params-node (first rest-kids)))
    (when (ir-node-list-p params-node)
      (let ((params (mapcar #'ir-canonical-type (ir-children params-node))))
        (when (every #'identity params)
          (let ((remaining (rest rest-kids)))
            (when (equal "->" (ir-symbol-name (first remaining)))
              (setf remaining (rest remaining)))
            (let* ((ret-node (first remaining))
                   (tail (rest remaining)))
              (when (equal "!" (ir-symbol-name (first tail)))
                (setf tail (rest tail)))
              (let* ((ret (and ret-node (ir-canonical-type ret-node)))
                     (effects-node (first tail))
                     (effect-tags (cond
                                    ((null effects-node) '())
                                    ((ir-node-list-p effects-node)
                                     (let ((entries (ir-children effects-node)))
                                       (if (equal "effects" (ir-symbol-name (first entries)))
                                           (rest entries)
                                           entries)))
                                    (t :invalid))))
                (when (and ret (not (eq effect-tags :invalid)))
                  (let ((names (mapcar #'ir-symbol-name effect-tags)))
                    (when (and (every #'identity names)
                               (every (lambda (tag)
                                        (member tag *ir-effect-tags* :test #'string=))
                                      names))
                      (ir-fn-type-text params ret names))))))))))))

(defun ir-byte-lane-type-p (type-text)
  "True when TYPE-TEXT is one of the byte lane types u8 or i8 allowed inside FFI
   pointers and byte slices (docs/FFI.md section 9.2)."
  (and (stringp type-text)
       (member type-text '("u8" "i8") :test #'string=)))

(defun ir-callback-type-name (type-text)
  "The callback declaration name of a (callback name) canonical type text, or nil."
  (when (and (stringp type-text)
             (> (length type-text) 1)
             (char= (char type-text 0) #\()
             (char= (char type-text (1- (length type-text))) #\)))
    (let* ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text)))))
           (head (first parts)))
      (when (and head (string= head "callback") (= (length parts) 2))
        (second parts)))))

(defun ir-callback-type-p (type-text)
  "True when TYPE-TEXT is a (callback name) type text of docs/FFI.md section 9.3."
  (not (null (ir-callback-type-name type-text))))

(defun ir-extern-inner-type-text (node)
  "Render a type node inside (ptr T), (mut-ptr T), or (slice T), allowing byte lanes
   u8/i8 and declared struct/type names in addition to canonical types."
  (let ((sym (ir-symbol-name node)))
    (cond
      ((and sym (ir-byte-lane-type-p sym)) sym)
      ((ir-canonical-type node))
      ((and sym *ir-module-env*
            (assoc sym (ir-module-env-fields *ir-module-env*) :test #'string=))
       sym)
      ((and sym *ir-module-env*
            (assoc sym (ir-module-env-types *ir-module-env*) :test #'string=))
       sym)
      (t nil))))

(defun ir-extern-type-text (node)
  "Render a type node in an extern or callback declaration before (types ...) and
   (callbacks ...) are necessarily collected. Preserves declared struct names,
   (ptr T), (mut-ptr T), (opt (ptr T)), (slice T), and (callback name)."
  (cond
    ((ir-symbol-name node) (ir-symbol-name node))
    ((ir-node-list-p node)
     (let* ((kids (ir-children node))
            (head (ir-head node))
            (n (length kids)))
       (cond
         ((and head (string= head "callback") (= n 2))
          (let ((target (ir-symbol-name (second kids))))
            (and target (format nil "(callback ~A)" target))))
         ((and head (member head '("ptr" "mut-ptr" "slice" "opt") :test #'string=) (= n 2))
          (let ((inner (ir-extern-type-text (second kids))))
            (and inner (format nil "(~A ~A)" head inner))))
         (t (ir-canonical-type node)))))
    (t nil)))

(defun ir-nullable-ptr-type-p (type-text)
  "True when TYPE-TEXT is (opt (ptr T)) or (opt (mut-ptr T))."
  (multiple-value-bind (kind payload err) (ir-opt-res-parts type-text)
    (declare (ignore err))
    (and (eq kind :opt) (ir-ptr-type-p payload))))

(defun ir-c-abi-struct-fields (type-text &optional fields-table)
  "The field alist of TYPE-TEXT when it names a struct (either a declared struct name or
   a canonical (struct ...) text), or nil otherwise."
  (let ((table (or fields-table
                   (and *ir-module-env* (ir-module-env-fields *ir-module-env*)))))
    (cond
      ((not (stringp type-text)) nil)
      ((and table (assoc type-text table :test #'string=))
       (cdr (assoc type-text table :test #'string=)))
      ((and (> (length type-text) 8)
            (string= "(struct " type-text :end2 8)
            (char= (char type-text (1- (length type-text))) #\)))
       (multiple-value-bind (nodes diags) (read-source type-text :file "<type>")
         (when (and (null diags) (= (length nodes) 1))
           (ir-type-fields (first nodes)))))
      (t nil))))

(defun ir-c-abi-type-p (type-text &key (allow-callback t) (allow-struct t) (allow-unit t)
                                    (allow-byte-lane nil) (visited nil)
                                    fields-table callbacks-table)
  "True when TYPE-TEXT is a C ABI boundary type of docs/FFI.md section 2 and section 9.
   Rejects (res T E), (opt T) where T is not a typed pointer, (fn ...), (closure ...),
   (array ...), (tuple ...), enums, and structs containing any non-C-compatible field."
  (cond
    ((not (stringp type-text)) nil)
    ((member type-text visited :test #'string=) nil)
    ((member type-text '("i32" "i64" "u32" "u64" "f32" "f64" "bool") :test #'string=) t)
    ((string= type-text "unit") allow-unit)
    ((and allow-byte-lane (ir-byte-lane-type-p type-text)) t)
    ((member type-text '("str" "bytes") :test #'string=) t)
    ((ir-slice-element-type type-text)
     (let ((elem (ir-slice-element-type type-text)))
       (ir-c-abi-type-p elem
                        :allow-callback nil
                        :allow-struct t
                        :allow-unit nil
                        :allow-byte-lane t
                        :visited visited
                        :fields-table fields-table
                        :callbacks-table callbacks-table)))
    ((ir-ptr-type-p type-text)
     (let ((pointee (ir-ptr-pointee-type type-text)))
       (ir-c-abi-type-p pointee
                        :allow-callback nil
                        :allow-struct t
                        :allow-unit nil
                        :allow-byte-lane t
                        :visited visited
                        :fields-table fields-table
                        :callbacks-table callbacks-table)))
    ((ir-nullable-ptr-type-p type-text)
     (multiple-value-bind (kind payload err) (ir-opt-res-parts type-text)
       (declare (ignore kind err))
       (ir-c-abi-type-p payload
                        :allow-callback nil
                        :allow-struct t
                        :allow-unit nil
                        :allow-byte-lane t
                        :visited visited
                        :fields-table fields-table
                        :callbacks-table callbacks-table)))
    ((ir-callback-type-p type-text)
     (and allow-callback
          (let ((cb-name (ir-callback-type-name type-text))
                (table (or callbacks-table
                           (and *ir-module-env* (ir-module-env-callbacks *ir-module-env*)))))
            (and cb-name table (not (null (assoc cb-name table :test #'string=)))))))
    ((and allow-struct (ir-c-abi-struct-fields type-text fields-table))
     (let ((fields (ir-c-abi-struct-fields type-text fields-table))
           (next-visited (cons type-text visited)))
       (and (not (null fields))
            (every (lambda (field)
                     (ir-c-abi-type-p (cdr field)
                                      :allow-callback nil
                                      :allow-struct t
                                      :allow-unit nil
                                      :allow-byte-lane t
                                      :visited next-visited
                                      :fields-table fields-table
                                      :callbacks-table callbacks-table))
                   fields))))
    (t nil)))

(defun ir-c-abi-struct-p (type-text &optional fields-table)
  "True when TYPE-TEXT is a C-compatible struct type of docs/FFI.md section 9.1."
  (and (stringp type-text)
       (not (null (ir-c-abi-struct-fields type-text fields-table)))
       (ir-c-abi-type-p type-text
                        :allow-callback nil
                        :allow-struct t
                        :allow-unit nil
                        :fields-table fields-table)))

(defun ir-c-abi-type-size-align (type-text &optional fields-table visited)
  "The (values size align) of a C ABI type of docs/FFI.md section 9."
  (cond
    ((not (stringp type-text)) (values nil nil))
    ((member type-text visited :test #'string=) (values nil nil))
    ((member type-text '("u8" "i8") :test #'string=) (values 1 1))
    ((member type-text '("bool" "i32" "u32" "f32") :test #'string=) (values 4 4))
    ((member type-text '("i64" "u64" "f64") :test #'string=) (values 8 8))
    ((string= type-text "unit") (values 0 1))
    ((or (ir-ptr-type-p type-text)
         (ir-nullable-ptr-type-p type-text)
         (ir-callback-type-p type-text))
     (values 4 4))
    ((or (member type-text '("str" "bytes") :test #'string=)
         (ir-slice-element-type type-text))
     (values 8 4))
    ((ir-c-abi-struct-fields type-text fields-table)
     (multiple-value-bind (entries total align)
         (ir-c-abi-struct-layout (ir-c-abi-struct-fields type-text fields-table)
                                 fields-table
                                 (cons type-text visited))
       (declare (ignore entries))
       (values total align)))
    (t (values nil nil))))

(defun ir-c-abi-struct-layout (fields &optional fields-table visited)
  "The deterministic layout (values entries total align) of a C-compatible struct,
   supporting scalar ABI fields, view descriptors ({ ptr, len }, size 8, align 4),
   typed pointers, nullable pointers, and nested C-compatible structs."
  (let ((offset 0)
        (max-align 1)
        (entries '()))
    (dolist (field fields)
      (multiple-value-bind (size falign)
          (ir-c-abi-type-size-align (cdr field) fields-table visited)
        (when (null size)
          (return-from ir-c-abi-struct-layout (values nil nil nil)))
        (let* ((capped (min falign 8))
               (at (ir-align-up offset capped)))
          (push (list (car field) (cdr field) at size) entries)
          (setf offset (+ at size))
          (setf max-align (max max-align capped)))))
    (values (nreverse entries) (ir-align-up offset max-align) max-align)))

(defun ir-compound-type (node)
  "Render a compound type node as canonical type text, or nil when invalid."
  (let* ((kids (ir-children node))
         (head (ir-head node))
         (n (length kids)))
    (cond
      ((and head (string= head "fn"))
       (ir-fn-type-node-text node))
      ((and head (string= head "callback"))
       (let ((target (and (= n 2) (ir-symbol-name (second kids)))))
         (and target (format nil "(callback ~A)" target))))
      ((and head (string= head "dyn"))
       (let ((tname (and (= n 2) (ir-symbol-name (second kids)))))
         (and tname (ir-dyn-type-text tname))))
      ((and head (member head '("ptr" "mut-ptr" "slice" "chan-tx" "chan-rx") :test #'string=))
       (let ((inner (and (= n 2) (ir-extern-inner-type-text (second kids)))))
         (and inner (format nil "(~A ~A)" head inner))))
      ((and head (string= head "opt"))
       (let ((inner (and (= n 2) (ir-canonical-type (second kids)))))
         (and inner (format nil "(opt ~A)" inner))))
      ((and head (member head '("own" "borrow" "borrow-mut") :test #'string=))
       (let ((inner (and (= n 2) (ir-type-text (second kids)))))
         (and inner (format nil "(~A ~A)" head inner))))
      ((and head (string= head "array"))
       (let ((inner (and (= n 3) (ir-canonical-type (second kids))))
             (size (ir-size-text (third kids))))
         (and inner size (format nil "(array ~A ~A)" inner size))))
      ((and head (string= head "res"))
       (let ((ok (and (= n 3) (ir-canonical-type (second kids)) (ir-canonical-type (third kids)))))
         (and ok (format nil "(res ~A ~A)" (ir-canonical-type (second kids))
                         (ir-canonical-type (third kids))))))
      ((and head (string= head "tuple"))
       (let ((parts (mapcar #'ir-canonical-type (rest kids))))
         (and (every #'identity parts)
              (format nil "(tuple~{ ~A~})" parts))))
      ((and head (member head '("struct" "enum") :test #'string=))
       (ir-labelled-type head (rest kids)))
      (t nil))))

(defun ir-chan-endpoint-type-p (type-text)
  "True when TYPE-TEXT is a (chan-tx T) or (chan-rx T) endpoint type (#187)."
  (and (stringp type-text)
       (or (and (>= (length type-text) 9) (string= "(chan-tx " (subseq type-text 0 9)))
           (and (>= (length type-text) 9) (string= "(chan-rx " (subseq type-text 0 9))))))

(defun ir-canonical-type (node)
  "Render a type node to canonical text, or nil when it is not a concrete type.
   The surface lowerer of issue #64 quotes an (opt T) or a (res T E) type as one symbol
   whose name is already the canonical text of the type, so a symbol that names one is
   accepted exactly like the compound node it was lowered from."
  (cond
    ((ir-symbol-name node)
     (let ((name (ir-symbol-name node)))
       (cond
         ((member name *ir-scalar-types* :test #'string=) name)
         ((not (null (nth-value 0 (ir-opt-res-parts name)))) name)
         ((not (null (ir-slice-element-type name))) name)
         ((ir-ptr-type-p name) name)
         ((ir-chan-endpoint-type-p name) name)
         ((ir-callback-type-p name) name)
         ((ir-ownership-type-p name) name)
         ((nth-value 3 (ir-fn-type-parts name)) name)
         ((nth-value 3 (ir-closure-type-parts name)) name)
         ((ir-dyn-type-p name) name)
         (t nil))))
    ((ir-node-list-p node) (ir-compound-type node))
    (t nil)))

(defun ir-type-text (node)
  "Canonical text for a type node, resolving declared type names as well."
  (or (ir-canonical-type node)
      (let ((name (ir-symbol-name node)))
        (and name
             *ir-module-env*
             (let ((entry (assoc name (ir-module-env-types *ir-module-env*) :test #'string=)))
               (and entry (cdr entry)))))))

(defun ir-type-fail (node context)
  "Report an invalid type node and return nil."
  (ir-diag "DRG-E3003" (ir-span node)
           :expected "a Core IR type"
           :found (ir-describe node)
           :message (format nil "~A is not a valid v0.1 Core IR type." context)
           :repair-hint "use unit, bool, i32, i64, u32, u64, f32, f64, str, bytes, or a ptr, slice, array, struct, or enum type")
  nil)

(defun ir-resolve-type (node context)
  "Type text for node, reporting a diagnostic when the type is invalid."
  (or (ir-type-text node) (ir-type-fail node context)))

(defun ir-pointer-type-p (type-text)
  "True when TYPE-TEXT is a type whose value is an i32 pointer into linear memory.
   An (opt T) and a (res T E) value live in a tagged union, exactly like an enum value of
   issue #63, so the memory instructions of issue #63 accept an opt or a res type in place
   of a bare i32 pointer. An ownership wrapper around a pointer type preserves its
   underlying representation."
  (let ((base (if (stringp type-text) (ir-unwrap-ownership-type type-text) nil)))
    (and (stringp base)
         (or (string= base "i32")
             (not (null (nth-value 0 (ir-opt-res-parts base))))))))

;;; -------------------------------------------------------------------------------------
;;; Effect sets
;;; -------------------------------------------------------------------------------------

(defun ir-parse-effects (node)
  "Return the non pure effect tags of an (effects ...) member as a list of strings."
  (let ((names '()))
    (dolist (tag (rest (ir-children node)))
      (let ((name (ir-symbol-name tag)))
        (cond
          ((null name)
           (ir-diag "DRG-E3004" (ir-span tag)
                    :expected "an effect tag"
                    :found (ir-describe tag)
                    :message "An effect set entry must be a bare effect tag."
                    :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe, net, clock, proc, threads, conc"))
          ((not (member name *ir-effect-tags* :test #'string=))
           (ir-diag "DRG-E3004" (ir-span tag)
                    :expected *ir-effect-tags*
                    :found name
                    :message (format nil "Unknown effect tag ~A." name)
                    :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe, net, clock, proc, threads, conc"))
          ((member name names :test #'string=)
           (ir-diag "DRG-E3004" (ir-span tag)
                    :expected "a distinct effect tag"
                    :found name
                    :message (format nil "Effect tag ~A is declared twice." name)
                    :repair-hint "remove the duplicate effect tag"))
          (t (push name names)))))
    (setf names (nreverse names))
    (cond
      ((null names)
       (ir-diag "DRG-E3004" (ir-span node)
                :expected "at least one effect tag"
                :found "an empty effect set"
                :message "An effect set must contain at least one tag."
                :repair-hint "write (effects pure) for a function with no effects")
       nil)
      ((and (member "pure" names :test #'string=) (> (length names) 1))
       (ir-diag "DRG-E3004" (ir-span node)
                :expected '("pure")
                :found names
                :message "The pure effect cannot be combined with another effect tag."
                :repair-hint "remove pure or remove the other effect tags")
       nil)
      (t (remove-if (lambda (name) (string= name "pure")) names)))))

(defun ir-require-effect (tag span sig context)
  "Report DRG-E3004 when the enclosing function does not declare tag."
  (let ((declared (ir-signature-effects sig)))
    (unless (member tag declared :test #'string=)
      (ir-diag "DRG-E3004" span
               :expected (list tag)
               :found declared
               :message (format nil "~A requires the ~A effect, which ~A does not declare."
                                context tag (ir-signature-name sig))
               :repair-hint (format nil "declare the ~A effect on ~A" tag (ir-signature-name sig))))
    nil))

;;; -------------------------------------------------------------------------------------
;;; Atoms, literals, and opcodes
;;; -------------------------------------------------------------------------------------

(defun ir-literal-type (node)
  "The Core IR type of a literal node, or nil when node is not a literal."
  (case (ast-node-kind node)
    (:int (getf (ast-node-value node) :type))
    (:float (getf (ast-node-value node) :type))
    (:bool "bool")
    (:unit "unit")
    (:string "str")
    (:bytes "bytes")
    (otherwise nil)))

(defun ir-atom-type (node scope sig)
  "The type of an atom node. Reports DRG-E3001 for an unbound symbol."
  (declare (ignore sig))
  (cond
    ((null node) nil)
    ((ir-symbol-name node)
     (let* ((name (ir-symbol-name node))
            (entry (assoc name scope :test #'string=)))
       (if entry
           (cdr entry)
           (progn
             (ir-diag "DRG-E3001" (ir-span node)
                      :expected "a parameter, local, temporary, or global in scope"
                      :found name
                      :message (format nil "Symbol ~A has no binding in scope." name)
                      :repair-hint (format nil "declare ~A as a parameter, a local, or a global" name))
             nil))))
    ((ir-node-list-p node)
     (ir-diag "DRG-E3003" (ir-span node)
              :expected "an atom"
              :found (ir-describe node)
              :message "An operand must be an atom, not a compound expression."
              :repair-hint "bind the expression to a temporary first")
     nil)
    (t
     (let ((type (ir-literal-type node)))
       (unless type
         (ir-diag "DRG-E3003" (ir-span node)
                  :expected "an atom"
                  :found (ir-describe node)
                  :message "Node is not a Core IR atom."
                  :repair-hint "use a literal, a parameter, a local, or a temporary"))
       type))))

(defun ir-expr-type (node scope labels sig)
  "The type of node when it may be an atom or an instruction."
  (cond
    ((null node) nil)
    ((ir-node-list-p node) (nth-value 0 (ir-check-instruction node scope labels sig)))
    (t (ir-atom-type node scope sig))))

(defun ir-opcode-parts (name)
  "Split a typed opcode such as i32.add into its type prefix and operation name."
  (let ((dot (and (stringp name) (position #\. name))))
    (if (null dot)
        (values nil nil)
        (values (subseq name 0 dot) (subseq name (1+ dot))))))

(defun ir-comparison-op-p (op)
  (and (stringp op)
       (or (member op '("eq" "ne" "lt" "gt" "le" "ge")
                   :test #'string=)
           (member op '("lt-s" "le-s" "gt-s" "ge-s" "lt-u" "le-u" "gt-u" "ge-u")
                   :test #'string=))))

(defun ir-trapping-op-p (op)
  (and (stringp op)
       (>= (length op) 3)
       (or (string= "div" (subseq op 0 3))
           (string= "rem" (subseq op 0 3)))))

(defun ir-binary-op-valid-p (prefix op)
  (cond
    ((member prefix *ir-integer-prefixes* :test #'string=)
     (member op *ir-integer-binary-ops* :test #'string=))
    ((member prefix *ir-float-prefixes* :test #'string=)
     (member op *ir-float-binary-ops* :test #'string=))
    ((string= prefix "bool")
     (member op *ir-bool-binary-ops* :test #'string=))
    (t nil)))

(defun ir-unary-op-valid-p (prefix op)
  (cond
    ((member prefix *ir-integer-prefixes* :test #'string=)
     (member op *ir-integer-unary-ops* :test #'string=))
    ((member prefix *ir-float-prefixes* :test #'string=)
     (member op *ir-float-unary-ops* :test #'string=))
    ((string= prefix "bool")
     (member op *ir-bool-unary-ops* :test #'string=))
     (t nil)))

;;; -------------------------------------------------------------------------------------
;;; Signature and registry lookup
;;; -------------------------------------------------------------------------------------

(defun ir-fn-lookup (name)
  (cdr (assoc name (ir-module-env-fns *ir-module-env*) :test #'string=)))

(defun ir-signature-param-types (sig)
  (mapcar #'cdr (ir-signature-params sig)))

(defun ir-register-fn (sig)
  (push (cons (ir-signature-name sig) sig) (ir-module-env-fns *ir-module-env*))
  sig)

;;; -------------------------------------------------------------------------------------
;;; Built-in boundary functions
;;; -------------------------------------------------------------------------------------
;;;
;;; A built-in is a Core IR function the language provides instead of the module. The io
;;; surface is the capability gated table *ir-io-builtins* of issue #74: print-i32,
;;; print-str, print-i64, print-f64, and proc-exit, each one writing to the host or
;;; terminating the host process under the io effect. The fs and env shims of issue #75 are
;;; the capability gated table *ir-host-builtins*: fs-read-file and fs-write-file under the
;;; fs effect, and env-argc, env-get-arg, and env-get-var under the env effect, each one
;;; returning the i32 byte count it transferred or -1i32. The linear memory primitives of
;;; issue #54 and issue #65 read and write the widths of *ir-memory-ops* under the alloc
;;; effect. A module may call any of them bare, as (print-i32 value), or through the call
;;; form, as (call print-i32 value); both spellings check identically through the built-in
;;; signature, so the arity, the argument types, and the required effect are the same.

;;; -------------------------------------------------------------------------------------
;;; Linear memory primitives (issue #54 and issue #65)
;;; -------------------------------------------------------------------------------------
;;;
;;; *ir-memory-ops* is the single normative table of the linear memory primitives. The
;;; checker, the surface lowerer, and both backends read it, so the checked signature of
;;; a primitive and the instruction each backend emits can never disagree.
;;;
;;; Each entry is (name kind val-type byte-width wasm-op wasm-align), where kind is :load
;;; or :store, val-type is the Core IR type the value of the access carries, byte-width is
;;; the number of bytes the access touches, wasm-op is the exact WebAssembly mnemonic, and
;;; wasm-align is the alignment exponent, the base two logarithm of the access width.
;;;
;;; Two rules of the table are worth spelling out. First, a load takes one i32 byte offset
;;; and returns its val-type, while a store takes that offset and one value of val-type and
;;; returns unit; every one of them requires the alloc effect on the caller. Second, the
;;; single byte primitives mem-load-u8 and mem-store-u8 carry u32 as their val-type, because
;;; u8 is not a standalone surface scalar type of the v0.1 checker: a single byte write
;;; stores the low eight bits of the low byte of the u32 value and a single byte read
;;; zero extends the byte it loads into the range 0..255 of a u32.

(defparameter *ir-memory-ops*
  '(;; four byte signed and unsigned integer accesses
    ("mem-load-i32"  :load  "i32" 4 "i32.load"    2)
    ("mem-store-i32" :store "i32" 4 "i32.store"   2)
    ("mem-load-u32"  :load  "u32" 4 "i32.load"    2)
    ("mem-store-u32" :store "u32" 4 "i32.store"   2)
    ;; eight byte signed and unsigned integer accesses
    ("mem-load-i64"  :load  "i64" 8 "i64.load"    3)
    ("mem-store-i64" :store "i64" 8 "i64.store"   3)
    ("mem-load-u64"  :load  "u64" 8 "i64.load"    3)
    ("mem-store-u64" :store "u64" 8 "i64.store"   3)
    ;; four and eight byte float accesses, which transfer the raw bit pattern
    ("mem-load-f32"  :load  "f32" 4 "f32.load"    2)
    ("mem-store-f32" :store "f32" 4 "f32.store"   2)
    ("mem-load-f64"  :load  "f64" 8 "f64.load"    3)
    ("mem-store-f64" :store "f64" 8 "f64.store"   3)
    ;; single byte accesses, whose v0.1 value carrier is u32
    ("mem-load-u8"   :load  "u32" 1 "i32.load8_u" 0)
    ("mem-store-u8"  :store "u32" 1 "i32.store8"  0))
  "The single normative table of the linear memory primitives, keyed by Core IR name.")

(defun ir-memory-op-spec (name)
  "The entry of name in *ir-memory-ops*, or nil when name is not a memory primitive."
  (and (stringp name)
       (assoc name *ir-memory-ops* :test #'string=)))

(defun ir-memory-op-kind (spec)
  "The :load or :store kind of one *ir-memory-ops* entry."
  (second spec))

(defun ir-memory-op-value-type (spec)
  "The Core IR type carried by the value of one *ir-memory-ops* entry."
  (third spec))

(defun ir-memory-op-byte-width (spec)
  "The number of bytes one *ir-memory-ops* entry transfers."
  (fourth spec))

(defun ir-memory-op-wasm-mnemonic (spec)
  "The WebAssembly mnemonic one *ir-memory-ops* entry emits, or :noop."
  (fifth spec))

(defun ir-memory-op-wasm-align (spec)
  "The WebAssembly alignment exponent of one *ir-memory-ops* entry."
  (sixth spec))

(defun ir-memory-op-store-p (spec)
  "True when the *ir-memory-ops* entry spec is a store."
  (and spec (eq :store (ir-memory-op-kind spec))))

(defun ir-memory-op-signature (spec)
  "The built-in signature of one *ir-memory-ops* entry."
  (let ((store-p (ir-memory-op-store-p spec))
        (value-type (ir-memory-op-value-type spec)))
    (make-ir-signature :name (first spec)
                       :params (if store-p
                                   (list (cons "addr" "i32") (cons "value" value-type))
                                   (list (cons "addr" "i32")))
                       :ret (if store-p "unit" value-type)
                       :effects '("alloc")
                       :import-p t)))

;;; -------------------------------------------------------------------------------------
;;; Deterministic arena primitives (issue #66)
;;; -------------------------------------------------------------------------------------
;;;
;;; The arena of issue #66 is the deterministic bump allocator of the 64 KiB linear memory
;;; page. Address 0..7 is the null sentinel of docs/ABI.md, so the heap pointer starts at
;;; 8 and every allocation is eight byte aligned. The three primitives are:
;;;
;;;   (alloc-bytes size)  (size i32) -> i32  ! (alloc)
;;;   (arena-mark)        () -> i32          ! (alloc)
;;;   (arena-reset mark)  (mark i32) -> unit ! (alloc)
;;;
;;; All three require the alloc effect on the caller, exactly like the linear memory
;;; primitives of *ir-memory-ops*, because they mutate the shared heap pointer.
;;;
;;; Issue #107 adds the two dynamic linear memory primitives, which live in the same table
;;; because they act on the very memory the arena allocates from and need the same effect:
;;;
;;;   (mem-pages)           () -> i32          ! (alloc)
;;;   (mem-grow delta)      (delta i32) -> i32 ! (alloc)
;;;
;;; mem-pages is the page count of the linear memory in 64 KiB units, and mem-grow grows it
;;; by delta pages and returns the previous page count, or -1i32 when the module would pass
;;; its configured maximum. The alloc-bytes primitive grows memory by itself, so a caller
;;; never has to grow it before an allocation.

(defparameter *ir-arena-builtins*
  '(;; name param-types return-type
    ("alloc-bytes" (("size" . "i32")) "i32")
    ("arena-mark" () "i32")
    ("arena-reset" (("mark" . "i32")) "unit")
    ("mem-pages" () "i32")
    ("mem-grow" (("delta" . "i32")) "i32"))
  "The arena primitives of issue #66 and the dynamic linear memory primitives of issue #107:
  the name, the ordered parameters, and the return type.")

(defun ir-arena-builtin-p (name)
  "True when name is one of the arena primitives of issue #66 or the dynamic linear
   memory primitives of issue #107."
  (and (stringp name)
       (not (null (assoc name *ir-arena-builtins* :test #'string=)))))

(defun ir-arena-builtin-signature (entry)
  "The built-in signature of one *ir-arena-builtins* entry."
  (make-ir-signature :name (first entry)
                     :params (second entry)
                     :ret (third entry)
                     :effects '("alloc")
                     :import-p t))

(defparameter *ir-io-builtins*
  '(;; name parameters return type wasm import field wasm parameter types
    ("print-i32" (("value" . "i32")) "unit" "print_i32" ("i32"))
    ("print-str" (("value" . "str")) "unit" "print_str" ("i32" "i32"))
    ("print-i64" (("value" . "i64")) "unit" "print_i64" ("i64"))
    ("print-f64" (("value" . "f64")) "unit" "print_f64" ("f64"))
    ("proc-exit" (("code" . "i32")) "unit" "proc_exit" ("i32")))
  "The capability gated io primitives of v0.1 Core IR, keyed by Core IR name.
   Each entry is (name parameters return-type wasm-import-field wasm-parameter-types).
   Every one of them returns unit, requires the io effect on the caller, and is the single
   source both backends read, so the checked signature and the host import never disagree.")

(defun ir-io-builtin-p (name)
  "True when name is one of the capability gated io primitives."
  (and (stringp name)
       (not (null (assoc name *ir-io-builtins* :test #'string=)))))

(defun ir-io-builtin-entry (name)
  "The *ir-io-builtins* entry of name, or nil."
  (and (stringp name) (assoc name *ir-io-builtins* :test #'string=)))

(defun ir-io-import-field (name)
  "The WebAssembly import field of the io primitive name, or nil."
  (fourth (ir-io-builtin-entry name)))

(defun ir-io-wasm-param-types (name)
  "The WebAssembly parameter types of the io primitive name, or nil."
  (fifth (ir-io-builtin-entry name)))

(defun ir-io-builtin-signature (entry)
  "The built-in signature of one *ir-io-builtins* entry."
  (make-ir-signature :name (first entry)
                     :params (second entry)
                     :ret (third entry)
                     :effects '("io")
                     :import-p t))

;;; -------------------------------------------------------------------------------------
;;; Capability gated fs and env host shims (issue #75)
;;; -------------------------------------------------------------------------------------
;;;
;;; The fs and env shims are the host boundary primitives of docs/CAPABILITIES.md. Like the
;;; io primitives of issue #74 they are provided by the language, they are named in exactly
;;; one table that the checker and both backends read, and every caller has to declare the
;;; effect the shim carries. Unlike the io primitives they return an i32 outcome instead of
;;; unit, so a caller can react to a missing file or an absent variable: every shim returns
;;; the number of bytes it transferred, and -1i32 when the host operation failed or the
;;; resource does not exist. A byte buffer argument is a plain (ptr, len) or (ptr, cap) pair
;;; of i32 word offsets into the linear memory of the module, so a shim never allocates and
;;; never grows the memory by itself.
;;;
;;; Each entry is (name parameters return-type wasm-import-field wasm-parameter-types
;;; effect). The first five elements have the same shape as an *ir-io-builtins* entry, so
;;; the WebAssembly backend walks both tables with the same accessors.

(defparameter *ir-host-builtins*
  '(;; name parameters return type wasm import field wasm parameter types effect
    ("fs-read-file"
     (("path-ptr" . "i32") ("path-len" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32"))
     "i32" "fs_read_file" ("i32" "i32" "i32" "i32") "fs")
    ("fs-write-file"
     (("path-ptr" . "i32") ("path-len" . "i32") ("data-ptr" . "i32") ("data-len" . "i32"))
     "i32" "fs_write_file" ("i32" "i32" "i32" "i32") "fs")
    ;; streaming file descriptor and directory I/O shims (issue #184, docs/FS_IO.md)
    ("fs-open"
     (("path-ptr" . "i32") ("path-len" . "i32") ("flags" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_open" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-read"
     (("handle" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_read" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-write"
     (("handle" . "i32") ("data-ptr" . "i32") ("data-len" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_write" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-seek"
     (("handle" . "i32") ("offset" . "i32") ("whence" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_seek" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-flush"
     (("handle" . "i32"))
     "i32" "fs_flush" ("i32") "fs")
    ("fs-close"
     (("handle" . "i32"))
     "i32" "fs_close" ("i32") "fs")
    ("fs-stat"
     (("path-ptr" . "i32") ("path-len" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_stat" ("i32" "i32" "i32") ("fs" "alloc"))
    ("fs-mkdir"
     (("path-ptr" . "i32") ("path-len" . "i32") ("mode" . "i32"))
     "i32" "fs_mkdir" ("i32" "i32" "i32") ("fs" "alloc"))
    ("fs-readdir"
     (("dir-handle" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32") ("res-ptr" . "i32"))
     "i32" "fs_readdir" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-rename"
     (("old-ptr" . "i32") ("old-len" . "i32") ("new-ptr" . "i32") ("new-len" . "i32"))
     "i32" "fs_rename" ("i32" "i32" "i32" "i32") ("fs" "alloc"))
    ("fs-remove"
     (("path-ptr" . "i32") ("path-len" . "i32") ("flags" . "i32"))
     "i32" "fs_remove" ("i32" "i32" "i32") ("fs" "alloc"))
    ("env-argc" () "i32" "env_argc" () "env")
    ("env-get-arg"
     (("index" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32"))
     "i32" "env_get_arg" ("i32" "i32" "i32") "env")
    ("env-get-var"
     (("name-ptr" . "i32") ("name-len" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32"))
     "i32" "env_get_var" ("i32" "i32" "i32" "i32") "env")
    ;; capability gated TCP/UDP sockets and polling (issue #185, docs/NET_IO.md)
    ("tcp-listen"
     (("addr-ptr" . "i32") ("backlog" . "i32") ("res-ptr" . "i32"))
     "i32" "net_tcp_listen" ("i32" "i32" "i32") ("net" "alloc"))
    ("tcp-accept"
     (("listener" . "i32") ("res-ptr" . "i32") ("addr-ptr" . "i32"))
     "i32" "net_tcp_accept" ("i32" "i32" "i32") ("net" "alloc"))
    ("tcp-connect"
     (("addr-ptr" . "i32") ("res-ptr" . "i32"))
     "i32" "net_tcp_connect" ("i32" "i32") ("net" "alloc"))
    ("sock-read"
     (("sock" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32") ("res-ptr" . "i32"))
     "i32" "net_sock_read" ("i32" "i32" "i32" "i32") ("net" "alloc"))
    ("sock-write"
     (("sock" . "i32") ("data-ptr" . "i32") ("data-len" . "i32") ("res-ptr" . "i32"))
     "i32" "net_sock_write" ("i32" "i32" "i32" "i32") ("net" "alloc"))
    ("udp-bind"
     (("addr-ptr" . "i32") ("res-ptr" . "i32"))
     "i32" "net_udp_bind" ("i32" "i32") ("net" "alloc"))
    ("udp-send"
     (("sock" . "i32") ("addr-ptr" . "i32") ("data-ptr" . "i32") ("data-len" . "i32") ("res-ptr" . "i32"))
     "i32" "net_udp_send" ("i32" "i32" "i32" "i32" "i32") ("net" "alloc"))
    ("udp-recv"
     (("sock" . "i32") ("out-ptr" . "i32") ("out-cap" . "i32") ("res-ptr" . "i32") ("addr-ptr" . "i32"))
     "i32" "net_udp_recv" ("i32" "i32" "i32" "i32" "i32") ("net" "alloc"))
    ("sock-close"
     (("sock" . "i32"))
     "i32" "net_sock_close" ("i32") "net")
    ("poll"
     (("entries-ptr" . "i32") ("entry-count" . "i32") ("timeout-ms" . "i32") ("results-ptr" . "i32") ("count-ptr" . "i32"))
     "i32" "net_poll" ("i32" "i32" "i32" "i32" "i32") ("net" "alloc"))
    ;; capability gated clocks, timers, processes, and signals (issue #186, docs/OS_RUNTIME.md)
    ("clock-monotonic-ns"
     (("res-ptr" . "i32"))
     "i32" "clock_monotonic_ns" ("i32") ("clock" "alloc"))
    ("clock-wall-utc"
     (("res-ptr" . "i32"))
     "i32" "clock_wall_utc" ("i32") ("clock" "alloc"))
    ("sleep-ns"
     (("duration" . "i64"))
     "i32" "sleep_ns" ("i64") "clock")
    ("proc-spawn"
     (("path-ptr" . "i32") ("path-len" . "i32") ("argv-ptr" . "i32") ("argv-len" . "i32")
      ("env-ptr" . "i32") ("env-len" . "i32") ("flags" . "i32") ("res-ptr" . "i32"))
     "i32" "proc_spawn" ("i32" "i32" "i32" "i32" "i32" "i32" "i32" "i32") ("proc" "alloc"))
    ("proc-wait"
     (("handle" . "i32") ("timeout-ns" . "i64") ("res-ptr" . "i32"))
     "i32" "proc_wait" ("i32" "i64" "i32") ("proc" "alloc"))
    ("proc-kill"
     (("handle" . "i32") ("signal" . "i32"))
     "i32" "proc_kill" ("i32" "i32") "proc")
    ("proc-close"
     (("handle" . "i32"))
     "i32" "proc_close" ("i32") "proc")
    ("proc-stdin"
     (("handle" . "i32") ("res-ptr" . "i32"))
     "i32" "proc_stdin" ("i32" "i32") ("proc" "alloc"))
    ("proc-stdout"
     (("handle" . "i32") ("res-ptr" . "i32"))
     "i32" "proc_stdout" ("i32" "i32") ("proc" "alloc"))
    ("proc-stderr"
     (("handle" . "i32") ("res-ptr" . "i32"))
     "i32" "proc_stderr" ("i32" "i32") ("proc" "alloc"))
    ("signal-watch"
     (("signal" . "i32"))
     "i32" "signal_watch" ("i32") "proc")
    ("signal-poll"
     (("out-ptr" . "i32") ("out-cap" . "i32") ("count-ptr" . "i32"))
     "i32" "signal_poll" ("i32" "i32" "i32") ("proc" "alloc"))
    ("signal-unwatch"
     (("signal" . "i32"))
     "i32" "signal_unwatch" ("i32") "proc")
    ;; capability gated OS threads, atomics, mutexes, and condvars (issue #188, docs/THREADS.md)
    ("atomic-i32-new"
     (("init" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i32_new" ("i32" "i32") ("alloc" "threads"))
    ("atomic-i32-load"
     (("cell" . "i32") ("order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i32_load" ("i32" "i32" "i32") ("alloc" "threads"))
    ("atomic-i32-store"
     (("cell" . "i32") ("value" . "i32") ("order" . "i32"))
     "i32" "atomic_i32_store" ("i32" "i32" "i32") "threads")
    ("atomic-i32-add"
     (("cell" . "i32") ("delta" . "i32") ("order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i32_add" ("i32" "i32" "i32" "i32") ("alloc" "threads"))
    ("atomic-i32-cas"
     (("cell" . "i32") ("expected" . "i32") ("desired" . "i32")
      ("ok-order" . "i32") ("fail-order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i32_cas" ("i32" "i32" "i32" "i32" "i32" "i32") ("alloc" "threads"))
    ("atomic-i64-new"
     (("init" . "i64") ("res-ptr" . "i32"))
     "i32" "atomic_i64_new" ("i64" "i32") ("alloc" "threads"))
    ("atomic-i64-load"
     (("cell" . "i32") ("order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i64_load" ("i32" "i32" "i32") ("alloc" "threads"))
    ("atomic-i64-store"
     (("cell" . "i32") ("value" . "i64") ("order" . "i32"))
     "i32" "atomic_i64_store" ("i32" "i64" "i32") "threads")
    ("atomic-i64-add"
     (("cell" . "i32") ("delta" . "i64") ("order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i64_add" ("i32" "i64" "i32" "i32") ("alloc" "threads"))
    ("atomic-i64-cas"
     (("cell" . "i32") ("expected" . "i64") ("desired" . "i64")
      ("ok-order" . "i32") ("fail-order" . "i32") ("res-ptr" . "i32"))
     "i32" "atomic_i64_cas" ("i32" "i64" "i64" "i32" "i32" "i32") ("alloc" "threads"))
    ("mutex-new"
     (("res-ptr" . "i32"))
     "i32" "mutex_new" ("i32") ("alloc" "threads"))
    ("mutex-lock"
     (("mutex" . "i32"))
     "i32" "mutex_lock" ("i32") "threads")
    ("mutex-try-lock"
     (("mutex" . "i32") ("res-ptr" . "i32"))
     "i32" "mutex_try_lock" ("i32" "i32") ("alloc" "threads"))
    ("mutex-unlock"
     (("mutex" . "i32"))
     "i32" "mutex_unlock" ("i32") "threads")
    ("mutex-close"
     (("mutex" . "i32"))
     "i32" "mutex_close" ("i32") "threads")
    ("condvar-new"
     (("res-ptr" . "i32"))
     "i32" "condvar_new" ("i32") ("alloc" "threads"))
    ("condvar-wait"
     (("condvar" . "i32") ("mutex" . "i32") ("res-ptr" . "i32"))
     "i32" "condvar_wait" ("i32" "i32" "i32") ("alloc" "threads"))
    ("condvar-wait-timeout-ns"
     (("condvar" . "i32") ("mutex" . "i32") ("timeout-ns" . "i64") ("res-ptr" . "i32"))
     "i32" "condvar_wait_timeout_ns" ("i32" "i32" "i64" "i32") ("alloc" "threads"))
    ("condvar-signal"
     (("condvar" . "i32"))
     "i32" "condvar_signal" ("i32") "threads")
    ("condvar-broadcast"
     (("condvar" . "i32"))
     "i32" "condvar_broadcast" ("i32") "threads")
    ("condvar-close"
     (("condvar" . "i32"))
     "i32" "condvar_close" ("i32") "threads")
    ("thread-spawn"
     (("entry" . "i32") ("arg" . "i32") ("res-ptr" . "i32"))
     "i32" "thread_spawn" ("i32" "i32" "i32") ("alloc" "threads"))
    ("thread-join"
     (("thread" . "i32") ("res-ptr" . "i32"))
     "i32" "thread_join" ("i32" "i32") ("alloc" "threads"))
    ("thread-yield"
     ()
     "i32" "thread_yield" () "threads"))
  "The capability gated fs, env, net, clock, proc, and threads host shims of issues #75,
   #184, #185, #186, and #188, keyed by Core IR name. Every entry is (name parameters
   return-type wasm-import-field wasm-parameter-types effect), where effect is either one
   effect tag string or a list of effect tag strings, so the checked signature, the
   WebAssembly import, and the C99 helper of one shim always agree.")

(defparameter *ir-net-builtin-names*
  '("tcp-listen" "tcp-accept" "tcp-connect" "sock-read" "sock-write"
    "udp-bind" "udp-send" "udp-recv" "sock-close" "poll")
  "The capability gated TCP/UDP socket and polling built-in names of issue #185.")

(defun ir-net-builtin-p (name)
  "True when name is one of the capability gated net host shims of issue #185."
  (and (stringp name)
       (not (null (member name *ir-net-builtin-names* :test #'string=)))))

(defparameter *ir-os-builtin-names*
  '("clock-monotonic-ns" "clock-wall-utc" "sleep-ns"
    "proc-spawn" "proc-wait" "proc-kill" "proc-close"
    "proc-stdin" "proc-stdout" "proc-stderr"
    "signal-watch" "signal-poll" "signal-unwatch")
  "The capability gated clock, timer, process, and signal built-in names of issue #186.")

(defun ir-os-builtin-p (name)
  "True when name is one of the capability gated clock or proc host shims of issue #186."
  (and (stringp name)
       (not (null (member name *ir-os-builtin-names* :test #'string=)))))

(defparameter *ir-threads-builtin-names*
  '("atomic-i32-new" "atomic-i32-load" "atomic-i32-store" "atomic-i32-add" "atomic-i32-cas"
    "atomic-i64-new" "atomic-i64-load" "atomic-i64-store" "atomic-i64-add" "atomic-i64-cas"
    "mutex-new" "mutex-lock" "mutex-try-lock" "mutex-unlock" "mutex-close"
    "condvar-new" "condvar-wait" "condvar-wait-timeout-ns"
    "condvar-signal" "condvar-broadcast" "condvar-close"
    "thread-spawn" "thread-join" "thread-yield")
  "The capability gated OS threads, atomics, mutex, and condvar built-in names of issue #188.")

(defun ir-threads-builtin-p (name)
  "True when name is one of the capability gated threads host shims of issue #188."
  (and (stringp name)
       (not (null (member name *ir-threads-builtin-names* :test #'string=)))))

;;; Isolated-arena actors, typed channels, and deterministic scheduler (issue #187, docs/ACTORS.md).
;;; These 14 primitives are kept in their own table (NOT *ir-host-builtins* or
;;; *ir-capability-builtins*) because WebAssembly executes them inside guest code with
;;; zero host imports for scheduling, zero Wasm threads, and zero shared memory.

(defparameter *ir-actor-builtins*
  '(("chan-new"
     (("cap" . "i32") ("tx-ptr" . "i32") ("rx-ptr" . "i32"))
     "i32" "chan_new" ("i32" "i32" "i32") ("alloc" "conc"))
    ("chan-send"
     (("tx" . "i32") ("payload-ptr" . "i32"))
     "i32" "chan_send" ("i32" "i32") ("alloc" "conc"))
    ("chan-try-send"
     (("tx" . "i32") ("payload-ptr" . "i32") ("outcome-ptr" . "i32"))
     "i32" "chan_try_send" ("i32" "i32" "i32") ("alloc" "conc"))
    ("chan-recv"
     (("rx" . "i32") ("out-ptr" . "i32"))
     "i32" "chan_recv" ("i32" "i32") ("alloc" "conc"))
    ("chan-try-recv"
     (("rx" . "i32") ("out-ptr" . "i32") ("outcome-ptr" . "i32"))
     "i32" "chan_try_recv" ("i32" "i32" "i32") ("alloc" "conc"))
    ("chan-len"
     (("rx" . "i32") ("res-ptr" . "i32"))
     "i32" "chan_len" ("i32" "i32") ("alloc" "conc"))
    ("actor-spawn"
     (("entry" . "i32") ("cap" . "i32") ("arg-ptr" . "i32") ("res-ptr" . "i32"))
     "i32" "actor_spawn" ("i32" "i32" "i32" "i32") ("alloc" "conc"))
    ("actor-self"
     (("res-ptr" . "i32"))
     "i32" "actor_self" ("i32") ("alloc" "conc"))
    ("actor-join"
     (("actor" . "i32") ("res-ptr" . "i32"))
     "i32" "actor_join" ("i32" "i32") ("alloc" "conc"))
    ("sched-fuel"
     (("res-ptr" . "i32"))
     "i32" "sched_fuel" ("i32") ("alloc" "conc"))
    ("chan-close-tx"
     (("tx" . "i32"))
     "i32" "chan_close_tx" ("i32") "conc")
    ("chan-close-rx"
     (("rx" . "i32"))
     "i32" "chan_close_rx" ("i32") "conc")
    ("actor-stop"
     (("actor" . "i32"))
     "i32" "actor_stop" ("i32") "conc")
    ("actor-yield"
     ()
     "i32" "actor_yield" () "conc"))
  "The 14 Core IR actor and channel built-ins of issue #187 (docs/ACTORS.md section 6.1).")

(defparameter *ir-actor-builtin-names*
  (mapcar #'first *ir-actor-builtins*)
  "The 14 actor and channel built-in names of issue #187.")

(defparameter *ir-actor-chan-max-cap* 64
  "DRG_CHAN_MAX_CAP of docs/ACTORS.md section 6.3.")

(defparameter *ir-actor-max-handles* 16
  "DRG_ACTOR_MAX_HANDLES of docs/ACTORS.md section 6.3.")

(defparameter *ir-chan-max-handles* 32
  "DRG_CHAN_MAX_HANDLES of docs/ACTORS.md section 6.3.")

(defparameter *ir-sched-quantum* 1024
  "DRG_SCHED_QUANTUM of docs/ACTORS.md section 6.3.")

(defparameter *ir-actor-max-payload* 256
  "DRG_ACTOR_MAX_PAYLOAD of docs/ACTORS.md section 6.3.")

(defun ir-actor-builtin-p (name)
  "True when name is one of the 14 actor and channel built-ins of issue #187."
  (and (stringp name)
       (not (null (member name *ir-actor-builtin-names* :test #'string=)))))

(defun ir-actor-builtin-entry (name)
  "The *ir-actor-builtins* entry of name, or nil."
  (and (stringp name) (assoc name *ir-actor-builtins* :test #'string=)))

(defun ir-actor-builtin-signature (entry)
  "The built-in signature of one *ir-actor-builtins* entry."
  (let ((eff (sixth entry)))
    (make-ir-signature :name (first entry)
                       :params (second entry)
                       :ret (third entry)
                       :effects (if (listp eff) eff (list eff))
                       :import-p nil)))

(defun ir-host-builtin-p (name)
  "True when name is one of the capability gated fs or env host shims."
  (and (stringp name)
       (not (null (assoc name *ir-host-builtins* :test #'string=)))))

(defun ir-host-builtin-entry (name)
  "The *ir-host-builtins* entry of name, or nil."
  (and (stringp name) (assoc name *ir-host-builtins* :test #'string=)))

(defun ir-host-builtin-effect (entry)
  "The effect tag (or list of effect tags) a *ir-host-builtins* entry requires."
  (sixth entry))

(defun ir-host-builtin-effects (entry)
  "The list of effect tags a *ir-host-builtins* entry requires on its caller."
  (let ((eff (ir-host-builtin-effect entry)))
    (if (listp eff) eff (list eff))))

(defun ir-host-builtin-signature (entry)
  "The built-in signature of one *ir-host-builtins* entry."
  (make-ir-signature :name (first entry)
                     :params (second entry)
                     :ret (third entry)
                     :effects (ir-host-builtin-effects entry)
                     :import-p t))

(defparameter *ir-capability-builtins*
  (append *ir-io-builtins* *ir-host-builtins*)
  "Every capability gated host primitive of v0.1 Core IR in canonical table order: the io
   primitives of issue #74 first, then the fs and env shims of issue #75. The WebAssembly
   Import section assigns the import indices of a module from this order, so a module that
   uses no capability keeps no import.")

(defparameter *ir-builtins*
  (append
   ;; every capability gated io primitive, generated from the shared io table
   (mapcar (lambda (entry) (cons (first entry) (ir-io-builtin-signature entry)))
           *ir-io-builtins*)
   ;; every capability gated fs and env host shim, generated from the shared host table
   (mapcar (lambda (entry) (cons (first entry) (ir-host-builtin-signature entry)))
           *ir-host-builtins*)
   ;; every isolated-arena actor and typed channel built-in of issue #187
   (mapcar (lambda (entry) (cons (first entry) (ir-actor-builtin-signature entry)))
           *ir-actor-builtins*)
   ;; every linear memory primitive of issue #54 and issue #65, generated from the
   ;; single shared table, so a new width is registered in exactly one place
   (mapcar (lambda (spec) (cons (first spec) (ir-memory-op-signature spec)))
           *ir-memory-ops*)
   ;; every arena primitive of issue #66, generated from the shared arena table
   (mapcar (lambda (entry) (cons (first entry) (ir-arena-builtin-signature entry)))
           *ir-arena-builtins*))
  "The built-in functions of v0.1 Core IR, keyed by name.")

(defun ir-builtin-signature (name)
  "The signature of the built-in function called name, or nil."
  (cdr (assoc name *ir-builtins* :test #'string=)))

(defun ir-callable-signature (name)
  "The signature a call to name reaches: a module function, an import, or a built-in."
  (or (ir-fn-lookup name) (ir-builtin-signature name)))

(defun ir-parse-bindings (node kind)
  "Parse a (params ...) or (locals ...) member into an alist of name and type text."
  (let ((result '())
        (seen '()))
    (dolist (entry (rest (ir-children node)))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (ir-type-text type-node))))
        (cond
          ((or (null name) (null type-node))
           (ir-diag "DRG-E3003" (ir-span entry)
                    :expected (format nil "a ~A entry (name type)" kind)
                    :found (ir-describe entry)
                    :message (format nil "A ~A entry must be a list of a name and a type." kind)
                    :repair-hint (format nil "write each ~A as (name type)" kind)))
          ((member name seen :test #'string=)
           (ir-diag "DRG-E3001" (ir-span entry)
                    :expected "a distinct name"
                    :found name
                    :message (format nil "The ~A name ~A is declared twice." kind name)
                    :repair-hint "rename or remove the duplicate entry"))
          ((null type)
           (ir-type-fail type-node (format nil "The ~A type of ~A" kind name)))
          (t
           (push name seen)
           (push (cons name type) result)))))
    (nreverse result)))

(defun ir-parse-ret (node)
  "Parse a (ret T) member into a type text."
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (cond
      ((null type-node)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(ret type)"
                :found (ir-describe node)
                :message "A ret member must name exactly one type."
                :repair-hint "write (ret type), for example (ret i32)")
       "unit")
      (t (or (ir-resolve-type type-node "The return type") "unit")))))

(defun ir-parse-fn (node)
  "Parse one (ir-fn ...) declaration, register its signature, and return it."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (members (cddr kids))
         (params-node (ir-member members "params"))
         (ret-node (ir-member members "ret"))
         (effects-node (ir-member members "effects"))
         (locals-node (ir-member members "locals"))
         (body-node (ir-member members "body")))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a function name symbol"
                :found (ir-describe (second kids))
                :message "An ir-fn declaration must start with a function name."
                :repair-hint "write (ir-fn name (params ...) (ret type) (effects ...) (locals ...) (body ...))")
       nil)
      ((ir-fn-lookup name)
       (ir-diag "DRG-E3001" (ir-span (second kids))
                :expected "a unique function name"
                :found name
                :message (format nil "The function name ~A is already declared in this module." name)
                :repair-hint "rename the function or remove the duplicate declaration")
       nil)
      ((ir-builtin-signature name)
       (ir-diag "DRG-E3001" (ir-span (second kids))
                :expected "a unique function name"
                :found name
                :message (format nil "The name ~A is reserved for a built-in function." name)
                :repair-hint (format nil "rename the function; ~A is provided by the language" name))
       nil)
      ((or (null params-node) (null ret-node) (null effects-node)
           (null locals-node) (null body-node))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(params ...) (ret type) (effects ...) (locals ...) (body ...)"
                :found (ir-describe node)
                :message (format nil "Function ~A is missing a required member." name)
                :repair-hint "write params, ret, effects, locals, and body on every ir-fn")
       nil)
      (t
       (let* ((params (ir-parse-bindings params-node "parameter"))
              (locals (ir-parse-bindings locals-node "local"))
              (ret (ir-parse-ret ret-node))
              (effects (ir-parse-effects effects-node))
              (body (rest (ir-children body-node))))
         (when (null body)
           (ir-diag "DRG-E3003" (ir-span body-node)
                    :expected "at least one instruction"
                    :found "an empty body"
                    :message (format nil "Function ~A has an empty body." name)
                    :repair-hint "end the body with a terminator such as (return value)"))
         (dolist (local locals)
           (when (assoc (car local) params :test #'string=)
             (ir-diag "DRG-E3001" (ir-span node)
                      :expected "a distinct name"
                      :found (car local)
                      :message (format nil "The local ~A repeats a parameter name of ~A."
                                       (car local) name)
                      :repair-hint "remove the local entry or rename the parameter")))
         (ir-register-fn (make-ir-signature :name name
                                            :params params
                                            :ret ret
                                            :effects effects
                                            :locals locals
                                            :body body
                                            :node node)))))))

;;; -------------------------------------------------------------------------------------
;;; Module members
;;; -------------------------------------------------------------------------------------

(defun ir-parse-import (node)
  "Parse one (import ...) declaration and register it as a callable signature."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (second kids)))
         (members (cddr kids))
         (params-node (ir-member members "params"))
         (ret-node (ir-member members "ret"))
         (effects-node (ir-member members "effects"))
         (capability-node (ir-member members "capability")))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "an import name symbol"
                :found (ir-describe (second kids))
                :message "An import declaration must start with a name."
                :repair-hint "write (import name (params ...) (ret type) (effects ...) (capability ...))")
       nil)
      ((ir-fn-lookup name)
       (ir-diag "DRG-E3001" (ir-span (second kids))
                :expected "a unique import name"
                :found name
                :message (format nil "The import name ~A is already declared in this module." name)
                :repair-hint "rename the import or remove the duplicate declaration")
       nil)
      ((ir-builtin-signature name)
       (ir-diag "DRG-E3001" (ir-span (second kids))
                :expected "a unique import name"
                :found name
                :message (format nil "The name ~A is reserved for a built-in function." name)
                :repair-hint (format nil "rename the import; ~A is provided by the language" name))
       nil)
      ((or (null params-node) (null ret-node) (null effects-node))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(params ...) (ret type) (effects ...) (capability ...)"
                :found (ir-describe node)
                :message (format nil "Import ~A is missing a required member." name)
                :repair-hint "write params, ret, effects, and capability on every import")
       nil)
      (t
       (let* ((params (ir-parse-bindings params-node "parameter"))
              (ret (ir-parse-ret ret-node))
              (effects (ir-parse-effects effects-node))
              (capability (ir-symbol-name (second (ir-children capability-node))))
              (required (ir-required-export-capability effects)))
         (cond
           ((and (member "io" effects :test #'string=) (not (equal capability "io")))
            (ir-diag "DRG-E3004" (ir-span node)
                     :expected '("io")
                     :found (or capability "nothing")
                     :message (format nil "Import ~A declares the io effect without the io capability." name)
                     :repair-hint "write (capability io) on the import"))
           ((and (member "ffi" effects :test #'string=) (not (equal capability "ffi")))
            (ir-diag "DRG-E3004" (ir-span node)
                     :expected '("ffi")
                     :found (or capability "nothing")
                     :message (format nil "Import ~A declares the ffi effect without the ffi capability." name)
                     :repair-hint "write (capability ffi) on the import"))
           ((and (member "fs" effects :test #'string=) (not (equal capability "fs")))
            (ir-diag "DRG-E3004" (ir-span node)
                     :expected '("fs")
                     :found (or capability "nothing")
                     :message (format nil "Import ~A declares the fs effect without the fs capability." name)
                     :repair-hint "write (capability fs) on the import"))
           ((and (member "env" effects :test #'string=) (not (equal capability "env")))
            (ir-diag "DRG-E3004" (ir-span node)
                     :expected '("env")
                     :found (or capability "nothing")
                     :message (format nil "Import ~A declares the env effect without the env capability." name)
                     :repair-hint "write (capability env) on the import"))
           ((and (null required) (not (equal capability "none")))
            (ir-diag "DRG-E3004" (ir-span node)
                     :expected '("none")
                     :found (or capability "nothing")
                     :message (format nil "Import ~A declares no boundary effect but claims a capability." name)
                     :repair-hint "write (capability none) on the import")))
         (ir-register-fn (make-ir-signature :name name
                                            :params params
                                            :ret ret
                                            :effects effects
                                            :import-p t
                                            :node node)))))))

(defun ir-global-mutable-marker-p (node)
  "True when node is the (mut) marker that makes a Core IR global writable."
  (and (ir-node-list-p node)
       (equal "mut" (ir-head node))
       (= 1 (length (ir-children node)))))

(defun ir-global-guard-marker-p (node)
  "True when node is a (guard Name) marker on a mutable global (#188)."
  (and (ir-node-list-p node)
       (equal "guard" (ir-head node))))

(defun ir-type-send-class (type-text &optional visited)
  "Classify TYPE-TEXT per docs/THREADS.md section 4.1:
   :both (sendable and shareable), :sendable, or :neither."
  (cond
    ((null type-text) :neither)
    ((member type-text visited :test #'string=) :sendable)
    ((member type-text '("i32" "i64" "u32" "u64" "f32" "f64" "unit" "bool")
             :test #'string=)
     :both)
    ((or (ir-borrow-type-p type-text)
         (ir-ptr-type-p type-text)
         (ir-chan-endpoint-type-p type-text)
         (ir-closure-type-p type-text)
         (ir-dyn-type-p type-text))
     :neither)
    (t
     (let ((seen (cons type-text visited)))
       (multiple-value-bind (own-kind inner) (ir-ownership-type-parts type-text)
         (cond
           ((eq own-kind :own)
            (if (eq (ir-type-send-class inner seen) :neither) :neither :sendable))
           ((or (eq own-kind :borrow) (eq own-kind :borrow-mut))
            :neither)
           (t
            (multiple-value-bind (or-kind ok-type err-type) (ir-opt-res-parts type-text)
              (cond
                ((eq or-kind :opt)
                 (if (eq (ir-type-send-class ok-type seen) :neither) :neither :sendable))
                ((eq or-kind :res)
                 (if (or (eq (ir-type-send-class ok-type seen) :neither)
                         (eq (ir-type-send-class err-type seen) :neither))
                     :neither
                     :sendable))
                (t
                 (let ((slice-el (ir-slice-element-type type-text)))
                   (cond
                     (slice-el :neither)
                     ((assoc type-text (ir-module-env-fields *ir-module-env*) :test #'string=)
                      (let ((fields (cdr (assoc type-text (ir-module-env-fields *ir-module-env*)
                                                :test #'string=))))
                        (if (every (lambda (f)
                                     (not (eq (ir-type-send-class (cdr f) seen) :neither)))
                                   fields)
                            :sendable
                            :neither)))
                     ((assoc type-text (ir-module-env-enums *ir-module-env*) :test #'string=)
                      (let ((variants (cdr (assoc type-text (ir-module-env-enums *ir-module-env*)
                                                  :test #'string=))))
                        (if (every (lambda (v)
                                     (let ((pt (cdr v)))
                                       (or (null pt)
                                           (string= pt "unit")
                                           (not (eq (ir-type-send-class pt seen) :neither)))))
                                   variants)
                            :sendable
                            :neither)))
                     ((assoc type-text (ir-module-env-arrays *ir-module-env*) :test #'string=)
                      (let ((el (car (cdr (assoc type-text (ir-module-env-arrays *ir-module-env*)
                                                 :test #'string=)))))
                        (if (eq (ir-type-send-class el seen) :neither) :neither :sendable)))
                     (t :neither)))))))))))))

(defparameter *ir-address-provenance-heads*
  '("alloc-bytes" "arena-mark" "region-push" "addr-of" "ptr-offset" "ptr-sub")
  "Core IR instruction heads that produce a linear-memory address word (#188 rule S2).")

(defun ir-expr-address-provenance-p (node)
  "True when NODE produces or names a value whose provenance is a linear-memory address."
  (cond
    ((null node) nil)
    ((ir-symbol-name node)
     (not (null (member (ir-symbol-name node) *ir-address-provenance* :test #'string=))))
    ((ir-node-list-p node)
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((and head (member head *ir-address-provenance-heads* :test #'string=)) t)
         ((and head (string= head "raw-cast"))
          (ir-expr-address-provenance-p (third kids)))
         (t nil))))
    (t nil)))

(defun ir-guard-name-of-expr (node)
  "Extract the global guard name symbol from a (with-lock M ...) lock expression, or nil."
  (cond
    ((null node) nil)
    ((ir-symbol-name node) (ir-symbol-name node))
    ((and (ir-node-list-p node) (equal "global-get" (ir-head node)))
     (ir-symbol-name (second (ir-children node))))
    (t nil)))

(defun ir-extern-symbol-literal (symbol-node name)
  "The C symbol text of a (symbol \"...\") member, or nil when malformed.
   When SYMBOL-NODE is nil the default symbol of NAME is returned."
  (if (null symbol-node)
      (ir-default-extern-symbol name)
      (let ((value-node (second (ir-children symbol-node))))
        (if (and value-node
                 (ast-node-p value-node)
                 (eq :string (ast-node-kind value-node)))
            (ast-node-value value-node)
            nil))))

(defun ir-parse-extern-bindings (node kind)
  "Parse a (params ...) member of an extern or callback declaration, preserving
   declared struct names, byte lanes inside pointers/slices, and (callback name)."
  (let ((result '())
        (seen '()))
    (dolist (entry (rest (ir-children node)))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (type (and type-node (ir-extern-type-text type-node))))
        (cond
          ((or (null name) (null type-node))
           (ir-diag "DRG-E3003" (ir-span entry)
                    :expected (format nil "a ~A entry (name type)" kind)
                    :found (ir-describe entry)
                    :message (format nil "A ~A entry must be a list of a name and a type." kind)
                    :repair-hint (format nil "write each ~A as (name type)" kind)))
          ((member name seen :test #'string=)
           (ir-diag "DRG-E3001" (ir-span entry)
                    :expected "a distinct name"
                    :found name
                    :message (format nil "The ~A name ~A is declared twice." kind name)
                    :repair-hint "rename or remove the duplicate entry"))
          ((null type)
           (ir-type-fail type-node (format nil "The ~A type of ~A" kind name)))
          (t
           (push name seen)
           (push (cons name type) result)))))
    (nreverse result)))

(defun ir-parse-extern-ret (node)
  "Parse a (ret T) member of an extern or callback declaration."
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (cond
      ((null type-node)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(ret type)"
                :found (ir-describe node)
                :message "A ret member must name exactly one type."
                :repair-hint "write (ret type), for example (ret i32)")
       "unit")
      (t (or (ir-extern-type-text type-node)
             (ir-type-fail type-node "The return type")
             "unit")))))

(defun ir-extern-record (node)
  "The parsed record (name params ret effects symbol) of an (extern ...) node, or nil.
   Only valid extern nodes produce a record; the emitters call this after the checker has
   accepted the module."
  (when (and (ir-node-list-p node) (equal "extern" (ir-head node)))
    (let* ((kids (ir-children node))
           (name (ir-symbol-name (second kids)))
           (members (cddr kids))
           (params-node (ir-member members "params"))
           (ret-node (ir-member members "ret"))
           (effects-node (ir-member members "effects"))
           (symbol (and name (ir-extern-symbol-literal
                              (ir-member members "symbol") name))))
      (when (and name params-node ret-node effects-node symbol)
        (let* ((params (ir-parse-extern-bindings params-node "parameter"))
               (ret (ir-parse-extern-ret ret-node))
               (effects (ir-parse-effects effects-node)))
          (list name params ret effects symbol))))))

(defun ir-callback-record (node)
  "The parsed record (name params ret effects symbol) of a (callback ...) node, or nil."
  (when (and (ir-node-list-p node) (equal "callback" (ir-head node)))
    (let* ((kids (ir-children node))
           (name (ir-symbol-name (second kids)))
           (members (cddr kids))
           (params-node (ir-member members "params"))
           (ret-node (ir-member members "ret"))
           (effects-node (ir-member members "effects"))
           (symbol (and name (ir-extern-symbol-literal
                              (ir-member members "symbol") name))))
      (when (and name params-node ret-node effects-node symbol)
        (let* ((params (ir-parse-extern-bindings params-node "parameter"))
               (ret (ir-parse-extern-ret ret-node))
               (effects (ir-parse-effects effects-node)))
          (list name params ret effects symbol))))))

(defun ir-callback-lookup (name)
  "The callback record named NAME in the current module env, or nil."
  (and *ir-module-env*
       (cdr (assoc name (ir-module-env-callbacks *ir-module-env*) :test #'string=))))

(defun ir-parse-callback (node)
  "Parse one (callback ...) declaration, register its signature, and defer ABI type
   validation until all (types ...) members are collected."
  (let* ((kids (ir-children node))
         (name-node (second kids))
         (name (ir-symbol-name name-node))
         (members (cddr kids))
         (params-node (ir-member members "params"))
         (ret-node (ir-member members "ret"))
         (effects-node (ir-member members "effects"))
         (symbol-node (ir-member members "symbol"))
         (symbol (and name (ir-extern-symbol-literal symbol-node name))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a callback name symbol"
                :found (ir-describe (second kids))
                :message "A callback declaration must start with a name."
                :repair-hint "write (callback name (params ...) (ret type) (effects ffi) (symbol \"c_name\"))") nil)
      ((ir-callback-lookup name)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a unique callback name"
                :found name
                :message (format nil "The callback name ~A is already declared in this module." name)
                :repair-hint "rename the callback or remove the duplicate declaration") nil)
      ((or (null params-node) (null ret-node) (null effects-node))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(params ...) (ret type) (effects ffi)"
                :found (ir-describe node)
                :message (format nil "Callback ~A is missing a required member." name)
                :repair-hint "write params, ret, and effects on every callback") nil)
      ((and symbol-node (null symbol))
       (ir-diag "DRG-E3003" (ir-span symbol-node)
                :expected "a C symbol string"
                :found (ir-describe symbol-node)
                :message "The symbol member of a callback must name a C symbol string."
                :repair-hint "write (symbol \"c_name\")") nil)
      (t
       (let* ((params (ir-parse-extern-bindings params-node "parameter"))
              (ret (ir-parse-extern-ret ret-node))
              (effects (ir-parse-effects effects-node))
              (raw (mapcar #'ir-symbol-name (rest (ir-children effects-node))))
              (record (list name params ret effects symbol)))
         (when (and raw (not (member "ffi" raw :test #'string=)))
           (ir-diag "DRG-E3004" (ir-span effects-node)
                    :expected '("ffi")
                    :found (or effects raw)
                    :message (format nil "Callback ~A must declare the ffi effect." name)
                    :repair-hint "declare the callback with (effects ffi)"))
         (push (cons name record) (ir-module-env-callbacks *ir-module-env*))
         (push (list record params-node ret-node) (ir-module-env-callback-sigs *ir-module-env*)))))
    nil))

(defun ir-validate-callback (entry)
  "Validate parameter and return types of a parsed callback after all types are loaded."
  (destructuring-bind (record params-node ret-node) entry
    (destructuring-bind (name params ret effects symbol) record
      (declare (ignore name effects symbol))
      (dolist (param params)
        (unless (ir-c-abi-type-p (cdr param) :allow-callback nil :allow-struct t :allow-unit nil)
          (ir-diag "DRG-E3003" (ir-span params-node)
                   :expected "a C ABI type (scalar, view, pointer, nullable pointer, or C-compatible struct)"
                   :found (cdr param)
                   :message (format nil "The callback parameter ~A has type ~A, which is not a C ABI callback type."
                                    (car param) (cdr param))
                   :repair-hint "use a scalar ABI type, view descriptor, typed pointer, or C-compatible struct")))
      (unless (ir-c-abi-type-p ret :allow-callback nil :allow-struct t :allow-unit t)
        (ir-diag "DRG-E3003" (ir-span ret-node)
                 :expected "a C ABI return type"
                 :found ret
                 :message (format nil "The callback return type ~A is not a C ABI type." ret)
                 :repair-hint "use a scalar ABI type, view descriptor, typed pointer, C-compatible struct, or unit")))))

(defun ir-parse-extern (node)
  "Parse one (extern ...) declaration, register its signature, and defer ABI type
   validation until all (types ...) and (callbacks ...) members are collected.
   An extern must declare the ffi effect (DRG-E3004 when it is absent), may only name a
   C ABI type of docs/FFI.md section 2 or section 9 (DRG-E3003), and a duplicate extern
   name is DRG-E3003."
  (let* ((kids (ir-children node))
         (name-node (second kids))
         (name (ir-symbol-name name-node))
         (members (cddr kids))
         (params-node (ir-member members "params"))
         (ret-node (ir-member members "ret"))
         (effects-node (ir-member members "effects"))
         (symbol-node (ir-member members "symbol"))
         (symbol (and name (ir-extern-symbol-literal symbol-node name))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "an extern name symbol"
                :found (ir-describe (second kids))
                :message "An extern declaration must start with a name."
                :repair-hint "write (extern name (params ...) (ret type) (effects ffi) (symbol \"c_name\"))") nil)
      ((ir-fn-lookup name)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a unique extern name"
                :found name
                :message (format nil "The extern name ~A is already declared in this module." name)
                :repair-hint "rename the extern or remove the duplicate declaration") nil)
      ((ir-builtin-signature name)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a unique extern name"
                :found name
                :message (format nil "The name ~A is reserved for a built-in function." name)
                :repair-hint (format nil "rename the extern; ~A is provided by the language" name)) nil)
      ((or (null params-node) (null ret-node) (null effects-node))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(params ...) (ret type) (effects ffi)"
                :found (ir-describe node)
                :message (format nil "Extern ~A is missing a required member." name)
                :repair-hint "write params, ret, and effects on every extern") nil)
      ((and symbol-node (null symbol))
       (ir-diag "DRG-E3003" (ir-span symbol-node)
                :expected "a C symbol string"
                :found (ir-describe symbol-node)
                :message "The symbol member of an extern must name a C symbol string."
                :repair-hint "write (symbol \"c_name\")") nil)
      (t
       (let* ((params (ir-parse-extern-bindings params-node "parameter"))
              (ret (ir-parse-extern-ret ret-node))
              (effects (ir-parse-effects effects-node))
              (raw (mapcar #'ir-symbol-name (rest (ir-children effects-node))))
              (sig (make-ir-signature :name name
                                      :params params
                                      :ret ret
                                      :effects effects
                                      :import-p t
                                      :extern-p t
                                      :extern-symbol symbol
                                      :extern-raw-params params
                                      :extern-raw-ret ret
                                      :node node)))
         (when (and raw (not (member "ffi" raw :test #'string=)))
           (ir-diag "DRG-E3004" (ir-span effects-node)
                    :expected '("ffi")
                    :found (or effects raw)
                    :message (format nil "Extern ~A must declare the ffi effect." name)
                    :repair-hint "declare the extern with (effects ffi)"))
         (ir-register-fn sig)
         (push (list sig params-node ret-node) (ir-module-env-extern-sigs *ir-module-env*)))))
    nil))

(defun ir-validate-extern (entry)
  "Validate parameter and return types of a parsed extern after all (types ...) and
   (callbacks ...) members are collected. Updates the signature for sret when the
   declared return type is a C-compatible struct."
  (destructuring-bind (sig params-node ret-node) entry
    (let ((params (ir-signature-extern-raw-params sig))
          (ret (ir-signature-extern-raw-ret sig)))
      (dolist (param params)
        (unless (ir-c-abi-type-p (cdr param)
                                 :allow-callback t
                                 :allow-struct t
                                 :allow-unit nil)
          (ir-diag "DRG-E3003" (ir-span params-node)
                   :expected "a C ABI type (scalar, view, pointer, nullable pointer, C-compatible struct, or callback)"
                   :found (cdr param)
                   :message (format nil "The extern parameter ~A has type ~A, which is not a C ABI type."
                                    (car param) (cdr param))
                   :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, C-compatible struct, or declared callback")))
      (unless (ir-c-abi-type-p ret
                               :allow-callback nil
                               :allow-struct t
                               :allow-unit t)
        (ir-diag "DRG-E3003" (ir-span ret-node)
                 :expected "a C ABI return type (scalar, view, pointer, nullable pointer, C-compatible struct, or unit)"
                 :found ret
                 :message (format nil "The extern return type ~A is not a C ABI type." ret)
                 :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, C-compatible struct, or unit"))
      (when (ir-c-abi-struct-p ret)
        (setf (ir-signature-extern-sret-p sig) t)
        (setf (ir-signature-params sig) (cons (cons "_sret" ret) params))
        (setf (ir-signature-ret sig) "unit")))))

(defun ir-collect-global (node)
  "Parse one (global Name T (init ...) [(mut)] [(guard G)]) declaration and register it.
   A trailing (mut) marker of issue #89 declares the global mutable, so it may be written
   by a global-set instruction; an optional (guard G) marker of issue #188 attaches the
   mutex handle global that guards access from thread-reachable functions."
  (let* ((kids (ir-children node))
         (name-node (second kids))
         (name (ir-symbol-name name-node))
         (type-node (third kids))
         (init-node (fourth kids))
         (marker-node (fifth kids))
         (guard-node (sixth kids))
         (type (and type-node (ir-type-text type-node)))
         (mut-p (and marker-node (ir-global-mutable-marker-p marker-node)))
         (guard-on-const-p (and marker-node (ir-global-guard-marker-p marker-node))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a global name symbol"
                :found (ir-describe name-node)
                :message "A global declaration must start with a name."
                :repair-hint "write (global Name type (init type literal))"))
      ((null type)
       (ir-type-fail type-node (format nil "The type of global ~A" name)))
      ((assoc name (ir-module-env-globals *ir-module-env*) :test #'string=)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a unique global name"
                :found name
                :message (format nil "The global name ~A is already declared in this module." name)
                :repair-hint "rename the global or remove the duplicate declaration"))
      (guard-on-const-p
       (ir-diag "DRG-E3003" (ir-span marker-node)
                :expected "(mut) before (guard Name)"
                :found (ir-describe marker-node)
                :message (format nil "Guarded global ~A must also carry the (mut) marker." name)
                :repair-hint "write (mut) before (guard Name)"))
      ((and marker-node (not mut-p))
       (ir-diag "DRG-E3003" (ir-span marker-node)
                :expected "(mut)"
                :found (ir-describe marker-node)
                :message (format nil "The mutability marker of global ~A is malformed." name)
                :repair-hint "write (mut) after the initializer, or omit it for a constant"))
      ((and guard-node (not (ir-global-guard-marker-p guard-node)))
       (ir-diag "DRG-E3003" (ir-span guard-node)
                :expected "(guard MutexGlobal)"
                :found (ir-describe guard-node)
                :message (format nil "The guard marker of global ~A is malformed." name)
                :repair-hint "write (guard MutexGlobal) after (mut)"))
      (t
       (cond
         ((null init-node)
          (ir-diag "DRG-E3003" (ir-span node)
                   :expected "(init type literal)"
                   :found (ir-describe init-node)
                   :message (format nil "The global ~A has no initializer." name)
                   :repair-hint (format nil "write (init ~A 0) with a constant initializer" type)))
         (t
          (let* ((init-kids (ir-children init-node))
                 (init-type-node (second init-kids))
                 (value-node (third init-kids))
                 (init-type (and init-type-node (ir-type-text init-type-node)))
                 (value-type (and value-node (ir-literal-type value-node))))
            (cond
              ((not (ir-node-list-p init-node))
               (ir-diag "DRG-E3003" (ir-span init-node)
                        :expected "(init type literal)"
                        :found (ir-describe init-node)
                        :message (format nil "The initializer of global ~A is not an init form." name)
                        :repair-hint (format nil "write (init ~A 0) with a constant initializer" type)))
              ((and init-type (not (string= init-type type)))
               (ir-diag "DRG-E3003" (ir-span init-node)
                        :expected type
                        :found init-type
                        :message (format nil "The initializer of global ~A has type ~A where ~A is declared."
                                         name init-type type)
                        :repair-hint (format nil "initialize the global with a ~A literal" type)))
              ((null value-node)
               (ir-diag "DRG-E3003" (ir-span init-node)
                        :expected "an initializer literal"
                        :found (ir-describe value-node)
                        :message (format nil "The initializer of global ~A has no value." name)
                        :repair-hint (format nil "write (init ~A <literal>)" type)))
              ((null value-type)
               (ir-diag "DRG-E3003" (ir-span value-node)
                        :expected "a constant initializer"
                        :found (ir-describe value-node)
                        :message (format nil "The initializer of global ~A is not a constant literal." name)
                        :repair-hint (format nil "initialize the global with a ~A literal" type)))
              ((not (string= value-type type))
               (ir-diag "DRG-E3003" (ir-span value-node)
                        :expected type
                        :found value-type
                        :message (format nil "The initializer value of global ~A has type ~A where ~A is declared."
                                         name value-type type)
                        :repair-hint (format nil "use a ~A literal" type)))))))
       (push (cons name type) (ir-module-env-globals *ir-module-env*))
       (push (cons name node) (ir-module-env-global-decl-nodes *ir-module-env*))
       (when mut-p
         (push name (ir-module-env-mutable-globals *ir-module-env*)))
       (when guard-node
         (let* ((gkids (ir-children guard-node))
                (gname (and (= (length gkids) 2) (ir-symbol-name (second gkids)))))
           (if (null gname)
               (ir-diag "DRG-E3003" (ir-span guard-node)
                        :expected "(guard MutexGlobal)"
                        :found (ir-describe guard-node)
                        :message (format nil "The guard marker of global ~A must name one mutex global." name)
                        :repair-hint "write (guard MutexGlobal)")
               (progn
                 (push (cons name gname) (ir-module-env-guarded-globals *ir-module-env*))
                 (push (cons name guard-node) (ir-module-env-global-guard-nodes *ir-module-env*))))))))))

(defun ir-type-fields (type-node)
  "The label and type alist of a struct or enum type node."
  (let ((head (ir-head type-node))
        (fields '()))
    (when (and head (member head '("struct" "enum") :test #'string=))
      (dolist (entry (rest (ir-children type-node)))
        (let* ((pair (ir-children entry))
               (label (ir-symbol-name (first pair)))
               (payload (second pair)))
          (when label
            (push (cons label (or (and payload
                                       (or (and (string= head "struct")
                                                (ir-symbol-name payload)
                                                *ir-module-env*
                                                (assoc (ir-symbol-name payload)
                                                       (ir-module-env-fields *ir-module-env*)
                                                       :test #'string=)
                                                (ir-symbol-name payload))
                                           (ir-type-text payload)))
                                  "unit"))
                  fields)))))
    (nreverse fields)))

(defun ir-layout-int (node)
  "The integer value of a literal node, or nil when node is not an integer literal."
  (and node
       (ast-node-p node)
       (eq :int (ast-node-kind node))
       (let ((value (getf (ast-node-value node) :value)))
         (and (integerp value) value))))

(defun ir-layout-fields-member (layout-node)
  "The ((field-name . offset) ...) alist of the (fields ...) entry of one layout member,
   or nil when the layout declares no field offsets."
  (dolist (entry (rest (ir-children layout-node)))
    (when (equal "fields" (ir-head entry))
      (let ((pairs '()))
        (dolist (pair (rest (ir-children entry)))
          (let ((label (ir-symbol-name (first (ir-children pair))))
                (offset (ir-layout-int (second (ir-children pair)))))
            (when (and label offset)
              (push (cons label offset) pairs))))
        (return-from ir-layout-fields-member (nreverse pairs)))))
  nil)

(defun ir-check-declared-layout (name type-node layout-node)
  "Report DRG-E3003 when the declared (layout ...) member of one struct type disagrees
   with the deterministic layout of docs/ABI.md section 4.1.
   A layout member is optional. When it is present it MUST state the byte size, the
   alignment, and every declared field offset that the shared ir-struct-layout helper
   computes, so a hand written declaration can never drift from the access offsets."
  (let ((fields (ir-type-fields type-node)))
    (when fields
      (multiple-value-bind (entries total align) (ir-struct-layout fields)
        (when (null total)
          (multiple-value-bind (c-entries c-total c-align)
              (ir-c-abi-struct-layout fields)
            (setf entries c-entries total c-total align c-align)))
        (when total
          (let ((declared-size nil)
                (declared-align nil)
                (declared-fields (ir-layout-fields-member layout-node)))
            (dolist (entry (rest (ir-children layout-node)))
              (cond
                ((equal "size" (ir-head entry)) (setf declared-size (ir-layout-int (second (ir-children entry)))))
                ((equal "align" (ir-head entry)) (setf declared-align (ir-layout-int (second (ir-children entry)))))))
            (cond
              ((and declared-size (/= declared-size total))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected total
                        :found declared-size
                        :message (format nil "The declared size ~D of ~A disagrees with the deterministic layout size ~D."
                                         declared-size name total)
                        :repair-hint (format nil "state (size ~D) or remove the layout member" total)))
              ((and declared-align (/= declared-align align))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected align
                        :found declared-align
                        :message (format nil "The declared alignment ~D of ~A disagrees with the deterministic layout alignment ~D."
                                         declared-align name align)
                        :repair-hint (format nil "state (align ~D) or remove the layout member" align)))
              ((and declared-fields
                    (not (equal declared-fields
                                (mapcar (lambda (entry) (cons (first entry) (third entry)))
                                        entries))))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected (mapcar (lambda (entry) (cons (first entry) (third entry))) entries)
                        :found declared-fields
                        :message (format nil "The declared field offsets of ~A disagree with the deterministic layout."
                                         name)
                        :repair-hint "state every field offset the declaration order fixes")))))))))

(defun ir-collect-type (node)
  "Parse one (ir-type name type (layout ...)) declaration and register it."
  (let* ((kids (ir-children node))
         (name-node (second kids))
         (name (ir-symbol-name name-node))
         (type-node (third kids))
         (type (and type-node (ir-canonical-type type-node)))
         (layout-node (fourth kids)))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a type name symbol"
                :found (ir-describe name-node)
                :message "An ir-type declaration must start with a name."
                :repair-hint "write (ir-type name (struct ...) (layout ...))"))
      ((null type)
       (ir-type-fail type-node (format nil "The definition of type ~A" name)))
      (t
       (let ((head (and type-node (ir-head type-node))))
         (when layout-node
           (cond
             ((and head (string= head "struct"))
              (ir-check-declared-layout name type-node layout-node))
             ((and head (string= head "array"))
              (ir-check-declared-array-layout name type-node layout-node))
             ((and head (string= head "enum"))
              (ir-check-declared-enum-layout name type-node layout-node)))))
       (push (cons name type) (ir-module-env-types *ir-module-env*))
       ;; A struct field table belongs to a struct alone: an enum has variants, not
       ;; fields, and the enum layout of issue #63 is read from the enums registry.
       (let ((head (and type-node (ir-head type-node))))
         (when (and head (string= head "struct"))
           (push (cons name (ir-type-fields type-node)) (ir-module-env-fields *ir-module-env*))))
       (let ((spec (ir-array-spec-of type-node)))
         (when spec
           (push (cons name spec) (ir-module-env-arrays *ir-module-env*))))
       (let ((variants (ir-enum-variants type-node)))
         (when variants
           (push (cons name variants) (ir-module-env-enums *ir-module-env*))))))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic aggregate layout (issue #61)
;;; -------------------------------------------------------------------------------------
;;;
;;; The struct layout algorithm of docs/ABI.md section 4.1 and docs/CORE_IR.md section 3.3
;;; is stated once, here, as a pure function of the field types in declaration order. The
;;; checker, the surface lowerer, and both backends call the same three helpers, so the
;;; offset a field-get or a field-set reaches, the byte size a struct-size reports, and the
;;; size the emitted C99 and Wasm code transfer can never disagree.
;;;
;;; The rules, from docs/ABI.md section 4.1:
;;;
;;;   1. Start with offset 0 and align 1.
;;;   2. For each field in declaration order: a = min(align-of(T), MAX_ALIGN), set
;;;      offset = align-up(offset, a), record that offset, then offset = offset + size-of(T)
;;;      and align = max(align, a). No field is ever reordered, packed, or overlapped.
;;;   3. The total size is align-up(offset, align), so the trailing padding is part of the
;;;      type.

(defparameter *ir-max-align* 8
  "The alignment cap MAX_ALIGN of docs/ABI.md section 4.1.")

(defun ir-align-up (n a)
  "Round the byte count N up to the next multiple of the alignment A."
  (let ((align (if (and (integerp a) (> a 1)) a 1)))
    (* (truncate (+ n align -1) align) align)))

(defun ir-scalar-size-align (type-name)
  "The (values size align) of one scalar Core IR type name.
   The table is the scalar carrier table of docs/ABI.md section 2: the four byte types are
   bool, i32, u32, and f32, the eight byte types are i64, u64, and f64, and unit has zero
   width and alignment 1. A name that is not a scalar type of the v0.1 subset, including a
   compound type, yields (values nil nil) so the caller reports a diagnostic."
  (cond
    ((not (stringp type-name)) (values nil nil))
    ((ir-ownership-type-p type-name)
     (ir-scalar-size-align (ir-ownership-inner-type type-name)))
    ((member type-name '("bool" "i32" "u32" "f32") :test #'string=) (values 4 4))
    ((member type-name '("i64" "u64" "f64") :test #'string=) (values 8 8))
    ((string= type-name "unit") (values 0 1))
    ;; A function type of issue #70 is carried by one i32 function table slot and a
    ;; closure type of issue #88 by one i32 environment pointer, so both are four byte
    ;; four aligned carriers that a closure environment record of docs/ABI.md section 6.7
    ;; can hold in one field.
    ((nth-value 3 (ir-fn-type-parts type-name)) (values 4 4))
    ;; A dynamic trait object (dyn T) of issue #174 is the i32 offset of an eight byte
    ;; fat pointer descriptor {data_ptr, vtable_ptr} in linear memory (docs/DYN_TRAITS.md 3.1).
    ((ir-dyn-type-p type-name) (values 4 4))
    (t (values nil nil))))

(defun ir-struct-layout (fields)
  "The deterministic layout of the struct FIELDS in declaration order.
   FIELDS is the ((field-name . field-type) ...) alist of one struct. Returns
   (values entries total align) where entries is a list of
   (field-name field-type offset size) in declaration order, total is the byte size
   including the trailing padding, and align is the struct alignment. Returns
   (values nil nil nil) when a field type has no scalar layout."
  (let ((offset 0)
        (max-align 1)
        (entries '()))
    (dolist (field fields)
      (multiple-value-bind (size falign) (ir-scalar-size-align (cdr field))
        (when (null size)
          (return-from ir-struct-layout (values nil nil nil)))
        (let* ((capped (min falign 8))
               (at (ir-align-up offset capped)))
          (push (list (car field) (cdr field) at size) entries)
          (setf offset (+ at size))
          (setf max-align (max max-align capped)))))
    (values (nreverse entries) (ir-align-up offset max-align) max-align)))

(defun ir-struct-fields-for (type-node &optional fields-table)
  "The ((field-name . field-type) ...) alist of the struct type TYPE-NODE.
   TYPE-NODE is a type name symbol or string resolved in FIELDS-TABLE, which defaults to
   the fields of the module being checked, or a literal (struct ...) node. Returns nil
   when TYPE-NODE does not name a struct."
  (let ((name (cond ((stringp type-node) type-node)
                    ((ir-symbol-name type-node)))))
    (cond
      (name
       (let ((table (or fields-table
                        (and *ir-module-env* (ir-module-env-fields *ir-module-env*)))))
         (cdr (and table (assoc name table :test #'string=)))))
      ((ir-node-list-p type-node) (ir-type-fields type-node))
      (t nil))))

(defun ir-field-layout (fields field-name)
  "The (values field-type offset size) of FIELD-NAME inside the struct FIELDS alist."
  (multiple-value-bind (entries total align) (ir-struct-layout fields)
    (declare (ignore total align))
    (let ((entry (find field-name (or entries '())
                       :key #'first :test #'string=)))
      (if entry
          (values (second entry) (third entry) (fourth entry))
          (values nil nil nil)))))

(defun ir-struct-field-info (type-name field-name &optional fields-table)
  "The (values field-type offset size) of FIELD-NAME in the struct type TYPE-NAME."
  (let ((fields (ir-struct-fields-for type-name fields-table)))
    (if fields
        (ir-field-layout fields field-name)
        (values nil nil nil))))

(defun ir-struct-size-of (type-node &optional fields-table)
  "The byte size of the struct type TYPE-NODE, or nil when it is not a struct."
  (let ((fields (ir-struct-fields-for type-node fields-table)))
    (if fields
        (nth-value 1 (ir-struct-layout fields))
        nil)))

(defun ir-field-carrier-type (field-type)
  "The scalar type that carries one field of FIELD-TYPE in linear memory, or nil.
   bool has no access width of its own in the v0.1 subset: its carrier is the four byte i32
   word of docs/ABI.md section 2, so a bool field is transferred as an i32."
  (cond
    ((not (stringp field-type)) nil)
    ((ir-ownership-type-p field-type)
     (ir-field-carrier-type (ir-ownership-inner-type field-type)))
    ((string= field-type "bool") "i32")
    ((member field-type '("i32" "u32" "i64" "u64" "f32" "f64") :test #'string=)
     field-type)
    ;; A function reference of issue #70 and a closure of issue #88 are both carried by
    ;; one i32 word, so a field of either type is transferred as an i32.
    ((nth-value 3 (ir-fn-type-parts field-type)) "i32")
    ;; A typed pointer of issue #169 is the one i32 carrier word of docs/ABI.md section
    ;; 5.1, so a (ptr T) or (mut-ptr T) field is transferred as an i32.
    ((ir-ptr-type-p field-type) "i32")
    ;; A dynamic trait object (dyn T) of issue #174 is carried by one i32 word.
    ((ir-dyn-type-p field-type) "i32")
    (t nil)))

(defun ir-field-memory-op (field-type kind)
  "The *ir-memory-ops* entry that transfers one field of FIELD-TYPE in linear memory.
   KIND is :load or :store. The entry is the shared table row, so a backend takes its
   WebAssembly mnemonic and alignment exponent from the same place it takes them for the
   matching mem-load and mem-store primitive."
  (let ((carrier (ir-field-carrier-type field-type)))
    (and carrier
         (ir-memory-op-spec (format nil "mem-~(~A~)-~(~A~)" kind carrier)))))

;;; -------------------------------------------------------------------------------------
;;; Fixed-size array layout (issue #62)
;;; -------------------------------------------------------------------------------------
;;;
;;; An array of docs/ABI.md section 4.2 is N contiguous elements of type T with stride
;;; align-up(size-of(T), align-of(T)) and total size N * stride. The stride is computed by
;;; the same ir-scalar-size-align and ir-align-up helpers that fix the struct layout of
;;; issue #61, so the checker, the surface lowerer, and both backends read one number.
;;; The array alignment is align-of(T).
;;;
;;; A declaration names the array type and states its element type and length:
;;;
;;;   (ir-type Vec4 (array i32 4) (layout (size 16) (align 4) (stride 4)))
;;;
;;; so the four instructions of issue #62 take the declared type name:
;;;
;;;   (array-size Name)              -> i32  ! (pure)
;;;   (array-len Name)               -> i32  ! (pure)
;;;   (array-get ptr Name idx)       -> T    ! (alloc), traps when idx is out of range
;;;   (array-set ptr Name idx val)   -> unit ! (alloc), traps when idx is out of range

(defun ir-array-spec-of (type-node)
  "The (element-type . length) of a literal (array T N) type node, or nil."
  (let* ((kids (ir-children type-node))
         (head (ir-head type-node)))
    (when (and head (string= head "array") (= (length kids) 3))
      (let ((element (ir-canonical-type (second kids)))
            (length (ir-layout-int (third kids))))
        (when (and element (integerp length) (> length 0))
          (cons element length))))))

(defun ir-array-layout (element-type length)
  "The (values stride align total) of an array of LENGTH elements of ELEMENT-TYPE.
   The stride is align-up(size-of(T), align-of(T)) and the total size is LENGTH * stride.
   Returns (values nil nil nil) when the element type has no scalar layout."
  (when (and (stringp element-type) (integerp length) (> length 0))
    (multiple-value-bind (size align) (ir-scalar-size-align element-type)
      (when size
        (let ((capped (min align *ir-max-align*)))
          (let ((stride (ir-align-up size capped)))
            (values stride capped (* stride length))))))))

(defun ir-array-decl-for (type-node &optional arrays-table)
  "The (element-type . length) of the array type TYPE-NODE, or nil when it is not one.
   TYPE-NODE is a type name symbol resolved in ARRAYS-TABLE, which defaults to the arrays
   declared by the module being checked, or a literal (array T N) node."
  (let ((name (cond ((stringp type-node) type-node)
                    ((ir-symbol-name type-node)))))
    (cond
      (name
       (let ((table (or arrays-table
                        (and *ir-module-env* (ir-module-env-arrays *ir-module-env*)))))
         (cdr (and table (assoc name table :test #'string=)))))
      ((ir-node-list-p type-node) (ir-array-spec-of type-node))
      (t nil))))

(defun ir-array-info (type-node &optional arrays-table)
  "The (values element-type length stride align total) of the array type TYPE-NODE.
   Returns (values nil nil nil nil nil) when TYPE-NODE is not a declared array type."
  (let ((decl (ir-array-decl-for type-node arrays-table)))
    (when decl
      (multiple-value-bind (stride align total) (ir-array-layout (car decl) (cdr decl))
        (when stride
          (values (car decl) (cdr decl) stride align total))))))

(defun ir-array-memory-op (element-type kind)
  "The *ir-memory-ops* entry that transfers one element of ELEMENT-TYPE in linear memory."
  (ir-field-memory-op element-type kind))

(defun ir-check-declared-array-layout (name type-node layout-node)
  "Report DRG-E3003 when the declared (layout ...) member of one array type disagrees
   with the deterministic layout of docs/ABI.md section 4.2.
   A layout member is optional. When it is present it MUST state the byte size, the
   alignment, and, when given, the element stride that the shared ir-array-layout helper
   computes, so a hand written declaration can never drift from the access arithmetic."
  (let ((spec (and type-node (ir-array-spec-of type-node))))
    (when spec
      (multiple-value-bind (stride align total) (ir-array-layout (car spec) (cdr spec))
        (when stride
          (let ((declared-size nil)
                (declared-align nil)
                (declared-stride nil))
            (dolist (entry (rest (ir-children layout-node)))
              (cond
                ((equal "size" (ir-head entry)) (setf declared-size (ir-layout-int (second (ir-children entry)))))
                ((equal "align" (ir-head entry)) (setf declared-align (ir-layout-int (second (ir-children entry)))))
                ((equal "stride" (ir-head entry)) (setf declared-stride (ir-layout-int (second (ir-children entry)))))))
            (cond
              ((and declared-size (/= declared-size total))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected total
                        :found declared-size
                        :message (format nil "The declared size ~D of ~A disagrees with the deterministic array size ~D."
                                         declared-size name total)
                        :repair-hint (format nil "state (size ~D) or remove the layout member" total)))
              ((and declared-align (/= declared-align align))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected align
                        :found declared-align
                        :message (format nil "The declared alignment ~D of ~A disagrees with the deterministic array alignment ~D."
                                         declared-align name align)
                        :repair-hint (format nil "state (align ~D) or remove the layout member" align)))
              ((and declared-stride (/= declared-stride stride))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected stride
                        :found declared-stride
                        :message (format nil "The declared stride ~D of ~A disagrees with the deterministic element stride ~D."
                                         declared-stride name stride)
                        :repair-hint (format nil "state (stride ~D) or remove the layout member" stride))))))))))

;;; -------------------------------------------------------------------------------------
;;; Tagged union layout (issue #63)
;;; -------------------------------------------------------------------------------------
;;;
;;; An enum of docs/ABI.md section 4.3 is a tagged union whose variants carry at most one
;;; scalar payload. Its layout is stated once, here, as a pure function of the variant
;;; payload types in declaration order:
;;;
;;;   1. Byte offset 0 is an i32 tag, the little endian zero based variant index.
;;;   2. max_align is the maximum alignment over the payload types and never below 4, and
;;;      the payload area starts at align-up(4, max_align).
;;;   3. The payload area is max over the payload sizes rounded up to max_align, and the
;;;      total size is align-up(payload_offset + payload_area, max_align).
;;;
;;; The checker, the surface lowerer, and both backends call these helpers, so the offset
;;; an enum access reaches, the byte size an enum-size reports, and the discriminant an
;;; enum-tag reports can never disagree.
;;;
;;; A declaration names the enum type and states its variants:
;;;
;;;   (ir-type Shape
;;;     (enum (Empty) (Square i32) (RectWide i64))
;;;     (layout (size 16) (align 8)))
;;;
;;; so the six instructions of issue #63 take the declared type name:
;;;
;;;   (enum-size Name)                  -> i32  ! (pure)
;;;   (enum-tag Name Variant)           -> i32  ! (pure)
;;;   (enum-is ptr Name Variant)        -> bool ! (alloc)
;;;   (enum-set ptr Name Variant [val]) -> unit ! (alloc)
;;;   (enum-payload ptr Name Variant)   -> T    ! (alloc), traps when the tag disagrees
;;;   (match ptr Name (Variant bind body ...) ...) -> the shared arm type ! (alloc)

(defun ir-enum-variants (type-node)
  "The ((variant-name . payload-type) ...) alist of a literal (enum ...) type node, or nil.
   A variant written (Name) carries the unit payload, and a variant written (Name T)
   carries one scalar payload of type T."
  (let ((head (ir-head type-node)))
    (when (and head (string= head "enum"))
      (ir-type-fields type-node))))

(defun ir-enum-decl-for (type-node &optional enums-table)
  "The ((variant-name . payload-type) ...) alist of the enum type TYPE-NODE, or nil.
   TYPE-NODE is a type name symbol or string resolved in ENUMS-TABLE, which defaults to
   the enums declared by the module being checked, or a literal (enum ...) node."
  (let ((name (cond ((stringp type-node) type-node)
                    ((ir-symbol-name type-node)))))
    (cond
      (name
       (let ((table (or enums-table
                        (and *ir-module-env* (ir-module-env-enums *ir-module-env*)))))
         (or (cdr (and table (assoc name table :test #'string=)))
             ;; An (opt T) or a (res T E) type text names the tagged union of issue #64, so
             ;; the enum instructions of issue #63 accept one wherever a declared enum name
             ;; is accepted.
             (ir-opt-res-variants name))))
      ((ir-node-list-p type-node)
       (or (ir-enum-variants type-node)
           (ir-opt-res-node-variants type-node)))
      (t nil))))

(defun ir-enum-layout (variants)
  "The deterministic layout of the enum VARIANTS in declaration order.
   VARIANTS is the ((variant-name . payload-type) ...) alist of one enum. Returns
   (values entries payload-offset total align) where entries is a list of
   (variant-name tag payload-type payload-size payload-align) in declaration order, tag is
   the zero based discriminant, total is the byte size including the padding, and align is
   the enum alignment. Returns (values nil nil nil nil) when a payload type has no scalar
   layout."
  (let ((entries '())
        (area 0)
        (max-align 4)
        (tag 0))
    (dolist (variant variants)
      (multiple-value-bind (size align) (ir-scalar-size-align (cdr variant))
        (when (null size)
          (return-from ir-enum-layout (values nil nil nil nil)))
        (let ((capped (min align *ir-max-align*)))
          (push (list (car variant) tag (cdr variant) size capped) entries)
          (setf area (max area size))
          (setf max-align (max max-align capped))))
      (setf tag (1+ tag)))
    (let* ((offset (ir-align-up 4 max-align))
           (payload-area (ir-align-up area max-align))
           (total (ir-align-up (+ offset payload-area) max-align)))
      (values (nreverse entries) offset total max-align))))

(defun ir-enum-info (type-node &optional enums-table)
  "The (values entries payload-offset total align) of the enum type TYPE-NODE.
   Returns (values nil nil nil nil) when TYPE-NODE is not a declared enum type."
  (let ((variants (ir-enum-decl-for type-node enums-table)))
    (if (null variants)
        (values nil nil nil nil)
        (ir-enum-layout variants))))

(defun ir-enum-variant-entry (type-node variant &optional enums-table)
  "The (variant-name tag payload-type payload-size payload-align) entry of VARIANT in the
   enum type TYPE-NODE, or nil when TYPE-NODE is not an enum or declares no such variant."
  (multiple-value-bind (entries offset total align) (ir-enum-info type-node enums-table)
    (declare (ignore offset total align))
    (find variant (or entries '()) :key #'first :test #'string=)))

(defun ir-enum-size-of (type-node &optional enums-table)
  "The total byte size of the enum type TYPE-NODE, or nil when it is not an enum."
  (let ((variants (ir-enum-decl-for type-node enums-table)))
    (if variants
        (nth-value 2 (ir-enum-layout variants))
        nil)))

(defun ir-enum-tag-of (type-node variant &optional enums-table)
  "The zero based discriminant of VARIANT in the enum type TYPE-NODE, or nil."
  (let ((entry (ir-enum-variant-entry type-node variant enums-table)))
    (and entry (second entry))))

(defun ir-enum-payload-offset (type-node &optional enums-table)
  "The byte offset of the payload area of the enum type TYPE-NODE, or nil."
  (nth-value 1 (ir-enum-info type-node enums-table)))

(defun ir-enum-payload-carrier (variant-entry)
  "The scalar carrier type of the payload of one enum variant ENTRY, or nil.
   The unit payload of a variant carries no bytes in linear memory."
  (let ((payload (third variant-entry)))
    (when (and (stringp payload) (not (string= payload "unit")))
      (ir-field-carrier-type payload))))

(defun ir-check-declared-enum-layout (name type-node layout-node)
  "Report DRG-E3003 when the declared (layout ...) member of one enum type disagrees
   with the deterministic layout of docs/ABI.md section 4.3.
   A layout member is optional. When it is present it MUST state the byte size and the
   alignment that the shared ir-enum-layout helper computes, so a hand written declaration
   can never drift from the offsets an enum access reaches."
  (let ((variants (ir-enum-variants type-node)))
    (when variants
      (multiple-value-bind (entries offset total align) (ir-enum-layout variants)
        (declare (ignore entries offset))
        (when total
          (let ((declared-size nil)
                (declared-align nil))
            (dolist (entry (rest (ir-children layout-node)))
              (cond
                ((equal "size" (ir-head entry)) (setf declared-size (ir-layout-int (second (ir-children entry)))))
                ((equal "align" (ir-head entry)) (setf declared-align (ir-layout-int (second (ir-children entry)))))))
            (cond
              ((and declared-size (/= declared-size total))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected total
                        :found declared-size
                        :message (format nil "The declared size ~D of ~A disagrees with the deterministic enum size ~D."
                                         declared-size name total)
                        :repair-hint (format nil "state (size ~D) or remove the layout member" total)))
              ((and declared-align (/= declared-align align))
               (ir-diag "DRG-E3003" (ir-span layout-node)
                        :expected align
                        :found declared-align
                        :message (format nil "The declared alignment ~D of ~A disagrees with the deterministic enum alignment ~D."
                                         declared-align name align)
                        :repair-hint (format nil "state (align ~D) or remove the layout member" align))))))))))

(defun ir-required-export-capability (effects)
  "The capability token an export of a function with EFFECTS requires, or nil.
   The io boundary of issue #74 comes first, then the ffi boundary of issue #76, then the
   fs and env host shims of issue #75, so a function that declares several boundaries keeps
   one deterministic export token."
  (cond
    ((member "io" effects :test #'string=) "io")
    ((member "ffi" effects :test #'string=) "ffi")
    ((member "fs" effects :test #'string=) "fs")
    ((member "env" effects :test #'string=) "env")
    (t nil)))

(defun ir-check-export (node)
  "Check one (name) or (name (capability tag)) export entry."
  (let* ((kids (ir-children node))
         (name (ir-symbol-name (first kids)))
         (capability-entry (second kids))
         (capability (ir-symbol-name (second (ir-children capability-entry))))
         (sig (and name (ir-fn-lookup name)))
         (required (and sig (ir-required-export-capability (ir-signature-effects sig)))))
    (cond
      ((null name)
       (ir-diag "DRG-E3001" (ir-span node)
                :expected "an exported function name"
                :found (ir-describe node)
                :message "An export entry must name a declared function."
                :repair-hint "write (exported-name) or (exported-name (capability io))"))
      ((null sig)
       (ir-diag "DRG-E3001" (ir-span node)
                :expected "a declared function"
                :found name
                :message (format nil "Export ~A names no function declared in this module." name)
                :repair-hint "export a name declared in (fns ...)"))
      ((and required (not (equal capability required)))
       (ir-diag "DRG-E3004" (ir-span node)
                :expected (list required)
                :found (or capability "nothing")
                :message (format nil "Export ~A requires the ~A capability token." name required)
                :repair-hint (format nil "write (~A (capability ~A)) in the exports member"
                                     name required)))
      ((and (null required) capability)
       (ir-diag "DRG-E3004" (ir-span node)
                :expected "no capability token"
                :found capability
                :message (format nil "Export ~A claims a capability that its function does not declare." name)
                :repair-hint (format nil "write (~A) in the exports member" name))))
    nil))

(defun ir-check-version (node)
  "Check that a (version \"0.1\") member carries the recognized version string."
  (let* ((kids (ir-children node))
         (version-node (second kids))
         (text (and version-node
                    (ast-node-p version-node)
                    (eq :string (ast-node-kind version-node))
                    (ast-node-value version-node))))
    (unless (equal text "0.1")
      (ir-diag "DRG-E3001" (ir-span version-node)
               :expected "0.1"
               :found (or text (ir-describe version-node))
               :message "The Core IR version must be the recognized string 0.1."
               :repair-hint "write (version \"0.1\")"))
    nil))

;;; -------------------------------------------------------------------------------------
;;; Module walk
;;; -------------------------------------------------------------------------------------

(defun ir-fn-scope (sig)
  "The binding alist visible inside sig: parameters, locals, and globals."
  (append (ir-signature-locals sig)
          (ir-signature-params sig)
          (ir-module-env-globals *ir-module-env*)))

(defun ir-check-fn-body (sig)
  (let ((*ir-loop-context* nil)
        (*ir-current-thread-reachable-p*
          (not (null (member (ir-signature-name sig)
                             (ir-module-env-thread-reachable *ir-module-env*)
                             :test #'string=))))
        (*ir-current-actor-reachable-p*
          (not (null (member (ir-signature-name sig)
                             (ir-module-env-actor-reachable *ir-module-env*)
                             :test #'string=))))
        (*ir-actor-self-vars* nil)
        (*ir-actor-tx-vars* nil)
        (*ir-actor-rx-vars* nil)
        (*ir-actor-closed-tx-vars* nil)
        (*ir-actor-closed-rx-vars* nil)
        (*ir-actor-tx-cells* nil)
        (*ir-actor-rx-cells* nil)
        (*ir-actor-self-cells* nil)
        (*ir-held-guards* nil)
        (*ir-address-provenance* nil))
    (ir-check-sequence (ir-signature-body sig) (ir-fn-scope sig) nil sig)
    (when *ir-ownership-active-p*
      (ir-own-check-fn sig))))

(defun ir-parse-actor-entries (member)
  "Parse an (actor-entries (Name ...)) module member (#187, docs/ACTORS.md section 2.4)."
  (let ((kids (rest (ir-children member))))
    (cond
      ((null kids) nil)
      ((and (= (length kids) 1) (ir-node-list-p (first kids)))
       (dolist (entry (ir-children (first kids)))
         (let ((name (ir-symbol-name entry)))
           (if name
               (setf (ir-module-env-actor-entries *ir-module-env*)
                     (append (ir-module-env-actor-entries *ir-module-env*) (list name)))
               (ir-diag "DRG-E3003" (ir-span entry)
                        :expected "an actor entry function name"
                        :found (ir-describe entry)
                        :message "Each entry in (actor-entries (...)) must be a function name symbol."
                        :repair-hint "write (actor-entries (worker))")))))
      (t
       (ir-diag "DRG-E3003" (ir-span member)
                :expected "(actor-entries (Name ...))"
                :found (ir-describe member)
                :message "An actor-entries member must wrap entry names in a single list."
                :repair-hint "write (actor-entries (worker))")))))

(defun ir-validate-actor-entries (entries-nodes)
  "Validate every function listed in (actor-entries ...) (#187 section 2.4)."
  (dolist (name (ir-module-env-actor-entries *ir-module-env*))
    (let ((sig (ir-fn-lookup name))
          (span (ir-span (first entries-nodes))))
      (cond
        ((or (null sig) (ir-signature-import-p sig) (ir-signature-extern-p sig))
         (ir-diag "DRG-E3003" span
                  :expected "a def-fn declared in this module"
                  :found name
                  :message (format nil "Actor entry ~A is not a function defined in this module." name)
                  :repair-hint "declare the entry function in (fns ...)"))
        ((not (and (equal (ir-signature-param-types sig) '("i32" "i32"))
                   (string= (ir-signature-ret sig) "i32")))
         (ir-diag "DRG-E3003" (ir-span (ir-signature-node sig))
                  :expected "(fn (i32 i32) i32 (effects ...))"
                  :found (ir-fn-type-text (ir-signature-param-types sig)
                                          (ir-signature-ret sig)
                                          (ir-signature-effects sig))
                  :message (format nil "Actor entry ~A must have signature (fn (i32 i32) i32 ...)." name)
                  :repair-hint "change the signature to (params (mbox i32) (arg i32)) (ret i32)"))))))

(defun ir-compute-actor-reachable ()
  "Compute the transitive set of functions reachable from (actor-entries ...) (#187)."
  (let ((worklist (copy-list (ir-module-env-actor-entries *ir-module-env*)))
        (visited '()))
    (loop while worklist do
      (let ((name (pop worklist)))
        (unless (member name visited :test #'string=)
          (push name visited)
          (let ((sig (ir-fn-lookup name)))
            (when (and sig (not (ir-signature-import-p sig)) (not (ir-signature-extern-p sig)))
              (dolist (stmt (ir-signature-body sig))
                (dolist (callee (ir-collect-callees-in-expr stmt))
                  (unless (member callee visited :test #'string=)
                    (push callee worklist)))))))))
    (setf (ir-module-env-actor-reachable *ir-module-env*) visited)))

(defun ir-parse-thread-entries (member)
  "Parse a (thread-entries (Name ...)) module member (#188, docs/THREADS.md section 4.2)."
  (let ((kids (rest (ir-children member))))
    (cond
      ((null kids) nil)
      ((and (= (length kids) 1) (ir-node-list-p (first kids)))
       (dolist (entry (ir-children (first kids)))
         (let ((name (ir-symbol-name entry)))
           (if name
               (setf (ir-module-env-thread-entries *ir-module-env*)
                     (append (ir-module-env-thread-entries *ir-module-env*) (list name)))
               (ir-diag "DRG-E3003" (ir-span entry)
                        :expected "a thread entry function name"
                        :found (ir-describe entry)
                        :message "Each entry in (thread-entries (...)) must be a function name symbol."
                        :repair-hint "write (thread-entries (worker))")))))
      (t
       (ir-diag "DRG-E3003" (ir-span member)
                :expected "(thread-entries (Name ...))"
                :found (ir-describe member)
                :message "A thread-entries member must wrap entry names in a single list."
                :repair-hint "write (thread-entries (worker))")))))

(defun ir-validate-thread-entries (entries-nodes)
  "Validate every function listed in (thread-entries ...) (#188 section 4.2)."
  (dolist (name (ir-module-env-thread-entries *ir-module-env*))
    (let ((sig (ir-fn-lookup name))
          (span (ir-span (first entries-nodes))))
      (cond
        ((or (null sig) (ir-signature-import-p sig) (ir-signature-extern-p sig))
         (ir-diag "DRG-E3003" span
                  :expected "a def-fn declared in this module"
                  :found name
                  :message (format nil "Thread entry ~A is not a function defined in this module." name)
                  :repair-hint "declare the entry function in (fns ...)"))
        ((not (and (equal (ir-signature-param-types sig) '("i32"))
                   (string= (ir-signature-ret sig) "i32")))
         (ir-diag "DRG-E3003" (ir-span (ir-signature-node sig))
                  :expected "(fn (i32) i32 (effects ...))"
                  :found (ir-fn-type-text (ir-signature-param-types sig)
                                          (ir-signature-ret sig)
                                          (ir-signature-effects sig))
                  :message (format nil "Thread entry ~A must take one i32 parameter and return i32." name)
                  :repair-hint "change the signature to (params (arg i32)) (ret i32)"))))))

(defun ir-validate-guarded-globals ()
  "Validate every (guard G) declaration (#188 section 4.5, rule S6)."
  (dolist (entry (nreverse (copy-list (ir-module-env-global-guard-nodes *ir-module-env*))))
    (let* ((name (car entry))
           (guard-node (cdr entry))
           (guard-name (cdr (assoc name (ir-module-env-guarded-globals *ir-module-env*) :test #'string=)))
           (guard-global (and guard-name
                              (assoc guard-name (ir-module-env-globals *ir-module-env*) :test #'string=)))
           (payload-type (cdr (assoc name (ir-module-env-globals *ir-module-env*) :test #'string=)))
           (decl-node (cdr (assoc name (ir-module-env-global-decl-nodes *ir-module-env*) :test #'string=))))
      (cond
        ((or (null guard-global) (not (string= (cdr guard-global) "i32")))
         (ir-diag "DRG-E3023" (ir-span guard-node)
                  :expected "a global holding an i32 mutex handle"
                  :found (if guard-global (cdr guard-global) (or guard-name "undeclared"))
                  :message (format nil "Guard ~A of global ~A is not a mutex handle global."
                                   (or guard-name "?") name)
                  :repair-hint "name a declared i32 global holding a mutex handle"))
        ((or (ir-own-type-p payload-type)
             (eq (ir-type-send-class payload-type) :neither))
         (ir-diag "DRG-E3023" (ir-span decl-node)
                  :expected "a shareable or sendable non-owning global payload type"
                  :found payload-type
                  :message (format nil "Guarded global ~A has non-shareable payload type ~A."
                                   name payload-type)
                  :repair-hint "store a scalar, handle word, or copyable aggregate of scalars"))))))

(defun ir-collect-callees-in-expr (node)
  "Return function names directly referenced by call or fn-ref inside NODE."
  (let ((names '()))
    (labels ((walk (n)
               (when (and n (ast-node-p n) (ir-node-list-p n))
                 (let ((head (ir-head n))
                       (kids (ir-children n)))
                   (cond
                     ((and head (string= head "call") (second kids))
                      (let ((target (ir-symbol-name (second kids))))
                        (when target (push target names)))
                      (dolist (arg (cddr kids)) (walk arg)))
                     ((and head (string= head "fn-ref") (second kids))
                      (let ((target (ir-symbol-name (second kids))))
                        (when target (push target names))))
                     (t (dolist (kid (rest kids)) (walk kid))))))))
      (walk node))
    names))

(defun ir-compute-thread-reachable ()
  "Compute the transitive set of functions reachable from (thread-entries ...) (#188)."
  (let ((worklist (copy-list (ir-module-env-thread-entries *ir-module-env*)))
        (visited '()))
    (loop while worklist do
      (let ((name (pop worklist)))
        (unless (member name visited :test #'string=)
          (push name visited)
          (let ((sig (ir-fn-lookup name)))
            (when (and sig (not (ir-signature-import-p sig)) (not (ir-signature-extern-p sig)))
              (dolist (stmt (ir-signature-body sig))
                (dolist (callee (ir-collect-callees-in-expr stmt))
                  (unless (member callee visited :test #'string=)
                    (push callee worklist)))))))))
    (setf (ir-module-env-thread-reachable *ir-module-env*) visited)))

(defparameter *ir-module-member-heads*
  '("version" "imports" "externs" "callbacks" "globals" "types" "traits" "vtables"
    "fns" "exports" "actor-entries" "thread-entries"))

(defun ir-check-member (member)
  "Dispatch one module member. Returns the two values of the member walk."
  (let ((head (ir-head member)))
    (cond
      ((null head)
       (ir-diag "DRG-E3003" (ir-span member)
                :expected "a module member"
                :found (ir-describe member)
                :message "A module member must be a list with a member head."
                :repair-hint "use one of version, imports, globals, types, fns, exports")
       nil)
      ((string= head "version") (ir-check-version member) nil)
      ((string= head "imports")
       (dolist (entry (rest (ir-children member))) (ir-parse-import entry))
       nil)
      ((string= head "externs")
       (dolist (entry (rest (ir-children member))) (ir-parse-extern entry))
       nil)
      ((string= head "callbacks")
       (dolist (entry (rest (ir-children member))) (ir-parse-callback entry))
       nil)
      ((string= head "globals")
       (dolist (entry (rest (ir-children member))) (ir-collect-global entry))
       nil)
      ((string= head "types")
       (dolist (entry (rest (ir-children member))) (ir-collect-type entry))
       nil)
      ((string= head "traits")
       (ir-parse-traits-member member)
       nil)
      ((string= head "vtables")
       (ir-parse-vtables-member member)
       nil)
      ((string= head "fns")
       (dolist (entry (rest (ir-children member))) (ir-parse-fn entry))
       nil)
      ((string= head "exports")
       (dolist (entry (rest (ir-children member))) (ir-check-export entry))
       nil)
      ((string= head "actor-entries")
       (ir-parse-actor-entries member)
       nil)
      ((string= head "thread-entries")
       (ir-parse-thread-entries member)
       nil)
      (t
       (ir-diag "DRG-E3003" (ir-span member)
                :expected *ir-module-member-heads*
                :found head
                :message (format nil "Unknown module member ~A." head)
                :repair-hint "use a module member defined by docs/CORE_IR.md")
       nil))))

(defun ir-check-module-members (members)
  "Walk the module members: register every signature first, then check the bodies."
  (let ((version-seen nil)
        (fn-names '())
        (actor-entry-nodes '())
        (thread-entry-nodes '()))
    (dolist (member members)
      (when (equal "version" (ir-head member))
        (setf version-seen t))
      (when (equal "actor-entries" (ir-head member))
        (push member actor-entry-nodes))
      (when (equal "thread-entries" (ir-head member))
        (push member thread-entry-nodes))
      (ir-check-member member)
      (when (equal "fns" (ir-head member))
        (dolist (entry (rest (ir-children member)))
          (let ((name (ir-symbol-name (second (ir-children entry)))))
            (when name (push name fn-names))))))
    (unless version-seen
      (ir-diag "DRG-E3001" nil
               :expected '("version")
               :found "no version member"
               :message "An ir-module must declare (version \"0.1\")."
               :repair-hint "add (version \"0.1\") to the module"))
    ;; Validate callbacks and externs after every (types ...) and (callbacks ...) member
    ;; has been registered so forward references resolve cleanly.
    (dolist (entry (nreverse (ir-module-env-callback-sigs *ir-module-env*)))
      (ir-validate-callback entry))
    (dolist (entry (nreverse (ir-module-env-extern-sigs *ir-module-env*)))
      (ir-validate-extern entry))
    (ir-validate-guarded-globals)
    (when actor-entry-nodes
      (ir-validate-actor-entries (nreverse actor-entry-nodes)))
    (ir-compute-actor-reachable)
    (when thread-entry-nodes
      (ir-validate-thread-entries (nreverse thread-entry-nodes)))
    (ir-compute-thread-reachable)
    (dolist (name (remove-duplicates (nreverse fn-names) :test #'string= :from-end t))
      (let ((sig (ir-fn-lookup name)))
        (when (and sig (not (ir-signature-import-p sig)))
          (ir-check-fn-body sig))))
    nil))

(defun ir-check-module (node)
  "Validate one ir-module AST node. Returns true when no error was recorded."
  (let ((kids (ir-children node)))
    (cond
      ((not (equal "ir-module" (ir-head node)))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "an ir-module form"
                :found (ir-describe node)
                :message "The top level Core IR form must be an ir-module declaration."
                :repair-hint "wrap the module in (ir-module name (version \"0.1\") (fns ...))")
       nil)
      ((null (ir-symbol-name (second kids)))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a module name symbol"
                :found (ir-describe (second kids))
                :message "ir-module requires a module name."
                :repair-hint "name the module with a symbol such as example/core")
       nil)
      (t (ir-check-module-members (cddr kids))))))

;;; -------------------------------------------------------------------------------------
;;; Instruction sequences
;;; -------------------------------------------------------------------------------------

(defun ir-check-sequence (nodes scope labels sig)
  "Check an instruction sequence in order and return the type of its last form."
  (let ((current scope)
        (type "unit"))
    (dolist (node nodes type)
      (multiple-value-setq (type current) (ir-check-instruction node current labels sig)))))

(defun ir-check-instruction (node scope labels sig)
  "Check one instruction. Returns the type of the form and the scope it leaves behind."
  (cond
    ((null node) (values nil scope))
    ((not (ir-node-list-p node)) (values (ir-atom-type node scope sig) scope))
    (t (ir-check-list-instruction node scope labels sig))))

(defun ir-check-list-instruction (node scope labels sig)
  (let ((head (ir-head node))
        (kids (ir-children node)))
    (cond
      ((null head)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a named Core IR instruction"
                :found (ir-describe node)
                :message "An instruction must start with a symbol."
                :repair-hint "start the form with an instruction name such as let or return")
       (values nil scope))
      ((string= head "let") (ir-check-let node scope labels sig))
      ((string= head "const") (ir-check-const node scope labels sig))
      ((string= head "return") (values (ir-check-return node scope labels sig) scope))
      ((string= head "if") (values (ir-check-if node scope labels sig) scope))
      ((string= head "call") (values (ir-check-call node scope labels sig) scope))
      ((string= head "fn-ref") (values (ir-check-fn-ref node scope sig) scope))
      ((string= head "callback-ref") (values (ir-check-callback-ref node scope sig) scope))
      ((string= head "call-indirect")
       (values (ir-check-call-indirect node scope labels sig) scope))
      ((ir-io-builtin-p head)
       (values (ir-check-builtin-form head node scope labels sig) scope))
      ((ir-host-builtin-p head)
       (values (ir-check-builtin-form head node scope labels sig) scope))
      ((ir-actor-builtin-p head)
       (values (ir-check-builtin-form head node scope labels sig) scope))
      ((ir-memory-op-spec head)
       (values (ir-check-builtin-form head node scope labels sig) scope))
      ((ir-arena-builtin-p head)
       (values (ir-check-builtin-form head node scope labels sig) scope))
      ((string= head "binop")
       (values (ir-check-binop (ir-symbol-name (second kids)) (cddr kids) node scope labels sig)
               scope))
      ((string= head "unop")
       (values (ir-check-unop (ir-symbol-name (second kids)) (cddr kids) node scope labels sig)
               scope))
      ((string= head "alloc") (values (ir-check-alloc node scope labels sig) scope))
      ((string= head "global-get") (values (ir-check-global-get node) scope))
      ((string= head "global-set") (values (ir-check-global-set node scope labels sig) scope))
      ((string= head "br") (ir-check-br node labels) (values "unit" scope))
      ((string= head "br-if") (ir-check-br-if node scope labels sig) (values "unit" scope))
      ((string= head "unreachable")
       (ir-require-effect "panic" (ir-span node) sig "unreachable")
       (values "unit" scope))
      ((string= head "trap")
       (ir-require-effect "panic" (ir-span node) sig "trap")
       (values "unit" scope))
      ((string= head "fuel-tick")
       (values (ir-check-fuel-tick node) scope))
      ((string= head "block") (values (ir-check-labelled node scope labels sig "block") scope))
      ((string= head "loop") (values (ir-check-loop node scope labels sig) scope))
      ((string= head "recur") (values (ir-check-recur node scope labels sig) scope))
      ((string= head "load") (values (ir-check-load node scope labels sig) scope))
      ((string= head "store") (ir-check-store node scope labels sig) (values "unit" scope))
      ((string= head "field-get") (values (ir-check-field-get node scope labels sig) scope))
      ((string= head "field-set") (ir-check-field-set node scope labels sig) (values "unit" scope))
      ((string= head "struct-size") (values (ir-check-struct-size node) scope))
      ((member head '("array-size" "array-len") :test #'string=)
       (values (ir-check-array-size node head) scope))
      ((string= head "array-get")
       (values (ir-check-array-get node scope labels sig) scope))
      ((string= head "array-set")
       (values (ir-check-array-set node scope labels sig) scope))
      ((string= head "stack-alloc")
       (values (ir-check-stack-alloc node) scope))
      ((string= head "stack-copy")
       (values (ir-check-stack-copy node scope sig) scope))
      ((string= head "stack-field-get")
       (values (ir-check-stack-field-get node scope sig) scope))
      ((string= head "stack-field-set")
       (values (ir-check-stack-field-set node scope sig) scope))
      ((string= head "stack-array-get")
       (values (ir-check-stack-array-get node scope sig) scope))
      ((string= head "stack-array-set")
       (values (ir-check-stack-array-set node scope sig) scope))
      ((string= head "str-len") (values (ir-check-str-len node scope sig) scope))
      ((string= head "bytes-len") (values (ir-check-bytes-len node scope sig) scope))
      ((string= head "bytes-get") (values (ir-check-bytes-get node scope labels sig) scope))
      ((string= head "slice-len") (values (ir-check-slice-len node scope sig) scope))
      ((string= head "slice-get") (values (ir-check-slice-get node scope labels sig) scope))
      ((string= head "addr-of") (values (ir-check-addr-of node scope labels sig) scope))
      ((string= head "ptr-read") (values (ir-check-ptr-read node scope labels sig) scope))
      ((string= head "ptr-write") (values (ir-check-ptr-write node scope labels sig) scope))
      ((string= head "ptr-offset") (values (ir-check-ptr-offset node scope labels sig) scope))
      ((string= head "ptr-sub") (values (ir-check-ptr-sub node scope labels sig) scope))
      ((string= head "ptr-diff") (values (ir-check-ptr-diff node scope labels sig) scope))
      ((string= head "slice-sub") (values (ir-check-slice-sub node scope labels sig) scope))
      ((string= head "raw-cast") (values (ir-check-raw-cast node scope labels sig) scope))
      ((string= head "enum-size") (values (ir-check-enum-size node) scope))
      ((string= head "enum-tag") (values (ir-check-enum-tag node) scope))
      ((string= head "enum-is")
       (values (ir-check-enum-is node scope labels sig) scope))
      ((string= head "enum-set")
       (values (ir-check-enum-set node scope labels sig) scope))
      ((string= head "enum-payload")
       (values (ir-check-enum-payload node scope labels sig) scope))
      ((string= head "match")
       (values (ir-check-match node scope labels sig) scope))
      ((member head '("opt/none" "opt/some" "res/ok" "res/err") :test #'string=)
       (values (ir-check-opt-res-constructor node scope labels sig) scope))
      ((string= head "closure-make")
       (values (ir-check-closure-make node scope labels sig) scope))
      ((string= head "vtable-ref")
       (values (ir-check-vtable-ref node scope sig) scope))
      ((string= head "dyn-make")
       (values (ir-check-dyn-make node scope labels sig) scope))
      ((string= head "dyn-call")
       (values (ir-check-dyn-call node scope labels sig) scope))
      ((string= head "try")
       (values (ir-check-try node scope labels sig) scope))
      ((member head '("borrow" "borrow-mut") :test #'string=)
       (values (ir-check-borrow node scope labels sig head) scope))
      ((member head '("scope-enter" "scope-exit") :test #'string=)
       (values "unit" scope))
      ((string= head "tag-get") (values "i32" scope))
      ((string= head "region-push")
       (ir-require-effect "alloc" (ir-span node) sig "region-push")
       (values "unit" scope))
      ((string= head "region-pop")
       (ir-require-effect "alloc" (ir-span node) sig "region-pop")
       (values "unit" scope))
      ((string= head "with-lock")
       (values (ir-check-with-lock node scope labels sig) scope))
      ((find #\. head)
       (values (ir-check-opcode-form head (rest kids) node scope labels sig) scope))
      (t
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a Core IR instruction"
                :found head
                :message (format nil "Unknown instruction ~A." head)
                :repair-hint "use an instruction named in docs/CORE_IR.md")
       (values nil scope)))))

;;; -------------------------------------------------------------------------------------
;;; Binding instructions
;;; -------------------------------------------------------------------------------------

(defun ir-note-actor-binding (name value-node)
  "Track endpoint, cell, and self-handle provenance across bindings (#187)."
  (when (and name value-node (ir-node-list-p value-node))
    (let ((head (ir-head value-node))
          (kids (ir-children value-node)))
      (when (and head (string= head "mem-load-i32") (= (length kids) 2))
        (let ((ptr-sym (ir-symbol-name (second kids))))
          (when ptr-sym
            (when (member ptr-sym *ir-actor-tx-cells* :test #'string=)
              (pushnew name *ir-actor-tx-vars* :test #'string=))
            (when (member ptr-sym *ir-actor-rx-cells* :test #'string=)
              (pushnew name *ir-actor-rx-vars* :test #'string=))
            (when (member ptr-sym *ir-actor-self-cells* :test #'string=)
              (pushnew name *ir-actor-self-vars* :test #'string=))))))))

(defun ir-bind-checked (name type value-node scope labels sig)
  "Bind name to type after checking that value-node has the declared type."
  (let ((value-type (ir-expr-type value-node scope labels sig)))
    (when (and type value-type (not (string= value-type type)))
      (ir-diag "DRG-E3003" (ir-span value-node)
               :expected type
               :found value-type
               :message (format nil "Binding ~A declares type ~A but is initialized with a ~A value."
                                name type value-type)
               :repair-hint (format nil "supply a ~A value or declare ~A as ~A"
                                    type name value-type)))
    (when (ir-expr-address-provenance-p value-node)
      (pushnew name *ir-address-provenance* :test #'string=))
    (ir-note-actor-binding name value-node)
    (when (and type (ir-chan-endpoint-type-p type))
      (if (string= "(chan-tx " (subseq type 0 9))
          (pushnew name *ir-actor-tx-vars* :test #'string=)
          (pushnew name *ir-actor-rx-vars* :test #'string=)))
    (values type (cons (cons name type) scope))))

(defun ir-check-simple-let (node rest scope labels sig)
  "Check (let name type expr) and (let name expr) binding instructions."
  (let ((name (ir-symbol-name (first rest))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(let name type expr)"
                :found (ir-describe (first rest))
                :message "A let binding must start with a name symbol."
                :repair-hint "write (let name type expr)")
       (values nil scope))
      ((= (length rest) 3)
       (let ((type (ir-resolve-type (second rest) (format nil "The type of binding ~A" name))))
         (ir-bind-checked name type (third rest) scope labels sig)))
      ((= (length rest) 2)
       (let* ((value-node (second rest))
              (value-type (ir-expr-type value-node scope labels sig)))
         (when (ir-expr-address-provenance-p value-node)
           (pushnew name *ir-address-provenance* :test #'string=))
         (ir-note-actor-binding name value-node)
         (if value-type
             (values value-type (cons (cons name value-type) scope))
             (values nil scope))))
      (t
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(let name type expr)"
                :found (ir-describe node)
                :message "A let binding has the wrong number of entries."
                :repair-hint "write (let name type expr)")
       (values nil scope)))))

(defun ir-check-let-block (node bindings body scope labels sig)
  "Check (let ((name type expr) ...) body ...) with a binding list."
  (declare (ignore node))
  (let ((current scope)
        (type "unit"))
    (dolist (binding (ir-children bindings))
      (let* ((kids (ir-children binding))
             (name (ir-symbol-name (first kids)))
             (declared (and (second kids) (ir-type-text (second kids))))
             (value-node (if (= (length kids) 3) (third kids) (second kids)))
             (value-type (if value-node (ir-expr-type value-node current labels sig) nil)))
        (cond
          ((null name)
           (ir-diag "DRG-E3003" (ir-span binding)
                    :expected "a binding (name type expr)"
                    :found (ir-describe binding)
                    :message "A let binding must start with a name symbol."
                    :repair-hint "write each binding as (name type expr)"))
          ((= (length kids) 3)
           (cond
             ((null declared)
              (ir-type-fail (second kids) (format nil "The type of binding ~A" name)))
             (t
              (when (and value-type (not (string= value-type declared)))
                (ir-diag "DRG-E3003" (ir-span value-node)
                         :expected declared
                         :found value-type
                         :message (format nil "Binding ~A declares type ~A but is initialized with a ~A value."
                                          name declared value-type)
                         :repair-hint (format nil "supply a ~A value" declared)))
              (when (ir-expr-address-provenance-p value-node)
                (pushnew name *ir-address-provenance* :test #'string=))
              (setf current (cons (cons name declared) current)))))
          ((= (length kids) 2)
           (when value-type
             (when (ir-expr-address-provenance-p value-node)
               (pushnew name *ir-address-provenance* :test #'string=))
             (setf current (cons (cons name value-type) current))))
          (t
           (ir-diag "DRG-E3003" (ir-span binding)
                    :expected "a binding (name type expr)"
                    :found (ir-describe binding)
                    :message "A let binding has the wrong number of entries."
                    :repair-hint "write each binding as (name type expr)")))))
    (dolist (form body)
      (multiple-value-setq (type current) (ir-check-instruction form current labels sig)))
    (values type current)))

(defun ir-check-let (node scope labels sig)
  "Check any let form: a single binding or a binding list followed by a body."
  (let ((rest (rest (ir-children node))))
    (cond
      ((null rest)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(let name type expr)"
                :found "an empty let"
                :message "A let form needs at least one binding."
                :repair-hint "write (let name type expr)")
       (values nil scope))
      ((ir-node-list-p (first rest))
       (ir-check-let-block node (first rest) (rest rest) scope labels sig))
      (t (ir-check-simple-let node rest scope labels sig)))))

(defun ir-check-const (node scope labels sig)
  "Check (const name type value) and (const type value)."
  (let ((rest (rest (ir-children node))))
    (cond
      ((= (length rest) 3)
       (let ((name (ir-symbol-name (first rest))))
         (if name
             (let ((type (ir-resolve-type (second rest)
                                          (format nil "The type of constant ~A" name))))
               (ir-bind-checked name type (third rest) scope labels sig))
             (progn
               (ir-diag "DRG-E3003" (ir-span node)
                        :expected "(const name type value)"
                        :found (ir-describe (first rest))
                        :message "A const binding must start with a name symbol."
                        :repair-hint "write (const name type value)")
               (values nil scope)))))
      ((= (length rest) 2)
       (let ((type (ir-resolve-type (first rest) "The type of a constant literal"))
             (value-type (ir-atom-type (second rest) scope sig)))
         (when (and type value-type (not (string= type value-type)))
           (ir-diag "DRG-E3003" (ir-span (second rest))
                    :expected type
                    :found value-type
                    :message (format nil "Constant declares type ~A but holds a ~A literal."
                                     type value-type)
                    :repair-hint (format nil "write a ~A literal" type)))
         (values type scope)))
      (t
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(const type value)"
                :found (ir-describe node)
                :message "A const instruction has the wrong number of entries."
                :repair-hint "write (const name type value)")
       (values nil scope)))))

;;; -------------------------------------------------------------------------------------
;;; Return and conditionals
;;; -------------------------------------------------------------------------------------

(defun ir-check-return (node scope labels sig)
  "Check (return value) against the declared return type of sig."
  (let* ((value-node (second (ir-children node)))
         (ret (ir-signature-ret sig))
         (value-type (and value-node (ir-expr-type value-node scope labels sig))))
    (cond
      ((null value-node)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected ret
                :found "no value"
                :message (format nil "Function ~A must return a value of type ~A."
                                 (ir-signature-name sig) ret)
                :repair-hint (format nil "write (return value) with a ~A value" ret))
       ret)
      ((and value-type (not (string= value-type ret)))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected ret
                :found value-type
                :message (format nil "Function ~A returns ~A but the returned value has type ~A."
                                 (ir-signature-name sig) ret value-type)
                :repair-hint (format nil "return a value of type ~A" ret))
       ret)
      (t
       (let ((sym (ir-symbol-name value-node)))
         (when (and sym
                    (or (member sym *ir-actor-tx-vars* :test #'string=)
                        (member sym *ir-actor-rx-vars* :test #'string=)
                        (member sym *ir-actor-self-vars* :test #'string=)))
           (ir-diag "DRG-E3033" (ir-span value-node)
                    :expected "a scope-confined endpoint or actor handle"
                    :found sym
                    :message (format nil "Endpoint or actor handle ~A cannot escape its scope via return." sym)
                    :repair-hint "close endpoints and join actors before returning"))
         (when (and *ir-current-actor-reachable-p*
                    (ir-expr-address-provenance-p value-node))
           (ir-diag "DRG-E3031" (ir-span value-node)
                    :expected "a sendable scalar value"
                    :found "linear-memory address provenance"
                    :message "An actor entry cannot return a pointer or view into its private arena."
                    :repair-hint "return an i32 scalar value or send a copied payload through a channel")))
       ret))))

(defun ir-check-arm (node label scope labels sig)
  "The type of a then or else arm, wrapped in (then ...) or (else ...) or bare."
  (cond
    ((null node) nil)
    ((and (ir-node-list-p node) (equal label (ir-head node)))
     (ir-check-sequence (rest (ir-children node)) scope labels sig))
    ((ir-node-list-p node) (nth-value 0 (ir-check-instruction node scope labels sig)))
    (t (ir-atom-type node scope sig))))

(defun ir-check-if (node scope labels sig)
  "Check (if cond then else) and return the type shared by both arms."
  (let* ((kids (ir-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids))
         (cond-type (and cond-node (ir-atom-type cond-node scope sig))))
    (when (and cond-type (not (string= cond-type "bool")))
      (ir-diag "DRG-E3003" (ir-span cond-node)
               :expected "bool"
               :found cond-type
               :message (format nil "An if condition has type ~A where bool is required." cond-type)
               :repair-hint "use a bool condition"))
    (when (null cond-node)
      (ir-diag "DRG-E3003" (ir-span node)
               :expected "(if cond (then ...) (else ...))"
               :found (ir-describe node)
               :message "An if form requires a condition."
               :repair-hint "write (if cond (then ...) (else ...))"))
    (let ((then-type (ir-check-arm then-node "then" scope labels sig))
          (else-type (ir-check-arm else-node "else" scope labels sig)))
      (cond
        ((null else-node)
         (ir-diag "DRG-E3003" (ir-span node)
                  :expected "(else ...)"
                  :found "no else arm"
                  :message "An if form must carry exactly one else arm."
                  :repair-hint "write (if cond (then ...) (else ...))")
         then-type)
        ((and then-type else-type (not (string= then-type else-type)))
         (ir-diag "DRG-E3003" (ir-span node)
                  :expected then-type
                  :found else-type
                  :message (format nil "The if arms disagree: the then arm has type ~A and the else arm has type ~A."
                                   then-type else-type)
                  :repair-hint (format nil "make both arms produce a ~A value" then-type))
         then-type)
        (t (or then-type else-type))))))

;;; -------------------------------------------------------------------------------------
;;; Calls
;;; -------------------------------------------------------------------------------------

(defun ir-check-call-effects (name callee span sig)
  "Report every effect of callee that sig does not declare."
  (let ((declared (ir-signature-effects sig)))
    (dolist (tag (ir-signature-effects callee))
      (unless (member tag declared :test #'string=)
        (ir-diag "DRG-E3004" span
                 :expected (list tag)
                 :found declared
                 :message (format nil "Call to ~A requires effect ~A, which ~A does not declare."
                                  name tag (ir-signature-name sig))
                 :repair-hint (format nil "declare the ~A effect on ~A" tag (ir-signature-name sig))))))
  nil)

(defun ir-extern-arg-compatible-p (actual expected)
  "True when an argument of type ACTUAL satisfies an extern parameter of type EXPECTED.
   A C-compatible struct parameter crosses as an i32 linear memory offset (docs/ABI.md
   section 6.5 and docs/FFI.md section 9.1), so either the struct type itself or an i32
   address matches. All other types require exact equality."
  (cond
    ((string= actual expected) t)
    ((and (ir-c-abi-struct-p expected) (string= actual "i32")) t)
    ((and (ir-c-abi-struct-p expected)
          (ir-c-abi-struct-p actual)
          (equal (ir-c-abi-struct-fields actual) (ir-c-abi-struct-fields expected)))
     t)
    (t nil)))

(defun ir-check-call-arguments (name args param-types node scope labels sig &optional extern-p)
  "Check the argument count and the argument types of a call."
  (cond
    ((/= (length args) (length param-types))
     (ir-diag "DRG-E3002" (ir-span node)
              :expected (format nil "~D arguments" (length param-types))
              :found (format nil "~D arguments" (length args))
              :message (format nil "Call to ~A supplies ~D arguments but the callee declares ~D parameters."
                               name (length args) (length param-types))
              :repair-hint (format nil "pass exactly ~D arguments to ~A" (length param-types) name)))
    (t
     (loop for arg in args
           for expected in param-types
           do (let ((actual (ir-expr-type arg scope labels sig)))
                (when (and actual
                           (not (if extern-p
                                    (ir-extern-arg-compatible-p actual expected)
                                    (string= actual expected))))
                  (ir-diag "DRG-E3003" (ir-span arg)
                           :expected expected
                           :found actual
                           :message (format nil "Argument to ~A has type ~A where ~A is required."
                                            name actual expected)
                           :repair-hint (format nil "pass a ~A argument to ~A" expected name)))))))
  nil)

(defun ir-check-thread-spawn-safety (node args scope labels sig)
  "Check static safety rules of docs/THREADS.md sections 4.2 and 4.3 on thread-spawn.
   Returns (values arg-rejected-p) where true means DRG-E3020 or DRG-E3021 was emitted
   for the arg operand so callers do not emit a duplicate DRG-E3003 type mismatch."
  (declare (ignore node))
  (let ((entry-node (first args))
        (arg-node (second args))
        (entries (ir-module-env-thread-entries *ir-module-env*))
        (arg-rejected nil))
    (when entry-node
      (let* ((is-int (and (ast-node-p entry-node) (eq :int (ast-node-kind entry-node))))
             (etype (and is-int (getf (ast-node-value entry-node) :type)))
             (eval (and is-int (getf (ast-node-value entry-node) :value))))
        (cond
          ((not (and is-int (string= etype "i32")))
           (ir-diag "DRG-E3024" (ir-span entry-node)
                    :expected "a literal i32 thread entry index"
                    :found (ir-describe entry-node)
                    :message "The entry operand of thread-spawn must be a literal i32 index into (thread-entries ...)."
                    :repair-hint "pass a literal i32 index such as 0i32 naming an entry in (thread-entries ...)"))
          ((or (< eval 0) (>= eval (length entries)))
           (ir-diag "DRG-E3024" (ir-span entry-node)
                    :expected (if entries
                                  (format nil "an entry index in 0..~D" (1- (length entries)))
                                  "a non-empty (thread-entries ...) member")
                    :found (format nil "~Di32" eval)
                    :message (format nil "Thread entry index ~Di32 is outside the module thread-entries table (size ~D)."
                                     eval (length entries))
                    :repair-hint "declare the entry function in (thread-entries (...)) and pass its index")))))
    (when arg-node
      (cond
        ((ir-expr-address-provenance-p arg-node)
         (setf arg-rejected t)
         (ir-diag "DRG-E3021" (ir-span arg-node)
                  :expected "a sendable scalar or shareable handle word"
                  :found "linear-memory address provenance"
                  :message "A value with linear-memory address provenance cannot cross the thread-spawn boundary."
                  :repair-hint "pass a scalar or a handle word instead of an address"))
        (t
         (let* ((arg-type (ir-expr-type arg-node scope labels sig))
                (class (and arg-type (ir-type-send-class arg-type))))
           (when (eq class :neither)
             (setf arg-rejected t)
             (ir-diag "DRG-E3020" (ir-span arg-node)
                      :expected "a sendable value or shareable handle word"
                      :found arg-type
                      :message (format nil "Value of non-sendable type ~A cannot cross the thread-spawn boundary."
                                       arg-type)
                      :repair-hint "pass a sendable scalar, handle word, or move-only sendable value"))))))
    arg-rejected))

(defun ir-check-with-lock (node scope labels sig)
  "Check (with-lock M EXPR ...) (#188 section 4.5)."
  (ir-require-effect "threads" (ir-span node) sig "with-lock")
  (let* ((kids (ir-children node))
         (lock-node (second kids))
         (body (cddr kids)))
    (cond
      ((null lock-node)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(with-lock mutex-expr expr ...)"
                :found "no mutex operand"
                :message "A with-lock form requires a mutex handle expression."
                :repair-hint "write (with-lock mutex-expr body ...)"))
      (t
       (let ((lock-type (ir-expr-type lock-node scope labels sig))
             (guard-name (ir-guard-name-of-expr lock-node)))
         (when (and lock-type (not (string= lock-type "i32")))
           (ir-diag "DRG-E3003" (ir-span lock-node)
                    :expected "i32"
                    :found lock-type
                    :message (format nil "The lock expression of with-lock must have type i32, found ~A."
                                     lock-type)
                    :repair-hint "pass an i32 mutex handle word"))
         (when (and guard-name (member guard-name *ir-held-guards* :test #'string=))
           (ir-diag "DRG-E3022" (ir-span lock-node)
                    :expected (format nil "a mutex not already held (held: ~{~A~^, ~})" *ir-held-guards*)
                    :found guard-name
                    :message (format nil "Nested with-lock on already-held mutex ~A would deadlock."
                                     guard-name)
                    :repair-hint "remove the inner with-lock or acquire a distinct mutex"))
         (let ((*ir-held-guards* (if guard-name
                                     (cons guard-name *ir-held-guards*)
                                     *ir-held-guards*)))
           (if body
               (ir-check-sequence body scope labels sig)
               "unit")))))))

(defparameter *ir-nondeterministic-actor-builtins*
  '("clock-monotonic-ns" "clock-wall-utc" "sleep-ns")
  "Clock/timer built-ins refused inside actor-reachable functions with DRG-E3036 (#187).")

(defun ir-check-actor-builtin-safety (name node args scope labels sig)
  "Check static safety rules DRG-E3031..DRG-E3036 of docs/ACTORS.md section 5.3.
   Returns non-nil when a specialized actor diagnostic replaced a duplicate DRG-E3003."
  (declare (ignore node))
  (let ((skip-dup nil))
    (cond
      ((string= name "actor-spawn")
       (let ((entry-node (first args))
             (cap-node (second args))
             (arg-node (third args))
             (entries (ir-module-env-actor-entries *ir-module-env*)))
         (when entry-node
           (let* ((is-int (and (ast-node-p entry-node) (eq :int (ast-node-kind entry-node))))
                  (etype (and is-int (getf (ast-node-value entry-node) :type)))
                  (eval (and is-int (getf (ast-node-value entry-node) :value))))
             (cond
               ((not (and is-int (string= etype "i32")))
                (ir-diag "DRG-E3035" (ir-span entry-node)
                         :expected "a literal i32 actor entry index"
                         :found (ir-describe entry-node)
                         :message "The entry operand of actor-spawn must be a literal i32 index into (actor-entries ...)."
                         :repair-hint "pass a literal i32 index such as 0i32 naming an entry in (actor-entries ...)"))
               ((or (< eval 0) (>= eval (length entries)))
                (ir-diag "DRG-E3035" (ir-span entry-node)
                         :expected (if entries
                                       (format nil "an entry index in 0..~D" (1- (length entries)))
                                       "a non-empty (actor-entries ...) member")
                         :found (format nil "~Di32" eval)
                         :message (format nil "Actor entry index ~Di32 is outside the module actor-entries table (size ~D)."
                                          eval (length entries))
                         :repair-hint "declare the entry function in (actor-entries (...)) and pass its index")))))
         (when (and cap-node (ast-node-p cap-node) (eq :int (ast-node-kind cap-node))
                    (string= (getf (ast-node-value cap-node) :type) "i32"))
           (let ((cval (getf (ast-node-value cap-node) :value)))
             (when (or (< cval 1) (> cval *ir-actor-chan-max-cap*))
               (ir-diag "DRG-E3032" (ir-span cap-node)
                        :expected (format nil "a channel capacity in 1..~D" *ir-actor-chan-max-cap*)
                        :found (format nil "~Di32" cval)
                        :message (format nil "Mailbox capacity ~Di32 is outside 1..~D."
                                         cval *ir-actor-chan-max-cap*)
                        :repair-hint "use a capacity between 1i32 and 64i32"))))
         (when arg-node
           (let* ((arg-type (ir-expr-type arg-node scope labels sig))
                  (class (and arg-type (ir-type-send-class arg-type))))
             (when (and arg-type (not (string= arg-type "i32")) (eq class :neither))
               (setf skip-dup t)
               (ir-diag "DRG-E3031" (ir-span arg-node)
                        :expected "a sendable payload value"
                        :found arg-type
                        :message (format nil "Value of non-sendable type ~A cannot cross the actor-spawn boundary."
                                         arg-type)
                        :repair-hint "pass an i32 address of a sendable payload cell"))))))
      ((string= name "chan-new")
       (let ((cap-node (first args))
             (tx-ptr (second args))
             (rx-ptr (third args)))
         (when (and cap-node (ast-node-p cap-node) (eq :int (ast-node-kind cap-node))
                    (string= (getf (ast-node-value cap-node) :type) "i32"))
           (let ((cval (getf (ast-node-value cap-node) :value)))
             (when (or (< cval 1) (> cval *ir-actor-chan-max-cap*))
               (ir-diag "DRG-E3032" (ir-span cap-node)
                        :expected (format nil "a channel capacity in 1..~D" *ir-actor-chan-max-cap*)
                        :found (format nil "~Di32" cval)
                        :message (format nil "Channel capacity ~Di32 is outside 1..~D."
                                         cval *ir-actor-chan-max-cap*)
                        :repair-hint "use a capacity between 1i32 and 64i32"))))
         (let ((tx-sym (ir-symbol-name tx-ptr))
               (rx-sym (ir-symbol-name rx-ptr)))
           (when tx-sym (pushnew tx-sym *ir-actor-tx-cells* :test #'string=))
           (when rx-sym (pushnew rx-sym *ir-actor-rx-cells* :test #'string=)))))
      ((or (string= name "chan-send") (string= name "chan-try-send"))
       (let ((tx-node (first args))
             (payload-node (second args)))
         (let ((tx-sym (ir-symbol-name tx-node)))
           (when tx-sym
             (cond
               ((member tx-sym *ir-actor-closed-tx-vars* :test #'string=)
                (ir-diag "DRG-E3032" (ir-span tx-node)
                         :expected "a live chan-tx endpoint"
                         :found (format nil "closed endpoint ~A" tx-sym)
                         :message (format nil "Channel send endpoint ~A was already closed." tx-sym)
                         :repair-hint "do not reuse a channel endpoint after closing it"))
               ((member tx-sym *ir-actor-rx-vars* :test #'string=)
                (ir-diag "DRG-E3032" (ir-span tx-node)
                         :expected "a chan-tx endpoint"
                         :found (format nil "chan-rx endpoint ~A" tx-sym)
                         :message (format nil "Cannot send on receive endpoint ~A." tx-sym)
                         :repair-hint "pass the chan-tx endpoint returned by chan-new")))))
         (when payload-node
           (let* ((ptype (ir-expr-type payload-node scope labels sig))
                  (class (and ptype (ir-type-send-class ptype))))
             (when (and ptype (not (string= ptype "i32")) (eq class :neither))
               (setf skip-dup t)
               (ir-diag "DRG-E3031" (ir-span payload-node)
                        :expected "a sendable payload value"
                        :found ptype
                        :message (format nil "Payload of non-sendable type ~A cannot cross a channel boundary."
                                         ptype)
                        :repair-hint "send a scalar or copyable aggregate instead of an endpoint, borrow, or pointer"))))))
      ((or (string= name "chan-recv") (string= name "chan-try-recv") (string= name "chan-len"))
       (let ((rx-sym (ir-symbol-name (first args))))
         (when rx-sym
           (cond
             ((member rx-sym *ir-actor-closed-rx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "a live chan-rx endpoint"
                       :found (format nil "closed endpoint ~A" rx-sym)
                       :message (format nil "Channel receive endpoint ~A was already closed." rx-sym)
                       :repair-hint "do not reuse a channel endpoint after closing it"))
             ((member rx-sym *ir-actor-tx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "a chan-rx endpoint"
                       :found (format nil "chan-tx endpoint ~A" rx-sym)
                       :message (format nil "Cannot receive on send endpoint ~A." rx-sym)
                       :repair-hint "pass the chan-rx endpoint returned by chan-new"))))))
      ((string= name "chan-close-tx")
       (let ((tx-sym (ir-symbol-name (first args))))
         (when tx-sym
           (cond
             ((member tx-sym *ir-actor-closed-tx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "an open chan-tx endpoint"
                       :found (format nil "already closed endpoint ~A" tx-sym)
                       :message (format nil "Channel send endpoint ~A is closed more than once." tx-sym)
                       :repair-hint "remove the duplicate chan-close-tx"))
             ((member tx-sym *ir-actor-rx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "a chan-tx endpoint"
                       :found (format nil "chan-rx endpoint ~A" tx-sym)
                       :message (format nil "Cannot call chan-close-tx on receive endpoint ~A." tx-sym)
                       :repair-hint "call chan-close-rx for a receive endpoint"))
             (t (pushnew tx-sym *ir-actor-closed-tx-vars* :test #'string=))))))
      ((string= name "chan-close-rx")
       (let ((rx-sym (ir-symbol-name (first args))))
         (when rx-sym
           (cond
             ((member rx-sym *ir-actor-closed-rx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "an open chan-rx endpoint"
                       :found (format nil "already closed endpoint ~A" rx-sym)
                       :message (format nil "Channel receive endpoint ~A is closed more than once." rx-sym)
                       :repair-hint "remove the duplicate chan-close-rx"))
             ((member rx-sym *ir-actor-tx-vars* :test #'string=)
              (ir-diag "DRG-E3032" (ir-span (first args))
                       :expected "a chan-rx endpoint"
                       :found (format nil "chan-tx endpoint ~A" rx-sym)
                       :message (format nil "Cannot call chan-close-rx on send endpoint ~A." rx-sym)
                       :repair-hint "call chan-close-tx for a send endpoint"))
             (t (pushnew rx-sym *ir-actor-closed-rx-vars* :test #'string=))))))
      ((string= name "actor-self")
       (let ((res-sym (ir-symbol-name (first args))))
         (when res-sym (pushnew res-sym *ir-actor-self-cells* :test #'string=))))
      ((or (string= name "actor-stop") (string= name "actor-join"))
       (let ((target-sym (ir-symbol-name (first args))))
         (when (and target-sym (member target-sym *ir-actor-self-vars* :test #'string=))
           (ir-diag "DRG-E3034" (ir-span (first args))
                    :expected "a distinct actor handle"
                    :found (format nil "self handle ~A" target-sym)
                    :message (format nil "An actor cannot ~A itself." name)
                    :repair-hint "stop or join only child or peer actor handles")))))
    skip-dup))

(defun ir-check-actor-nondet (name span)
  "Refuse nondeterministic sources inside actor-reachable functions with DRG-E3036 (#187)."
  (when (and *ir-current-actor-reachable-p*
             (or (member name *ir-nondeterministic-actor-builtins* :test #'string=)
                 (ir-threads-builtin-p name)
                 (string= name "addr-of")))
    (ir-diag "DRG-E3036" span
             :expected "a deterministic operation inside an actor body"
             :found name
             :message (format nil "Nondeterministic source ~A is forbidden inside an actor body." name)
             :repair-hint "remove clocks, threads, and address-taking from actor-reachable functions")))

(defun ir-check-builtin-form (name node scope labels sig)
  "Check a bare built-in call such as (print-i32 value).
   The argument count, the argument types, and the required effects are those of the
   built-in signature, so (print-i32 v) and (call print-i32 v) check identically."
  (let ((callee (ir-builtin-signature name))
        (args (rest (ir-children node))))
    (cond
      ((null callee)
       (ir-diag "DRG-E3001" (ir-span node)
                :expected "a built-in function name"
                :found (or name "nothing")
                :message (format nil "The built-in function ~A is not provided by v0.1 Core IR."
                                 (or name "in this position"))
                :repair-hint "call a built-in such as print-i32, or declare the callee in (fns ...)")
       nil)
      (t
       (ir-check-actor-nondet name (ir-span node))
       (let ((skip-arg-type-p
               (or (and (string= name "thread-spawn")
                        (= (length args) 3)
                        (ir-check-thread-spawn-safety node args scope labels sig))
                   (and (ir-actor-builtin-p name)
                        (ir-check-actor-builtin-safety name node args scope labels sig)))))
         (if skip-arg-type-p
             (when (string= name "thread-spawn")
               (ir-expr-type (first args) scope labels sig)
               (let ((res-type (ir-expr-type (third args) scope labels sig)))
                 (when (and res-type (not (string= res-type "i32")))
                   (ir-diag "DRG-E3003" (ir-span (third args))
                            :expected "i32"
                            :found res-type
                            :message (format nil "Argument to thread-spawn has type ~A where i32 is required."
                                             res-type)
                            :repair-hint "pass an i32 argument to thread-spawn"))))
             (ir-check-call-arguments name args (ir-signature-param-types callee)
                                      node scope labels sig)))
       (ir-check-call-effects name callee (ir-span node) sig)
       (ir-signature-ret callee)))))

(defun ir-check-call (node scope labels sig)
  "Check (call name arg ...) and return the declared return type of the callee."
  (let* ((kids (ir-children node))
         (target-node (second kids))
         (name (ir-symbol-name target-node))
         (args (cddr kids)))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span target-node)
                :expected "a callee name"
                :found (ir-describe target-node)
                :message "A call requires a callee name."
                :repair-hint "write (call name arg ...)")
       nil)
      (t
       (let ((callee (ir-callable-signature name)))
         (if (null callee)
             (progn
               (ir-diag "DRG-E3001" (ir-span target-node)
                        :expected "a declared function or import"
                        :found name
                        :message (format nil "Call target ~A is not declared in this module." name)
                        :repair-hint (format nil "declare a function named ~A in (fns ...) or (imports ...), or call a built-in such as print-i32"
                                             name))
               nil)
             (progn
               (ir-check-actor-nondet name (ir-span node))
               (let ((skip-arg-type-p
                       (or (and (string= name "thread-spawn")
                                (= (length args) 3)
                                (ir-check-thread-spawn-safety node args scope labels sig))
                           (and (ir-actor-builtin-p name)
                                (ir-check-actor-builtin-safety name node args scope labels sig)))))
                 (if skip-arg-type-p
                     (when (string= name "thread-spawn")
                       (ir-expr-type (first args) scope labels sig)
                       (let ((res-type (ir-expr-type (third args) scope labels sig)))
                         (when (and res-type (not (string= res-type "i32")))
                           (ir-diag "DRG-E3003" (ir-span (third args))
                                    :expected "i32"
                                    :found res-type
                                    :message (format nil "Argument to thread-spawn has type ~A where i32 is required."
                                                     res-type)
                                    :repair-hint "pass an i32 argument to thread-spawn"))))
                     (ir-check-call-arguments name args (ir-signature-param-types callee)
                                              node scope labels sig (ir-signature-extern-p callee))))
               (ir-check-call-effects name callee (ir-span node) sig)
               (ir-signature-ret callee))))))))

(defun ir-check-fn-ref (node scope sig)
  "Check (fn-ref name) and return the canonical function type text of the callee."
  (declare (ignore scope sig))
  (let* ((kids (ir-children node))
         (name-node (second kids))
         (name (ir-symbol-name name-node)))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a function name"
                :found (ir-describe name-node)
                :message "A fn-ref requires a function name."
                :repair-hint "write (fn-ref name)")
       nil)
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "1 operand"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A fn-ref takes exactly one function name."
                :repair-hint "write (fn-ref name)")
       nil)
      (t
       (let ((callee (ir-fn-lookup name)))
         (if (null callee)
             (progn
               (ir-diag "DRG-E3001" (ir-span name-node)
                        :expected "a function declared in this module"
                        :found name
                        :message (format nil "The function reference ~A names no declared function."
                                         name)
                        :repair-hint (format nil "declare a function named ~A in (fns ...)" name))
               nil)
             (ir-fn-type-text (ir-signature-param-types callee)
                              (ir-signature-ret callee)
                              (ir-signature-effects callee))))))))

(defun ir-check-callback-ref (node scope sig)
  "Check (callback-ref cb-name fn-name) and return (callback cb-name).
   Verifies that CB-NAME is a declared callback, FN-NAME is a top-level function in (fns ...)
   (not an import, extern, or closure value), and that FN-NAME's parameter and return types
   match CB-NAME's declared C callback signature (DRG-E3003 on any mismatch)."
  (declare (ignore scope sig))
  (let* ((kids (ir-children node))
         (cb-node (second kids))
         (fn-node (third kids))
         (cb-name (ir-symbol-name cb-node))
         (fn-name (ir-symbol-name fn-node)))
    (cond
      ((/= (length kids) 3)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "2 operands (callback-name fn-name)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A callback-ref takes a callback declaration name and a top-level function name."
                :repair-hint "write (callback-ref cb-name fn-name)")
       nil)
      ((or (null cb-name) (null fn-name))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "two symbol names"
                :found (ir-describe node)
                :message "A callback-ref requires symbol names for the callback and target function."
                :repair-hint "write (callback-ref cb-name fn-name)")
       nil)
      (t
       (let ((cb (ir-callback-lookup cb-name))
             (callee (ir-fn-lookup fn-name)))
         (cond
           ((null cb)
            (ir-diag "DRG-E3003" (ir-span cb-node)
                     :expected "a declared callback name"
                     :found cb-name
                     :message (format nil "Callback ~A is not declared in this module." cb-name)
                     :repair-hint "declare the callback with (callbacks (callback ...))")
            nil)
           ((null callee)
            (ir-diag "DRG-E3001" (ir-span fn-node)
                     :expected "a top-level function declared in this module"
                     :found fn-name
                     :message (format nil "Callback target ~A names no declared function." fn-name)
                     :repair-hint (format nil "declare a top-level function named ~A in (fns ...)" fn-name))
            nil)
           ((ir-signature-import-p callee)
            (ir-diag "DRG-E3003" (ir-span fn-node)
                     :expected "a top-level Drogen function"
                     :found fn-name
                     :message (format nil "Callback target ~A cannot be an import or extern." fn-name)
                     :repair-hint "pass a top-level function declared in (fns ...)")
            nil)
           (t
            (let ((cb-params (mapcar #'cdr (second cb)))
                  (cb-ret (third cb))
                  (fn-params (ir-signature-param-types callee))
                  (fn-ret (ir-signature-ret callee)))
              (cond
                ((/= (length cb-params) (length fn-params))
                 (ir-diag "DRG-E3003" (ir-span fn-node)
                          :expected (format nil "~D callback parameters" (length cb-params))
                          :found (format nil "~D function parameters" (length fn-params))
                          :message (format nil "Function ~A has ~D parameters but callback ~A expects ~D."
                                           fn-name (length fn-params) cb-name (length cb-params))
                          :repair-hint "match the callback parameter list exactly")
                 nil)
                ((not (every #'ir-extern-arg-compatible-p fn-params cb-params))
                 (ir-diag "DRG-E3003" (ir-span fn-node)
                          :expected cb-params
                          :found fn-params
                          :message (format nil "Function ~A parameter types ~A do not match callback ~A types ~A."
                                           fn-name fn-params cb-name cb-params)
                          :repair-hint "match the callback parameter types exactly")
                 nil)
                ((not (ir-extern-arg-compatible-p fn-ret cb-ret))
                 (ir-diag "DRG-E3003" (ir-span fn-node)
                          :expected cb-ret
                          :found fn-ret
                          :message (format nil "Function ~A returns ~A but callback ~A expects ~A."
                                           fn-name fn-ret cb-name cb-ret)
                          :repair-hint "match the callback return type exactly")
                 nil)
                (t (format nil "(callback ~A)" cb-name)))))))))))

(defun ir-check-call-indirect (node scope labels sig)
  "Check (call-indirect callee arg ...) and return the return type of the callee.
   The callee operand MUST have a function type, the argument count and types MUST match
   that function type, and every effect the type declares MUST be declared by the
   enclosing function, so a pure caller can never reach an effectful callback."
  (let* ((kids (ir-children node))
         (callee-node (second kids))
         (args (cddr kids)))
    (cond
      ((null callee-node)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a callee operand of function type"
                :found "no callee"
                :message "A call-indirect requires a callee operand of function type."
                :repair-hint "write (call-indirect f arg ...)")
       nil)
      (t
       (let ((callee-type (ir-expr-type callee-node scope labels sig)))
         (if (null callee-type)
             nil
             (multiple-value-bind (params ret effects ok)
                 (ir-fn-type-parts callee-type)
               (if (not ok)
                   (progn
                     (ir-diag "DRG-E3003" (ir-span callee-node)
                              :expected "a function type such as (fn (i32) i32 (effects pure))"
                              :found callee-type
                              :message "The callee of call-indirect must have a function type."
                              :repair-hint "pass a parameter or binding declared with a (fn ...) type")
                     nil)
                   (progn
                     (ir-check-call-arguments "call-indirect" args params node scope labels sig)
                     (let ((declared (ir-signature-effects sig)))
                       (dolist (tag effects)
                         (unless (or (string= tag "pure")
                                     (member tag declared :test #'string=))
                           (ir-diag "DRG-E3004" (ir-span node)
                                    :expected (list tag)
                                    :found declared
                                    :message (format nil "Indirect call requires effect ~A, which ~A does not declare."
                                                     tag (ir-signature-name sig))
                                    :repair-hint (format nil "declare the ~A effect on ~A or pass a pure callback"
                                                         tag (ir-signature-name sig))))))
                     ret)))))))))

;;; -------------------------------------------------------------------------------------
;;; Typed operators
;;; -------------------------------------------------------------------------------------

(defun ir-check-opcode-form (opcode args node scope labels sig)
  "Accept a bare typed opcode used as an instruction head: (i32.add a b)."
  (cond
    ((ir-conversion-spec opcode)
     (ir-check-unop opcode args node scope labels sig))
    ((= (length args) 1)
     (ir-check-unop opcode args node scope labels sig))
    (t (ir-check-binop opcode args node scope labels sig))))

(defun ir-check-opcode-head (opcode node)
  "Report an unknown or malformed typed opcode and return nil."
  (ir-diag "DRG-E3003" (ir-span node)
           :expected "a typed opcode such as i32.add"
           :found (or opcode "nothing")
           :message (format nil "The operator ~A is not a v0.1 typed opcode."
                            (or opcode "in this position"))
           :repair-hint "name the operator type.opname with a v0.1 type prefix")
  nil)

(defun ir-check-binop (opcode args node scope labels sig)
  "Check a binary operator. Returns the result type or nil."
  (declare (ignore labels))
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (progn
      (cond
        ((null prefix) (ir-check-opcode-head opcode node))
        ((not (or (member prefix *ir-integer-prefixes* :test #'string=)
                  (member prefix *ir-float-prefixes* :test #'string=)
                  (string= prefix "bool")))
         (ir-check-opcode-head opcode node))
        ((not (ir-binary-op-valid-p prefix op))
         (ir-diag "DRG-E3003" (ir-span node)
                  :expected "a binary opcode of the operand type"
                  :found (or opcode "nothing")
                  :message (format nil "The operator ~A is not a binary operator of type ~A."
                                   (or opcode "in this position") prefix)
                  :repair-hint "use an operator such as add, mul, eq, or lt for the operand type")
         nil)
        ((/= (length args) 2)
         (ir-diag "DRG-E3002" (ir-span node)
                  :expected "2 operands"
                  :found (format nil "~D operands" (length args))
                  :message (format nil "The operator ~A requires exactly two operands." opcode)
                  :repair-hint "supply exactly two operands")
         nil)
        (t
         (dolist (arg args)
           (let ((type (ir-atom-type arg scope sig)))
             (when (and type (not (string= type prefix)))
               (ir-diag "DRG-E3003" (ir-span arg)
                        :expected prefix
                        :found type
                        :message (format nil "An operand of ~A has type ~A where ~A is required."
                                         opcode type prefix)
                        :repair-hint (format nil "use a ~A operand or an explicit conversion" prefix)))))
         (when (ir-trapping-op-p op)
           (ir-require-effect "panic" (ir-span node) sig (format nil "The operator ~A" opcode)))
         (if (ir-comparison-op-p op) "bool" prefix))))))

(defun ir-check-conversion (opcode args node scope sig)
  "Check an explicit numeric conversion. Returns the result type or nil.

   A conversion takes exactly one operand of its source type, and a truncating
   conversion requires the panic effect."
  (multiple-value-bind (source result traps-p) (ir-conversion-spec opcode)
    (cond
      ((/= (length args) 1)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "1 operand"
                :found (format nil "~D operands" (length args))
                :message (format nil "The conversion ~A requires exactly one operand." opcode)
                :repair-hint "supply exactly one operand")
       nil)
      (t
       (let ((type (ir-atom-type (first args) scope sig)))
         (when (and type (not (string= type source)))
           (ir-diag "DRG-E3003" (ir-span (first args))
                    :expected source
                    :found type
                    :message (format nil "The operand of ~A has type ~A where ~A is required."
                                     opcode type source)
                    :repair-hint (format nil "use a ~A operand or an explicit conversion" source)))
         (when traps-p
           (ir-require-effect "panic" (ir-span node) sig
                              (format nil "The conversion ~A" opcode)))
         result)))))

(defun ir-check-unop (opcode args node scope labels sig)
  "Check a unary operator. Returns the result type or nil."
  (declare (ignore labels))
  (when (ir-conversion-spec opcode)
    (return-from ir-check-unop (ir-check-conversion opcode args node scope sig)))
  (multiple-value-bind (prefix op) (ir-opcode-parts opcode)
    (cond
      ((or (null prefix)
           (not (or (member prefix *ir-integer-prefixes* :test #'string=)
                    (member prefix *ir-float-prefixes* :test #'string=)
                    (string= prefix "bool"))))
       (ir-check-opcode-head opcode node))
      ((not (ir-unary-op-valid-p prefix op))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a unary opcode of the operand type"
                :found (or opcode "nothing")
                :message (format nil "The operator ~A is not a unary operator of type ~A."
                                 (or opcode "in this position") prefix)
                :repair-hint "use a unary operator such as eqz, neg, abs, or not")
       nil)
      ((/= (length args) 1)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "1 operand"
                :found (format nil "~D operands" (length args))
                :message (format nil "The operator ~A requires exactly one operand." opcode)
                :repair-hint "supply exactly one operand")
       nil)
      (t
       (let* ((arg (first args))
              (type (ir-atom-type arg scope sig)))
         (when (and type (not (string= type prefix)))
           (ir-diag "DRG-E3003" (ir-span arg)
                    :expected prefix
                    :found type
                    :message (format nil "The operand of ~A has type ~A where ~A is required."
                                     opcode type prefix)
                    :repair-hint (format nil "use a ~A operand or an explicit conversion" prefix)))
         (cond
           ((string= op "eqz") "bool")
           (t prefix)))))))

;;; -------------------------------------------------------------------------------------
;;; Allocation and memory
;;; -------------------------------------------------------------------------------------

(defun ir-check-alloc (node scope labels sig)
  "Check (alloc type (align n)). Returns the i32 pointer type."
  (declare (ignore scope labels))
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (ir-require-effect "alloc" (ir-span node) sig "alloc")
    (cond
      ((null type-node)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(alloc type (align n))"
                :found (ir-describe node)
                :message "An alloc instruction must name the allocated type."
                :repair-hint "write (alloc type (align n))"))
      ((null (ir-type-text type-node))
       (ir-diag "DRG-E3001" (ir-span type-node)
                :expected "a declared type"
                :found (ir-describe type-node)
                :message (format nil "The allocated type ~A is not declared in this module."
                                 (or (ir-symbol-name type-node) "in this position"))
                :repair-hint "declare the type in (types ...) or use a scalar type")))
    "i32"))

(defun ir-check-fuel-tick (node)
  "Check (fuel-tick) of issue #96 and return the unit type.
   A fuel tick charges one unit of the deterministic fuel budget that the instrumented
   module declares as its mutable global, and it traps when the budget is spent. It is
   the instrumentation the fuel meter of src/opt/fuel.lisp writes, so it takes no operands
   and reports no effect tag: any function may carry one, metered or not. Whether the
   module actually declares the fuel global is the concern of each backend, which reports
   DRG-E4001 for a tick it cannot charge against a declared global."
  (let ((kids (ir-children node)))
    (when (/= 1 (length kids))
      (ir-diag "DRG-E3003" (ir-span node)
               :expected "(fuel-tick)"
               :found (ir-describe node)
               :message "The fuel-tick instruction takes no operands."
               :repair-hint "write (fuel-tick)"))
    "unit"))

(defun ir-check-global-guard (name span &optional write-p)
  "Check section 4.4/4.5 guard rules for mutable global NAME from a thread-reachable fn.
   Reading a global that is itself a mutex handle guard of a guarded global is permitted."
  (when (and *ir-current-thread-reachable-p*
             (member name (ir-module-env-mutable-globals *ir-module-env*) :test #'string=)
             (or write-p
                 (null (rassoc name (ir-module-env-guarded-globals *ir-module-env*)
                               :test #'string=))))
    (let ((guard (cdr (assoc name (ir-module-env-guarded-globals *ir-module-env*) :test #'string=))))
      (cond
        ((null guard)
         (ir-diag "DRG-E3022" span
                  :expected "a guarded global accessed inside (with-lock ...)"
                  :found (format nil "unguarded mutable global ~A" name)
                  :message (format nil "Thread-reachable function accesses unguarded mutable global ~A."
                                   name)
                  :repair-hint "add (guard MutexGlobal) to the global and access it inside (with-lock MutexGlobal ...)"))
        ((not (member guard *ir-held-guards* :test #'string=))
         (ir-diag "DRG-E3022" span
                  :expected (format nil "holding guard ~A via (with-lock ~A ...)" guard guard)
                  :found (format nil "guard ~A not held" guard)
                  :message (format nil "Access to guarded global ~A requires holding mutex ~A in (with-lock ~A ...)."
                                   name guard guard)
                  :repair-hint (format nil "wrap the access in (with-lock ~A ...)" guard)))))))

(defun ir-check-global-get (node)
  "Check (global-get Name) and return the declared type of the global."
  (let* ((name-node (second (ir-children node)))
         (name (ir-symbol-name name-node))
         (entry (and name
                     (assoc name (ir-module-env-globals *ir-module-env*) :test #'string=))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(global-get Name)"
                :found (ir-describe node)
                :message "A global-get instruction must name a global."
                :repair-hint "write (global-get Name)")
       nil)
      ((null entry)
       (ir-diag "DRG-E3001" (ir-span name-node)
                :expected "a declared global"
                :found name
                :message (format nil "Global ~A is not declared in this module." name)
                :repair-hint (format nil "declare (global ~A type (init type literal)) in (globals ...)"
                                     name))
       nil)
      (t
       (ir-check-global-guard name (ir-span node))
       (cdr entry)))))

(defun ir-check-global-set (node scope labels sig)
  "Check (global-set Name value) and return the unit type.
   Writing a module global mutates a location shared by the whole module, so it requires
   the alloc effect of docs/CORE_IR.md section 5 exactly like a mem-store, and the target
   must be the mutable (global Name T (init T literal) (mut)) declaration of issue #89."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "global-set")
  (let* ((kids (ir-children node))
         (operands (rest kids))
         (name-node (first operands))
         (value-node (second operands))
         (name (ir-symbol-name name-node))
         (entry (and name
                     (assoc name (ir-module-env-globals *ir-module-env*) :test #'string=))))
    (cond
      ((/= (length operands) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(global-set Name value)"
                :found (format nil "~D operands" (length operands))
                :message "A global-set instruction takes exactly a global name and a value."
                :repair-hint "write (global-set Name value)"))
      ((null name)
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a global name symbol"
                :found (ir-describe name-node)
                :message "A global-set instruction must name a global."
                :repair-hint "write (global-set Name value)"))
      ((null entry)
       (ir-diag "DRG-E3001" (ir-span name-node)
                :expected "a declared global"
                :found name
                :message (format nil "Global ~A is not declared in this module." name)
                :repair-hint (format nil "declare (global ~A type (init type literal) (mut)) in (globals ...)"
                                     name)))
      ((not (member name (ir-module-env-mutable-globals *ir-module-env*) :test #'string=))
       (ir-diag "DRG-E3003" (ir-span name-node)
                :expected "a mutable global"
                :found "an immutable constant"
                :message (format nil "Global ~A is an immutable constant and cannot be written." name)
                :repair-hint (format nil "declare ~A with the (mut) marker to make it writable" name)))
      (t
       (ir-check-global-guard name (ir-span node) t)
       (let ((vsym (ir-symbol-name value-node)))
         (when (and vsym
                    (or (member vsym *ir-actor-tx-vars* :test #'string=)
                        (member vsym *ir-actor-rx-vars* :test #'string=)
                        (member vsym *ir-actor-self-vars* :test #'string=)))
           (ir-diag "DRG-E3033" (ir-span value-node)
                    :expected "a non-endpoint value"
                    :found vsym
                    :message (format nil "Endpoint or actor handle ~A cannot escape into global ~A." vsym name)
                    :repair-hint "keep channel endpoints and actor handles local to their owning scope")))
       (let ((value-type (and value-node (ir-atom-type value-node scope sig))))
         (when (and value-type (not (string= value-type (cdr entry))))
           (ir-diag "DRG-E3003" (ir-span value-node)
                    :expected (cdr entry)
                    :found value-type
                    :message (format nil "The global ~A of type ~A receives a ~A value."
                                     name (cdr entry) value-type)
                    :repair-hint (format nil "write a ~A value" (cdr entry)))))))
    "unit"))

(defun ir-check-load (node scope labels sig)
  "Check (load type (align n) (offset n) pointer) and return the accessed type."
  (declare (ignore labels))
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (pointer (car (last kids)))
         (type (and type-node (ir-type-text type-node)))
         (pointer-type (ir-atom-type pointer scope sig)))
    (unless type (ir-type-fail type-node "The accessed type of a load"))
    (when (and pointer-type (not (string= pointer-type "i32")))
      (ir-diag "DRG-E3003" (ir-span pointer)
               :expected "i32"
               :found pointer-type
               :message "A load pointer must have type i32."
               :repair-hint "pass an i32 pointer"))
    (or type "unit")))

(defun ir-check-store (node scope labels sig)
  "Check (store type (align n) (offset n) pointer value)."
  (declare (ignore labels))
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (count (length kids))
         (pointer (and (> count 1) (nth (- count 2) kids)))
         (value (car (last kids)))
         (type (and type-node (ir-type-text type-node)))
         (pointer-type (and pointer (ir-atom-type pointer scope sig)))
         (value-type (and value (ir-atom-type value scope sig))))
    (unless type (ir-type-fail type-node "The accessed type of a store"))
    (when (and pointer-type (not (string= pointer-type "i32")))
      (ir-diag "DRG-E3003" (ir-span pointer)
               :expected "i32"
               :found pointer-type
               :message "A store pointer must have type i32."
               :repair-hint "pass an i32 pointer"))
    (when (and type value-type (not (string= type value-type)))
      (ir-diag "DRG-E3003" (ir-span value)
               :expected type
               :found value-type
               :message (format nil "A store of type ~A receives a ~A value." type value-type)
               :repair-hint (format nil "store a ~A value" type)))
    nil))

(defun ir-field-lookup (type-node field)
  "The declared type of field in the owning type, or nil when it is unknown."
  (let* ((name (ir-symbol-name type-node))
         (entry (and name
                     (assoc name (ir-module-env-fields *ir-module-env*) :test #'string=)))
         (inline (and (null entry) (ir-type-fields type-node))))
    (cdr (assoc field (or (and entry (cdr entry)) inline) :test #'string=))))

(defun ir-check-field-access (node scope sig &key (require-alloc t))
  "Validate the pointer, the owning type, and the field label shared by field-get and
   field-set, and return the canonical type of the accessed field.
   An arena field access reads or writes linear memory, so it requires the alloc effect of
   docs/CORE_IR.md section 5 exactly like a mem-load or a mem-store primitive. The stack
   field access of issue #170 reaches the same offset inside the shadow stack frame of the
   current function, so REQUIRE-ALLOC is nil there and the check is otherwise identical."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (field-node (fourth kids))
         (pointer-type (and pointer (ir-atom-type pointer scope sig)))
         (field (ir-symbol-name field-node))
         (declared (and field (ir-field-lookup type-node field))))
    (when require-alloc
      (ir-require-effect "alloc" (ir-span node) sig (ir-head node)))
    (when (and pointer-type (not (string= pointer-type "i32")))
      (ir-diag "DRG-E3003" (ir-span pointer)
               :expected "i32"
               :found pointer-type
               :message (format nil "A ~A pointer must have type i32." (ir-head node))
               :repair-hint "pass an i32 pointer"))
    (when (null field)
      (ir-diag "DRG-E3001" (ir-span field-node)
               :expected "a field label"
               :found (ir-describe field-node)
               :message (format nil "A ~A instruction requires a field label." (ir-head node))
               :repair-hint "name the field declared by the owning type"))
    (when (and field (null declared))
      (ir-diag "DRG-E3001" (ir-span field-node)
               :expected "a declared field label"
               :found field
               :message (format nil "The type ~A declares no field named ~A."
                                (or (ir-symbol-name type-node) "in this position") field)
               :repair-hint "declare the field in the owning type"))
    (when (and declared (null (ir-field-carrier-type declared)))
      (ir-diag "DRG-E3003" (ir-span field-node)
               :expected "a field of a scalar type with a linear memory layout"
               :found declared
               :message (format nil "The field ~A has type ~A, which a v0.1 field access cannot transfer."
                                field declared)
               :repair-hint "declare the field as bool, i32, u32, i64, u64, f32, or f64")
      (setf declared nil))
    (when (and declared (null (ir-struct-size-of type-node)))
      (ir-diag "DRG-E3003" (ir-span type-node)
               :expected "a declared struct type with a deterministic layout"
               :found (ir-describe type-node)
               :message (format nil "The type ~A has no deterministic layout to access."
                                (or (ir-symbol-name type-node) "in this position"))
               :repair-hint "declare the struct with (types (ir-type name (struct ...) (layout ...)))")
      (setf declared nil))
    declared))

(defun ir-check-field-get (node scope labels sig)
  "Check (field-get pointer type field) and return the type of the accessed field."
  (declare (ignore labels))
  (or (ir-check-field-access node scope sig) "unit"))

(defun ir-check-struct-size (node)
  "Check (struct-size type) and return the i32 type.
   struct-size reads no memory and writes no memory, so it is a pure instruction: it is the
   byte size of docs/ABI.md section 4.1 as a constant, ready for (alloc-bytes ...)."
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (size (and type-node (ir-struct-size-of type-node))))
    (cond
      ((null size)
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a declared struct type with a deterministic layout"
                :found (ir-describe type-node)
                :message (format nil "The type ~A has no deterministic layout to report."
                                 (or (ir-symbol-name type-node) "in this position"))
                :repair-hint "declare the struct with (types (ir-type name (struct ...) (layout ...)))"))
      ((rest (cddr kids))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "(struct-size type)"
                :found (ir-describe node)
                :message "A struct-size instruction takes exactly one struct type."
                :repair-hint "write (struct-size name)")))
    "i32"))

(defun ir-check-field-set (node scope labels sig)
  "Check (field-set pointer type field value)."
  (declare (ignore labels))
  (let* ((declared (ir-check-field-access node scope sig))
         (value (nth 4 (ir-children node)))
         (value-type (and value (ir-atom-type value scope sig))))
    (when (and declared value-type (not (string= declared value-type)))
      (ir-diag "DRG-E3003" (ir-span value)
               :expected declared
               :found value-type
               :message (format nil "The stored value has type ~A where the field type is ~A."
                                value-type declared)
               :repair-hint (format nil "store a ~A value" declared)))
    nil))

(defun ir-array-instruction-info (node type-node)
  "The (values element-type length stride align total) of one array instruction.
   Reports DRG-E3001 when TYPE-NODE does not name a declared fixed-size array type."
  (let ((info (and type-node (ir-array-info type-node))))
    (if info
        info
        (progn
          (ir-diag "DRG-E3001" (ir-span (or type-node node))
                   :expected "a fixed-size array type name declared in this module"
                   :found (ir-describe type-node)
                   :message (format nil "The array type ~A is not declared in this module."
                                    (or (ir-symbol-name type-node) "in this position"))
                   :repair-hint "declare it with (types (ir-type Name (array T N) (layout ...)))")
          nil))))

(defun ir-check-array-size (node head)
  "Check (array-size Name) or (array-len Name) and return the i32 type.
   Both read no memory and write no memory, so they are pure instructions: they report the
   total byte size and the element length of docs/ABI.md section 4.2 as i32 constants."
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (cond
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected (format nil "(~A Name)" head)
                :found (format nil "~D operands" (1- (length kids)))
                :message (format nil "An ~A instruction takes exactly one array type name." head)
                :repair-hint (format nil "write (~A Vec4)" head)))
      (t (ir-array-instruction-info node type-node)))
    "i32"))

(defun ir-check-array-operands (node scope sig kind)
  "Validate the pointer and the index, and the stored value for a store, shared by
   array-get and array-set. Returns the element type of the addressed array, or nil.
   The pointer and the index must be i32, and a stored value must have the element type."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (index (fourth kids))
         (value (fifth kids))
         (head (ir-head node))
         (element (ir-array-instruction-info node type-node))
         (pointer-type (and pointer (ir-atom-type pointer scope sig)))
         (index-type (and index (ir-atom-type index scope sig)))
         (value-type (and value (ir-atom-type value scope sig))))
    (when (and pointer-type (not (string= pointer-type "i32")))
      (ir-diag "DRG-E3003" (ir-span pointer)
               :expected "i32"
               :found pointer-type
               :message (format nil "An ~A pointer must have type i32." head)
               :repair-hint "pass an i32 pointer"))
    (when (and index-type (not (string= index-type "i32")))
      (ir-diag "DRG-E3003" (ir-span index)
               :expected "i32"
               :found index-type
               :message (format nil "An ~A index must have type i32." head)
               :repair-hint "pass an i32 index"))
    (when (and (eq kind :store) element value-type (not (string= element value-type)))
      (ir-diag "DRG-E3003" (ir-span value)
               :expected element
               :found value-type
               :message (format nil "The stored value has type ~A where the array element type is ~A."
                                value-type element)
               :repair-hint (format nil "store a ~A value" element)))
    element))

(defun ir-check-array-get (node scope labels sig)
  "Check (array-get ptr Name idx) and return the element type of the array.
   An array access reads linear memory, so it requires the alloc effect, and it traps
   when idx is outside 0 <= idx < N."
  (declare (ignore labels))
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(array-get ptr Name idx)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An array-get instruction takes exactly three operands."
                :repair-hint "write (array-get ptr Vec4 idx)")
       "unit")
      (t
       (ir-require-effect "alloc" (ir-span node) sig "array-get")
       (or (ir-check-array-operands node scope sig :load) "unit")))))

(defun ir-check-array-set (node scope labels sig)
  "Check (array-set ptr Name idx val) and return unit.
   An array write mutates linear memory, so it requires the alloc effect, and it traps
   when idx is outside 0 <= idx < N."
  (declare (ignore labels))
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 5)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(array-set ptr Name idx val)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An array-set instruction takes exactly four operands."
                :repair-hint "write (array-set ptr Vec4 idx value)"))
      (t
       (ir-require-effect "alloc" (ir-span node) sig "array-set")
       (ir-check-array-operands node scope sig :store)))
    "unit"))

;;; -------------------------------------------------------------------------------------
;;; Stack-allocated aggregates (issue #170)
;;; -------------------------------------------------------------------------------------
;;;
;;; A stack aggregate is a struct or a fixed-size array that lives in the shadow stack
;;; frame of the function that created it instead of in the arena of docs/CORE_IR.md
;;; section 3.5. The frame is the caller owned region of docs/ABI.md section 5.2, so
;;; building, reading, writing, copying, passing, and returning one of these values needs
;;; no alloc effect and no heap byte at all. Six instructions address a stack aggregate:
;;;
;;;   (stack-alloc Type)                    -> i32  ! (pure)
;;;   (stack-field-get ptr Type field)      -> T    ! (pure)
;;;   (stack-field-set ptr Type field val)  -> unit ! (pure)
;;;   (stack-array-get ptr Type idx)        -> T    ! (pure), traps when idx is out of range
;;;   (stack-array-set ptr Type idx val)    -> unit ! (pure), traps when idx is out of range
;;;   (stack-copy dst src Type)             -> unit ! (pure)
;;;
;;; The layout of the aggregate is the one of docs/ABI.md section 4.1 for a struct and
;;; section 4.2 for a fixed-size array, read through the same helpers the arena allocated
;;; instructions use, so the two kinds of aggregate can never disagree about a byte. What
;;; changes is where the bytes live: the address a stack-alloc yields points into the
;;; shadow stack frame of the current function rather than into the bump arena.

(defun ir-stack-aggregate-layout (type-node &optional fields-table arrays-table)
  "The (values kind size align) of one stack aggregate type node, or (values nil nil nil).
   KIND is :struct or :array, SIZE is the byte size including padding, and ALIGN is the
   natural alignment of docs/ABI.md sections 4.1 and 4.2. A type node that names neither a
   struct nor a fixed-size array, including a scalar or a declared enum, yields nil so the
   caller reports a diagnostic."
  (let ((fields (ir-struct-fields-for type-node fields-table)))
    (if fields
        (multiple-value-bind (entries total align) (ir-struct-layout fields)
          (if (and entries total (> total 0))
              (values :struct total align)
              (values nil nil nil)))
        (let ((decl (ir-array-decl-for type-node arrays-table)))
          (if (null decl)
              (values nil nil nil)
              (multiple-value-bind (stride align total)
                  (ir-array-layout (car decl) (cdr decl))
                (if (and stride total (> total 0))
                    (values :array total align)
                    (values nil nil nil))))))))

(defun ir-check-stack-aggregate-type (node type-node context)
  "Report DRG-E3001 when TYPE-NODE does not name a stack aggregate, and return the kind."
  (multiple-value-bind (kind size align) (ir-stack-aggregate-layout type-node)
    (declare (ignore size align))
    (unless kind
      (ir-diag "DRG-E3001" (ir-span (or type-node node))
               :expected "a declared struct or fixed-size array type"
               :found (ir-describe type-node)
               :message (format nil "~A does not name a stack aggregate." context)
               :repair-hint "declare it with (types (ir-type Name (struct ...) (layout ...))) or (ir-type Name (array T N) (layout ...))"))
    kind))

(defun ir-check-stack-address (node scope sig operand what)
  "Report DRG-E3003 when the OPERAND of a stack instruction is not an i32 address."
  (let ((type (and operand (ir-atom-type operand scope sig))))
    (when (and type (not (string= type "i32")))
      (ir-diag "DRG-E3003" (ir-span operand)
               :expected "i32"
               :found type
               :message (format nil "The ~A of ~A must have type i32."
                                what (ir-head node))
               :repair-hint "pass the address a stack-alloc yields"))
    type))

(defun ir-check-stack-alloc (node)
  "Check (stack-alloc Type) and return the i32 type of the frame address it yields.
   The instruction reserves a fresh zero-filled slot of the declared struct or fixed-size
   array type in the shadow stack frame of the enclosing function, so it needs no effect
   at all: a function that only builds, reads, writes, and copies stack aggregates stays
   pure."
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (cond
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(stack-alloc Type)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A stack-alloc instruction takes exactly one aggregate type name."
                :repair-hint "write (stack-alloc point)"))
      (t (ir-check-stack-aggregate-type node type-node "The stack-alloc operand")))
    "i32"))

(defun ir-check-stack-copy (node scope sig)
  "Check (stack-copy dst src Type) and return unit.
   The copy transfers the full byte range of the declared aggregate from the source slot to
   the destination slot, which is the value semantics of docs/ABI.md section 5.2: the two
   slots hold identical bytes afterwards, padding included."
  (let* ((kids (ir-children node))
         (destination (second kids))
         (source (third kids))
         (type-node (fourth kids)))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(stack-copy dst src Type)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A stack-copy instruction takes exactly three operands."
                :repair-hint "write (stack-copy dst src point)"))
      (t
       (ir-check-stack-address node scope sig destination "destination")
       (ir-check-stack-address node scope sig source "source")
       (ir-check-stack-aggregate-type node type-node "The stack-copy operand")))
    "unit"))

(defun ir-check-stack-field-get (node scope sig)
  "Check (stack-field-get pointer Type field) and return the type of the field.
   A stack field access reaches the same deterministic offset of docs/ABI.md section 4.1 a
   field-get reaches, but it addresses the shadow stack frame, so it needs no effect."
  (or (ir-check-field-access node scope sig :require-alloc nil) "unit"))

(defun ir-check-stack-field-set (node scope sig)
  "Check (stack-field-set pointer Type field value) and return unit."
  (let* ((declared (ir-check-field-access node scope sig :require-alloc nil))
         (value (nth 4 (ir-children node)))
         (value-type (and value (ir-atom-type value scope sig))))
    (when (and declared value-type (not (string= declared value-type)))
      (ir-diag "DRG-E3003" (ir-span value)
               :expected declared
               :found value-type
               :message (format nil "The stored value has type ~A where the field type is ~A."
                                value-type declared)
               :repair-hint (format nil "store a ~A value" declared)))
    "unit"))

(defun ir-check-stack-array-get (node scope sig)
  "Check (stack-array-get ptr Name idx) and return the element type of the array.
   The index is bounds checked exactly like the arena allocated array-get, and the access
   needs no effect because it addresses the shadow stack frame."
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(stack-array-get ptr Name idx)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A stack-array-get instruction takes exactly three operands."
                :repair-hint "write (stack-array-get ptr Vec4 idx)")
       "unit")
      (t (or (ir-check-array-operands node scope sig :load) "unit")))))

(defun ir-check-stack-array-set (node scope sig)
  "Check (stack-array-set ptr Name idx val) and return unit."
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 5)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(stack-array-set ptr Name idx val)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A stack-array-set instruction takes exactly four operands."
                :repair-hint "write (stack-array-set ptr Vec4 idx value)"))
      (t (ir-check-array-operands node scope sig :store)))
    "unit"))

;;; -------------------------------------------------------------------------------------
;;; Shadow stack frame layout (issue #170)
;;; -------------------------------------------------------------------------------------
;;;
;;; The sites of one function body are laid out in one deterministic frame: a
;;; (stack-alloc Type) site is aligned up to the natural alignment of its type, takes
;;; size-of(Type) bytes, and the frame size is the total rounded up to eight. Both backends
;;; and the checker read the same offsets from this one helper, so a frame address means
;;; the same byte on either backend.

(defun ir-stack-frame-layout (body-nodes &optional fields-table arrays-table)
  "The shadow stack frame layout of the stack-alloc sites of one function body.
   Returns (values total offsets), where total is the frame byte size rounded up to eight
   and offsets is an eq hash table mapping each stack-alloc node to its byte offset in the
   frame. Sites are laid out in source order, each one aligned up to the natural alignment
   of its type, so the layout is a pure function of the body text."
  (let ((cursor 0)
        (max-align 1)
        (offsets (make-hash-table :test #'eq)))
    (labels ((walk (node)
               (when (ir-node-list-p node)
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (when (and head (string= head "stack-alloc"))
                     (multiple-value-bind (kind size align)
                         (ir-stack-aggregate-layout (second kids) fields-table arrays-table)
                       (declare (ignore kind))
                       (when (and size (> size 0))
                         (let* ((capped (min align *ir-max-align*))
                                (at (ir-align-up cursor capped)))
                           (setf (gethash node offsets) at)
                           (setf cursor (+ at size))
                           (setf max-align (max max-align capped))))))
                   (dolist (kid kids) (walk kid))))))
      (dolist (node body-nodes) (walk node)))
    (values (ir-align-up cursor 8) offsets)))

;;; -------------------------------------------------------------------------------------
;;; View primitives (issue #67)
;;; -------------------------------------------------------------------------------------
;;;
;;; A str, bytes, and (slice T) value is a fat pointer held in the static data region of
;;; docs/ABI.md section 5. The five checked primitives of issue #67 read it:
;;;
;;;   (str-len s)          (s str)             -> i32 ! (alloc)
;;;   (bytes-len b)        (b bytes)           -> i32 ! (alloc)
;;;   (bytes-get b idx)    (b bytes)(i32)      -> u32 ! (alloc), traps on OOB index
;;;   (slice-len s)        (s (slice T))       -> i32 ! (alloc)
;;;   (slice-get s idx)    (s (slice T))(i32)  -> T ! (alloc), traps on OOB index

(defun ir-check-view-arg-count (node expected form)
  "Report DRG-E3002 when NODE does not carry EXPECTED operands."
  (let ((count (1- (length (ir-children node)))))
    (when (/= count expected)
      (ir-diag "DRG-E3002" (ir-span node)
               :expected (format nil "~D operands" expected)
               :found (format nil "~D operands" count)
               :message (format nil "The instruction ~A takes exactly ~D operands."
                                (ir-head node) expected)
               :repair-hint (format nil "write (~A)" form)))
    (= count expected)))

(defun ir-check-view-atom-type (arg scope sig)
  "The type text of the atom ARG in SCOPE."
  (and arg (ir-atom-type arg scope sig)))

(defun ir-check-str-len (node scope sig)
  "Check (str-len s) and return the i32 type."
  (ir-require-effect "alloc" (ir-span node) sig "str-len")
  (when (ir-check-view-arg-count node 1 "str-len s")
    (let ((type (ir-check-view-atom-type (second (ir-children node)) scope sig)))
      (when (and type (not (string= type "str")))
        (ir-diag "DRG-E3003" (ir-span (second (ir-children node)))
                 :expected "str"
                 :found type
                 :message "The operand of str-len must have type str."
                 :repair-hint "pass a str operand"))))
  "i32")

(defun ir-check-bytes-len (node scope sig)
  "Check (bytes-len b) and return the i32 type."
  (ir-require-effect "alloc" (ir-span node) sig "bytes-len")
  (when (ir-check-view-arg-count node 1 "bytes-len b")
    (let ((type (ir-check-view-atom-type (second (ir-children node)) scope sig)))
      (when (and type (not (string= type "bytes")))
        (ir-diag "DRG-E3003" (ir-span (second (ir-children node)))
                 :expected "bytes"
                 :found type
                 :message "The operand of bytes-len must have type bytes."
                 :repair-hint "pass a bytes operand"))))
  "i32")

(defun ir-check-bytes-get (node scope labels sig)
  "Check (bytes-get b idx) and return the u32 type."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "bytes-get")
  (when (ir-check-view-arg-count node 2 "bytes-get b idx")
    (let* ((kids (ir-children node))
           (type (ir-check-view-atom-type (second kids) scope sig))
           (index (third kids))
           (index-type (ir-check-view-atom-type index scope sig)))
      (when (and type (not (string= type "bytes")))
        (ir-diag "DRG-E3003" (ir-span (second kids))
                 :expected "bytes"
                 :found type
                 :message "The view operand of bytes-get must have type bytes."
                 :repair-hint "pass a bytes operand"))
      (when (and index-type (not (string= index-type "i32")))
        (ir-diag "DRG-E3003" (ir-span index)
                 :expected "i32"
                 :found index-type
                 :message "The index operand of bytes-get must have type i32."
                 :repair-hint "pass an i32 index"))))
  "u32")

(defun ir-check-slice-len (node scope sig)
  "Check (slice-len s) and return the i32 type."
  (ir-require-effect "alloc" (ir-span node) sig "slice-len")
  (when (ir-check-view-arg-count node 1 "slice-len s")
    (let* ((arg (second (ir-children node)))
           (type (ir-check-view-atom-type arg scope sig)))
      (when (and type (null (ir-slice-element-type type)))
        (ir-diag "DRG-E3003" (ir-span arg)
                 :expected "(slice T)"
                 :found type
                 :message "The operand of slice-len must have a slice type."
                 :repair-hint "pass a (slice T) operand"))))
  "i32")

(defun ir-check-slice-get (node scope labels sig)
  "Check (slice-get s idx) and return the element type of the slice."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "slice-get")
  (let ((element nil))
    (when (ir-check-view-arg-count node 2 "slice-get s idx")
      (let* ((kids (ir-children node))
             (arg (second kids))
             (type (ir-check-view-atom-type arg scope sig))
             (index (third kids))
             (index-type (ir-check-view-atom-type index scope sig)))
        (cond
          ((and type (null (ir-slice-element-type type)))
           (ir-diag "DRG-E3003" (ir-span arg)
                    :expected "(slice T)"
                    :found type
                    :message "The view operand of slice-get must have a slice type."
                    :repair-hint "pass a (slice T) operand"))
          (type (setf element (ir-slice-element-type type))))
        (when (and index-type (not (string= index-type "i32")))
          (ir-diag "DRG-E3003" (ir-span index)
                   :expected "i32"
                   :found index-type
                   :message "The index operand of slice-get must have type i32."
                   :repair-hint "pass an i32 index"))))
    (or element "unit")))

;;; -------------------------------------------------------------------------------------
;;; Typed pointer instructions (issue #169)
;;; -------------------------------------------------------------------------------------
;;;
;;; A typed pointer of docs/SPEC.md section 3.4 is carried by one i32 word on both
;;; backends, so the three instructions the lowerer and both backends share are:
;;;
;;;   (addr-of place)     -> (mut-ptr T) ! (alloc)
;;;   (ptr-read p)        -> T          ! (alloc panic)
;;;   (ptr-write p value) -> unit       ! (alloc panic)
;;;
;;; The place of addr-of is a local binding whose storage the MVP promotes into one eight
;;; byte aligned arena slot of docs/ABI.md section 5.1, so the instruction carries the
;;; alloc effect. ptr-read and ptr-write carry the alloc effect of the access and the panic
;;; effect of the alignment and extent traps of docs/ABI.md section 5.1. A nullable
;;; (opt (ptr T)) value is a tagged union and never a pointer, so dereferencing one is
;;; DRG-E3003, and writing through an immutable (ptr T) is the same DRG-E3003.

(defun ir-check-addr-of (node scope labels sig)
  "Check (addr-of place) and return the mutable pointer type of the place."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "addr-of")
  (ir-check-actor-nondet "addr-of" (ir-span node))
  (let ((type nil))
    (when (ir-check-view-arg-count node 1 "addr-of place")
      (let* ((place (second (ir-children node)))
             (place-type (ir-check-view-atom-type place scope sig)))
        (cond
          ((null place-type) nil)
          ((null (ir-field-carrier-type place-type))
           (ir-diag "DRG-E3003" (ir-span place)
                    :expected "a place whose type has a memory carrier"
                    :found place-type
                    :message "The place of addr-of must have a type with a storage carrier."
                    :repair-hint "address a place of a scalar type such as i32, i64, or f64"))
          (t (setf type (format nil "(mut-ptr ~A)" place-type))))))
    (or type "unit")))

(defun ir-check-ptr-deref-operand (node scope sig)
  "The (values pointee mutable) of the pointer operand of NODE, or nil.
   Reports DRG-E3003 when the operand has no binding, when it is a nullable
   (opt (ptr T)) value that has to be eliminated through match or try first, and when it
   is not a typed pointer at all."
  (let* ((pointer (second (ir-children node)))
         (type (ir-check-view-atom-type pointer scope sig)))
    (cond
      ((null type) nil)
      ((null (ir-ptr-type-parts type))
       (ir-diag "DRG-E3003" (ir-span pointer)
                :expected "(ptr T) or (mut-ptr T)"
                :found type
                :message (format nil "The operand of ~A must be a typed pointer." (ir-head node))
                :repair-hint (if (not (null (nth-value 0 (ir-opt-res-parts type))))
                                 "eliminate the opt through match or try, then dereference the payload"
                                 "declare the operand with a (ptr T) or a (mut-ptr T) type"))
       nil)
      (t (values (ir-ptr-pointee-type type) (ir-ptr-mutable-p type))))))

(defun ir-check-ptr-read (node scope labels sig)
  "Check (ptr-read p) and return the type of the pointee of p."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "ptr-read")
  (ir-require-effect "panic" (ir-span node) sig "ptr-read")
  (let ((pointee nil))
    (when (ir-check-view-arg-count node 1 "ptr-read p")
      (setf pointee (ir-check-ptr-deref-operand node scope sig)))
    (or pointee "unit")))

(defun ir-check-ptr-write (node scope labels sig)
  "Check (ptr-write p value) and return unit."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "ptr-write")
  (ir-require-effect "panic" (ir-span node) sig "ptr-write")
  (when (ir-check-view-arg-count node 2 "ptr-write p value")
    (multiple-value-bind (pointee mutable) (ir-check-ptr-deref-operand node scope sig)
      (when pointee
        (let* ((value (third (ir-children node)))
               (value-type (ir-check-view-atom-type value scope sig)))
          (cond
            ((null mutable)
             (ir-diag "DRG-E3003" (ir-span node)
                      :expected "(mut-ptr T)"
                      :found (format nil "(ptr ~A)" pointee)
                      :message "Writing through an immutable (ptr T) is not allowed."
                      :repair-hint "declare the pointer as a (mut-ptr T) or take the address with addr-of"))
            ((and value-type (not (string= value-type pointee)))
             (ir-diag "DRG-E3003" (ir-span value)
                      :expected pointee
                      :found value-type
                      :message (format nil "ptr-write requires a ~A value." pointee)
                      :repair-hint (format nil "pass a ~A value" pointee))))))))
  "unit")

;;; -------------------------------------------------------------------------------------
;;; Pointer arithmetic and slice sub-ranging (issue #172)
;;; -------------------------------------------------------------------------------------
;;;
;;; The four checked primitives of docs/POINTER_ARITH.md sections 2 and 4 build directly on
;;; the typed pointers of issue #169:
;;;
;;;   (ptr-offset p n)        (p (ptr T))(n i32) -> (ptr T)  ! (panic), traps out of range
;;;   (ptr-sub p n)           (p (ptr T))(n i32) -> (ptr T)  ! (panic), traps out of range
;;;   (ptr-diff a b)          (a (ptr T))(b (ptr T)) -> i64  ! (panic), traps on a remainder
;;;   (slice-sub s a b)       (s (slice T))(a i32)(b i32) -> (slice T) ! (alloc panic)
;;;
;;; The element stride is step(T) = size-of(T) of docs/ABI.md section 4 and is read from the
;;; shared ir-scalar-size-align helper, never from a backend table. The mutability of the
;;; result of ptr-offset and ptr-sub is the mutability of the operand, so arithmetic never
;;; acquires a right the program did not have. ptr-add and ptr-offset are one Core IR node
;;; spelled ptr-offset, which is what keeps the emitted bytes of the two spellings equal.

(defun ir-ptr-element-step (pointer-type)
  "The element step step(T) of a (ptr T) or (mut-ptr T) type text, or nil.
   The step is size-of(T) as docs/ABI.md section 4 fixes it, and it exists only when T has
   a memory carrier, so a pointer to unit has no step to scale by."
  (let ((pointee (ir-ptr-pointee-type pointer-type)))
    (when (and pointee (ir-field-carrier-type pointee))
      (nth-value 0 (ir-scalar-size-align pointee)))))

(defun ir-check-ptr-offset-form (node scope sig head)
  "Check (ptr-offset p n) or (ptr-sub p n) and return the pointer type of the operand.
   HEAD is the Core IR head, so a diagnostic names the primitive the module wrote.
   The result type is the pointer type of the operand, so the mutability of the result is
   the mutability of the operand and arithmetic never acquires a right the program did
   not have, the rule of docs/POINTER_ARITH.md section 2.3."
  (ir-require-effect "panic" (ir-span node) sig head)
  (let ((result nil))
    (when (ir-check-view-arg-count node 2 (format nil "~A p n" head))
      (let* ((kids (ir-children node))
             (pointer (second kids))
             (count (third kids))
             (pointer-type (ir-check-view-atom-type pointer scope sig))
             (count-type (ir-check-view-atom-type count scope sig)))
        (cond
          ((null pointer-type) nil)
          ((null (ir-ptr-type-parts pointer-type))
           (ir-diag "DRG-E3003" (ir-span pointer)
                    :expected "(ptr T) or (mut-ptr T)"
                    :found pointer-type
                    :message (format nil "The pointer operand of ~A must be a typed pointer." head)
                    :repair-hint "declare the operand with a (ptr T) or a (mut-ptr T) type"))
          ((null (ir-ptr-element-step pointer-type))
           (ir-diag "DRG-E3003" (ir-span pointer)
                    :expected "a typed pointer whose element has a byte size"
                    :found pointer-type
                    :message (format nil "The element type of a ~A operand must have a byte size."
                                     head)
                    :repair-hint "point at a scalar element such as i32, i64, or f64"))
          (t (setf result pointer-type)))
        (when (and count-type (not (string= count-type "i32")))
          (ir-diag "DRG-E3003" (ir-span count)
                   :expected "i32"
                   :found count-type
                   :message (format nil "The element count of ~A must have type i32." head)
                   :repair-hint "pass an i32 element count"))))
    (or result "unit")))

(defun ir-check-ptr-offset (node scope labels sig)
  "Check (ptr-offset p n) and return the pointer type of the operand."
  (declare (ignore labels))
  (ir-check-ptr-offset-form node scope sig "ptr-offset"))

(defun ir-check-ptr-sub (node scope labels sig)
  "Check (ptr-sub p n) and return the pointer type of the operand."
  (declare (ignore labels))
  (ir-check-ptr-offset-form node scope sig "ptr-sub"))

(defun ir-check-ptr-diff (node scope labels sig)
  "Check (ptr-diff a b) and return i64.
   Both operands must address the same element type, so a pointer to i32 and a pointer to
   i64 are DRG-E3003 even though both carriers are one i32 word."
  (declare (ignore labels))
  (ir-require-effect "panic" (ir-span node) sig "ptr-diff")
  (when (ir-check-view-arg-count node 2 "ptr-diff a b")
    (let* ((kids (ir-children node))
           (a (second kids))
           (b (third kids))
           (a-type (ir-check-view-atom-type a scope sig))
           (b-type (ir-check-view-atom-type b scope sig)))
      (cond
        ((and a-type (null (ir-ptr-type-parts a-type)))
         (ir-diag "DRG-E3003" (ir-span a)
                  :expected "(ptr T) or (mut-ptr T)"
                  :found a-type
                  :message "The minuend of ptr-diff must be a typed pointer."
                  :repair-hint "declare the operand with a (ptr T) or a (mut-ptr T) type"))
        ((and b-type (null (ir-ptr-type-parts b-type)))
         (ir-diag "DRG-E3003" (ir-span b)
                  :expected "(ptr T) or (mut-ptr T)"
                  :found b-type
                  :message "The subtrahend of ptr-diff must be a typed pointer."
                  :repair-hint "declare the operand with a (ptr T) or a (mut-ptr T) type"))
        ((and a-type b-type
              (not (string= (ir-ptr-pointee-type a-type) (ir-ptr-pointee-type b-type))))
         (ir-diag "DRG-E3003" (ir-span node)
                  :expected (format nil "(ptr ~A) or (mut-ptr ~A)"
                                    (ir-ptr-pointee-type a-type)
                                    (ir-ptr-pointee-type a-type))
                  :found (format nil "~A and ~A" a-type b-type)
                  :message "Both operands of ptr-diff must address the same element type."
                  :repair-hint "subtract two pointers of one element type"))
        (t nil))))
  "i64")

(defun ir-check-slice-sub (node scope labels sig)
  "Check (slice-sub s start end) and return the slice type of the source view.
   The bounds are the half open interval rule of docs/POINTER_ARITH.md section 4.2 and are
   checked at runtime, so the checker only validates the operand types."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "slice-sub")
  (ir-require-effect "panic" (ir-span node) sig "slice-sub")
  (let ((result nil))
    (when (ir-check-view-arg-count node 3 "slice-sub s start end")
      (let* ((kids (ir-children node))
             (view (second kids))
             (start (third kids))
             (end (fourth kids))
             (view-type (ir-check-view-atom-type view scope sig))
             (start-type (ir-check-view-atom-type start scope sig))
             (end-type (ir-check-view-atom-type end scope sig)))
        (cond
          ((and view-type (null (ir-slice-element-type view-type)))
           (ir-diag "DRG-E3003" (ir-span view)
                    :expected "(slice T)"
                    :found view-type
                    :message "The view operand of slice-sub must have a slice type."
                    :repair-hint "pass a (slice T) operand"))
          (view-type (setf result view-type)))
        (when (and start-type (not (string= start-type "i32")))
          (ir-diag "DRG-E3003" (ir-span start)
                   :expected "i32"
                   :found start-type
                   :message "The start bound of slice-sub must have type i32."
                   :repair-hint "pass an i32 start bound"))
        (when (and end-type (not (string= end-type "i32")))
          (ir-diag "DRG-E3003" (ir-span end)
                   :expected "i32"
                   :found end-type
                   :message "The end bound of slice-sub must have type i32."
                   :repair-hint "pass an i32 end bound"))))
    (or result "unit")))

;;; -------------------------------------------------------------------------------------
;;; The raw pointer cast (issue #181)
;;; -------------------------------------------------------------------------------------
;;;
;;; A raw pointer cast of docs/CAPABILITIES.md section 8.2 is a cast between an integer
;;; address and a pointer, or between (ptr A) and (ptr B). Both ends of the cast are
;;; carried by the one i32 word of docs/ABI.md section 5.1, so the instruction is
;;;
;;;   (raw-cast T x) -> T ! (unsafe)
;;;
;;; and it reinterprets the word without touching memory, so both backends emit the
;;; operand and nothing else. The instruction carries the unsafe capability of section 8.1
;;; instead of the alloc or panic effects of a memory access, because the cast itself reads
;;; and writes nothing: it is the proof the program did not give that the checker refuses
;;; to invent, which is exactly what the unsafe tag pays for.

(defun ir-raw-cast-word-type-p (type-text)
  "True when TYPE-TEXT is one i32 word a raw pointer cast may name.
   The word types are the integer address types i32 and u32 and every typed pointer, so a
   cast between two of them is always the same width reinterpretation and never a numeric
   conversion: an i32 to i64 widening belongs to the conversion opcodes of issue #86."
  (and (stringp type-text)
       (or (member type-text '("i32" "u32") :test #'string=)
           (ir-ptr-type-p type-text))))

(defun ir-check-raw-cast (node scope labels sig)
  "Check (raw-cast T x) and return T.
   The cast requires the unsafe effect of docs/CAPABILITIES.md section 8.1, both the target
   type T and the type of the operand must be a word type, and a non word type is
   DRG-E3003 so a raw cast can never become a numeric conversion."
  (declare (ignore labels))
  (ir-require-effect "unsafe" (ir-span node) sig "raw-cast")
  (let ((result nil))
    (when (ir-check-view-arg-count node 2 "raw-cast T x")
      (let* ((kids (ir-children node))
             (type-node (second kids))
             (value (third kids))
             (target (ir-canonical-type type-node))
             (source (ir-check-view-atom-type value scope sig)))
        (cond
          ((null target)
           (ir-diag "DRG-E3003" (ir-span type-node)
                    :expected "an i32, u32, (ptr T), or (mut-ptr T) type"
                    :found (ir-describe type-node)
                    :message "The target type of raw-cast must be an i32 word type."
                    :repair-hint "write (raw-cast i32 p) or (raw-cast (ptr u32) n)"))
          ((null (ir-raw-cast-word-type-p target))
           (ir-diag "DRG-E3003" (ir-span type-node)
                    :expected "an i32, u32, (ptr T), or (mut-ptr T) type"
                    :found target
                    :message "A raw pointer cast only reinterprets one i32 address word."
                    :repair-hint "cast between an integer address and a pointer, or between two pointer types"))
          ((and source (null (ir-raw-cast-word-type-p source)))
           (ir-diag "DRG-E3003" (ir-span value)
                    :expected "an i32, u32, (ptr T), or (mut-ptr T) value"
                    :found source
                    :message "The operand of raw-cast must be an i32 word value."
                    :repair-hint "cast an integer address or a typed pointer"))
          (target (setf result target)))))
    (or result "unit")))

;;; -------------------------------------------------------------------------------------
;;; Enum instructions and the exhaustive match (issue #63)
;;; -------------------------------------------------------------------------------------

(defun ir-enum-instruction-info (node type-node)
  "The (values entries payload-offset total align) of one enum instruction.
   Reports DRG-E3001 when TYPE-NODE does not name a declared enum type."
  (let ((info (and type-node (ir-enum-info type-node))))
    (if info
        info
        (progn
          (ir-diag "DRG-E3001" (ir-span (or type-node node))
                   :expected "an enum type name declared in this module"
                   :found (ir-describe type-node)
                   :message (format nil "The enum type ~A is not declared in this module."
                                    (or (ir-symbol-name type-node) "in this position"))
                   :repair-hint "declare it with (types (ir-type Name (enum (Variant) ...) (layout ...)))")
          nil))))

(defun ir-enum-variant-check (node type-node variant-node)
  "The variant entry that VARIANT-NODE names in the enum type TYPE-NODE, or nil.
   Reports DRG-E3001 when the enum declares no such variant."
  (let* ((variant (ir-symbol-name variant-node))
         (entry (and variant (ir-enum-variant-entry type-node variant))))
    (cond
      ((null variant)
       (ir-diag "DRG-E3001" (ir-span variant-node)
                :expected "a declared enum variant name"
                :found (ir-describe variant-node)
                :message (format nil "An ~A instruction requires a variant name." (ir-head node))
                :repair-hint "name one variant declared by the enum type")
       nil)
      ((null entry)
       (ir-diag "DRG-E3001" (ir-span variant-node)
                :expected "a declared enum variant name"
                :found variant
                :message (format nil "The enum ~A declares no variant named ~A."
                                 (or (ir-symbol-name type-node) "in this position") variant)
                :repair-hint "name a variant declared by the enum type")
       nil)
      (t entry))))

(defun ir-check-enum-size (node)
  "Check (enum-size Name) and return the i32 type.
   enum-size reads no memory and writes no memory, so it is a pure instruction: it is the
   total byte size of docs/ABI.md section 4.3 as a constant, ready for (alloc-bytes ...)."
  (let* ((kids (ir-children node))
         (type-node (second kids)))
    (cond
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(enum-size Name)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An enum-size instruction takes exactly one enum type name."
                :repair-hint "write (enum-size Shape)"))
      (t (ir-enum-instruction-info node type-node)))
    "i32"))

(defun ir-check-enum-tag (node)
  "Check (enum-tag Name Variant) and return the i32 type.
   The discriminant is the zero based variant index in declaration order, so enum-tag is a
   pure constant exactly like enum-size."
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 3)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(enum-tag Name Variant)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An enum-tag instruction takes an enum type name and a variant name."
                :repair-hint "write (enum-tag Shape Square)"))
      ((ir-enum-instruction-info node (second kids))
       (ir-enum-variant-check node (second kids) (third kids))))
    "i32"))

(defun ir-check-enum-memory-operands (node scope sig kind)
  "Validate the pointer, the enum type, the variant, and the stored value shared by
   enum-is, enum-set, and enum-payload, and return the enum variant entry, or nil.
   Every enum instruction that reaches linear memory requires the alloc effect."
  (let* ((kids (ir-children node))
         (head (ir-head node))
         (pointer (second kids))
         (value (fifth kids))
         (pointer-type (and pointer (ir-atom-type pointer scope sig))))
    (ir-require-effect "alloc" (ir-span node) sig head)
    (when (and pointer-type (not (ir-pointer-type-p pointer-type)))
      (ir-diag "DRG-E3003" (ir-span pointer)
               :expected "i32"
               :found pointer-type
               :message (format nil "An ~A pointer must have type i32." head)
               :repair-hint "pass an i32 pointer"))
    (let ((entry (ir-enum-variant-check node (third kids) (fourth kids))))
      (when (and entry (eq kind :store))
        (let ((payload (third entry)))
          (cond
            ((string= payload "unit")
             (when value
               (ir-diag "DRG-E3002" (ir-span value)
                        :expected "no payload value"
                        :found (ir-describe value)
                        :message (format nil "The variant ~A carries no payload, so enum-set stores the tag alone."
                                         (first entry))
                        :repair-hint "write (enum-set ptr Name Variant) without a value")))
            ((null value)
             (ir-diag "DRG-E3002" (ir-span node)
                      :expected "a payload value"
                      :found "no value"
                      :message (format nil "The variant ~A carries a ~A payload that enum-set must store."
                                       (first entry) payload)
                      :repair-hint (format nil "write (enum-set ptr Name ~A value)" (first entry))))
            (t
             (let ((value-type (ir-atom-type value scope sig)))
               (when (and value-type (not (string= value-type payload)))
                 (ir-diag "DRG-E3003" (ir-span value)
                          :expected payload
                          :found value-type
                          :message (format nil "The stored payload has type ~A where the variant ~A carries ~A."
                                           value-type (first entry) payload)
                          :repair-hint (format nil "store a ~A payload value" payload))))))))
      entry)))

(defun ir-check-enum-is (node scope labels sig)
  "Check (enum-is ptr Name Variant) and return bool.
   The check compares the tag at offset 0 with the zero based discriminant, so it reads
   linear memory and therefore requires the alloc effect."
  (declare (ignore labels))
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(enum-is ptr Name Variant)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An enum-is instruction takes a pointer, an enum type name, and a variant name."
                :repair-hint "write (enum-is ptr Shape Square)"))
      (t (ir-check-enum-memory-operands node scope sig :load)))
    "bool"))

(defun ir-check-enum-set (node scope labels sig)
  "Check (enum-set ptr Name Variant [val]) and return unit."
  (declare (ignore labels))
  (let ((kids (ir-children node)))
    (cond
      ((not (member (length kids) '(4 5)))
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(enum-set ptr Name Variant [val])"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An enum-set instruction takes a pointer, an enum type name, a variant name, and, when the variant carries a payload, one value."
                :repair-hint "write (enum-set ptr Shape Square value)"))
      (t (ir-check-enum-memory-operands node scope sig :store)))
    "unit"))

(defun ir-check-enum-payload (node scope labels sig)
  "Check (enum-payload ptr Name Variant) and return the payload type of the variant.
   Reading a payload whose tag disagrees with the variant is a trap, exactly as reading a
   tag outside the declared range is a trap in docs/ABI.md section 4.3."
  (declare (ignore labels))
  (let ((kids (ir-children node)))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(enum-payload ptr Name Variant)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "An enum-payload instruction takes a pointer, an enum type name, and a variant name."
                :repair-hint "write (enum-payload ptr Shape Square)")
       "unit")
      (t
       (let ((entry (ir-check-enum-memory-operands node scope sig :load)))
         (cond
           ((null entry) "unit")
           ((string= (third entry) "unit")
            (ir-diag "DRG-E3003" (ir-span node)
                     :expected "a variant that carries a payload"
                     :found (first entry)
                     :message (format nil "The variant ~A carries no payload to read." (first entry))
                     :repair-hint "name a variant whose declaration carries a type")
            "unit")
           (t (third entry))))))))

(defun ir-match-arm-parts (arm)
  "The (values variant bind body) of one match arm (Variant bind instr ...).
   VARIANT is `_` for the wildcard arm, and BIND is `_` when the arm binds nothing."
  (let ((kids (ir-children arm)))
    (values (ir-symbol-name (first kids))
            (ir-symbol-name (second kids))
            (cddr kids))))

(defun ir-check-match-arm (arm scope labels sig enum-type)
  "The (values variant-name type) of one checked match arm, or (values nil nil)."
  (multiple-value-bind (variant bind body) (ir-match-arm-parts arm)
    (cond
      ((null variant)
       (ir-diag "DRG-E3001" (ir-span arm)
                :expected "a match arm (Variant bind body ...)"
                :found (ir-describe arm)
                :message "A match arm must start with a variant name or the wildcard _."
                :repair-hint "write each arm as (Variant bind body ...) or (_ _ body ...)")
       (values nil nil))
      ((string= variant "_")
       (values "_" (ir-check-match-body arm body scope labels sig)))
      (t
       (let ((entry (ir-enum-variant-entry enum-type variant)))
         (cond
           ((null entry)
            (ir-diag "DRG-E3001" (ir-span arm)
                     :expected "a declared enum variant name"
                     :found variant
                     :message (format nil "The enum ~A declares no variant named ~A."
                                      (or (ir-symbol-name enum-type) "in this position") variant)
                     :repair-hint "name a variant declared by the enum type")
            (values nil nil))
           ((null bind)
            (ir-diag "DRG-E3001" (ir-span arm)
                     :expected "a binding name or _"
                     :found (ir-describe arm)
                     :message (format nil "Every match arm names the binding of its payload, or _ when it binds nothing.")
                     :repair-hint "write the arm as (Variant _ body ...) when the payload is not read")
            (values nil nil))
           ((and (not (string= bind "_")) (string= (third entry) "unit"))
            (ir-diag "DRG-E3003" (ir-span arm)
                     :expected "_"
                     :found bind
                     :message (format nil "The variant ~A carries no payload, so ~A cannot bind one."
                                      variant bind)
                     :repair-hint "write _ as the bind of a variant without a payload")
            (values nil nil))
           (t
            (let ((body-scope (if (string= bind "_")
                                  scope
                                  (cons (cons bind (third entry)) scope))))
              (values variant
                      (ir-check-match-body arm body body-scope labels sig))))))))))

(defun ir-check-match-body (arm body scope labels sig)
  "Check the instruction sequence BODY of one match arm and return its type."
  (cond
    ((null body)
     (ir-diag "DRG-E3002" (ir-span arm)
              :expected "a match arm body"
              :found "no body instruction"
              :message "A match arm requires at least one instruction."
              :repair-hint "end the arm with a value or a return instruction")
     nil)
    (t (ir-check-sequence body scope labels sig))))

(defun ir-check-match-reachability (node arms)
  "Report DRG-E3010 on the first match arm that no value can reach (#178).
   ARMS is the list of the variant names the checked arms cover, in source order, with the
   wildcard `_` for an arm that matches every remaining variant. An arm that repeats a
   variant an earlier arm already named, and any arm that follows the wildcard arm, are
   both unreachable. At most one arm is reported, the first one in source order.
   Returns t when one diagnostic was reported."
  (let ((seen '())
        (wild nil)
        (reported nil))
    (dolist (variant arms)
      (cond
        (reported nil)
        ((and (not (string= variant "_")) (member variant seen :test #'string=))
         (ir-diag "DRG-E3010" (ir-span node)
                  :expected "a distinct match arm per variant"
                  :found variant
                  :message (format nil "The match arm ~A repeats an arm that an earlier arm already covers, so no value ever reaches it." variant)
                  :repair-hint "remove the duplicate arm or merge the two bodies")
         (setf reported t))
        ((and wild (not (string= variant "_")))
         (ir-diag "DRG-E3010" (ir-span node)
                  :expected "an arm that some value still reaches"
                  :found variant
                  :message (format nil "The match arm ~A follows the wildcard arm, so no value ever reaches it." variant)
                  :repair-hint "remove the arm after the wildcard arm, or move it above the wildcard arm")
         (setf reported t))
        (t
         (when (string= variant "_")
           (setf wild t))
         (push variant seen))))
    reported))

(defun ir-check-match-coverage (node arms enum-type)
  "Report DRG-E3005 when the arms of NODE do not cover every declared variant.
   A wildcard arm covers every variant at once. The missing variant names are listed in
   the diagnostic message and in the repair hint, in declaration order."
  (unless (member "_" arms :test #'string=)
    (let ((missing '()))
      (dolist (variant (ir-enum-decl-for enum-type))
        (unless (member (first variant) arms :test #'string=)
          (push (first variant) missing)))
      (when missing
        (setf missing (nreverse missing))
        (ir-diag "DRG-E3005" (ir-span node)
                 :expected (mapcar #'first (ir-enum-decl-for enum-type))
                 :found arms
                 :message (format nil "The match on ~A does not cover every variant; missing variant~P ~{~A~^, ~}."
                                  (or (ir-symbol-name enum-type) "an enum")
                                  (length missing) missing)
                 :repair-hint (format nil "add an arm for ~{~A~^, ~}, or add a wildcard (_ _ body ...)"
                                      missing)))))
  nil)

(defun ir-check-match (node scope labels sig)
  "Check an exhaustive (match ptr Name (Variant bind body ...) ...) and return its type.
   Every declared variant of the enum must be covered by an arm, or by a wildcard arm, and
   every arm must produce the same type. The match reads the tag and the payload from
   linear memory, so it requires the alloc effect."
  (let* ((kids (ir-children node))
         (pointer (second kids))
         (type-node (third kids))
         (arms (cdddr kids))
         (pointer-type (and pointer (ir-atom-type pointer scope sig))))
    (cond
      ((< (length kids) 3)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(match ptr Name (Variant bind body ...) ...)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A match instruction takes a pointer, an enum type name, and its arms."
                :repair-hint "write (match ptr Shape (Square v v))")
       nil)
      (t
       (ir-require-effect "alloc" (ir-span node) sig "match")
       (when (and pointer-type (not (ir-pointer-type-p pointer-type)))
         (ir-diag "DRG-E3003" (ir-span pointer)
                  :expected "i32"
                  :found pointer-type
                  :message "A match pointer must have type i32."
                  :repair-hint "pass an i32 pointer"))
       (if (null (ir-enum-instruction-info node type-node))
           nil
           (progn
             (when (null arms)
               (ir-diag "DRG-E3002" (ir-span node)
                        :expected "at least one match arm"
                        :found "no arm"
                        :message "A match instruction requires at least one arm."
                        :repair-hint "add an arm for every variant of the enum"))
             (let ((names '())
                   (source-names '())
                   (type nil))
               (dolist (arm arms)
                 (multiple-value-bind (variant arm-type)
                     (ir-check-match-arm arm scope labels sig type-node)
                   (when variant (push variant source-names))
                   (cond
                     ((null variant) nil)
                     ((member variant names :test #'string=)
                      ;; An arm that repeats a variant an earlier arm named is the
                      ;; unreachable arm of issue #178, which DRG-E3010 names, so the
                      ;; duplicate is left to ir-check-match-reachability below.
                      nil)
                     (t
                      (push variant names)
                      (cond
                        ((null arm-type) nil)
                        ((null type) (setf type arm-type))
                        ((not (string= type arm-type))
                         (ir-diag "DRG-E3003" (ir-span arm)
                                  :expected type
                                  :found arm-type
                                  :message (format nil "The match arms disagree: the ~A arm has type ~A where ~A is required."
                                                   variant arm-type type)
                                  :repair-hint (format nil "make every arm produce a ~A value" type))))))))
               (unless (ir-check-match-reachability node (reverse source-names))
                 (ir-check-match-coverage node names type-node))
               type)))))))

;;; -------------------------------------------------------------------------------------
;;; Optional and result types (issue #64)
;;; -------------------------------------------------------------------------------------
;;;
;;; An (opt T) value is the tagged union of docs/ABI.md section 4.3 with exactly two
;;; variants, named in declaration order so that the discriminants are fixed:
;;;
;;;   tag 0  none   no payload
;;;   tag 1  some   a T payload
;;;
;;; and a (res T E) value is the tagged union whose variants are
;;;
;;;   tag 0  err    an E payload
;;;   tag 1  ok     a T payload
;;;
;;; Both are therefore the same tagged union layout the enum types of issue #63 use, with
;;; the same i32 tag at offset 0, the same deterministic payload offset, and the same
;;; total size, so neither backend needs a new opcode or a new runtime helper. The payload
;;; type of a variant MUST be a scalar type of docs/ABI.md section 2.
;;;
;;; The four constructors allocate one value and write its tag and payload:
;;;
;;;   (opt/none T)            -> (opt T)     ! (alloc)
;;;   (opt/some T val)        -> (opt T)     ! (alloc)
;;;   (res/ok T E val)        -> (res T E)   ! (alloc)
;;;   (res/err T E val)       -> (res T E)   ! (alloc)
;;;
;;; Deconstruction is the exhaustive (match ptr (opt T) (none _ b ...) (some v b ...)) of
;;; issue #63, whose exhaustiveness check reports the very same DRG-E3005, and the six
;;; enum instructions accept an (opt T) or a (res T E) type node in place of a declared
;;; enum name.
;;;
;;; (try expr (x T) (er E) body ...) propagates the failing variant of expr to the
;;; enclosing function: on none or err the enclosing function returns expr unchanged, and
;;; on some or ok the payload is bound to x and the body runs. Its type is the type of the
;;; body, never an inferred one.

(defparameter *ir-opt-none-variant* "none"
  "The name of the absent variant of an (opt T) value; its discriminant is 0.")

(defparameter *ir-opt-some-variant* "some"
  "The name of the present variant of an (opt T) value; its discriminant is 1.")

(defparameter *ir-res-err-variant* "err"
  "The name of the failure variant of a (res T E) value; its discriminant is 0.")

(defparameter *ir-res-ok-variant* "ok"
  "The name of the success variant of a (res T E) value; its discriminant is 1.")

(defun ir-canonical-type-parts (text)
  "The top level type texts of the canonical type text TEXT, or nil when it is not one.
   The scan is parenthesis aware, so \"(res (opt i32) i32)\" yields the three texts the
   res type is made of and never splits inside a nested compound type."
  (when (and (stringp text) (plusp (length text)))
    (let ((parts '())
          (start nil)
          (depth 0))
      (loop for index from 0 below (length text)
            for character = (char text index)
            do (cond
                 ((char= character #\()
                  (when (and (zerop depth) (null start)) (setf start index))
                  (setf depth (1+ depth)))
                 ((char= character #\))
                  (when (plusp depth) (setf depth (1- depth))))
                 ((and (char= character #\Space) (zerop depth))
                  (when start (push (subseq text start index) parts))
                  (setf start nil))
                 ((null start) (setf start index))))
      (when start (push (subseq text start) parts))
      (nreverse parts))))

(defun ir-opt-res-parts (type-text)
  "The (values kind payload error) of the canonical type text of an opt or res type.
   KIND is :opt or :res, PAYLOAD is the T text, and ERROR is the E text of a res type and
   nil for an opt type. Returns nil when TYPE-TEXT is not an opt or a res type."
  (when (and (stringp type-text)
             (> (length type-text) 1)
             (char= (char type-text 0) #\()
             (char= (char type-text (1- (length type-text))) #\)))
    (let* ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text)))))
           (head (first parts)))
      (cond
        ((and head (string= head "opt") (= (length parts) 2))
         (values :opt (second parts) nil))
        ((and head (string= head "res") (= (length parts) 3))
         (values :res (second parts) (third parts)))
        (t nil)))))

(defun ir-slice-element-type (type-text)
  "The element type text of a (slice T) type text, or nil when it is not a slice type."
  (when (and (stringp type-text)
             (> (length type-text) 1)
             (char= (char type-text 0) #\()
             (char= (char type-text (1- (length type-text))) #\)))
    (let* ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text)))))
           (head (first parts)))
      (when (and head (string= head "slice") (= (length parts) 2))
        (second parts)))))

(defun ir-ptr-type-parts (type-text)
  "The (values pointee mutable) of a (ptr T) or (mut-ptr T) type text, or nil.
   POINTEE is the canonical type text of T and MUTABLE is true for a (mut-ptr T) type
   and nil for a (ptr T) type, so the checker, the lowerer, and both backends read the
   one rule of docs/SPEC.md section 3.4 that separates a mutable from an immutable
   pointer. A nullable pointer is written (opt (ptr T)) or (opt (mut-ptr T)) and is not
   a typed pointer by itself, so it yields nil here and DRG-E3003 at a dereference."
  (when (and (stringp type-text)
             (> (length type-text) 1)
             (char= (char type-text 0) #\()
             (char= (char type-text (1- (length type-text))) #\)))
    (let* ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text)))))
           (head (first parts)))
      (cond
        ((and head (string= head "ptr") (= (length parts) 2))
         (values (second parts) nil))
        ((and head (string= head "mut-ptr") (= (length parts) 2))
         (values (second parts) t))
        (t nil)))))

(defun ir-ptr-type-p (type-text)
  "True when TYPE-TEXT is the canonical text of a (ptr T) or a (mut-ptr T) type."
  (not (null (nth-value 0 (ir-ptr-type-parts type-text)))))

(defun ir-ptr-pointee-type (type-text)
  "The type text T a (ptr T) or (mut-ptr T) type points at, or nil."
  (nth-value 0 (ir-ptr-type-parts type-text)))

(defun ir-ptr-mutable-p (type-text)
  "True when TYPE-TEXT is the canonical text of a mutable (mut-ptr T) type."
  (nth-value 1 (ir-ptr-type-parts type-text)))

;;; -------------------------------------------------------------------------------------
;;; Ownership and borrow type helpers and static checker (issue #180, docs/OWNERSHIP.md)
;;; -------------------------------------------------------------------------------------

(defun ir-ownership-type-parts (type-text)
  "The (values kind inner) of an (own T), (borrow T), or (borrow-mut T) canonical type
   text, or nil when TYPE-TEXT is not an ownership wrapper type. KIND is :own, :borrow,
   or :borrow-mut."
  (when (and (stringp type-text)
             (> (length type-text) 1)
             (char= (char type-text 0) #\()
             (char= (char type-text (1- (length type-text))) #\)))
    (let* ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text)))))
           (head (first parts)))
      (cond
        ((and head (string= head "own") (= (length parts) 2))
         (values :own (second parts)))
        ((and head (string= head "borrow") (= (length parts) 2))
         (values :borrow (second parts)))
        ((and head (string= head "borrow-mut") (= (length parts) 2))
         (values :borrow-mut (second parts)))
        (t nil)))))

(defun ir-ownership-type-p (type-text)
  "True when TYPE-TEXT is an (own T), (borrow T), or (borrow-mut T) type."
  (not (null (nth-value 0 (ir-ownership-type-parts type-text)))))

(defun ir-own-type-p (type-text)
  "True when TYPE-TEXT is an (own T) type."
  (eq :own (nth-value 0 (ir-ownership-type-parts type-text))))

(defun ir-borrow-type-p (type-text)
  "True when TYPE-TEXT is a (borrow T) or (borrow-mut T) type."
  (let ((kind (nth-value 0 (ir-ownership-type-parts type-text))))
    (or (eq kind :borrow) (eq kind :borrow-mut))))

(defun ir-borrow-shared-type-p (type-text)
  "True when TYPE-TEXT is a shared (borrow T) type."
  (eq :borrow (nth-value 0 (ir-ownership-type-parts type-text))))

(defun ir-borrow-mut-type-p (type-text)
  "True when TYPE-TEXT is an exclusive (borrow-mut T) type."
  (eq :borrow-mut (nth-value 0 (ir-ownership-type-parts type-text))))

(defun ir-ownership-inner-type (type-text)
  "The inner type text T of an (own T), (borrow T), or (borrow-mut T) type, or nil."
  (nth-value 1 (ir-ownership-type-parts type-text)))

(defun ir-unwrap-ownership-type (type-text)
  "Recursively unwrap outer ownership wrappers to obtain the underlying ABI type text."
  (let ((cur type-text))
    (loop while (ir-ownership-type-p cur)
          do (setf cur (ir-ownership-inner-type cur)))
    cur))

(defun ir-type-contains-own-p (type-text &optional visited)
  "True when TYPE-TEXT is (own T) or contains an owned payload inside an aggregate,
   opt, res, tuple, slice, or array. A borrow is non-owning, so (borrow (own T)) is nil."
  (when (and (stringp type-text)
             (not (member type-text visited :test #'string=)))
    (let ((seen (cons type-text visited)))
      (multiple-value-bind (own-kind inner) (ir-ownership-type-parts type-text)
        (declare (ignore inner))
        (cond
          ((eq own-kind :own) t)
          ((or (eq own-kind :borrow) (eq own-kind :borrow-mut)) nil)
          (t
           (multiple-value-bind (or-kind ok-type err-type) (ir-opt-res-parts type-text)
             (cond
               ((eq or-kind :opt) (ir-type-contains-own-p ok-type seen))
               ((eq or-kind :res)
                (or (ir-type-contains-own-p ok-type seen)
                    (ir-type-contains-own-p err-type seen)))
               (t
                (let ((slice-el (ir-slice-element-type type-text)))
                  (cond
                    (slice-el (ir-type-contains-own-p slice-el seen))
                    ((and (> (length type-text) 1)
                          (char= (char type-text 0) #\()
                          (char= (char type-text (1- (length type-text))) #\)))
                     (let* ((parts (ir-canonical-type-parts
                                    (subseq type-text 1 (1- (length type-text)))))
                            (head (first parts)))
                       (cond
                         ((and head (string= head "tuple"))
                          (some (lambda (p) (ir-type-contains-own-p p seen)) (rest parts)))
                         ((and head (string= head "array") (= (length parts) 3))
                          (ir-type-contains-own-p (second parts) seen))
                         (t nil))))
                    (*ir-module-env*
                     (let ((fields (cdr (assoc type-text (ir-module-env-fields *ir-module-env*)
                                               :test #'string=)))
                           (arr (cdr (assoc type-text (ir-module-env-arrays *ir-module-env*)
                                            :test #'string=)))
                           (vars (cdr (assoc type-text (ir-module-env-enums *ir-module-env*)
                                             :test #'string=))))
                       (or (some (lambda (f) (ir-type-contains-own-p (cdr f) seen)) fields)
                           (and arr (ir-type-contains-own-p (car arr) seen))
                           (some (lambda (v) (ir-type-contains-own-p (cdr v) seen)) vars))))
                    (t nil))))))))))))

(defun ir-type-contains-borrow-p (type-text &optional visited)
  "True when TYPE-TEXT is a borrow or contains a borrow anywhere inside opt, res, own,
   tuple, slice, array, or a declared struct/array/enum type."
  (when (and (stringp type-text)
             (not (member type-text visited :test #'string=)))
    (let ((seen (cons type-text visited)))
      (multiple-value-bind (own-kind inner) (ir-ownership-type-parts type-text)
        (cond
          ((or (eq own-kind :borrow) (eq own-kind :borrow-mut)) t)
          ((eq own-kind :own) (ir-type-contains-borrow-p inner seen))
          (t
           (multiple-value-bind (or-kind ok-type err-type) (ir-opt-res-parts type-text)
             (cond
               ((eq or-kind :opt) (ir-type-contains-borrow-p ok-type seen))
               ((eq or-kind :res)
                (or (ir-type-contains-borrow-p ok-type seen)
                    (ir-type-contains-borrow-p err-type seen)))
               (t
                (let ((slice-el (ir-slice-element-type type-text)))
                  (cond
                    (slice-el (ir-type-contains-borrow-p slice-el seen))
                    ((and (> (length type-text) 1)
                          (char= (char type-text 0) #\()
                          (char= (char type-text (1- (length type-text))) #\)))
                     (let* ((parts (ir-canonical-type-parts
                                    (subseq type-text 1 (1- (length type-text)))))
                            (head (first parts)))
                       (cond
                         ((and head (string= head "tuple"))
                          (some (lambda (p) (ir-type-contains-borrow-p p seen)) (rest parts)))
                         ((and head (string= head "array") (= (length parts) 3))
                          (ir-type-contains-borrow-p (second parts) seen))
                         (t nil))))
                    (*ir-module-env*
                     (let ((fields (cdr (assoc type-text (ir-module-env-fields *ir-module-env*)
                                               :test #'string=)))
                           (arr (cdr (assoc type-text (ir-module-env-arrays *ir-module-env*)
                                            :test #'string=)))
                           (vars (cdr (assoc type-text (ir-module-env-enums *ir-module-env*)
                                             :test #'string=))))
                       (or (some (lambda (f) (ir-type-contains-borrow-p (cdr f) seen)) fields)
                           (and arr (ir-type-contains-borrow-p (car arr) seen))
                           (some (lambda (v) (ir-type-contains-borrow-p (cdr v) seen)) vars))))
                    (t nil))))))))))))

(defun ir-type-contains-borrow-mut-p (type-text &optional visited)
  "True when TYPE-TEXT is (borrow-mut T) or carries an exclusive borrow inside own, opt,
   res, tuple, array, or a declared struct/array/enum type."
  (when (and (stringp type-text)
             (not (member type-text visited :test #'string=)))
    (let ((seen (cons type-text visited)))
      (multiple-value-bind (own-kind inner) (ir-ownership-type-parts type-text)
        (cond
          ((eq own-kind :borrow-mut) t)
          ((eq own-kind :borrow) nil)
          ((eq own-kind :own) (ir-type-contains-borrow-mut-p inner seen))
          (t
           (multiple-value-bind (or-kind ok-type err-type) (ir-opt-res-parts type-text)
             (cond
               ((eq or-kind :opt) (ir-type-contains-borrow-mut-p ok-type seen))
               ((eq or-kind :res)
                (or (ir-type-contains-borrow-mut-p ok-type seen)
                    (ir-type-contains-borrow-mut-p err-type seen)))
               ((and (> (length type-text) 1)
                     (char= (char type-text 0) #\()
                     (char= (char type-text (1- (length type-text))) #\)))
                (let* ((parts (ir-canonical-type-parts
                               (subseq type-text 1 (1- (length type-text)))))
                       (head (first parts)))
                  (cond
                    ((and head (string= head "tuple"))
                     (some (lambda (p) (ir-type-contains-borrow-mut-p p seen)) (rest parts)))
                    ((and head (string= head "array") (= (length parts) 3))
                     (ir-type-contains-borrow-mut-p (second parts) seen))
                    (t nil))))
               (*ir-module-env*
                (let ((fields (cdr (assoc type-text (ir-module-env-fields *ir-module-env*)
                                          :test #'string=)))
                      (arr (cdr (assoc type-text (ir-module-env-arrays *ir-module-env*)
                                       :test #'string=)))
                      (vars (cdr (assoc type-text (ir-module-env-enums *ir-module-env*)
                                        :test #'string=))))
                  (or (some (lambda (f) (ir-type-contains-borrow-mut-p (cdr f) seen)) fields)
                      (and arr (ir-type-contains-borrow-mut-p (car arr) seen))
                      (some (lambda (v) (ir-type-contains-borrow-mut-p (cdr v) seen)) vars))))
               (t nil)))))))))

(defun ir-type-linear-p (type-text)
  "True when TYPE-TEXT requires single-owner linear/affine tracking."
  (ir-type-contains-own-p type-text))

(defun ir-type-copyable-p (type-text)
  "True when TYPE-TEXT may be freely copied (contains no own and no borrow-mut)."
  (and (not (ir-type-contains-own-p type-text))
       (not (ir-type-contains-borrow-mut-p type-text))))

(defun ir-string-mentions-ownership-p (text)
  "True when canonical type text TEXT contains an ownership constructor token."
  (and (stringp text)
       (or (search "(own " text)
           (search "(borrow " text)
           (search "(borrow-mut " text))))

(defun ir-module-uses-ownership-p (node)
  "True when Core IR module NODE contains any (own ...), (borrow ...), or
   (borrow-mut ...) type or expression anywhere in its AST."
  (cond
    ((null node) nil)
    ((ir-symbol-name node)
     (let ((name (ir-symbol-name node)))
       (or (member name '("own" "borrow" "borrow-mut") :test #'string=)
           (ir-string-mentions-ownership-p name))))
    ((ir-node-list-p node)
     (some #'ir-module-uses-ownership-p (ir-children node)))
    (t nil)))

(defun ir-check-borrow (node scope labels sig head)
  "Type-check (borrow expr) or (borrow-mut expr) and return its wrapper type text."
  (let* ((kids (ir-children node))
         (operand (second kids)))
    (cond
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected (format nil "(~A expr)" head)
                :found (format nil "~D operands" (1- (length kids)))
                :message (format nil "A ~A form takes exactly one operand." head)
                :repair-hint (format nil "write (~A h)" head))
       nil)
      (t
       (let ((op-type (ir-expr-type operand scope labels sig)))
         (when op-type
           (format nil "(~A ~A)" head op-type)))))))

;;; --- Static ownership/move/provenance/XOR/escape state machine ---

(defstruct ir-own-binding
  (name "" :type string)
  (type "" :type string)
  (linear-p nil)
  (borrow-kind nil)
  (state :live)
  (moved-at nil)
  (moved-by nil)
  (provenance '() :type list)
  (reborrowed-from nil)
  (temp-p nil)
  (decl-scope 0 :type integer)
  (decl-order 0 :type integer)
  (decl-span nil))

(defstruct ir-own-state
  (bindings '() :type list)
  (scope-depth 0 :type integer)
  (next-order 0 :type integer)
  (terminated nil)
  (loop-pre-bindings '() :type list)
  (loop-moved-on-recur '() :type list))

(defun ir-own-temp-name-p (name)
  "True when NAME is a compiler-generated temporary binding starting with %."
  (and (stringp name) (plusp (length name)) (char= (char name 0) #\%)))

(defun ir-own-clone-binding (b)
  (make-ir-own-binding
   :name (ir-own-binding-name b)
   :type (ir-own-binding-type b)
   :linear-p (ir-own-binding-linear-p b)
   :borrow-kind (ir-own-binding-borrow-kind b)
   :state (ir-own-binding-state b)
   :moved-at (ir-own-binding-moved-at b)
   :moved-by (ir-own-binding-moved-by b)
   :provenance (copy-list (ir-own-binding-provenance b))
   :reborrowed-from (ir-own-binding-reborrowed-from b)
   :temp-p (ir-own-binding-temp-p b)
   :decl-scope (ir-own-binding-decl-scope b)
   :decl-order (ir-own-binding-decl-order b)
   :decl-span (ir-own-binding-decl-span b)))

(defun ir-own-clone-state (state)
  (make-ir-own-state
   :bindings (mapcar #'ir-own-clone-binding (ir-own-state-bindings state))
   :scope-depth (ir-own-state-scope-depth state)
   :next-order (ir-own-state-next-order state)
   :terminated (ir-own-state-terminated state)
   :loop-pre-bindings (copy-list (ir-own-state-loop-pre-bindings state))
   :loop-moved-on-recur (copy-list (ir-own-state-loop-moved-on-recur state))))

(defun ir-own-lookup (state name)
  (and name (find name (ir-own-state-bindings state)
                  :key #'ir-own-binding-name :test #'string=)))

(defun ir-own-borrow-kind-of-type (type-text)
  (cond
    ((ir-borrow-shared-type-p type-text) :shared)
    ((ir-borrow-mut-type-p type-text) :mut)
    (t nil)))

(defun ir-own-register (state name type span &key provenance reborrowed-from)
  (let* ((order (ir-own-state-next-order state))
         (bkind (ir-own-borrow-kind-of-type type))
         (binding (make-ir-own-binding
                   :name name
                   :type (or type "")
                   :linear-p (ir-type-linear-p type)
                   :borrow-kind bkind
                   :state :live
                   :provenance (copy-list provenance)
                   :reborrowed-from reborrowed-from
                   :temp-p (ir-own-temp-name-p name)
                   :decl-scope (ir-own-state-scope-depth state)
                   :decl-order order
                   :decl-span span)))
    (setf (ir-own-state-next-order state) (1+ order))
    (push binding (ir-own-state-bindings state))
    binding))

(defun ir-own-active-borrows-of (state prov-list &key exclude-name)
  "Return all live borrows in STATE whose provenance intersects PROV-LIST."
  (remove-if-not
   (lambda (b)
     (and (ir-own-binding-borrow-kind b)
          (eq (ir-own-binding-state b) :live)
          (not (and exclude-name (string= exclude-name (ir-own-binding-name b))))
          (some (lambda (p) (member p prov-list :test #'string=))
                (ir-own-binding-provenance b))))
   (ir-own-state-bindings state)))

(defun ir-own-end-borrow (state b)
  "End borrow binding B and unsuspend any exclusive borrow it reborrowed."
  (when (and b (ir-own-binding-borrow-kind b)
             (not (eq (ir-own-binding-state b) :disposed)))
    (setf (ir-own-binding-state b) :disposed)
    (let ((parent-name (ir-own-binding-reborrowed-from b)))
      (when parent-name
        (let ((parent (ir-own-lookup state parent-name)))
          (when (and parent (eq (ir-own-binding-state parent) :suspended))
            (setf (ir-own-binding-state parent) :live)))))))

(defun ir-own-exit-scope (state depth &optional result-node)
  "End all borrows and dispose all remaining live linear owners at or inside DEPTH,
   in deterministic reverse declaration order. When RESULT-NODE names a binding returned
   out of the exiting scope, that binding is promoted to the enclosing scope (and checked
   so a returned borrow cannot outlive an owner disposed at this scope exit)."
  (let* ((result-name (and result-node (ir-symbol-name result-node)))
         (result-binding (and result-name (ir-own-lookup state result-name)))
         (in-scope (sort (copy-list
                          (remove-if-not (lambda (b)
                                           (>= (ir-own-binding-decl-scope b) depth))
                                         (ir-own-state-bindings state)))
                         #'> :key #'ir-own-binding-decl-order))
         (dying-owners (remove-if-not (lambda (b)
                                        (and (ir-own-binding-linear-p b)
                                             (not (eq b result-binding))
                                             (eq (ir-own-binding-state b) :live)))
                                      in-scope)))
    ;; If the value escaping this scope is a borrow of an owner dying here, reject it!
    (when (and result-binding
               (ir-own-binding-borrow-kind result-binding))
      (dolist (owner dying-owners)
        (when (member (ir-own-binding-name owner)
                      (ir-own-binding-provenance result-binding)
                      :test #'string=)
          (ir-diag "DRG-E3003" (ir-span result-node)
                   :expected "a borrow whose owner outlives this scope"
                   :found (format nil "borrow ~A of exiting owner ~A"
                                  result-name (ir-own-binding-name owner))
                   :message (format nil "Borrow escape: borrow ~A cannot outlive owner ~A declared in the exiting scope."
                                    result-name (ir-own-binding-name owner))
                   :repair-hint (format nil "return an owned value or use borrow ~A before scope exit"
                                        result-name)))))
    ;; Promote the escaping result binding to the enclosing scope.
    (when (and result-binding (>= (ir-own-binding-decl-scope result-binding) depth))
      (setf (ir-own-binding-decl-scope result-binding) (max 0 (1- depth))))
    (dolist (b in-scope)
      (when (and (ir-own-binding-borrow-kind b)
                 (not (eq b result-binding)))
        (ir-own-end-borrow state b)))
    (dolist (b dying-owners)
      (setf (ir-own-binding-state b) :disposed)
      (setf (ir-own-binding-moved-by b) "scope-exit disposal")))
  (setf (ir-own-state-scope-depth state) (max 0 (1- depth))))

(defun ir-own-check-use (state node what &key move-p)
  "Validate a read or move of symbol NODE in STATE. Returns the binding record or nil."
  (let* ((name (ir-symbol-name node))
         (b (and name (ir-own-lookup state name)))
         (span (ir-span node)))
    (cond
      ((null b) nil)
      ((eq (ir-own-binding-state b) :moved)
       (ir-diag "DRG-E3003" span
                :expected (format nil "a live binding ~A" name)
                :found (format nil "moved binding ~A" name)
                :message (format nil "Use after move: binding ~A was already moved by ~A and cannot be used by ~A."
                                 name (or (ir-own-binding-moved-by b) "an earlier move") what)
                :repair-hint (format nil "do not reuse ~A after moving it, or pass a borrow instead" name))
       b)
      ((eq (ir-own-binding-state b) :disposed)
       (ir-diag "DRG-E3003" span
                :expected (format nil "a live binding ~A" name)
                :found (format nil "disposed binding ~A" name)
                :message (format nil "Use after disposal: binding ~A was already disposed by ~A and cannot be used by ~A."
                                 name (or (ir-own-binding-moved-by b) "scope exit") what)
                :repair-hint (format nil "keep ~A live across ~A or acquire a new owner" name what))
       b)
      ((eq (ir-own-binding-state b) :suspended)
       (ir-diag "DRG-E3003" span
                :expected (format nil "an active exclusive borrow ~A" name)
                :found (format nil "suspended borrow ~A" name)
                :message (format nil "Exclusive borrow ~A is suspended while a reborrow of it is live and cannot be used by ~A."
                                 name what)
                :repair-hint (format nil "end the reborrow of ~A before using ~A" name name))
       b)
      (t
       (when move-p
         (cond
           ((ir-own-binding-linear-p b)
            (let ((active (ir-own-active-borrows-of state (list name))))
              (when active
                (let ((conflict (first active)))
                  (ir-diag "DRG-E3003" span
                           :expected (format nil "no live borrow of ~A" name)
                           :found (format nil "live borrow ~A" (ir-own-binding-name conflict))
                           :message (format nil "Cannot move ~A in ~A while borrow ~A (scope ~D) is still live."
                                            name what
                                            (ir-own-binding-name conflict)
                                            (ir-own-binding-decl-scope conflict))
                           :repair-hint (format nil "end borrow ~A before moving ~A"
                                                (ir-own-binding-name conflict) name))))
              (setf (ir-own-binding-state b) :moved)
              (setf (ir-own-binding-moved-at b) span)
              (setf (ir-own-binding-moved-by b) what)
              (when (member name (ir-own-state-loop-pre-bindings state) :test #'string=)
                (push (cons name span) (ir-own-state-loop-moved-on-recur state)))))
           ((ir-type-contains-borrow-mut-p (ir-own-binding-type b))
            (setf (ir-own-binding-state b) :moved)
            (setf (ir-own-binding-moved-at b) span)
            (setf (ir-own-binding-moved-by b) what))))
       b))))

(defun ir-own-check-borrow-op (state node kind)
  "Check (borrow target) or (borrow-mut target) in STATE.
   Returns (values borrow-type provenance reborrowed-from)."
  (let* ((kids (ir-children node))
         (target (second kids))
         (span (ir-span node)))
    (if (ir-symbol-name target)
        (let* ((name (ir-symbol-name target))
               (b (ir-own-check-use state target (if (eq kind :mut) "borrow-mut" "borrow")
                                    :move-p nil)))
          (cond
            ((null b)
             (values (format nil "(~A i32)" (if (eq kind :mut) "borrow-mut" "borrow"))
                     (list name) nil))
            ((ir-own-binding-borrow-kind b)
             (let ((bkind (ir-own-binding-borrow-kind b)))
               (cond
                 ((and (eq bkind :shared) (eq kind :mut))
                  (ir-diag "DRG-E3003" span
                           :expected "an exclusive borrow or owner"
                           :found (format nil "shared borrow ~A" name)
                           :message (format nil "Cannot take an exclusive (borrow-mut) reborrow from shared borrow ~A." name)
                           :repair-hint (format nil "take a shared (borrow ~A) or borrow the owner mutably" name))
                  (values (format nil "(borrow-mut ~A)" (ir-own-binding-type b))
                          (ir-own-binding-provenance b) nil))
                 ((and (eq bkind :mut) (eq kind :shared))
                  (ir-diag "DRG-E3003" span
                           :expected "a shared borrow or owner without an overlapping exclusive borrow"
                           :found (format nil "exclusive borrow ~A" name)
                           :message (format nil "Cannot reborrow exclusive borrow ~A as shared while ~A is live." name name)
                           :repair-hint (format nil "end exclusive borrow ~A before creating a shared borrow" name))
                  (values (format nil "(borrow ~A)" (ir-own-binding-type b))
                          (ir-own-binding-provenance b) nil))
                 ((and (eq bkind :mut) (eq kind :mut))
                  (setf (ir-own-binding-state b) :suspended)
                  (values (format nil "(borrow-mut ~A)" (ir-own-binding-type b))
                          (ir-own-binding-provenance b) name))
                 (t
                  (values (format nil "(borrow ~A)" (ir-own-binding-type b))
                          (ir-own-binding-provenance b) nil)))))
            (t
             (let* ((prov (list name))
                    (conflicts (ir-own-active-borrows-of state prov)))
               (dolist (c conflicts)
                 (let ((ckind (ir-own-binding-borrow-kind c)))
                   (when (or (eq kind :mut) (eq ckind :mut))
                     (ir-diag "DRG-E3003" span
                              :expected (if (eq kind :mut)
                                            (format nil "no overlapping borrow of ~A" name)
                                            (format nil "no overlapping exclusive borrow of ~A" name))
                              :found (format nil "~A borrow ~A (scope ~D)"
                                             (if (eq ckind :mut) "exclusive" "shared")
                                             (ir-own-binding-name c)
                                             (ir-own-binding-decl-scope c))
                              :message (format nil "Borrow conflict on ~A: ~A borrow at scope ~D overlaps live ~A borrow ~A (scope ~D)."
                                               name
                                               (if (eq kind :mut) "exclusive" "shared")
                                               (ir-own-state-scope-depth state)
                                               (if (eq ckind :mut) "exclusive" "shared")
                                               (ir-own-binding-name c)
                                               (ir-own-binding-decl-scope c))
                              :repair-hint (format nil "end borrow ~A before creating this borrow of ~A"
                                                   (ir-own-binding-name c) name)))))
               (values (format nil "(~A ~A)"
                               (if (eq kind :mut) "borrow-mut" "borrow")
                               (ir-own-binding-type b))
                       prov nil)))))
        (multiple-value-bind (ttype tprov treb)
            (ir-own-check-expr state target nil)
          (values (and ttype (format nil "(~A ~A)" (if (eq kind :mut) "borrow-mut" "borrow") ttype))
                  tprov treb)))))

(defun ir-own-merge-states (pre s1 s2)
  "Merge ownership states after two mutually exclusive branches."
  (cond
    ((and (ir-own-state-terminated s1) (ir-own-state-terminated s2))
     (let ((m (ir-own-clone-state pre)))
       (setf (ir-own-state-terminated m) t)
       m))
    ((ir-own-state-terminated s1) s2)
    ((ir-own-state-terminated s2) s1)
    (t
     (let ((m (ir-own-clone-state pre)))
       (dolist (b (ir-own-state-bindings m))
         (let ((b1 (ir-own-lookup s1 (ir-own-binding-name b)))
               (b2 (ir-own-lookup s2 (ir-own-binding-name b))))
           (cond
             ((and b1 (eq (ir-own-binding-state b1) :moved))
              (setf (ir-own-binding-state b) :moved
                    (ir-own-binding-moved-at b) (ir-own-binding-moved-at b1)
                    (ir-own-binding-moved-by b) (ir-own-binding-moved-by b1)))
             ((and b2 (eq (ir-own-binding-state b2) :moved))
              (setf (ir-own-binding-state b) :moved
                    (ir-own-binding-moved-at b) (ir-own-binding-moved-at b2)
                    (ir-own-binding-moved-by b) (ir-own-binding-moved-by b2)))
             ((or (and b1 (eq (ir-own-binding-state b1) :disposed))
                  (and b2 (eq (ir-own-binding-state b2) :disposed)))
              (setf (ir-own-binding-state b) :disposed))
             ((or (and b1 (eq (ir-own-binding-state b1) :suspended))
                  (and b2 (eq (ir-own-binding-state b2) :suspended)))
              (setf (ir-own-binding-state b) :suspended)))))
       (setf (ir-own-state-loop-moved-on-recur m)
             (append (ir-own-state-loop-moved-on-recur s1)
                     (ir-own-state-loop-moved-on-recur s2)))
       m))))

(defun ir-own-consume-temp-borrows (state args)
  "End any compiler-generated temporary borrows passed as arguments to a call,
   including exclusive temp borrows already marked :moved into the call parameter."
  (dolist (arg args)
    (let* ((name (ir-symbol-name arg))
           (b (and name (ir-own-temp-name-p name) (ir-own-lookup state name))))
      (when (and b (ir-own-binding-borrow-kind b)
                 (member (ir-own-binding-state b) '(:live :moved)))
        (ir-own-end-borrow state b)))))

(defun ir-own-check-args (state args what)
  "Check call arguments left-to-right, moving linear/exclusive values, then end temp borrows."
  (let ((provs '()))
    (dolist (arg args)
      (if (ir-symbol-name arg)
          (let ((b (ir-own-check-use state arg what :move-p t)))
            (when b
              (setf provs (append provs (ir-own-binding-provenance b)))))
          (multiple-value-bind (atype aprovs) (ir-own-check-expr state arg nil)
            (declare (ignore atype))
            (setf provs (append provs aprovs)))))
    (ir-own-consume-temp-borrows state args)
    provs))

(defun ir-own-check-expr (state node sig)
  "Check one Core IR expression/instruction NODE for ownership rules in STATE.
   Returns (values type-text provenance reborrowed-from)."
  (cond
    ((or (null node) (ir-own-state-terminated state)) (values nil nil nil))
    ((not (ir-node-list-p node))
     (let ((b (ir-own-check-use state node "expression use" :move-p nil)))
       (if b
           (values (ir-own-binding-type b)
                   (ir-own-binding-provenance b)
                   (ir-own-binding-reborrowed-from b))
           (values nil nil nil))))
    (t
     (let ((head (ir-head node))
           (kids (ir-children node)))
       (cond
         ((null head) (values nil nil nil))
         ((string= head "scope-enter")
          (incf (ir-own-state-scope-depth state))
          (values "unit" nil nil))
         ((string= head "scope-exit")
          (ir-own-exit-scope state (ir-own-state-scope-depth state) (third kids))
          (values "unit" nil nil))
         ((string= head "borrow")
          (ir-own-check-borrow-op state node :shared))
         ((string= head "borrow-mut")
          (ir-own-check-borrow-op state node :mut))
         ((string= head "let")
          (let ((rest (rest kids)))
            (cond
              ((= (length rest) 3)
               (let* ((name (ir-symbol-name (first rest)))
                      (type (ir-type-text (second rest)))
                      (rhs (third rest)))
                 (multiple-value-bind (rtype rprov rreb)
                     (cond
                       ((ir-symbol-name rhs)
                        (let ((src (ir-own-check-use state rhs
                                                     (format nil "move into binding ~A" (or name "?"))
                                                     :move-p t)))
                          (if src
                              (let ((sp (ir-own-binding-provenance src))
                                    (sr (ir-own-binding-reborrowed-from src)))
                                ;; Transferring a temporary borrow into a named binding
                                ;; ends the temp alias so only the named binding stays live.
                                (when (and (ir-own-binding-borrow-kind src)
                                           (ir-own-binding-temp-p src)
                                           name
                                           (not (ir-own-temp-name-p name)))
                                  (setf (ir-own-binding-state src) :disposed))
                                (values (ir-own-binding-type src) sp sr))
                              (values type nil nil))))
                       (t (ir-own-check-expr state rhs sig)))
                   (when name
                     (ir-own-register state name (or type rtype) (ir-span (first rest))
                                      :provenance rprov :reborrowed-from rreb))
                   (values (or type rtype) rprov rreb))))
              ((= (length rest) 2)
               (let* ((name (ir-symbol-name (first rest)))
                      (rhs (second rest)))
                 (multiple-value-bind (rtype rprov rreb)
                     (if (ir-symbol-name rhs)
                         (let ((src (ir-own-check-use state rhs
                                                      (format nil "move into binding ~A" (or name "?"))
                                                      :move-p t)))
                           (if src
                               (values (ir-own-binding-type src)
                                       (ir-own-binding-provenance src)
                                       (ir-own-binding-reborrowed-from src))
                               (values nil nil nil)))
                         (ir-own-check-expr state rhs sig))
                   (when name
                     (ir-own-register state name rtype (ir-span (first rest))
                                      :provenance rprov :reborrowed-from rreb))
                   (values rtype rprov rreb))))
              (t (values nil nil nil)))))
         ((string= head "return")
          (let ((val (second kids)))
            (when val
              (if (ir-symbol-name val)
                  (let ((b (ir-own-check-use state val "return" :move-p t)))
                    (when (and b (ir-type-contains-borrow-p (ir-own-binding-type b)))
                      (ir-diag "DRG-E3003" (ir-span val)
                               :expected "an owned or copyable return value"
                               :found (ir-own-binding-type b)
                               :message (format nil "Borrow escape: cannot return borrow ~A of type ~A from function ~A."
                                                (ir-own-binding-name b)
                                                (ir-own-binding-type b)
                                                (if sig (ir-signature-name sig) "?"))
                               :repair-hint "return an owned value or copy instead of a borrow")))
                  (multiple-value-bind (vtype vprov) (ir-own-check-expr state val sig)
                    (when (or (and vtype (ir-type-contains-borrow-p vtype)) vprov)
                      (when (and vtype (ir-type-contains-borrow-p vtype))
                        (ir-diag "DRG-E3003" (ir-span val)
                                 :expected "an owned or copyable return value"
                                 :found vtype
                                 :message (format nil "Borrow escape: cannot return borrow value of type ~A from function ~A."
                                                  vtype (if sig (ir-signature-name sig) "?"))
                                 :repair-hint "return an owned value or copy instead of a borrow"))))))
            (setf (ir-own-state-terminated state) t)
            (values (and sig (ir-signature-ret sig)) nil nil)))
         ((string= head "call")
          (let* ((callee-name (ir-symbol-name (second kids)))
                 (args (cddr kids))
                 (callee (and callee-name (ir-callable-signature callee-name))))
            (ir-own-check-args state args (format nil "call to ~A" (or callee-name "?")))
            (values (and callee (ir-signature-ret callee)) nil nil)))
         ((string= head "call-indirect")
          (let ((args (cddr kids)))
            (ir-own-check-use state (second kids) "call-indirect callee" :move-p nil)
            (ir-own-check-args state args "call-indirect")
            (values nil nil nil)))
         ((string= head "global-set")
          (let* ((gname (ir-symbol-name (second kids)))
                 (val (third kids))
                 (gentry (and gname *ir-module-env*
                              (assoc gname (ir-module-env-globals *ir-module-env*) :test #'string=))))
            (when val
              (if (ir-symbol-name val)
                  (let ((b (ir-own-check-use state val (format nil "global-set ~A" (or gname "?"))
                                             :move-p t)))
                    (when (and b (ir-type-contains-borrow-p (ir-own-binding-type b)))
                      (ir-diag "DRG-E3003" (ir-span val)
                               :expected "a non-borrowed value for global-set"
                               :found (ir-own-binding-type b)
                               :message (format nil "Borrow escape: cannot store borrow ~A into global ~A."
                                                (ir-own-binding-name b) (or gname "?"))
                               :repair-hint "store an owned or plain value in a global instead of a borrow")))
                  (multiple-value-bind (vtype) (ir-own-check-expr state val sig)
                    (when (and vtype (ir-type-contains-borrow-p vtype))
                      (ir-diag "DRG-E3003" (ir-span val)
                               :expected "a non-borrowed value for global-set"
                               :found vtype
                               :message (format nil "Borrow escape: cannot store borrow of type ~A into global ~A."
                                                vtype (or gname "?"))
                               :repair-hint "store an owned or plain value in a global instead of a borrow")))))
            (when (and gentry (ir-type-contains-borrow-p (cdr gentry)))
              (ir-diag "DRG-E3003" (ir-span node)
                       :expected "a non-borrowed global type"
                       :found (cdr gentry)
                       :message (format nil "Borrow escape: global ~A cannot hold borrow type ~A."
                                        gname (cdr gentry))
                       :repair-hint "use an owned or plain type for the global"))
            (values "unit" nil nil)))
         ((string= head "closure-make")
          (let ((captures (cddddr kids)))
            (dolist (cap captures)
              (if (ir-symbol-name cap)
                  (let ((b (ir-own-check-use state cap "closure capture" :move-p t)))
                    (when (and b (ir-type-contains-borrow-p (ir-own-binding-type b)))
                      (ir-diag "DRG-E3003" (ir-span cap)
                               :expected "a non-borrowed closure capture"
                               :found (ir-own-binding-type b)
                               :message (format nil "Borrow escape: closure cannot capture borrow ~A of type ~A."
                                                (ir-own-binding-name b) (ir-own-binding-type b))
                               :repair-hint "capture an owned or copied value instead of a borrow")))
                  (ir-own-check-expr state cap sig)))
            (values nil nil nil)))
         ((string= head "vtable-ref")
          (values "i32" nil nil))
         ((string= head "dyn-make")
          (ir-own-check-use state (third kids) "dyn-make data" :move-p nil)
          (ir-own-check-use state (fourth kids) "dyn-make vtable" :move-p nil)
          (values (ir-type-text (second kids)) nil nil))
         ((string= head "dyn-call")
          (ir-own-check-use state (fourth kids) "dyn-call object" :move-p nil)
          (ir-own-check-args state (cddddr kids) "dyn-call")
          (values nil nil nil))
         ((member head '("opt/some" "res/ok" "res/err") :test #'string=)
          (let* ((res-p (member head '("res/ok" "res/err") :test #'string=))
                 (val (if res-p (fourth kids) (third kids)))
                 (provs '())
                 (ok-t (ir-type-text (second kids)))
                 (err-t (and res-p (ir-type-text (third kids))))
                 (full-t (if res-p
                             (and ok-t err-t (format nil "(res ~A ~A)" ok-t err-t))
                             (and ok-t (format nil "(opt ~A)" ok-t)))))
            (when val
              (if (ir-symbol-name val)
                  (let ((b (ir-own-check-use state val head :move-p t)))
                    (when b (setf provs (ir-own-binding-provenance b))))
                  (multiple-value-bind (vt vp) (ir-own-check-expr state val sig)
                    (declare (ignore vt))
                    (setf provs vp))))
            (ir-own-consume-temp-borrows state (when val (list val)))
            (values full-t provs nil)))
         ((string= head "if")
          (let* ((cond-node (second kids))
                 (then-node (third kids))
                 (else-node (fourth kids)))
            (when cond-node
              (if (ir-symbol-name cond-node)
                  (ir-own-check-use state cond-node "if condition" :move-p nil)
                  (ir-own-check-expr state cond-node sig)))
            (let* ((pre (ir-own-clone-state state))
                   (s-then (ir-own-clone-state pre))
                   (s-else (ir-own-clone-state pre)))
              (incf (ir-own-state-scope-depth s-then))
              (if (and (ir-node-list-p then-node) (equal "then" (ir-head then-node)))
                  (ir-own-check-seq (rest (ir-children then-node)) s-then sig)
                  (ir-own-check-expr s-then then-node sig))
              (ir-own-exit-scope s-then (ir-own-state-scope-depth s-then))
              (incf (ir-own-state-scope-depth s-else))
              (if (and (ir-node-list-p else-node) (equal "else" (ir-head else-node)))
                  (ir-own-check-seq (rest (ir-children else-node)) s-else sig)
                  (ir-own-check-expr s-else else-node sig))
              (ir-own-exit-scope s-else (ir-own-state-scope-depth s-else))
              (let ((merged (ir-own-merge-states pre s-then s-else)))
                (setf (ir-own-state-bindings state) (ir-own-state-bindings merged)
                      (ir-own-state-terminated state) (ir-own-state-terminated merged)
                      (ir-own-state-loop-moved-on-recur state)
                      (ir-own-state-loop-moved-on-recur merged))))
            (values nil nil nil)))
         ((string= head "match")
          (let* ((scrut (second kids))
                 (type-node (third kids))
                 (arms (cdddr kids))
                 (scrut-b (and scrut (ir-symbol-name scrut) (ir-own-lookup state (ir-symbol-name scrut))))
                 (scrut-is-borrow (and scrut-b (ir-own-binding-borrow-kind scrut-b))))
            ;; Consuming an owned scrutinee moves it once; matching a borrow only reads.
            (when scrut
              (if (ir-symbol-name scrut)
                  (ir-own-check-use state scrut "match" :move-p (not scrut-is-borrow))
                  (ir-own-check-expr state scrut sig)))
            (let* ((pre (ir-own-clone-state state))
                   (arm-states '())
                   (variants (or (ir-opt-res-node-variants type-node)
                                 (let ((tname (ir-symbol-name type-node)))
                                   (and tname *ir-module-env*
                                        (cdr (assoc tname (ir-module-env-enums *ir-module-env*)
                                                    :test #'string=)))))))
              (dolist (arm arms)
                (let* ((akids (ir-children arm))
                       (variant (ir-symbol-name (first akids)))
                       (bind-name (ir-symbol-name (second akids)))
                       (abody (cddr akids))
                       (payload (cdr (assoc variant variants :test #'string=)))
                       (s-arm (ir-own-clone-state pre)))
                  (incf (ir-own-state-scope-depth s-arm))
                  (when (and bind-name (not (string= bind-name "_")) payload)
                    (when (and scrut-is-borrow (ir-type-linear-p payload))
                      (ir-diag "DRG-E3003" (ir-span (second akids))
                               :expected "a borrowed or copyable payload binding"
                               :found payload
                               :message (format nil "Cannot move owned payload ~A out of borrowed scrutinee in match arm ~A."
                                                payload variant)
                               :repair-hint "match an owned scrutinee to move its payload"))
                    (ir-own-register s-arm bind-name payload (ir-span (second akids))
                                     :provenance (and scrut-b (ir-own-binding-provenance scrut-b))))
                  (ir-own-check-seq abody s-arm sig)
                  (ir-own-exit-scope s-arm (ir-own-state-scope-depth s-arm))
                  (push s-arm arm-states)))
              (setf arm-states (nreverse arm-states))
              (when arm-states
                (let ((acc (first arm-states)))
                  (dolist (s (rest arm-states))
                    (setf acc (ir-own-merge-states pre acc s)))
                  (setf (ir-own-state-bindings state) (ir-own-state-bindings acc)
                        (ir-own-state-terminated state) (ir-own-state-terminated acc)
                        (ir-own-state-loop-moved-on-recur state)
                        (ir-own-state-loop-moved-on-recur acc)))))
            (when scrut-b (ir-own-consume-temp-borrows state (list scrut)))
            (values nil nil nil)))
         ((string= head "try")
          (let* ((expr (second kids))
                 (ok-binding (third kids))
                 (err-binding (fourth kids))
                 (flush-nodes (ir-try-flush-nodes node))
                 (body (ir-try-body-nodes node))
                 (ok-name (ir-symbol-name (first (ir-children ok-binding))))
                 (ok-type (ir-type-text (second (ir-children ok-binding))))
                 (err-name (ir-symbol-name (first (ir-children err-binding))))
                 (err-type (ir-type-text (second (ir-children err-binding))))
                 (expr-prov nil))
            (when expr
              (if (ir-symbol-name expr)
                  (let ((b (ir-own-check-use state expr "try" :move-p t)))
                    (when b
                      (setf expr-prov (ir-own-binding-provenance b))
                      (multiple-value-bind (k p e) (ir-opt-res-parts (ir-own-binding-type b))
                        (declare (ignore p))
                        (when (and (eq k :res) (ir-type-contains-borrow-p e))
                          (ir-diag "DRG-E3003" (ir-span expr)
                                   :expected "a non-borrowed error type for try propagation"
                                   :found e
                                   :message (format nil "Borrow escape: try cannot propagate borrowed error type ~A out of function ~A."
                                                    e (if sig (ir-signature-name sig) "?"))
                                   :repair-hint "return an owned or copyable error type instead of a borrow")))))
                  (multiple-value-bind (et ep) (ir-own-check-expr state expr sig)
                    (setf expr-prov ep)
                    (multiple-value-bind (k p e) (ir-opt-res-parts et)
                      (declare (ignore p))
                      (when (and (eq k :res) (ir-type-contains-borrow-p e))
                        (ir-diag "DRG-E3003" (ir-span expr)
                                 :expected "a non-borrowed error type for try propagation"
                                 :found e
                                 :message (format nil "Borrow escape: try cannot propagate borrowed error type ~A out of function ~A."
                                                  e (if sig (ir-signature-name sig) "?"))
                                 :repair-hint "return an owned or copyable error type instead of a borrow"))))))
            (when (and err-type (ir-type-contains-borrow-p err-type))
              (ir-diag "DRG-E3003" (ir-span err-binding)
                       :expected "a non-borrowed error type for try propagation"
                       :found err-type
                       :message (format nil "Borrow escape: try cannot propagate borrowed error type ~A out of function ~A."
                                        err-type (if sig (ir-signature-name sig) "?"))
                       :repair-hint "return an owned or copyable error type instead of a borrow"))
            ;; Check error propagation flush path separately from success body.
            (when flush-nodes
              (let ((s-flush (ir-own-clone-state state)))
                (ir-own-check-seq flush-nodes s-flush sig)))
            ;; Success body path.
            (let ((s-body (ir-own-clone-state state)))
              (incf (ir-own-state-scope-depth s-body))
              (when ok-name
                (ir-own-register s-body ok-name ok-type (ir-span ok-binding)
                                 :provenance expr-prov))
              (when err-name
                (ir-own-register s-body err-name err-type (ir-span err-binding)
                                 :provenance expr-prov))
              (ir-own-check-seq body s-body sig)
              (ir-own-exit-scope s-body (ir-own-state-scope-depth s-body)))
            (values nil nil nil)))
         ((string= head "loop")
          (cond
            ((ir-loop-header-p (second kids))
             (let ((header (second kids))
                   (body (cddr kids))
                   (pre-names (mapcar #'ir-own-binding-name (ir-own-state-bindings state))))
               (let ((inits '()))
                 (dolist (entry (ir-children header))
                   (let* ((ekids (ir-children entry))
                          (lname (ir-symbol-name (first ekids)))
                          (ltype (ir-type-text (second ekids)))
                          (linit (third ekids))
                          (lprov nil))
                     (when linit
                       (if (ir-symbol-name linit)
                           (let ((b (ir-own-check-use state linit
                                                      (format nil "loop binding ~A" (or lname "?"))
                                                      :move-p t)))
                             (when b (setf lprov (ir-own-binding-provenance b))))
                           (multiple-value-bind (it ip) (ir-own-check-expr state linit sig)
                             (declare (ignore it))
                             (setf lprov ip))))
                     (push (list lname ltype lprov (ir-span (first ekids))) inits)))
                 (incf (ir-own-state-scope-depth state))
                 (let ((old-pre (ir-own-state-loop-pre-bindings state))
                       (old-moved (ir-own-state-loop-moved-on-recur state)))
                   (setf (ir-own-state-loop-pre-bindings state)
                         (append pre-names old-pre))
                   (setf (ir-own-state-loop-moved-on-recur state) '())
                   (dolist (info (nreverse inits))
                     (when (first info)
                       (ir-own-register state (first info) (second info) (fourth info)
                                        :provenance (third info))))
                   (ir-own-check-seq body state sig)
                   (ir-own-exit-scope state (ir-own-state-scope-depth state))
                   (setf (ir-own-state-loop-pre-bindings state) old-pre)
                   (setf (ir-own-state-loop-moved-on-recur state) old-moved)))))
            (t
             (ir-own-check-seq (cddr kids) state sig)))
          (values "unit" nil nil))
         ((string= head "recur")
          (let ((args (rest kids)))
            (dolist (pair (ir-own-state-loop-moved-on-recur state))
              (ir-diag "DRG-E3003" (or (cdr pair) (ir-span node))
                       :expected (format nil "outer owned binding ~A not moved inside loop" (car pair))
                       :found (format nil "outer owned binding ~A moved before recur" (car pair))
                       :message (format nil "Double move across loop iterations: outer owned binding ~A is moved before recur."
                                        (car pair))
                       :repair-hint (format nil "pass ~A as a loop binding or move it after the loop exits" (car pair))))
            (ir-own-check-args state args "recur")
            (setf (ir-own-state-terminated state) t)
            (values (and sig (ir-signature-ret sig)) nil nil)))
         ((member head '("field-set" "array-set" "store" "ptr-write" "enum-set") :test #'string=)
          (let* ((target (second kids))
                 (val (car (last kids)))
                 (tb (and target (ir-symbol-name target) (ir-own-lookup state (ir-symbol-name target)))))
            (when (and tb (eq (ir-own-binding-borrow-kind tb) :shared))
              (ir-diag "DRG-E3003" (ir-span node)
                       :expected "an owner or exclusive (borrow-mut) binding"
                       :found (format nil "shared borrow ~A" (ir-own-binding-name tb))
                       :message (format nil "Cannot mutate through shared borrow ~A in ~A."
                                        (ir-own-binding-name tb) head)
                       :repair-hint "use an exclusive (borrow-mut) borrow to mutate"))
            (when val
              (if (ir-symbol-name val)
                  (let ((vb (ir-own-check-use state val head :move-p t)))
                    (when (and vb (ir-type-contains-borrow-p (ir-own-binding-type vb)))
                      (ir-diag "DRG-E3003" (ir-span val)
                               :expected "a non-borrowed value"
                               :found (ir-own-binding-type vb)
                               :message (format nil "Borrow escape: cannot store borrow ~A into aggregate/memory via ~A."
                                                (ir-own-binding-name vb) head)
                               :repair-hint "store an owned or plain value instead of a borrow")))
                  (multiple-value-bind (vt) (ir-own-check-expr state val sig)
                    (when (and vt (ir-type-contains-borrow-p vt))
                      (ir-diag "DRG-E3003" (ir-span val)
                               :expected "a non-borrowed value"
                               :found vt
                               :message (format nil "Borrow escape: cannot store borrow of type ~A into aggregate/memory via ~A."
                                                vt head)
                               :repair-hint "store an owned or plain value instead of a borrow")))))
            (ir-own-consume-temp-borrows state (list target))
            (values "unit" nil nil)))
         ((member head '("field-get" "array-get" "enum-payload") :test #'string=)
          (let* ((target (second kids))
                 (tb (and target (ir-symbol-name target) (ir-own-lookup state (ir-symbol-name target)))))
            (when target
              (if (ir-symbol-name target)
                  (ir-own-check-use state target head :move-p nil)
                  (ir-own-check-expr state target sig)))
            (when (and tb (ir-own-binding-linear-p tb))
              (let ((elem-type
                      (cond
                        ((string= head "field-get")
                         (let ((tname (ir-unwrap-ownership-type (ir-own-binding-type tb)))
                               (fname (ir-symbol-name (fourth kids))))
                           (nth-value 0 (ir-struct-field-info tname fname))))
                        ((string= head "array-get")
                         (let* ((tname (ir-unwrap-ownership-type (ir-own-binding-type tb)))
                                (arr (and *ir-module-env*
                                          (cdr (assoc tname (ir-module-env-arrays *ir-module-env*)
                                                      :test #'string=)))))
                           (car arr)))
                        (t
                         (let* ((tname (ir-unwrap-ownership-type (ir-own-binding-type tb)))
                                (vname (ir-symbol-name (fourth kids)))
                                (vars (and *ir-module-env*
                                           (cdr (assoc tname (ir-module-env-enums *ir-module-env*)
                                                       :test #'string=)))))
                           (cdr (assoc vname vars :test #'string=)))))))
                (when (and elem-type (ir-type-linear-p elem-type))
                  (ir-diag "DRG-E3003" (ir-span node)
                           :expected "a borrow or whole-aggregate move"
                           :found (format nil "partial move of ~A from ~A" elem-type (ir-own-binding-name tb))
                           :message (format nil "Partial move is not allowed: cannot extract owned value of type ~A from owned aggregate ~A."
                                            elem-type (ir-own-binding-name tb))
                           :repair-hint "borrow the aggregate or move it as a whole"))))
            (ir-own-consume-temp-borrows state (list target))
            (values nil nil nil)))
         ((string= head "block")
          (incf (ir-own-state-scope-depth state))
          (ir-own-check-seq (cddr kids) state sig)
          (ir-own-exit-scope state (ir-own-state-scope-depth state))
          (values "unit" nil nil))
         (t
          (let ((args (rest kids)))
            (ir-own-check-args state args head)
            (values nil nil nil))))))))

(defun ir-own-check-seq (nodes state sig)
  (dolist (node nodes)
    (when (ir-own-state-terminated state)
      (return))
    (ir-own-check-expr state node sig)))

(defun ir-own-check-fn (sig)
  "Run the static ownership/move/provenance/XOR/escape pass on function SIG."
  (let ((ret (ir-signature-ret sig)))
    (when (and ret (ir-type-contains-borrow-p ret))
      (ir-diag "DRG-E3003" (ir-span (ir-signature-node sig))
               :expected "a non-borrowed return type"
               :found ret
               :message (format nil "Borrow escape: function ~A cannot declare return type ~A containing a borrow."
                                (ir-signature-name sig) ret)
               :repair-hint "return an owned or copyable value instead of a borrow")))
  (let ((state (make-ir-own-state)))
    (dolist (param (ir-signature-params sig))
      (let* ((pname (car param))
             (ptype (cdr param))
             (prov (when (ir-borrow-type-p ptype)
                     (list (format nil "param:~A" pname)))))
        (ir-own-register state pname ptype (ir-span (ir-signature-node sig))
                         :provenance prov)))
    (ir-own-check-seq (ir-signature-body sig) state sig)
    (unless (ir-own-state-terminated state)
      (ir-own-exit-scope state 0))))

(defun ir-opt-res-variants (type-text)
  "The ((variant-name . payload-type) ...) alist of an (opt T) or (res T E) type text.
   The variants are listed in discriminant order, so the first entry of an opt is the
   absent none variant with tag 0 and the first entry of a res is the err variant with
   tag 0."
  (multiple-value-bind (kind payload error) (ir-opt-res-parts type-text)
    (cond
      ((eq kind :opt)
       (list (cons *ir-opt-none-variant* "unit")
             (cons *ir-opt-some-variant* payload)))
      ((eq kind :res)
       (list (cons *ir-res-err-variant* error)
             (cons *ir-res-ok-variant* payload)))
      (t nil))))

(defun ir-opt-res-node-variants (node)
  "The variant alist of an (opt T) or (res T E) type node, or nil.
   A match instruction names its scrutinee type as one node, so an opt or a res type node
   is accepted wherever a declared enum type name is."
  (let ((head (ir-head node)))
    (when (and head (member head '("opt" "res") :test #'string=))
      (ir-opt-res-variants (ir-canonical-type node)))))

(defun ir-payload-layout-p (type-text)
  "True when TYPE-TEXT names a type with a scalar layout in linear memory."
  (not (null (nth-value 0 (ir-scalar-size-align type-text)))))

(defun ir-opt-res-payload-node (node context)
  "The Core IR type text of one payload type node, or nil after a DRG-E3003 report."
  (let ((text (ir-resolve-type node context)))
    (cond
      ((null text) nil)
      ((not (ir-payload-layout-p text))
       (ir-diag "DRG-E3003" (ir-span node)
                :expected "a scalar payload type"
                :found text
                :message (format nil "~A has no scalar layout in linear memory." text)
                :repair-hint "use unit, bool, i32, i64, u32, u64, f32, or f64 as a payload type")
       nil)
      (t text))))

(defun ir-opt-res-value-check (node value-node expected scope labels sig)
  "Check that the stored VALUE-NODE of a constructor has type EXPECTED."
  (let ((value-type (and value-node (ir-expr-type value-node scope labels sig))))
    (when (and value-type expected (not (string= value-type expected)))
      (ir-diag "DRG-E3003" (ir-span (or value-node node))
               :expected expected
               :found value-type
               :message (format nil "The payload of ~A has type ~A where ~A is required."
                                (ir-head node) value-type expected)
               :repair-hint (format nil "supply a ~A payload value" expected))))
  nil)

(defun ir-check-opt-constructor (node scope labels sig)
  "Check (opt/none T) or (opt/some T val) and return the text of the (opt T) type.
   Both constructors allocate the tagged union of docs/ABI.md section 4.3, so both require
   the alloc effect."
  (let* ((kids (ir-children node))
         (head (ir-head node))
         (some-p (string= head "opt/some"))
         (expected-count (if some-p 3 2)))
    (ir-require-effect "alloc" (ir-span node) sig head)
    (cond
      ((/= (length kids) expected-count)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected (if some-p "(opt/some T val)" "(opt/none T)")
                :found (format nil "~D operands" (1- (length kids)))
                :message (format nil "An ~A constructor takes a payload type~A."
                                 head (if some-p " and one value" ""))
                :repair-hint (if some-p "write (opt/some i32 value)" "write (opt/none i32)"))
       nil)
      (t
       (let ((payload (ir-opt-res-payload-node (second kids)
                                               (format nil "The payload type of ~A" head))))
         (when (and payload some-p)
           (ir-opt-res-value-check node (third kids) payload scope labels sig))
         (if payload (format nil "(opt ~A)" payload) nil))))))

(defun ir-check-res-constructor (node scope labels sig)
  "Check (res/ok T E val) or (res/err T E val) and return the text of the (res T E) type."
  (let* ((kids (ir-children node))
         (head (ir-head node))
         (ok-p (string= head "res/ok")))
    (ir-require-effect "alloc" (ir-span node) sig head)
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(res/ok T E val)"
                :found (format nil "~D operands" (1- (length kids)))
                :message (format nil "A ~A constructor takes the ok type, the error type, and one value."
                                 head)
                :repair-hint "write (res/ok i32 i32 value)")
       nil)
      (t
       (let ((ok-type (ir-opt-res-payload-node (second kids)
                                              (format nil "The ok type of ~A" head)))
             (err-type (ir-opt-res-payload-node (third kids)
                                               (format nil "The error type of ~A" head))))
         (when (and ok-type err-type)
           (ir-opt-res-value-check node (fourth kids) (if ok-p ok-type err-type)
                                   scope labels sig))
         (if (and ok-type err-type)
             (format nil "(res ~A ~A)" ok-type err-type)
             nil))))))

;;; -------------------------------------------------------------------------------------
;;; Closure environment records (issue #88)
;;; -------------------------------------------------------------------------------------
;;;
;;; A closure is one environment record allocated out of the arena of issue #66:
;;;
;;;   (closure-make EnvType ClosureType slot capture ...)
;;;
;;; EnvType names the declared struct type of the record. Its first field is the function
;;; slot of the lifted trampoline and the remaining fields are the captured bindings in
;;; declaration order, laid out by the ir-struct-layout rules of issue #61 with no field
;;; reordered, packed, or overlapped. ClosureType is the canonical closure type text the
;;; instruction produces, SLOT is the atom of function type that holds the table slot of
;;; the trampoline, and every capture is an atom whose type is the declared field type.
;;; The instruction allocates, so it requires the alloc effect of its function.

(defun ir-closure-env-fields (type-node)
  "The ((field-name . field-type) ...) alist of the closure environment record type
   TYPE-NODE, or nil when it is not a declared struct type."
  (and type-node (ir-struct-fields-for type-node)))

(defun ir-check-closure-make (node scope labels sig)
  "Check (closure-make EnvType ClosureType slot capture ...) and return ClosureType.
   The environment record of the instruction must agree with the closure type it
   produces and with the trampoline the slot names, so no closure can be built whose
   record, signature, or captures disagree with its declared type."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "closure-make")
  (let* ((kids (ir-children node))
         (env-node (second kids))
         (type-node (third kids))
         (slot-node (fourth kids))
         (captures (cddddr kids))
         (fields (ir-closure-env-fields env-node))
         (closure-type (and type-node (ir-canonical-type type-node))))
    (cond
      ((< (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(closure-make EnvType ClosureType slot capture ...)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A closure-make instruction takes an environment type, a closure type, a slot operand, and one operand per capture."
                :repair-hint "write (closure-make EnvType ClosureType slot)")
       nil)
      ((null fields)
       (ir-diag "DRG-E3001" (ir-span env-node)
                :expected "a closure environment struct type declared in this module"
                :found (ir-describe env-node)
                :message (format nil "The closure environment type ~A is not declared in this module."
                                 (or (ir-symbol-name env-node) "in this position"))
                :repair-hint "declare it with (ir-type Name (struct ...) (layout ...)) in (types ...)")
       nil)
      ((not (ir-closure-type-p closure-type))
       (ir-diag "DRG-E3003" (ir-span (or type-node node))
                :expected "a closure type such as (closure (i32) i32 (effects pure))"
                :found (or closure-type (ir-describe type-node))
                :message "A closure-make instruction must state the closure type it produces."
                :repair-hint "write the canonical (closure (T...) R (effects ...)) type text")
       nil)
      ((not (nth-value 3 (ir-fn-type-parts (cdr (first fields)))))
       (ir-diag "DRG-E3003" (ir-span env-node)
                :expected "a closure environment record whose first field is the function slot"
                :found (cdr (first fields))
                :message "The first field of a closure environment record must have a function type."
                :repair-hint "declare the record as (struct (fn-slot (fn (i32 T...) R (effects ...))) (capture T) ...)")
       nil)
      ((/= (length captures) (1- (length fields)))
       (ir-diag "DRG-E3002" (ir-span node)
                :expected (format nil "~D capture operands" (1- (length fields)))
                :found (format nil "~D capture operands" (length captures))
                :message (format nil "The closure environment record ~A declares ~D captures."
                                 (ir-symbol-name env-node) (1- (length fields)))
                :repair-hint "supply one operand per declared capture field")
       nil)
      (t
       (let* ((slot-field-type (cdr (first fields)))
              (slot-type (ir-atom-type slot-node scope sig)))
         (when (and slot-type (not (string= slot-type slot-field-type)))
           (ir-diag "DRG-E3003" (ir-span slot-node)
                    :expected slot-field-type
                    :found slot-type
                    :message "The function slot operand is not a reference to the trampoline of the record."
                    :repair-hint "pass the (fn-ref name) value of the lifted trampoline"))
         ;; The trampoline takes the environment pointer ahead of the declared parameters,
         ;; so the closure type is exactly its signature without that leading i32.
         (multiple-value-bind (slot-params slot-ret slot-effects slot-ok)
             (ir-fn-type-parts slot-field-type)
           (multiple-value-bind (type-params type-ret type-effects type-ok)
               (ir-closure-type-parts closure-type)
             (when (and slot-ok type-ok
                        (not (and (equal (rest slot-params) type-params)
                                  (string= slot-ret type-ret))))
               (ir-diag "DRG-E3003" (ir-span (or type-node node))
                        :expected (ir-closure-type-text (rest slot-params) slot-ret slot-effects)
                        :found closure-type
                        :message "The closure type disagrees with the signature of its trampoline."
                        :repair-hint "state the closure type without the environment pointer parameter"))))
         (loop for capture in captures
               for field in (rest fields)
               do (let ((capture-type (ir-atom-type capture scope sig)))
                    (when (and capture-type (not (string= capture-type (cdr field))))
                      (ir-diag "DRG-E3003" (ir-span capture)
                               :expected (cdr field)
                               :found capture-type
                               :message (format nil "The capture operand of the field ~A has type ~A where ~A is required."
                                                (car field) capture-type (cdr field))
                               :repair-hint (format nil "capture a ~A value" (cdr field))))
                    (when (and capture-type
                               (or (ir-chan-endpoint-type-p capture-type)
                                   (let ((csym (ir-symbol-name capture)))
                                     (and csym
                                          (or (member csym *ir-actor-tx-vars* :test #'string=)
                                              (member csym *ir-actor-rx-vars* :test #'string=)
                                              (member csym *ir-actor-self-vars* :test #'string=))))))
                      (ir-diag "DRG-E3033" (ir-span capture)
                               :expected "a non-endpoint capture value"
                               :found (or (ir-symbol-name capture) capture-type)
                               :message "A channel endpoint or actor handle cannot be captured by a closure."
                               :repair-hint "keep endpoints and actor handles local to their owning scope"))
                    (when (and *ir-current-thread-reachable-p*
                               (or (ir-expr-address-provenance-p capture)
                                   (and capture-type
                                        (eq (ir-type-send-class capture-type) :neither))))
                      (ir-diag "DRG-E3020" (ir-span capture)
                               :expected "a sendable capture"
                               :found (or capture-type "address provenance")
                               :message (format nil "Closure reachable from a thread entry cannot capture non-sendable value of type ~A."
                                                (or capture-type "address"))
                               :repair-hint "capture only sendable values or handle words")))))
         closure-type))))

;;; -------------------------------------------------------------------------------------
;;; Dynamic trait objects and fat-pointer vtables (issue #174)
;;; -------------------------------------------------------------------------------------

(defun ir-parse-trait-method-entry (node)
  "Parse (method name (params T...) (ret R) (effects E...)) -> (name params ret effects)."
  (let* ((kids (ir-children node))
         (mname (ir-symbol-name (second kids)))
         (params-node (ir-member (cddr kids) "params"))
         (ret-node (ir-member (cddr kids) "ret"))
         (eff-node (ir-member (cddr kids) "effects")))
    (when (and (equal "method" (ir-head node)) mname)
      (let ((params (if params-node
                        (mapcar #'ir-type-text (rest (ir-children params-node)))
                        '()))
            (ret (if ret-node (ir-type-text (second (ir-children ret-node))) "unit"))
            (effects (if eff-node
                         (remove-if (lambda (e) (or (null e) (string= e "pure")))
                                    (mapcar #'ir-symbol-name (rest (ir-children eff-node))))
                         '())))
        (list mname params (or ret "unit") effects)))))

(defun ir-parse-traits-member (member)
  "Register (traits (trait Name (method ...) ...) ...) into *ir-module-env*."
  (dolist (entry (rest (ir-children member)))
    (when (and (ir-node-list-p entry) (equal "trait" (ir-head entry)))
      (let* ((tname (ir-symbol-name (second (ir-children entry))))
             (methods (remove nil
                              (mapcar #'ir-parse-trait-method-entry
                                      (cddr (ir-children entry))))))
        (when (and tname *ir-module-env*)
          (push (cons tname methods) (ir-module-env-traits *ir-module-env*)))))))

(defun ir-parse-vtables-member (member)
  "Register (vtables (vtable Name (trait T) (type S) (size N) (align A) (wrappers ...)) ...)
   into *ir-module-env*."
  (dolist (entry (rest (ir-children member)))
    (when (and (ir-node-list-p entry) (equal "vtable" (ir-head entry)))
      (let* ((kids (ir-children entry))
             (vname (ir-symbol-name (second kids)))
             (rest-kids (cddr kids))
             (trait-node (ir-member rest-kids "trait"))
             (type-node (ir-member rest-kids "type"))
             (size-node (ir-member rest-kids "size"))
             (align-node (ir-member rest-kids "align"))
             (wrappers-node (ir-member rest-kids "wrappers"))
             (tname (and trait-node (ir-symbol-name (second (ir-children trait-node)))))
             (sname (and type-node (ir-type-text (second (ir-children type-node)))))
             (size (and size-node (ir-layout-int (second (ir-children size-node)))))
             (align (and align-node (ir-layout-int (second (ir-children align-node)))))
             (wrappers (and wrappers-node
                            (mapcar #'ir-symbol-name (rest (ir-children wrappers-node))))))
        (when (and vname tname sname (integerp size) (integerp align) *ir-module-env*)
          (push (list vname tname sname size align wrappers)
                (ir-module-env-vtables *ir-module-env*)))))))

(defun ir-collect-traits-from-module (node)
  "Extract the alist (trait-name . ((mname params ret effects) ...)) from an ir-module NODE."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (member (ir-member members "traits"))
         (result '()))
    (when member
      (dolist (entry (rest (ir-children member)))
        (when (and (ir-node-list-p entry) (equal "trait" (ir-head entry)))
          (let* ((tname (ir-symbol-name (second (ir-children entry))))
                 (methods (remove nil
                                  (mapcar #'ir-parse-trait-method-entry
                                          (cddr (ir-children entry))))))
            (when tname
              (push (cons tname methods) result))))))
    (nreverse result)))

(defun ir-collect-vtables-from-module (node)
  "Extract the list of (vtable-name trait-name type-name size align wrappers) records
   from an ir-module NODE, in declaration order."
  (let* ((members (if (ir-node-list-p node) (cddr (ir-children node)) '()))
         (member (ir-member members "vtables"))
         (result '()))
    (when member
      (dolist (entry (rest (ir-children member)))
        (when (and (ir-node-list-p entry) (equal "vtable" (ir-head entry)))
          (let* ((kids (ir-children entry))
                 (vname (ir-symbol-name (second kids)))
                 (rest-kids (cddr kids))
                 (trait-node (ir-member rest-kids "trait"))
                 (type-node (ir-member rest-kids "type"))
                 (size-node (ir-member rest-kids "size"))
                 (align-node (ir-member rest-kids "align"))
                 (wrappers-node (ir-member rest-kids "wrappers"))
                 (tname (and trait-node (ir-symbol-name (second (ir-children trait-node)))))
                 (sname (and type-node (ir-symbol-name (second (ir-children type-node)))))
                 (size (and size-node (ir-layout-int (second (ir-children size-node)))))
                 (align (and align-node (ir-layout-int (second (ir-children align-node)))))
                 (wrappers (and wrappers-node
                                (mapcar #'ir-symbol-name (rest (ir-children wrappers-node))))))
            (when (and vname tname sname (integerp size) (integerp align))
              (push (list vname tname sname size align wrappers) result))))))
    (nreverse result)))

(defun ir-check-vtable-ref (node scope sig)
  "Check (vtable-ref Name) and return i32."
  (declare (ignore scope sig))
  (let* ((kids (ir-children node))
         (vname (ir-symbol-name (second kids))))
    (cond
      ((/= (length kids) 2)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(vtable-ref vtable-name)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A vtable-ref instruction takes exactly one vtable name."
                :repair-hint "write (vtable-ref vtable__trait__type)")
       nil)
      ((or (null vname)
           (null *ir-module-env*)
           (null (assoc vname (ir-module-env-vtables *ir-module-env*) :test #'string=)))
       (ir-diag "DRG-E3001" (ir-span (or (second kids) node))
                :expected "a vtable record declared in (vtables ...)"
                :found (or vname (ir-describe (second kids)))
                :message (format nil "Unknown vtable record ~A." (or vname "?"))
                :repair-hint "emit the vtable in (vtables ...)")
       nil)
      (t "i32"))))

(defun ir-check-dyn-make (node scope labels sig)
  "Check (dyn-make (dyn T) %data %vtable) and return (dyn T)."
  (declare (ignore labels))
  (ir-require-effect "alloc" (ir-span node) sig "dyn-make")
  (let* ((kids (ir-children node))
         (type-node (second kids))
         (data-node (third kids))
         (vtable-node (fourth kids))
         (dyn-type (and type-node (ir-canonical-type type-node))))
    (cond
      ((/= (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(dyn-make (dyn Trait) data-ptr vtable-ptr)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A dyn-make instruction takes a (dyn Trait) type, a data pointer, and a vtable pointer."
                :repair-hint "write (dyn-make (dyn Trait) %data %vtable)")
       nil)
      ((not (ir-dyn-type-p dyn-type))
       (ir-diag "DRG-E3003" (ir-span (or type-node node))
                :expected "(dyn Trait)"
                :found (or dyn-type (ir-describe type-node))
                :message "A dyn-make instruction must produce a (dyn Trait) object type."
                :repair-hint "write (dyn Trait)")
       nil)
      (t
       (let ((data-type (ir-atom-type data-node scope sig))
             (vt-type (ir-atom-type vtable-node scope sig)))
         (when (and data-type (not (string= data-type "i32")))
           (ir-diag "DRG-E3003" (ir-span data-node)
                    :expected "i32"
                    :found data-type
                    :message "The data pointer operand of dyn-make must have type i32."
                    :repair-hint "pass an i32 linear memory address"))
         (when (and vt-type (not (string= vt-type "i32")))
           (ir-diag "DRG-E3003" (ir-span vtable-node)
                    :expected "i32"
                    :found vt-type
                    :message "The vtable pointer operand of dyn-make must have type i32."
                    :repair-hint "pass the i32 result of (vtable-ref ...)")))
       dyn-type))))

(defun ir-check-dyn-call (node scope labels sig)
  "Check (dyn-call Trait method %obj %arg ...) and return the method's declared return type."
  (declare (ignore labels))
  (let* ((kids (ir-children node))
         (tname (ir-symbol-name (second kids)))
         (mname (ir-symbol-name (third kids)))
         (obj-node (fourth kids))
         (args (cddddr kids)))
    (cond
      ((< (length kids) 4)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(dyn-call Trait method obj arg ...)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A dyn-call requires a trait name, method name, and object operand."
                :repair-hint "write (dyn-call Trait method %obj %arg ...)")
       nil)
      (t
       (let ((trait-entry (and tname *ir-module-env*
                               (assoc tname (ir-module-env-traits *ir-module-env*)
                                      :test #'string=))))
         (cond
           ((null trait-entry)
            (ir-diag "DRG-E3003" (ir-span (second kids))
                     :expected "a trait declared in (traits ...)"
                     :found (or tname (ir-describe (second kids)))
                     :message (format nil "Unknown trait ~A in dyn-call." (or tname "?"))
                     :repair-hint "declare the trait in (traits ...)")
            nil)
           (t
            (let ((method-entry (and mname (assoc mname (cdr trait-entry) :test #'string=))))
              (cond
                ((null method-entry)
                 (ir-diag "DRG-E3003" (ir-span (third kids))
                          :expected (format nil "a method declared by trait ~A" tname)
                          :found (or mname (ir-describe (third kids)))
                          :message (format nil "Trait ~A has no method ~A." tname (or mname "?"))
                          :repair-hint "name a method declared by the trait")
                 nil)
                (t
                 (let ((params (second method-entry))
                       (ret (third method-entry))
                       (effects (fourth method-entry))
                       (expected-obj (ir-dyn-type-text tname))
                       (obj-type (ir-atom-type obj-node scope sig)))
                   (when (and obj-type (not (string= obj-type expected-obj)))
                     (ir-diag "DRG-E3003" (ir-span obj-node)
                              :expected expected-obj
                              :found obj-type
                              :message (format nil "dyn-call receiver for trait ~A has type ~A, expected ~A."
                                               tname obj-type expected-obj)
                              :repair-hint (format nil "pass a value of type ~A" expected-obj)))
                   (dolist (eff effects)
                     (ir-require-effect eff (ir-span node) sig
                                        (format nil "dyn-call ~A/~A" tname mname)))
                   (ir-check-call-arguments (format nil "dyn-call ~A/~A" tname mname)
                                            args params node scope nil sig)
                   ret)))))))))))

(defun ir-check-opt-res-constructor (node scope labels sig)
  "Check one opt or res constructor and return the Core IR type text it produces."
  (let ((head (ir-head node)))
    (if (member head '("opt/none" "opt/some") :test #'string=)
        (ir-check-opt-constructor node scope labels sig)
        (ir-check-res-constructor node scope labels sig))))

(defun ir-check-try-binding (node binding label expected-type)
  "Check one (name Type) binding of a try form and return (values name type-text).
   EXPECTED-TYPE is the payload or the error type the operand of the try carries."
  (let* ((kids (ir-children binding))
         (name (and (ir-node-list-p binding) (ir-symbol-name (first kids))))
         (type-node (second kids))
         (type-text (and type-node (ir-type-text type-node))))
    (cond
      ((null name)
       (ir-diag "DRG-E3003" (ir-span (or binding node))
                :expected (format nil "~A binding (name Type)" label)
                :found (ir-describe binding)
                :message (format nil "A try ~A binding must start with a name symbol." label)
                :repair-hint (format nil "write (~A value-type) as the ~A binding" label label))
       (values nil nil))
      ((null type-text)
       (ir-diag "DRG-E3003" (ir-span (or type-node binding))
                :expected "a Core IR type"
                :found (ir-describe type-node)
                :message (format nil "The ~A binding of a try form states no valid type." label)
                :repair-hint (format nil "write (~A ~A)" name (or expected-type "unit")))
       (values nil nil))
      ((and expected-type (not (string= type-text expected-type)))
       (ir-diag "DRG-E3003" (ir-span (or type-node binding))
                :expected expected-type
                :found type-text
                :message (format nil "The ~A binding of the try declares ~A where the operand carries ~A."
                                 label type-text expected-type)
                :repair-hint (format nil "write (~A ~A)" name expected-type))
       (values nil nil))
        (t (values name type-text)))))

(defun ir-try-flush-node (node)
  "The (flush ...) section of one Core IR try form, or nil when it carries none.
   A try returns its operand out of the enclosing function when the tag of the operand is
   the failing one, so every lexical scope it exits expands its deferred cleanup in this
   section before that early return (issue #179, docs/CORE_IR.md section 4.8). The section
   is absent when no lexical scope of the try holds a deferred expression, so a try in a
   module that uses no defer lowers exactly as it did before issue #179."
  (let ((head (first (nthcdr 4 (ir-children node)))))
    (and (ir-node-list-p head)
         (equal "flush" (ir-head head))
         head)))

(defun ir-try-flush-nodes (node)
  "The deferred cleanup instructions of the optional (flush ...) section of NODE.
   The section head is the section marker, not an instruction, so the instructions are the
   rest of its children. Returns nil when the try carries no flush section."
  (let ((section (ir-try-flush-node node)))
    (and section (rest (ir-children section)))))

(defun ir-try-body-nodes (node)
  "The body instruction nodes of one Core IR try form.
   The body starts after the operand, the two bindings, and the optional flush section."
  (let ((rest (nthcdr 4 (ir-children node))))
    (if (ir-try-flush-node node) (rest rest) rest)))

(defun ir-check-try (node scope labels sig)
  "Check (try expr (x T) (er E) body ...) and return the type of its body.
   EXPR must evaluate to an (opt T) or a (res T E) value and the enclosing function must
   return a value of the same kind whose error type matches, so the failing variant can be
   propagated unchanged. Every rejection is a DRG-E3003 that names the repair."
  (let* ((kids (ir-children node))
         (expr (second kids))
         (ok-binding (third kids))
         (err-binding (fourth kids))
         (flush-nodes (ir-try-flush-nodes node))
         (body (ir-try-body-nodes node)))
    (cond
      ((< (length kids) 5)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "(try expr (x T) (er E) body ...)"
                :found (format nil "~D operands" (1- (length kids)))
                :message "A try form takes an operand, an ok binding, an error binding, and a body."
                :repair-hint "write (try value (x i32) (er i32) body)")
       nil)
      (t
       ;; A try reads the discriminant at offset 0 of the value it propagates, so it
       ;; reaches linear memory exactly like a match does and requires the alloc effect.
       (ir-require-effect "alloc" (ir-span node) sig "try")
       ;; The flush section runs on the early return path, before the two bindings are in
       ;; scope, so its deferred instructions are checked in the enclosing scope. Their
       ;; effects join the required set N(f) of the enclosing function like any other.
       (when flush-nodes
         (ir-check-sequence flush-nodes scope labels sig))
       (let ((expr-type (and expr (ir-expr-type expr scope labels sig))))
         (if (null expr-type)
             nil
             (multiple-value-bind (kind payload error) (ir-opt-res-parts expr-type)
               (cond
                 ((null kind)
                  (ir-diag "DRG-E3003" (ir-span (or expr node))
                           :expected "an (opt T) or a (res T E) value"
                           :found expr-type
                           :message (format nil "A try operand must be an (opt T) or a (res T E) value, not ~A."
                                            expr-type)
                           :repair-hint "wrap the value in a (res/ok T E value) or an (opt/some T value) constructor")
                  nil)
                 (t (ir-check-try-body node sig kind payload error ok-binding err-binding
                                      body scope labels expr-type))))))))))

(defun ir-check-try-body (node sig kind payload error ok-binding err-binding body scope labels expr-type)
  "Check the bindings and the body of one try form whose operand has type EXPR-TYPE."
  (let* ((ret (ir-signature-ret sig)))
    (multiple-value-bind (ret-kind ret-payload ret-error) (ir-opt-res-parts ret)
      (declare (ignore ret-payload))
      (let* ((expected-error (if (eq kind :res) error "unit"))
             (enclosing-ok (cond
                             ((null ret-kind) nil)
                             ((not (eq ret-kind kind)) nil)
                             ((and (eq kind :res) (not (string= (or ret-error "") error))) nil)
                             (t t))))
        (cond
          ((null ret-kind)
           (ir-diag "DRG-E3003" (ir-span (or (first (ir-children node)) node))
                    :expected (format nil "an enclosing function that returns ~A"
                                      (if (eq kind :opt) "(opt R)" "(res R E)"))
                    :found ret
                    :message (format nil "A try form is only allowed inside a function whose return type is an ~A value, and ~A returns ~A."
                                     (if (eq kind :opt) "opt" "res")
                                     (ir-signature-name sig) ret)
                    :repair-hint (format nil "return ~A from ~A, or remove the try form"
                                         (if (eq kind :opt) "(opt R)" (format nil "(res R ~A)" error))
                                         (ir-signature-name sig)))
           nil)
          ((not enclosing-ok)
           (ir-diag "DRG-E3003" (ir-span (or (first (ir-children node)) node))
                    :expected (if (eq kind :opt)
                                  "an enclosing function that returns (opt R)"
                                  (format nil "an enclosing function that returns (res R ~A)" error))
                    :found ret
                    :message (format nil "The try propagates ~A but ~A returns ~A, whose error type differs."
                                     expr-type (ir-signature-name sig) ret)
                    :repair-hint (if (eq kind :opt)
                                     "return an (opt R) value from the enclosing function, or remove the try"
                                     (format nil "return a (res R ~A) value from the enclosing function, or remove the try"
                                             error)))
           nil)
          (t
           (multiple-value-bind (ok-name ok-type)
               (ir-check-try-binding node ok-binding "ok" payload)
             (declare (ignore ok-type))
             (multiple-value-bind (err-name err-type)
                 (ir-check-try-binding node err-binding "error" expected-error)
               (declare (ignore err-type))
               (let ((body-scope (append (when ok-name (list (cons ok-name payload)))
                                         (when err-name (list (cons err-name expected-error)))
                                         scope)))
                 (ir-check-sequence body body-scope labels sig))))))))))

;;; -------------------------------------------------------------------------------------
;;; Structured control flow
;;; -------------------------------------------------------------------------------------

(defun ir-check-br (node labels)
  "Check that the label of (br label) is an enclosing block or loop label."
  (let* ((label-node (second (ir-children node)))
         (label (ir-symbol-name label-node)))
    (cond
      ((null label)
       (ir-diag "DRG-E3006" (ir-span node)
                :expected "a branch label"
                :found (ir-describe label-node)
                :message "A branch instruction must name a label."
                :repair-hint "write (br $label) naming an enclosing block or loop")
       nil)
      ((member label labels :test #'string=) t)
      (t
       (ir-diag "DRG-E3006" (ir-span label-node)
                :expected (if labels labels '("an enclosing block or loop label"))
                :found label
                :message (format nil "The branch label ~A is not an enclosing block or loop label."
                                 label)
                :repair-hint "branch to a label declared by an enclosing block or loop")
       nil))))

(defun ir-check-br-if (node scope labels sig)
  "Check (br-if label cond). The condition must have type bool."
  (ir-check-br node labels)
  (let* ((kids (ir-children node))
         (cond-node (third kids))
         (cond-type (and cond-node (ir-atom-type cond-node scope sig))))
    (cond
      ((null cond-node)
       (ir-diag "DRG-E3002" (ir-span node)
                :expected "a label and a bool condition"
                :found "one operand"
                :message "A br-if instruction requires a label and a condition."
                :repair-hint "write (br-if $label cond)"))
      ((and cond-type (not (string= cond-type "bool")))
       (ir-diag "DRG-E3003" (ir-span cond-node)
                :expected "bool"
                :found cond-type
                :message (format nil "A br-if condition has type ~A where bool is required."
                                 cond-type)
                :repair-hint "use a bool condition")))
    nil))

(defun ir-check-labelled (node scope labels sig kind)
  "Check a (block label ...) or (loop label ...) form and return the body type."
  (let* ((kids (ir-children node))
         (label-node (second kids))
         (label (ir-symbol-name label-node))
         (body (cddr kids)))
    (cond
      ((null label)
       (ir-diag "DRG-E3006" (ir-span node)
                :expected (format nil "a ~A label" kind)
                :found (ir-describe label-node)
                :message (format nil "A ~A form must name its label." kind)
                :repair-hint (format nil "write (~A $label instr ...)" kind))
       nil)
      ((member label labels :test #'string=)
       (ir-diag "DRG-E3006" (ir-span label-node)
                :expected "a distinct label"
                :found label
                :message (format nil "The label ~A is already declared in this function." label)
                :repair-hint "rename the label")
       nil)
      (t (ir-check-sequence body scope (cons label labels) sig)))))

;;; -------------------------------------------------------------------------------------
;;; loop and recur
;;; -------------------------------------------------------------------------------------
;;;
;;; A (loop $label body ...) is the labelled Wasm loop of section 4.9 of docs/CORE_IR.md.
;;; A (loop [(var T init) ...] body ...) is the checked loop of issue #46: every binding
;;; declares its own type, and a (recur expr ...) inside body jumps back to the loop
;;; header after assigning the new values to the loop variables simultaneously.

(defun ir-loop-header-p (node)
  "True when node is the binding list of a (loop [(var T init) ...] body ...) form."
  (and node (ast-node-p node) (ir-node-list-p node)))

(defun ir-parse-loop-bindings (node scope labels sig)
  "Parse the loop header binding list of node into an ordered (name . type) alist.
   Returns (values bindings ok-p); ok-p is nil when any entry was rejected."
  (let ((result '())
        (seen '())
        (ok t))
    (dolist (entry (ir-children node))
      (let* ((kids (ir-children entry))
             (name (ir-symbol-name (first kids)))
             (type-node (second kids))
             (init-node (third kids))
             (type (and type-node (ir-type-text type-node)))
             (init-type (and init-node (ir-expr-type init-node scope labels sig))))
        (cond
          ((or (null name) (null type-node) (null init-node))
           (ir-diag "DRG-E3003" (ir-span entry)
                    :expected "a loop binding (name type init)"
                    :found (ir-describe entry)
                    :message "A loop binding must be a list of a name, a type, and an initializer."
                    :repair-hint "write each loop binding as (name type init)")
           (setf ok nil))
          ((member name seen :test #'string=)
           (ir-diag "DRG-E3001" (ir-span entry)
                    :expected "a distinct loop variable name"
                    :found name
                    :message (format nil "The loop variable ~A is declared twice." name)
                    :repair-hint "rename or remove the duplicate loop binding")
           (setf ok nil))
          ((null type)
           (ir-type-fail type-node (format nil "The type of loop variable ~A" name))
           (setf ok nil))
          (t
           (when (and init-type (not (string= init-type type)))
             (ir-diag "DRG-E3003" (ir-span init-node)
                      :expected type
                      :found init-type
                      :message (format nil "Loop variable ~A declares type ~A but is initialized with a ~A value."
                                       name type init-type)
                      :repair-hint (format nil "initialize ~A with a ~A value" name type))
             (setf ok nil))
           (push name seen)
           (push (cons name type) result)))))
    (values (nreverse result) ok)))

(defun ir-check-recur-loop (node scope labels sig)
  "Check (loop [(var T init) ...] body ...) and return its type text."
  (let* ((kids (ir-children node))
         (bindings-node (second kids))
         (body (cddr kids)))
    (multiple-value-bind (bindings ok) (ir-parse-loop-bindings bindings-node scope labels sig)
      (when (null body)
        (ir-diag "DRG-E3003" (ir-span node)
                 :expected "a loop body"
                 :found "no body"
                 :message "A loop form requires a body."
                 :repair-hint "write (loop [(x i32 0i32)] body)"))
      (when (null (ir-children bindings-node))
        (ir-diag "DRG-E3003" (ir-span bindings-node)
                 :expected "at least one loop binding"
                 :found "an empty loop header"
                 :message "A loop form requires at least one loop variable."
                 :repair-hint "write (loop [(x i32 0i32)] body)"))
      (let ((*ir-loop-context* (cons (if ok (mapcar #'cdr bindings) :error)
                                     *ir-loop-context*)))
        (ir-check-sequence body (append bindings scope) labels sig))
      "unit")))

(defun ir-check-loop (node scope labels sig)
  "Check any (loop ...) form: a labelled loop or a loop with recur bindings."
  (if (ir-loop-header-p (second (ir-children node)))
      (ir-check-recur-loop node scope labels sig)
      (ir-check-labelled node scope labels sig "loop")))

(defun ir-check-recur (node scope labels sig)
  "Check (recur expr ...) against the innermost enclosing loop header.
   A recur transfers control unconditionally, so it reports the declared return type of
   the enclosing function, exactly as an explicit return does. That way an arm holding a
   recur agrees with an arm holding the returned value."
  (let* ((args (rest (ir-children node)))
         (context (first *ir-loop-context*)))
    (cond
      ((null *ir-loop-context*)
       (ir-diag "DRG-E3006" (ir-span node)
                :expected "an enclosing loop"
                :found "a recur outside any loop"
                :message "A recur instruction must appear inside the body of a loop."
                :repair-hint "move the recur into a loop body, or bind the loop variables with let")
       nil)
      ((eq :error context) nil)
      ((/= (length args) (length context))
       (ir-diag "DRG-E3002" (ir-span node)
                :expected (format nil "~D recur arguments" (length context))
                :found (format nil "~D arguments" (length args))
                :message (format nil "A recur instruction inside this loop supplies ~D arguments but the loop declares ~D variables."
                                 (length args) (length context))
                :repair-hint (format nil "pass exactly ~D arguments to recur" (length context)))
       nil)
      (t
       (loop for arg in args
             for expected in context
             do (let ((actual (ir-expr-type arg scope labels sig)))
                  (when (and actual (not (string= actual expected)))
                    (ir-diag "DRG-E3003" (ir-span arg)
                             :expected expected
                             :found actual
                             :message (format nil "A recur argument has type ~A where ~A is required."
                                              actual expected)
                             :repair-hint (format nil "pass a ~A argument to recur" expected)))))
       (ir-signature-ret sig)))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun ir-span-file (span)
  (if span (source-span-file span) ""))

(defun ir-span-start (span)
  (if span (source-span-byte-start span) 0))

(defun ir-span-end (span)
  (if span (source-span-byte-end span) 0))

(defun ir-diagnostic-less-p (left right)
  "The deterministic diagnostic order of docs/DIAGNOSTICS.md section 1.2."
  (let* ((left-span (diagnostic-span left))
         (right-span (diagnostic-span right))
         (left-file (ir-span-file left-span))
         (right-file (ir-span-file right-span)))
    (cond
      ((not (string= left-file right-file)) (string< left-file right-file))
      ((/= (ir-span-start left-span) (ir-span-start right-span))
       (< (ir-span-start left-span) (ir-span-start right-span)))
      ((/= (ir-span-end left-span) (ir-span-end right-span))
       (< (ir-span-end left-span) (ir-span-end right-span)))
      (t (string< (diagnostic-code left) (diagnostic-code right))))))

(defun ir-sort-diagnostics (diagnostics)
  "Sort diagnostics by file, byte start, byte end, and code, keeping ties in order."
  (stable-sort (copy-list diagnostics) #'ir-diagnostic-less-p))

(defun ir-error-p (diagnostics)
  (not (null (find-if (lambda (diag) (eq :error (diagnostic-severity diag))) diagnostics))))

(defun check-ir-module (node)
  "Validate one Core IR module node. Returns (values ok-p diagnostics)."
  (let ((*ir-diagnostics* nil)
        (*ir-module-env* (make-ir-module-env))
        (*ir-loop-context* nil)
        (*ir-ownership-active-p* (ir-module-uses-ownership-p node)))
    (ir-check-module node)
    (let ((diagnostics (ir-sort-diagnostics *ir-diagnostics*)))
      (values (not (ir-error-p diagnostics)) diagnostics))))

(defun check-ir-source (source &key (file "<input>"))
  "Read and validate Core IR source text. Returns (values ok-p diagnostics)."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (let ((diagnostics '())
              (ok t))
          (dolist (node nodes)
            (multiple-value-bind (node-ok node-diagnostics) (check-ir-module node)
              (unless node-ok (setf ok nil))
              (setf diagnostics (append diagnostics node-diagnostics))))
          (values ok (ir-sort-diagnostics diagnostics))))))

;;; -------------------------------------------------------------------------------------
;;; Static data layout for views (issue #67)
;;; -------------------------------------------------------------------------------------
;;;
;;; Every string and bytes literal is interned once in the static data region of
;;; docs/ABI.md section 5. The region starts at byte 8, the first address past the null
;;; guard, and holds the payload bytes of each distinct literal followed by its eight byte
;;; fat pointer descriptor (ptr: u32, len: u32). The bump heap base is aligned up to eight
;;; bytes above the end of the region, so an arena allocation can never overwrite static
;;; data. The layout is a pure function of the distinct literal bytes in first occurrence
;;; order, so the WebAssembly and C99 backends agree on every address.

(defun ir-utf8-bytes (string)
  "The UTF-8 encoding of STRING as a simple vector of unsigned bytes."
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (flet ((push-byte (byte)
             (vector-push-extend (logand byte #xFF) buffer)))
      (loop for character across string
            for code = (char-code character)
            do (cond
                 ((< code #x80) (push-byte code))
                 ((< code #x800)
                  (push-byte (logior #xC0 (ash code -6)))
                  (push-byte (logior #x80 (logand code #x3F))))
                 ((< code #x10000)
                  (push-byte (logior #xE0 (ash code -12)))
                  (push-byte (logior #x80 (logand (ash code -6) #x3F)))
                  (push-byte (logior #x80 (logand code #x3F))))
                 (t
                  (push-byte (logior #xF0 (ash code -18)))
                  (push-byte (logior #x80 (logand (ash code -12) #x3F)))
                  (push-byte (logior #x80 (logand (ash code -6) #x3F)))
                  (push-byte (logior #x80 (logand code #x3F)))))))
    (let* ((n (length buffer))
           (result (make-array n :element-type '(unsigned-byte 8))))
      (loop for i from 0 below n do (setf (aref result i) (aref buffer i)))
      result)))

(defun ir-literal-bytes (node)
  "The byte vector of one string or bytes literal node, or nil when NODE is not one."
  (case (ast-node-kind node)
    (:string (ir-utf8-bytes (ast-node-value node)))
    (:bytes
     (let* ((items (ast-node-value node))
            (n (length items))
            (result (make-array n :element-type '(unsigned-byte 8))))
       (loop for i from 0 below n
             do (setf (aref result i) (logand (nth i items) #xFF)))
       result))
    (otherwise nil)))

(defun ir-collect-data-literals (node)
  "The distinct literal byte vectors of NODE in first occurrence order."
  (let ((seen '()))
    (labels ((walk (n)
               (cond
                 ((null n) nil)
                 ((not (ast-node-p n)) nil)
                 ((member (ast-node-kind n) '(:string :bytes))
                  (let ((bytes (ir-literal-bytes n)))
                    (unless (some (lambda (entry) (equalp entry bytes)) seen)
                      (setf seen (append seen (list bytes))))))
                 ((ir-node-list-p n)
                  (dolist (kid (ast-node-value n)) (walk kid))))))
      (walk node))
    seen))

(defun ir-data-layout (literals &optional vtables fn-table)
  "The (values entries blob heap-base vtable-offsets) of the static data layout.
   ENTRIES is a list of (bytes payload-address descriptor-address) in layout order,
   BLOB is the byte vector placed at offset 8, HEAP-BASE is the aligned bump heap base
   above the region, and VTABLE-OFFSETS is an alist of (vtable-name . byte-offset) for
   any vtables of issue #174 (nil when VTABLES is nil)."
  (let ((cursor 8)
        (entries '())
        (vtable-offsets '()))
    (dolist (bytes literals)
      (let* ((len (length bytes))
             (payload (if (> len 0) cursor 0))
             (descriptor nil))
        (when (> len 0)
          (setf cursor (+ cursor len)))
        (setf cursor (ir-align-up cursor 4))
        (setf descriptor cursor)
        (setf cursor (+ cursor 8))
        (push (list bytes payload descriptor) entries)))
    ;; Place vtable records of docs/DYN_TRAITS.md section 3.2 right after literals,
    ;; aligned to 4 bytes: (size u32) (align u32) (slot_0 u32) ... (slot_{k-1} u32).
    (when vtables
      (setf cursor (ir-align-up cursor 4))
      (dolist (vt vtables)
        (let* ((vname (first vt))
               (wrappers (sixth vt))
               (vsize (+ 8 (* 4 (length wrappers)))))
          (push (cons vname cursor) vtable-offsets)
          (setf cursor (+ cursor vsize)))))
    (setf vtable-offsets (nreverse vtable-offsets))
    (let* ((heap-base (ir-align-up cursor 8))
           (blob (make-array (- heap-base 8)
                             :element-type '(unsigned-byte 8)
                             :initial-element 0)))
      (dolist (entry entries)
        (let* ((bytes (first entry))
               (payload (second entry))
               (descriptor (third entry))
               (len (length bytes)))
          (when (> len 0)
            (loop for i from 0 below len
                  do (setf (aref blob (+ (- payload 8) i)) (aref bytes i))))
          (let ((base (- descriptor 8)))
            (loop for i from 0 below 4
                  do (setf (aref blob (+ base i))
                           (logand (ash payload (* -8 i)) #xFF))
                     (setf (aref blob (+ base 4 i))
                           (logand (ash len (* -8 i)) #xFF))))))
      (when vtables
        (flet ((write-u32 (byte-offset word)
                 (let ((idx (- byte-offset 8)))
                   (loop for i from 0 below 4
                         do (setf (aref blob (+ idx i))
                                  (logand (ash word (* -8 i)) #xFF))))))
          (dolist (vt vtables)
            (let* ((vname (first vt))
                   (size (fourth vt))
                   (align (fifth vt))
                   (wrappers (sixth vt))
                   (base (cdr (assoc vname vtable-offsets :test #'string=))))
              (write-u32 base size)
              (write-u32 (+ base 4) align)
              (loop for wname in wrappers
                    for i from 0
                    for slot = (or (cdr (assoc wname fn-table :test #'string=)) 0)
                    do (write-u32 (+ base 8 (* 4 i)) slot))))))
      (values (nreverse entries) blob heap-base vtable-offsets))))

(defun ir-data-entry-for (bytes entries)
  "The data layout entry whose payload bytes equal BYTES, or nil."
  (find bytes entries :key #'first :test #'equalp))

(defun ir-data-descriptor (node entries)
  "The descriptor address of a literal NODE in ENTRIES, or nil."
  (let* ((bytes (and node (ast-node-p node) (ir-literal-bytes node)))
         (entry (and bytes (ir-data-entry-for bytes entries))))
    (and entry (third entry))))
