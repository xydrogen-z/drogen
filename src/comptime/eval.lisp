;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Compile-time evaluation, issue #176, Stage 1.
;;;
;;; This module implements the (const-fn ...), (comptime ...), and (static-assert ...)
;;; forms of docs/COMPTIME.md over the surface AST. It runs after the deterministic
;;; monomorphization of issue #87 and before the surface to Core IR lowering, folds every
;;; evaluable (comptime ...) into a literal, removes (const-fn ...) declarations so no
;;; runtime definition is emitted, and checks module level and leading static assertions.
;;; A module that uses none of the three forms is returned unchanged, so its emitted bytes
;;; and cache key do not move.
;;;
;;; The evaluator carries one deterministic fuel budget. One unit is charged per const-fn
;;; call and per loop iteration; the default budget is *comptime-default-fuel*. Exhausting
;;; it is DRG-E7003, never a hang and never a runtime fallback.
;;;
;;; The allowed subset is the scalar subset of docs/COMPTIME.md section 3: literals, module
;;; constants, let/if/match/loop/recur/do, typed arithmetic, comparison, boolean, and
;;; conversion operators, const-fn calls, and the type constant queries. Aggregate values,
;;; aggregate folding into static data images, cross-module const-fn calls, and generic
;;; const-fn declarations are Stage 2 and are rejected with DRG-E7004 where they would
;;; otherwise be silently deferred.

;;; -------------------------------------------------------------------------------------
;;; Limits and contexts
;;; -------------------------------------------------------------------------------------

(defparameter *comptime-default-fuel* 100000
  "The fixed default compile-time fuel budget of docs/COMPTIME.md section 4.2.
   It is a constant independent of the host, the clock, and the number of modules.")

(defstruct (ct-value (:constructor %make-ct-value))
  "One compile-time value. KIND is :int, :float, :bool, :unit, :string, or :bytes."
  (type nil :type (or null string))
  (kind nil :type (or null keyword))
  (value nil))

(defstruct (ct-const-fn (:constructor %make-ct-const-fn))
  "One (const-fn ...) declaration."
  (name "" :type string)
  (params '())
  (ret nil)
  (body nil)
  (node nil)
  (span nil))

(defstruct (ct-ctx (:constructor %make-ct-ctx))
  "The state of one compile-time evaluation run."
  (fuel *comptime-default-fuel* :type integer)
  (consumed 0 :type integer)
  (diagnostics '())
  (const-fns '())
  (consts '())
  (globals '())
  (structs '())
  (arrays '())
  (enums '())
  (runtime-fns '())
  (exports '())
  (failed nil))

(defun make-ct-ctx (&key (fuel *comptime-default-fuel*))
  "Build an empty compile-time context with the budget FUEL."
  (%make-ct-ctx :fuel fuel))

;;; -------------------------------------------------------------------------------------
;;; Diagnostics
;;; -------------------------------------------------------------------------------------

(defun ct-diag (ctx code node &key expected found message repair-hint)
  "Record one compile-time diagnostic at stage comptime and return nil."
  (setf (ct-ctx-failed ctx) t)
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "comptime"
                         :span (and node (ast-node-p node) (ast-node-span node))
                         :expected expected
                         :found found
                         :message (or message "")
                         :repair-hint repair-hint)
        (ct-ctx-diagnostics ctx))
  nil)

(defun ct-fail (ctx code node &key expected found message repair-hint)
  "Record one diagnostic and return (values nil nil), the evaluator failure pair."
  (ct-diag ctx code node :expected expected :found found
           :message message :repair-hint repair-hint)
  (values nil nil))

(defun ct-burn (ctx amount node)
  "Charge AMOUNT fuel units in CTX, recording DRG-E7003 and returning nil when spent."
  (let ((next (+ (ct-ctx-consumed ctx) amount)))
    (cond
      ((> next (ct-ctx-fuel ctx))
       (ct-diag ctx "DRG-E7003" node
                :expected (format nil "at most ~D fuel units" (ct-ctx-fuel ctx))
                :found (format nil "~D fuel units" next)
                :message (format nil "Compile-time evaluation exhausted the fuel budget of ~D units."
                                (ct-ctx-fuel ctx))
                :repair-hint (format nil "raise the compile-time fuel budget above ~D or shorten the computation"
                                    (ct-ctx-fuel ctx)))
       nil)
      (t
       (setf (ct-ctx-consumed ctx) next)
       t))))

;;; -------------------------------------------------------------------------------------
;;; Small AST helpers
;;; -------------------------------------------------------------------------------------

(defun ct-head (node)
  "The symbol name of the head of list NODE, or nil."
  (and (node-list-p node) (node-symbol-name (first (node-children node)))))

(defun ct-form-p (node head)
  "True when NODE is a list headed by HEAD."
  (and (node-list-p node) (equal head (ct-head node))))

(defun ct-span (node)
  "The source span of NODE, or nil."
  (and node (ast-node-p node) (ast-node-span node)))

(defun ct-member (members head)
  "The first member of MEMBERS headed by HEAD, or nil."
  (find-if (lambda (member) (ct-form-p member head)) members))

(defun ct-contains-head-p (node head)
  "True when the subtree NODE contains a list headed by HEAD anywhere."
  (cond
    ((null node) nil)
    ((not (ast-node-p node)) nil)
    ((member (ast-node-kind node) '(:list :bracket-list) :test #'eq)
     (or (equal head (ct-head node))
         (some (lambda (child) (ct-contains-head-p child head))
               (node-children node))))
    (t nil)))

(defun ct-module-node-p (node)
  "True when NODE is a surface (module ...) form."
  (ct-form-p node "module"))

;;; -------------------------------------------------------------------------------------
;;; Literal nodes and values
;;; -------------------------------------------------------------------------------------

(defun ct-make-value (type kind value)
  "Build a ct-value of TYPE, KIND, and VALUE."
  (%make-ct-value :type type :kind kind :value value))

(defun ct-parse-int-literal (node)
  "The (values type value) of integer literal NODE, or nil."
  (when (and (ast-node-p node) (eq :int (ast-node-kind node)))
    (let ((value (getf (ast-node-value node) :value))
          (type (getf (ast-node-value node) :type)))
      (when (integerp value)
        (values type value)))))

(defun ct-parse-float-literal (node)
  "The (values type raw) of float literal NODE, or nil."
  (when (and (ast-node-p node) (eq :float (ast-node-kind node)))
    (let ((raw (getf (ast-node-value node) :raw))
          (type (getf (ast-node-value node) :type)))
      (when (stringp raw)
        (values type raw)))))

(defun ct-float-value (raw type)
  "Read the decimal text RAW as the float TYPE, a single-float for f32 and a double-float
   otherwise."
  (let ((*read-default-float-format* 'double-float))
    (let ((parsed (ignore-errors (read-from-string raw))))
      (when (realp parsed)
        (coerce parsed (if (string= type "f32") 'single-float 'double-float))))))

(defun ct-float-raw (value)
  "The canonical decimal text of a folded float VALUE.
   The text is valid under the reader's float literal grammar: digits, a decimal point,
   digits, and an optional exponent introduced by e."
  (let* ((type (ct-value-type value))
         (float (coerce (ct-value-value value)
                        (if (string= type "f32") 'single-float 'double-float)))
         (text (let ((*read-default-float-format* 'double-float))
                 (write-to-string float)))
         (lowered (string-downcase text))
         (normalized (substitute #\e #\d lowered))
         (normalized (substitute #\e #\f normalized))
         (dot (position #\. normalized))
         (e (position #\e normalized)))
    (cond
      ((null dot)
       ;; An integer valued float such as "5e0" or "5": insert a decimal point.
       (let* ((head (if e (subseq normalized 0 e) normalized))
              (tail (if e (subseq normalized e) "")))
         (concatenate 'string head ".0" tail)))
      (t normalized))))

(defun ct-literal-node (value span)
  "Build a literal AST node holding VALUE, inheriting SPAN."
  (let ((kind (ct-value-kind value))
        (type (ct-value-type value))
        (raw-value (ct-value-value value)))
    (case kind
      (:int (make-ast-node :int (list :type type :value raw-value) span))
      (:float (make-ast-node :float (list :type type :raw (ct-float-raw value)) span))
      (:bool (make-ast-node :bool raw-value span))
      (:unit (make-ast-node :unit :unit span))
      (:string (make-ast-node :string raw-value span))
      (:bytes (make-ast-node :bytes raw-value span))
      (t (error "ct-literal-node: unknown value kind ~S" kind)))))

;;; -------------------------------------------------------------------------------------
;;; Numeric helpers
;;; -------------------------------------------------------------------------------------

(defun ct-width (type)
  "The bit width of the integer or float TYPE, or nil."
  (cond
    ((member type '("i32" "u32" "f32") :test #'string=) 32)
    ((member type '("i64" "u64" "f64") :test #'string=) 64)
    (t nil)))

(defun ct-signed-p (type)
  "True when the integer TYPE is signed."
  (member type '("i32" "i64") :test #'string=))

(defun ct-float-type-p (type)
  "True when TYPE is f32 or f64."
  (member type '("f32" "f64") :test #'string=))

(defun ct-unsigned (value width)
  "The unsigned WIDTH-bit pattern of VALUE."
  (mod value (expt 2 width)))

(defun ct-wrap (value width signed)
  "Wrap VALUE to WIDTH bits, interpreting it as SIGNED or UNSIGNED."
  (let* ((bits (expt 2 width))
         (magnitude (mod value bits)))
    (if (and signed (>= magnitude (expt 2 (1- width))))
        (- magnitude bits)
        magnitude)))

(defun ct-min-signed (width)
  "The most negative value of a SIGNED WIDTH-bit integer."
  (- (expt 2 (1- width))))

(defun ct-max-signed (width)
  "The most positive value of a SIGNED WIDTH-bit integer."
  (1- (expt 2 (1- width))))

(defun ct-max-unsigned (width)
  "The most positive value of an UNSIGNED WIDTH-bit integer."
  (1- (expt 2 width)))

(defun ct-float-bad-p (value)
  "True when VALUE is a NaN or an infinity, which compile-time folding rejects."
  (and (floatp value)
       (or (not (= value value))
           (and (not (zerop value)) (= value (+ value value))))))

(defun ct-scalar-type-p (type)
  "True when TYPE is one of the v0.1 scalar types."
  (member type '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
          :test #'string=))

;;; -------------------------------------------------------------------------------------
;;; Type tables
;;; -------------------------------------------------------------------------------------

(defun ct-resolve-type-name (node)
  "The surface name text of type NODE, or nil when NODE is not a named type."
  (and node (ast-node-p node) (node-symbol-name node)))

(defun ct-define-struct (ctx member)
  "Record the fields of the (def-struct Name (field T) ...) member MEMBER."
  (let* ((kids (node-children member))
         (name (node-symbol-name (second kids)))
         (fields '()))
    (when name
      (dolist (entry (cddr kids))
        (when (node-list-p entry)
          (let ((field-name (node-symbol-name (first (node-children entry))))
                (field-type (second (node-children entry))))
            (when field-name
              (push (cons field-name field-type) fields)))))
      (setf (ct-ctx-structs ctx)
            (acons name (nreverse fields) (ct-ctx-structs ctx))))))

(defun ct-define-array (ctx member)
  "Record the (def-array Name T N) member MEMBER in the array table of CTX."
  (let* ((kids (node-children member))
         (name (node-symbol-name (second kids)))
         (element (third kids))
         (length-node (fourth kids))
         (length (and (ast-node-p length-node) (eq :int (ast-node-kind length-node))
                      (getf (ast-node-value length-node) :value))))
    (when (and name element (integerp length))
      (setf (ct-ctx-arrays ctx)
            (acons name (list name element length) (ct-ctx-arrays ctx))))))

(defun ct-define-enum (ctx member)
  "Record the (def-enum Name (Variant) (Variant T) ...) member MEMBER."
  (let* ((kids (node-children member))
         (name (node-symbol-name (second kids)))
         (variants '()))
    (when name
      (dolist (entry (cddr kids))
        (when (node-list-p entry)
          (let ((variant (node-symbol-name (first (node-children entry))))
                (payload-node (second (node-children entry))))
            (when variant
              (push (cons variant
                          (or (and payload-node (node-symbol-name payload-node)) "unit"))
                    variants)))))
      (setf (ct-ctx-enums ctx)
            (acons name (nreverse variants) (ct-ctx-enums ctx))))))

(defun ct-probe (ctx fn)
  "Call FN in CTX while suppressing any diagnostic it would record.
   Returns the value FN produced, or nil when FN failed. Used to probe constant
   initializers without turning an ordinary runtime initializer into a compile error."
  (let ((saved-diagnostics (ct-ctx-diagnostics ctx))
        (saved-failed (ct-ctx-failed ctx))
        (saved-consumed (ct-ctx-consumed ctx)))
    (unwind-protect
         (let ((value nil))
           (multiple-value-bind (result ok) (funcall fn)
             (when ok (setf value result)))
           value)
      (setf (ct-ctx-diagnostics ctx) saved-diagnostics
            (ct-ctx-failed ctx) saved-failed
            (ct-ctx-consumed ctx) saved-consumed))))

(defun ct-define-global (ctx member)
  "Record the (def-const|def-global name type value) member MEMBER.
   The initializer is remembered as a compile-time value only when it is a constant
   expression; otherwise the binding is recorded as unknown."
  (let* ((kids (node-children member))
         (name (node-symbol-name (second kids)))
         (type (ct-resolve-type-name (third kids)))
         (init (fourth kids)))
    (when (and name init)
      (let ((value (ct-probe ctx (lambda () (ct-eval ctx init '())))))
        (setf (ct-ctx-globals ctx)
              (acons name
                     (%make-ct-value :type type
                                    :kind (and value (ct-value-kind value))
                                    :value (and value (ct-value-value value)))
                     (ct-ctx-globals ctx)))
        (setf (ct-ctx-consts ctx)
              (acons name
                     (%make-ct-value :type type
                                    :kind (and value (ct-value-kind value))
                                    :value (and value (ct-value-value value)))
                     (ct-ctx-consts ctx)))))))

(defun ct-declare-const-fn (ctx node)
  "Parse and register the (const-fn ...) declaration NODE in CTX."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (params-node (third kids))
         (arrow (fourth kids))
         (ret-node (fifth kids))
         (bang (sixth kids))
         (effects-node (seventh kids))
         (tail (nthcdr 7 kids)))
    (cond
      ((or (null name) (not (ct-form-p node "const-fn")))
       (ct-diag ctx "DRG-E7004" node
                :expected "a (const-fn ...) declaration"
                :found (if name (format nil "symbol ~A" name) "a non symbol")
                :message "A const-fn declaration must start with a name."
                :repair-hint "write (const-fn name ((p i32)) -> i32 ! (pure) body)")
       nil)
      ((or (null (node-symbol-name arrow)) (not (equal "->" (node-symbol-name arrow))))
       (ct-diag ctx "DRG-E7004" node
                :expected "the signature ((p T) ...) -> R ! (pure) body"
                :found "a missing ->"
                :message "A const-fn signature requires -> before the return type."
                :repair-hint "write (const-fn name ((p i32)) -> i32 ! (pure) body)")
       nil)
      ((or (null (node-symbol-name bang)) (not (equal "!" (node-symbol-name bang))))
       (ct-diag ctx "DRG-E7004" node
                :expected "the signature ((p T) ...) -> R ! (pure) body"
                :found "a missing !"
                :message "A const-fn signature requires ! before the effect set."
                :repair-hint "write (const-fn name ((p i32)) -> i32 ! (pure) body)")
       nil)
      ((null (ct-resolve-type-name ret-node))
       (ct-diag ctx "DRG-E7004" node
                :expected "a scalar return type"
                :found (if ret-node (print-node ret-node) "no return type")
                :message "A const-fn requires a scalar return type."
                :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64")
       nil)
      ((not (and (node-list-p effects-node)
                 (= (length (node-children effects-node)) 1)
                 (equal "pure" (node-symbol-name (first (node-children effects-node))))))
       (let ((tags (when (node-list-p effects-node)
                     (mapcar #'node-symbol-name (node-children effects-node)))))
         (ct-diag ctx "DRG-E7001" node
                  :expected '("pure")
                  :found (or tags "an effect set")
                  :message (format nil "const-fn ~A must declare exactly (pure)." name)
                  :repair-hint "declare the function with the effect set (pure)"))
       nil)
      ((null tail)
       (ct-diag ctx "DRG-E7004" node
                :expected "a body expression"
                :found "no body"
                :message "A const-fn requires a body expression."
                :repair-hint "write the body after the effect set")
       nil)
      (t
       (let ((params '()))
         (dolist (entry (if (node-list-p params-node) (node-children params-node) '()))
           (let ((entry-name (and (node-list-p entry) (node-symbol-name (first (node-children entry)))))
                 (entry-type (and (node-list-p entry) (node-symbol-name (second (node-children entry))))))
             (when (and entry-name entry-type)
               (push (cons entry-name entry-type) params))))
         (let ((fn (%make-ct-const-fn :name name
                                      :params (nreverse params)
                                      :ret (node-symbol-name ret-node)
                                      :body (car (last tail))
                                      :node node
                                      :span (ct-span node))))
           (push fn (ct-ctx-const-fns ctx))
           fn))))))

(defun ct-build-tables (ctx module)
  "Fill the declaration tables and constant values of CTX from the members of MODULE."
  (let ((members (cdr (node-children module))))
    (dolist (member members)
      (let ((head (ct-head member)))
        (cond
          ((string= head "exports")
           (setf (ct-ctx-exports ctx)
                 (mapcar #'node-symbol-name
                         (remove-if-not #'node-symbol-name (cdr (node-children member))))))
          ((or (string= head "def-fn") (string= head "def-extern"))
           (let ((name (node-symbol-name (second (node-children member)))))
             (when name (push name (ct-ctx-runtime-fns ctx))))))))
    (setf (ct-ctx-runtime-fns ctx) (nreverse (ct-ctx-runtime-fns ctx)))
    ;; declarations are registered before the constant values that may call or read them
    (dolist (member members)
      (let ((head (ct-head member)))
        (cond
          ((string= head "const-fn") (ct-declare-const-fn ctx member))
          ((string= head "def-struct") (ct-define-struct ctx member))
          ((string= head "def-array") (ct-define-array ctx member))
          ((string= head "def-enum") (ct-define-enum ctx member)))))
    (dolist (member members)
      (let ((head (ct-head member)))
        (cond
          ((string= head "def-const") (ct-define-global ctx member))
          ((string= head "def-global") (ct-define-global ctx member)))))))

(defun ct-const-fn-lookup (ctx name)
  "The ct-const-fn named NAME in CTX, or nil."
  (find name (ct-ctx-const-fns ctx) :key #'ct-const-fn-name :test #'string=))

;;; -------------------------------------------------------------------------------------
;;; Values and environments
;;; -------------------------------------------------------------------------------------

(defparameter *ct-effectful-ops*
  '("global-set" "print-str" "print-i64" "print-f64" "proc-exit"
    "alloc-bytes" "arena-mark" "arena-reset" "mem-pages" "mem-grow"
    "fs-read-file" "fs-write-file" "env-argc" "env-get-arg" "env-get-var"
    "fs-open" "fs-read" "fs-write" "fs-seek" "fs-flush" "fs-close"
    "fs-stat" "fs-mkdir" "fs-readdir" "fs-rename" "fs-remove"
    "tcp-listen" "tcp-accept" "tcp-connect" "sock-read" "sock-write"
    "udp-bind" "udp-send" "udp-recv" "sock-close" "poll"
    "clock-monotonic-ns" "clock-wall-utc" "sleep-ns"
    "proc-spawn" "proc-wait" "proc-kill" "proc-close"
    "proc-stdin" "proc-stdout" "proc-stderr"
    "signal-watch" "signal-poll" "signal-unwatch"
    "atomic-i32-new" "atomic-i32-load" "atomic-i32-store" "atomic-i32-add" "atomic-i32-cas"
    "atomic-i64-new" "atomic-i64-load" "atomic-i64-store" "atomic-i64-add" "atomic-i64-cas"
    "mutex-new" "mutex-lock" "mutex-try-lock" "mutex-unlock" "mutex-close"
    "condvar-new" "condvar-wait" "condvar-wait-timeout-ns"
    "condvar-signal" "condvar-broadcast" "condvar-close"
    "thread-spawn" "thread-join" "thread-yield" "with-lock"
    "chan-new" "chan-send" "chan-try-send" "chan-recv" "chan-try-recv"
    "chan-len" "chan-close-tx" "chan-close-rx"
    "actor-spawn" "actor-self" "actor-join" "actor-stop" "actor-yield" "sched-fuel"
    "closure" "closure-call" "defer" "try" "unsafe" "return"
    "mem-load-i32" "mem-store-i32" "mem-load-i64" "mem-store-i64"
    "mem-load-u32" "mem-store-u32" "mem-load-u64" "mem-store-u64"
    "mem-load-f32" "mem-store-f32" "mem-load-f64" "mem-store-f64"
    "mem-load-i8" "mem-store-i8" "mem-load-u8" "mem-store-u8"
    "mem-load-i16" "mem-store-i16" "mem-load-u16" "mem-store-u16")
  "The effectful operations that a compile-time evaluation rejects with DRG-E7001.")

(defun ct-lookup-value (ctx env name)
  "The (values value found) of NAME in ENV, the constant table, or the global table."
  (let ((entry (assoc name env :test #'string=)))
    (cond
      (entry (values (cdr entry) t))
      ((assoc name (ct-ctx-consts ctx) :test #'string=)
       (values (cdr (assoc name (ct-ctx-consts ctx) :test #'string=)) t))
      ((assoc name (ct-ctx-globals ctx) :test #'string=)
       (values (cdr (assoc name (ct-ctx-globals ctx) :test #'string=)) t))
      (t (values nil nil)))))

(defun ct-known-value-p (value)
  "True when VALUE is a known compile-time value."
  (and value (ct-value-kind value) t))

(defun ct-bind (env name value)
  "Extend ENV with NAME bound to VALUE."
  (cons (cons name value) env))

(defun ct-binding-pairs (bindings-node)
  "The ((name . init) ...) pairs of a let or loop binding list BINDINGS-NODE."
  (let ((pairs '()))
    (dolist (binding (if (node-list-p bindings-node) (node-children bindings-node) '()))
      (let ((name (and (node-list-p binding) (node-symbol-name (first (node-children binding)))))
            (init (and (node-list-p binding) (third (node-children binding)))))
        (when (and name init)
          (push (cons name init) pairs))))
    (nreverse pairs)))

;;; -------------------------------------------------------------------------------------
;;; Evaluation
;;; -------------------------------------------------------------------------------------

(defun ct-eval (ctx expr env)
  "Evaluate EXPR in ENV, returning (values ct-value ok)."
  (cond
    ((not (ast-node-p expr))
     (ct-fail ctx "DRG-E7004" nil :expected "an expression" :found "not an expression"
              :message "Compile-time evaluation expected an expression."
              :repair-hint "write the expression in the surface syntax"))
    ((eq (ast-node-kind expr) :int)
     (multiple-value-bind (type value) (ct-parse-int-literal expr)
       (if value (values (ct-make-value type :int value) t)
           (ct-fail ctx "DRG-E7004" expr :expected "an integer literal"
                    :found "an integer literal without a usable value"))))
    ((eq (ast-node-kind expr) :float)
     (multiple-value-bind (type raw) (ct-parse-float-literal expr)
       (if raw
           (let ((value (ct-float-value raw type)))
             (if (or (null value) (ct-float-bad-p value))
                 (ct-fail ctx "DRG-E7004" expr :expected "a finite float"
                          :found raw :message "A compile-time float literal is NaN or infinite."
                          :repair-hint "write a finite float literal")
                 (values (ct-make-value type :float value) t)))
           (ct-fail ctx "DRG-E7004" expr :expected "a float literal" :found "a non literal"))))
    ((eq (ast-node-kind expr) :bool)
     (values (ct-make-value "bool" :bool (ast-node-value expr)) t))
    ((eq (ast-node-kind expr) :unit)
     (values (ct-make-value "unit" :unit :unit) t))
    ((eq (ast-node-kind expr) :string)
     (values (ct-make-value "str" :string (ast-node-value expr)) t))
    ((eq (ast-node-kind expr) :bytes)
     (values (ct-make-value "bytes" :bytes (ast-node-value expr)) t))
    ((eq (ast-node-kind expr) :symbol)
     (ct-eval-symbol ctx expr env))
    ((eq (ast-node-kind expr) :list)
     (ct-eval-list ctx expr env))
    (t (ct-fail ctx "DRG-E7004" expr :expected "a compile-time expression"
                :found (print-node expr)
                :message "This expression is not in the compile-time evaluation subset."
                :repair-hint "use literals, let/if/match/loop/do, typed operators, or const-fn calls"))))

(defun ct-eval-symbol (ctx node env)
  "Evaluate the symbol NODE in ENV."
  (let ((name (node-symbol-name node)))
    (cond
      ((null name)
       (ct-fail ctx "DRG-E7004" node :expected "a symbol" :found "a non symbol"
                :message "A compile-time symbol must have a name."
                :repair-hint "write a plain lower case name"))
      (t
       (multiple-value-bind (value found) (ct-lookup-value ctx env name)
         (cond
           (found (values value t))
           ((ct-const-fn-lookup ctx name)
            (ct-fail ctx "DRG-E7004" node
                     :expected "a value" :found (format nil "the function ~A" name)
                     :message (format nil "~A names a const-fn, which is callable but not a value." name)
                     :repair-hint "call it with arguments or bind the result with let"))
           ((member name (ct-ctx-runtime-fns ctx) :test #'string=)
            (ct-fail ctx "DRG-E7001" node
                     :expected "a compile-time constant" :found (format nil "the runtime function ~A" name)
                     :message (format nil "Runtime function ~A has no compile-time value." name)
                     :repair-hint "move the reference into runtime code or use a constant"))
           (t
            (ct-fail ctx "DRG-E7004" node
                     :expected "a parameter, a let binding, or a module constant"
                     :found name
                     :message (format nil "Symbol ~A has no compile-time binding." name)
                     :repair-hint "bind it with let, define it with def-const, or pass it as a const-fn argument"))))))))

(defun ct-eval-list (ctx node env)
  "Evaluate the list NODE in ENV."
  (let ((head (ct-head node)))
    (cond
      ((null head)
       (ct-fail ctx "DRG-E7004" node :expected "a form headed by a symbol"
                :found "a list without a symbol head"
                :message "A compile-time form must be headed by a symbol."
                :repair-hint "write the head as a lower case symbol"))
      ((string= head "comptime")
       (ct-eval-comptime ctx node env))
      ((string= head "let")
       (ct-eval-let ctx node env))
      ((string= head "if")
       (ct-eval-if ctx node env))
      ((string= head "match")
       (ct-eval-match ctx node env))
      ((string= head "loop")
       (ct-eval-loop ctx node env))
      ((string= head "do")
       (ct-eval-do ctx node env))
      ((string= head "recur")
       (ct-fail ctx "DRG-E7004" node
                :expected "a loop body" :found "a recur outside a loop tail"
                :message "recur is only legal in tail position inside a loop."
                :repair-hint "move the recur into the body of a loop"))
      ((string= head "static-assert")
       (ct-fail ctx "DRG-E7004" node
                :expected "a leading static-assert in a declaration body"
                :found "a static-assert in expression position"
                :message "static-assert is not an expression and must be leading."
                :repair-hint "move the assertion to the leading position of the body"))
      ((ct-const-fn-lookup ctx head)
       (ct-call-const-fn ctx node env))
      ((member head (ct-ctx-runtime-fns ctx) :test #'string=)
       (ct-fail ctx "DRG-E7001" node
                :expected "a compile-time constant" :found (format nil "the runtime call ~A" head)
                :message (format nil "Call to runtime function ~A from compile-time evaluation is not allowed." head)
                :repair-hint "move the call into runtime code or replace it with a constant"))
      ((member head *ct-effectful-ops* :test #'string=)
       (ct-fail ctx "DRG-E7001" node
                :expected '("pure") :found head
                :message (format nil "The operation ~A is not a pure compile-time operation." head)
                :repair-hint "remove the effectful operation or move it to runtime code"))
      ((ct-operator-p head)
       (ct-eval-operator ctx node env))
      ((ct-query-p head)
       (ct-eval-query ctx node env))
      (t
       (ct-fail ctx "DRG-E7004" node
                :expected "a const-fn call, an operator, or a type query"
                :found (format nil "the call ~A" head)
                :message (format nil "Cannot evaluate the call to ~A at compile time." head)
                :repair-hint "call a const-fn of this module, use a typed operator, or define the name with def-const")))))

(defun ct-eval-comptime (ctx node env)
  "Evaluate the operand of the (comptime ...) form NODE."
  (let ((operand (second (node-children node))))
    (if (null operand)
        (ct-fail ctx "DRG-E7004" node :expected "(comptime expr)"
                 :found "no operand"
                 :message "A comptime form requires exactly one operand."
                 :repair-hint "write (comptime expr)")
        (ct-eval ctx operand env))))

(defun ct-eval-let (ctx node env)
  "Evaluate the (let [(name type init) ...] body) form NODE."
  (let* ((kids (node-children node))
         (bindings-node (second kids))
         (body (third kids))
         (bindings (ct-binding-pairs bindings-node))
         (env env))
    (cond
      ((null body)
       (ct-fail ctx "DRG-E7004" node :expected "(let binding-list body)"
                :found "no body" :message "A let form requires a body."
                :repair-hint "write the body after the binding list"))
      ((> (length kids) 3)
       (ct-fail ctx "DRG-E7004" node :expected "(let binding-list body)"
                :found "more than one body form"
                :message "A let form takes one body expression."
                :repair-hint "wrap the extra forms in a do"))
      (t
       (dolist (binding bindings)
         (multiple-value-bind (value ok) (ct-eval ctx (cdr binding) env)
           (if (or (not ok) (not (ct-known-value-p value)))
               (return-from ct-eval-let (values nil nil))
               (setf env (ct-bind env (car binding) value)))))
       (ct-eval ctx body env)))))

(defun ct-eval-if (ctx node env)
  "Evaluate the (if cond then else) form NODE."
  (let* ((kids (node-children node))
         (cond-node (second kids))
         (then-node (third kids))
         (else-node (fourth kids)))
    (cond
      ((or (null cond-node) (null then-node) (null else-node))
       (ct-fail ctx "DRG-E7004" node :expected "(if cond then else)"
                :found "an incomplete if"
                :message "An if form requires a condition and both branches."
                :repair-hint "write (if cond then else)"))
      (t
       (multiple-value-bind (condition ok) (ct-eval ctx cond-node env)
         (cond
           ((or (not ok) (null condition)) (values nil nil))
           ((not (eq (ct-value-kind condition) :bool))
            (ct-fail ctx "DRG-E7004" node :expected "bool"
                     :found (or (ct-value-type condition) "no type")
                     :message "An if condition must have type bool."
                     :repair-hint "use a comparison or a bool literal"))
           (t (ct-eval ctx (if (ct-value-value condition) then-node else-node) env))))))))

(defun ct-eval-do (ctx node env)
  "Evaluate the (do e1 ... en) form NODE, returning the value of the last form."
  (let ((expressions (rest (node-children node))))
    (cond
      ((null expressions)
       (ct-fail ctx "DRG-E7004" node :expected "(do expr ...)"
                :found "no expressions" :message "A do form requires at least one expression."
                :repair-hint "write the expression the do should evaluate"))
      (t
       (let ((value nil))
         (dolist (expression expressions)
           (multiple-value-bind (result ok) (ct-eval ctx expression env)
             (if (or (not ok) (null result))
                 (return-from ct-eval-do (values nil nil))
                 (setf value result))))
         (values value t))))))

;;; -------------------------------------------------------------------------------------
;;; Literal match
;;; -------------------------------------------------------------------------------------

(defun ct-match-arm-parts (arm)
  "The (values pattern guard body) of one literal match arm ARM."
  (let* ((kids (node-children arm))
         (count (length kids))
         (pattern (first kids))
         (second-node (second kids)))
    (cond
      ((null pattern) (values nil nil nil))
      ((= count 2)
       (if (ct-form-p second-node "when")
           (values pattern second-node nil)
           (values pattern nil second-node)))
      ((= count 3)
       (if (ct-form-p second-node "when")
           (values pattern second-node (third kids))
           (values pattern nil (third kids))))
      ((= count 4)
       (if (ct-form-p (third kids) "when")
           (values pattern (third kids) (fourth kids))
           (values pattern nil (fourth kids))))
      (t (values pattern nil nil)))))

(defun ct-pattern-matches (ctx pattern value env)
  "The (values matched-p new-env) of PATTERN against VALUE in ENV."
  (let ((name (and (ast-node-p pattern) (node-symbol-name pattern))))
    (cond
      ((null pattern) (values nil nil))
      ((string= (or name "") "_") (values t env))
      (name (values t (ct-bind env name value)))
      ((ast-node-p pattern)
       (cond
         ((member (ast-node-kind pattern) '(:int :float :bool) :test #'eq)
          (multiple-value-bind (pattern-value ok) (ct-eval ctx pattern env)
            (if (and ok pattern-value (ct-value-eq pattern-value value))
                (values t env)
                (values nil nil))))
         (t
          (ct-diag ctx "DRG-E7004" pattern
                   :expected "a wildcard, a binding, or a literal pattern"
                   :found (print-node pattern)
                   :message "Aggregate and enum patterns are deferred to Stage 2."
                   :repair-hint "use _, a binding, or a literal pattern in Stage 1")
          (values nil nil))))
      (t (values nil nil)))))

(defun ct-value-eq (a b)
  "True when the compile-time values A and B are equal and of the same type."
  (and a b
       (equal (ct-value-type a) (ct-value-type b))
       (eq (ct-value-kind a) (ct-value-kind b))
       (cond
         ((eq (ct-value-kind a) :float)
          (= (ct-value-value a) (ct-value-value b)))
         (t (equal (ct-value-value a) (ct-value-value b))))))

(defun ct-match-arm-body (ctx node env)
  "The (values body arm-env ok) of the first matching arm of the literal match NODE."
  (let* ((kids (node-children node))
         (scrutinee-node (second kids))
         (arms (cddr kids)))
    (multiple-value-bind (scrutinee ok) (ct-eval ctx scrutinee-node env)
      (if (or (not ok) (null scrutinee))
          (values nil nil nil)
          (progn
            (dolist (arm arms)
              (multiple-value-bind (pattern guard body) (ct-match-arm-parts arm)
                (when pattern
                  (multiple-value-bind (matches binding-env)
                      (ct-pattern-matches ctx pattern scrutinee env)
                    (when matches
                      (let ((guard-ok t))
                        (when guard
                          (let ((guard-expr (second (node-children guard))))
                            (multiple-value-bind (gvalue gok) (ct-eval ctx guard-expr binding-env)
                              (if (and gok gvalue (eq (ct-value-kind gvalue) :bool)
                                       (ct-value-value gvalue))
                                  (setf guard-ok t)
                                  (setf guard-ok nil)))))
                        (when (and guard-ok body)
                          (return-from ct-match-arm-body (values body binding-env t)))))))))
            (values nil nil nil))))))

(defun ct-eval-match (ctx node env)
  "Evaluate the literal (match scrutinee arm ...) form NODE."
  (let* ((kids (node-children node))
         (scrutinee-node (second kids))
         (arms (cddr kids)))
    (cond
      ((or (null scrutinee-node) (null arms))
       (ct-fail ctx "DRG-E7004" node :expected "(match expr arm ...)"
                :found "an incomplete match" :message "A match needs a scrutinee and at least one arm."
                :repair-hint "write (match expr (pattern body) ...)"))
      (t
       (multiple-value-bind (body arm-env ok) (ct-match-arm-body ctx node env)
         (if (or (not ok) (null body))
             (ct-fail ctx "DRG-E7004" node
                      :expected "a match arm that covers the scrutinee"
                      :found "no matching arm"
                      :message "Compile-time evaluation found no matching match arm."
                      :repair-hint "add a wildcard arm or cover every value")
             (ct-eval ctx body arm-env)))))))

;;; -------------------------------------------------------------------------------------
;;; Loops and tail position
;;; -------------------------------------------------------------------------------------

(defun ct-loop-parts (node)
  "The (values bindings invariants body) of the loop NODE."
  (let* ((kids (node-children node))
         (bindings-node (second kids))
         (rest-kids (cddr kids))
         (invariants '())
         (body nil))
    (dolist (form rest-kids)
      (cond
        ((ct-form-p form "invariant")
         (push (second (node-children form)) invariants))
        ((null body) (setf body form))))
    (values (ct-binding-pairs bindings-node) (nreverse invariants) body)))

(defun ct-invariant-fail (ctx invariant)
  "Validate one loop invariant value node INVARIANT in CTX."
  (multiple-value-bind (value ok) (ct-eval ctx invariant '())
    (declare (ignore value ok))
    t))

(defun ct-eval-loop (ctx node env)
  "Evaluate the (loop [(name type init) ...] body) form NODE."
  (let* ((kids (node-children node))
         (bindings-node (second kids))
         (invariants '())
         (body nil))
    (dolist (form (cddr kids))
      (cond
        ((ct-form-p form "invariant")
         (push (second (node-children form)) invariants))
        ((null body) (setf body form))))
    (setf invariants (nreverse invariants))
    (let ((bindings (ct-binding-pairs bindings-node)))
      (cond
        ((null body)
         (ct-fail ctx "DRG-E7004" node :expected "(loop binding-list body)"
                  :found "no body" :message "A loop form requires a body expression."
                  :repair-hint "write the body after the binding list"))
        (t
         (let ((outer-env env)
               (loop-names (mapcar #'car bindings))
               (loop-vals '())
               (ok t))
           (dolist (binding bindings)
             (multiple-value-bind (value vok) (ct-eval ctx (cdr binding) outer-env)
               (if (or (not vok) (null value))
                   (setf ok nil)
                   (push value loop-vals))))
           (if (not ok)
               (values nil nil)
               (progn
                 (setf loop-vals (nreverse loop-vals))
                 (loop
                   (unless (ct-burn ctx 1 node)
                     (return (values nil nil)))
                   (let ((iter-env (append (mapcar #'cons loop-names loop-vals) outer-env)))
                     (dolist (invariant invariants)
                       (multiple-value-bind (value vok) (ct-eval ctx invariant iter-env)
                         (cond
                           ((or (not vok) (null value))
                            (return-from ct-eval-loop (values nil nil)))
                           ((not (eq (ct-value-kind value) :bool))
                            (ct-fail ctx "DRG-E7004" invariant :expected "bool"
                                     :found (or (ct-value-type value) "no type")
                                     :message "A loop invariant must have type bool."
                                     :repair-hint "write a bool invariant")
                            (return-from ct-eval-loop (values nil nil)))
                           ((not (ct-value-value value))
                            (ct-fail ctx "DRG-E7004" invariant
                                     :expected "#t" :found "#f"
                                     :message "A loop invariant is false during compile-time evaluation."
                                     :repair-hint "correct the invariant or the loop")
                            (return-from ct-eval-loop (values nil nil))))))
                     (multiple-value-bind (value new-vals recur-p)
                         (ct-eval-tail ctx body iter-env loop-names)
                       (cond
                         (recur-p (setf loop-vals new-vals))
                         ((null value) (return (values nil nil)))
                         (t (return (values value t)))))))))))))))

(defun ct-eval-tail (ctx expr env recur-names)
  "Evaluate EXPR in tail position. Returns (values value new-vals recur-p)."
  (let ((head (and (ast-node-p expr) (eq :list (ast-node-kind expr)) (ct-head expr))))
    (cond
      ((and head (string= head "recur"))
       (let ((args (rest (node-children expr))))
         (cond
           ((/= (length args) (length recur-names))
            (ct-fail ctx "DRG-E7004" expr
                     :expected (format nil "~D argument(s)" (length recur-names))
                     :found (format nil "~D argument(s)" (length args))
                     :message "A recur must pass one value per loop binding."
                     :repair-hint "pass one new value for every loop binding")
            (values nil nil nil))
           (t
            (let ((new-vals '()) (ok t))
              (dolist (arg args)
                (multiple-value-bind (value vok) (ct-eval ctx arg env)
                  (if (or (not vok) (null value))
                      (setf ok nil)
                      (push value new-vals))))
              (if ok (values nil (nreverse new-vals) t) (values nil nil nil)))))))
      ((and head (string= head "let"))
       (let* ((bindings (ct-binding-pairs (second (node-children expr))))
              (body (third (node-children expr)))
              (env env))
         (if (null body)
             (progn (ct-fail ctx "DRG-E7004" expr :expected "(let binding-list body)"
                             :found "no body" :message "A let form requires a body.")
                    (values nil nil nil))
             (progn
               (dolist (binding bindings)
                 (multiple-value-bind (value vok) (ct-eval ctx (cdr binding) env)
                   (if (or (not vok) (null value))
                       (return-from ct-eval-tail (values nil nil nil))
                       (setf env (ct-bind env (car binding) value)))))
               (ct-eval-tail ctx body env recur-names)))))
      ((and head (string= head "if"))
       (let ((cond-node (second (node-children expr)))
             (then-node (third (node-children expr)))
             (else-node (fourth (node-children expr))))
         (if (or (null cond-node) (null then-node) (null else-node))
             (progn (ct-fail ctx "DRG-E7004" expr :expected "(if cond then else)"
                             :found "an incomplete if"
                             :message "An if form requires a condition and both branches.")
                    (values nil nil nil))
             (multiple-value-bind (condition cok) (ct-eval ctx cond-node env)
               (cond
                 ((or (not cok) (null condition)) (values nil nil nil))
                 ((not (eq (ct-value-kind condition) :bool))
                  (ct-fail ctx "DRG-E7004" expr :expected "bool" :found "non bool condition"
                           :message "An if condition must have type bool.")
                  (values nil nil nil))
                 (t (ct-eval-tail ctx (if (ct-value-value condition) then-node else-node)
                                  env recur-names)))))))
      ((and head (string= head "do"))
       (let ((expressions (rest (node-children expr))))
         (if (null expressions)
             (progn (ct-fail ctx "DRG-E7004" expr :expected "(do expr ...)"
                             :found "no expressions" :message "A do form requires an expression.")
                    (values nil nil nil))
             (progn
               (dolist (expression (butlast expressions))
                 (multiple-value-bind (value vok) (ct-eval ctx expression env)
                   (if (or (not vok) (null value))
                       (return-from ct-eval-tail (values nil nil nil)))))
               (ct-eval-tail ctx (car (last expressions)) env recur-names)))))
      ((and head (string= head "match"))
       (multiple-value-bind (body arm-env mok) (ct-match-arm-body ctx expr env)
         (if (or (not mok) (null body))
             (progn (ct-fail ctx "DRG-E7004" expr
                             :expected "a match arm that covers the scrutinee"
                             :found "no matching arm"
                             :message "Compile-time evaluation found no matching match arm.")
                    (values nil nil nil))
             (ct-eval-tail ctx body arm-env recur-names))))
      ((and head (string= head "loop"))
       (multiple-value-bind (value ok) (ct-eval-loop ctx expr env)
         (if ok (values value nil nil) (values nil nil nil))))
      (t
       (multiple-value-bind (value ok) (ct-eval ctx expr env)
         (if ok (values value nil nil) (values nil nil nil)))))))

;;; -------------------------------------------------------------------------------------
;;; Operators
;;; -------------------------------------------------------------------------------------

(defun ct-split-opcode (opcode)
  "The (values prefix operation) of a typed opcode such as i32.add."
  (let ((dot (and (stringp opcode) (position #\. opcode))))
    (if (null dot)
        (values nil nil)
        (values (subseq opcode 0 dot) (subseq opcode (1+ dot))))))

(defun ct-operator-p (head)
  "True when HEAD is a typed opcode spelling such as i32.add or bool.not."
  (multiple-value-bind (prefix operation) (ct-split-opcode head)
    (and prefix (plusp (length operation))
         (member prefix '("i32" "i64" "u32" "u64" "f32" "f64" "bool") :test #'string=)
         t)))

(defun ct-query-p (head)
  "True when HEAD is one of the type constant queries."
  (member head '("struct-size" "array-size" "array-len" "enum-size" "enum-tag")
          :test #'string=))

(defun ct-eval-operator (ctx node env)
  "Evaluate the typed operator or conversion NODE."
  (let* ((kids (node-children node))
         (head (ct-head node))
         (arg-nodes (rest kids)))
    (cond
      ((null head)
       (ct-fail ctx "DRG-E7004" node :expected "an operator" :found "no head"))
      ((null arg-nodes)
       (ct-fail ctx "DRG-E7004" node :expected "an operator operand" :found head))
      (t
       (let ((conversion (assoc head *ir-conversion-ops* :test #'string=)))
         (if conversion
             (if (/= (length arg-nodes) 1)
                 (ct-fail ctx "DRG-E7004" node :expected "one operand"
                          :found (format nil "~D operand(s)" (length arg-nodes))
                          :message "A conversion takes exactly one operand."
                          :repair-hint "write (source.to-destination operand)")
                 (multiple-value-bind (value ok) (ct-eval ctx (first arg-nodes) env)
                   (if (or (not ok) (null value))
                       (values nil nil)
                       (ct-eval-conversion ctx node value head))))
             (multiple-value-bind (prefix operation) (ct-split-opcode head)
               (ct-eval-operator-typed ctx node prefix operation arg-nodes env))))))))

(defun ct-eval-operator-typed (ctx node prefix operation arg-nodes env)
  "Evaluate the typed operator PREFIX.OPERATION with ARG-NODES in ENV."
  (let ((args '()) (ok t))
    (dolist (arg arg-nodes)
      (multiple-value-bind (value vok) (ct-eval ctx arg env)
        (if (or (not vok) (null value))
            (setf ok nil)
            (push value args))))
    (if (not ok)
        (values nil nil)
        (progn
          (setf args (nreverse args))
          (cond
            ((member prefix '("i32" "i64" "u32" "u64") :test #'string=)
             (cond
               ((member operation '("eqz" "clz" "ctz") :test #'string=)
                (if (/= (length args) 1)
                    (ct-fail ctx "DRG-E7004" node :expected "one operand" :found "another count"
                             :message "An integer unary operator takes one operand.")
                    (ct-eval-integer-unary ctx node prefix operation (first args))))
               (t
                (if (/= (length args) 2)
                    (ct-fail ctx "DRG-E7004" node :expected "two operands" :found "another count"
                             :message "An integer binary operator takes two operands.")
                    (ct-eval-integer-binary ctx node prefix operation args)))))
            ((member prefix '("f32" "f64") :test #'string=)
             (cond
               ((member operation '("neg" "abs") :test #'string=)
                (if (/= (length args) 1)
                    (ct-fail ctx "DRG-E7004" node :expected "one operand" :found "another count"
                             :message "A float unary operator takes one operand.")
                    (ct-eval-float-unary ctx node prefix operation (first args))))
               (t
                (if (/= (length args) 2)
                    (ct-fail ctx "DRG-E7004" node :expected "two operands" :found "another count"
                             :message "A float binary operator takes two operands.")
                    (ct-eval-float-binary ctx node prefix operation args)))))
            ((string= prefix "bool")
             (cond
               ((member operation '("and" "or" "xor" "eq" "ne") :test #'string=)
                (if (/= (length args) 2)
                    (ct-fail ctx "DRG-E7004" node :expected "two operands" :found "another count"
                             :message "A bool binary operator takes two operands.")
                    (ct-eval-bool-binary ctx node operation args)))
               ((string= operation "not")
                (if (/= (length args) 1)
                    (ct-fail ctx "DRG-E7004" node :expected "one operand" :found "another count"
                             :message "A bool unary operator takes one operand.")
                    (ct-eval-bool-unary ctx node (first args))))
               (t (ct-fail ctx "DRG-E7004" node :expected "a bool operator" :found operation
                           :message "Unknown bool operator."))))
            (t (ct-fail ctx "DRG-E7004" node :expected "a typed operator" :found operation
                        :message "Unknown typed operator.")))))))

(defun ct-eval-integer-binary (ctx node type operation args)
  "Evaluate an integer binary OPERATION over TYPED ARGS."
  (let* ((width (ct-width type))
         (signed (ct-signed-p type))
         (a (ct-value-value (first args)))
         (b (ct-value-value (second args))))
    (labels ((fail (found message hint)
               (ct-fail ctx "DRG-E7004" node :expected type :found found
                        :message message :repair-hint hint))
             (ua () (ct-unsigned a width))
             (ub () (ct-unsigned b width))
             (mk (x) (ct-make-value type :int (ct-wrap x width signed)))
             (mb (x) (ct-make-value "bool" :bool x))
             (unsigned-op-p ()
               (cond
                 ((member operation '("div-u" "rem-u" "shr-u" "lt-u" "le-u" "gt-u" "ge-u")
                          :test #'string=) t)
                 ((member operation '("div-s" "rem-s" "shr-s" "lt-s" "le-s" "gt-s" "ge-s")
                          :test #'string=) nil)
                 (t (not signed))))
             (div-op-p ()
               (member operation '("div" "div-s" "div-u" "rem" "rem-s" "rem-u") :test #'string=)))
      (cond
        ((member operation '("add" "sub" "mul") :test #'string=)
         (values (mk (cond ((string= operation "add") (+ a b))
                           ((string= operation "sub") (- a b))
                           (t (* a b))))
                 t))
        ((member operation '("and" "or" "xor") :test #'string=)
         (values (mk (cond ((string= operation "and") (logand (ua) (ub)))
                           ((string= operation "or") (logior (ua) (ub)))
                           (t (logxor (ua) (ub)))))
                 t))
        ((member operation '("shl" "shr" "shr-s" "shr-u") :test #'string=)
         (cond
           ((or (< b 0) (>= b width))
            (fail (format nil "~D" b)
                  "A shift count outside 0 <= count < width is not a compile-time constant."
                  "write a shift count in range"))
           ((string= operation "shl")
            (values (mk (ash (ua) b)) t))
           ((or (string= operation "shr-u") (and (string= operation "shr") (not signed)))
            (values (mk (ash (ua) (- b))) t))
           (t
            (values (mk (ash a (- b))) t))))
        ((div-op-p)
         (cond
           ((= b 0)
            (fail "0" "Division or remainder by zero is not a compile-time constant."
                  "write a nonzero divisor"))
           ((and (not (unsigned-op-p))
                 (= a (ct-min-signed width)) (= b -1))
            (fail "minimum / -1"
                  "Signed minimum divided by minus one is not a compile-time constant."
                  "use a different divisor or a widening conversion"))
           (t
            (let* ((x (if (unsigned-op-p) (ua) a))
                   (y (if (unsigned-op-p) (ub) b))
                   (result (if (member operation '("div" "div-s" "div-u") :test #'string=)
                               (truncate x y)
                               (rem x y))))
              (values (mk result) t)))))
        ((member operation '("eq" "ne" "lt" "gt" "le" "ge"
                             "lt-s" "le-s" "gt-s" "ge-s" "lt-u" "le-u" "gt-u" "ge-u")
                 :test #'string=)
         (let* ((x (if (unsigned-op-p) (ua) a))
                (y (if (unsigned-op-p) (ub) b))
                (result (cond
                          ((string= operation "eq") (= a b))
                          ((string= operation "ne") (/= a b))
                          ((member operation '("lt" "lt-s" "lt-u") :test #'string=) (< x y))
                          ((member operation '("le" "le-s" "le-u") :test #'string=) (<= x y))
                          ((member operation '("gt" "gt-s" "gt-u") :test #'string=) (> x y))
                          (t (>= x y)))))
           (values (mb result) t)))
        (t (fail operation "Unknown integer operator."
                 "use an operator of the docs/SPEC.md section 4.5 table"))))))

(defun ct-eval-integer-unary (ctx node type operation arg)
  "Evaluate the integer unary OPERATION over the ct-value ARG."
  (let* ((width (ct-width type))
         (signed (ct-signed-p type))
         (value (ct-value-value arg))
         (u (ct-unsigned value width)))
    (cond
      ((string= operation "eqz")
       (values (ct-make-value "bool" :bool (= value 0)) t))
      ((string= operation "clz")
       (let ((count (if (zerop u)
                        width
                        (loop for shift from (1- width) downto 0
                              when (logbitp shift u) return (- width 1 shift)))))
         (values (ct-make-value type :int (ct-wrap count width signed)) t)))
      ((string= operation "ctz")
       (let ((count (if (zerop u)
                        width
                        (loop for shift from 0 below width
                              when (logbitp shift u) return shift))))
         (values (ct-make-value type :int (ct-wrap count width signed)) t)))
      (t (ct-fail ctx "DRG-E7004" node :expected "eqz, clz, or ctz" :found operation
                  :message "Unknown integer unary operator."
                  :repair-hint "use eqz, clz, or ctz")))))

(defun ct-eval-float-binary (ctx node type operation args)
  "Evaluate a float binary OPERATION over ARGS in TYPE."
  (let* ((float-type (if (string= type "f32") 'single-float 'double-float))
         (a (coerce (ct-value-value (first args)) float-type))
         (b (coerce (ct-value-value (second args)) float-type))
         (is-comparison (member operation '("eq" "ne" "lt" "gt" "le" "ge") :test #'string=)))
    (cond
      ((not (member operation '("add" "sub" "mul" "div" "eq" "ne" "lt" "gt" "le" "ge")
                     :test #'string=))
       (ct-fail ctx "DRG-E7004" node :expected "a float operator" :found operation
                :message "Unknown float operator."))
      (is-comparison
       (values (ct-make-value "bool" :bool
                              (cond
                                ((string= operation "eq") (= a b))
                                ((string= operation "ne") (/= a b))
                                ((string= operation "lt") (< a b))
                                ((string= operation "gt") (> a b))
                                ((string= operation "le") (<= a b))
                                (t (>= a b))))
               t))
      (t
       (let ((result (cond ((string= operation "add") (+ a b))
                           ((string= operation "sub") (- a b))
                           ((string= operation "mul") (* a b))
                           (t (/ a b)))))
         (if (ct-float-bad-p result)
             (ct-fail ctx "DRG-E7004" node :expected "a finite float" :found (format nil "~A" result)
                      :message "A floating point operation produced NaN or infinity."
                      :repair-hint "use a finite result or a widening conversion")
             (values (ct-make-value type :float (coerce result float-type)) t)))))))

(defun ct-eval-float-unary (ctx node type operation arg)
  "Evaluate the float unary OPERATION over ARG in TYPE."
  (let* ((float-type (if (string= type "f32") 'single-float 'double-float))
         (value (coerce (ct-value-value arg) float-type)))
    (cond
      ((not (member operation '("neg" "abs") :test #'string=))
       (ct-fail ctx "DRG-E7004" node :expected "neg or abs" :found operation
                :message "Unknown float unary operator."))
      (t
       (let ((result (if (string= operation "neg") (- value) (abs value))))
         (if (ct-float-bad-p result)
             (ct-fail ctx "DRG-E7004" node :expected "a finite float" :found (format nil "~A" result)
                      :message "A floating point operation produced NaN or infinity."
                      :repair-hint "use a finite result")
             (values (ct-make-value type :float (coerce result float-type)) t)))))))

(defun ct-eval-bool-binary (ctx node operation args)
  "Evaluate a bool binary OPERATION over ARGS."
  (let ((first-value (first args))
        (second-value (second args)))
    (if (or (not (eq (ct-value-kind first-value) :bool))
            (not (eq (ct-value-kind second-value) :bool)))
        (ct-fail ctx "DRG-E7004" node :expected "bool" :found "non bool operand"
                 :message "A bool operator requires bool operands."
                 :repair-hint "use bool operands")
        (let ((a (ct-value-value first-value))
              (b (ct-value-value second-value)))
          (values (ct-make-value "bool" :bool
                                 (cond
                                   ((string= operation "and") (and a b))
                                   ((string= operation "or") (or a b))
                                   ((string= operation "xor") (not (eq a b)))
                                   ((string= operation "eq") (eq a b))
                                   (t (not (eq a b)))))
                  t)))))

(defun ct-eval-bool-unary (ctx node arg)
  "Evaluate bool.not over ARG."
  (if (not (eq (ct-value-kind arg) :bool))
      (ct-fail ctx "DRG-E7004" node :expected "bool" :found "non bool operand"
               :message "bool.not requires a bool operand."
               :repair-hint "use a bool operand")
      (values (ct-make-value "bool" :bool (not (ct-value-value arg))) t)))

(defun ct-eval-conversion (ctx node value opcode)
  "Evaluate the conversion OPCODE over the ct-value VALUE."
  (let* ((spec (assoc opcode *ir-conversion-ops* :test #'string=))
         (source (second spec))
         (target (third spec))
         (from-kind (ct-value-kind value))
         (raw (ct-value-value value))
         (source-width (ct-width source))
         (target-width (ct-width target)))
    (cond
      ((member target '("f32" "f64") :test #'string=)
       (let* ((float-type (if (string= target "f32") 'single-float 'double-float))
              (number (cond
                        ((eq from-kind :float) raw)
                        ((and (integerp raw) (stringp opcode) (search "-u" opcode)) (ct-unsigned raw source-width))
                        (t raw)))
              (result (coerce number float-type)))
         (if (ct-float-bad-p result)
             (ct-fail ctx "DRG-E7004" node :expected "a finite float" :found (format nil "~A" result)
                      :message "A conversion produced NaN or infinity.")
             (values (ct-make-value target :float result) t))))
      ((and (eq from-kind :float) (integerp target-width))
       (cond
         ((ct-float-bad-p raw)
          (ct-fail ctx "DRG-E7004" node :expected "a finite float" :found "NaN or infinity"
                   :message "A float to integer conversion of NaN or infinity traps."
                   :repair-hint "use a finite float"))
         (t
          (let* ((truncated (truncate raw))
                 (signed (ct-signed-p target))
                 (in-range (if signed
                               (and (<= truncated (ct-max-signed target-width))
                                    (>= truncated (ct-min-signed target-width)))
                               (and (<= truncated (ct-max-unsigned target-width))
                                    (>= truncated 0)))))
            (if (not in-range)
                (ct-fail ctx "DRG-E7004" node :expected "a value that fits" :found truncated
                         :message "A float to integer conversion value does not fit the destination type."
                         :repair-hint "use a value in range or a widening conversion")
                (values (ct-make-value target :int (ct-wrap truncated target-width signed)) t))))))
      ((integerp target-width)
       (let* ((signed (ct-signed-p target))
              (extend-u (and (stringp opcode) (search "-u" opcode)))
              (value (cond
                       ((and extend-u source-width) (ct-unsigned raw source-width))
                       (t raw))))
         (values (ct-make-value target :int (ct-wrap value target-width signed)) t)))
      (t
       (ct-fail ctx "DRG-E7004" node :expected "a known conversion" :found opcode
                :message "Unsupported conversion operands.")))))

;;; -------------------------------------------------------------------------------------
;;; Type constant queries
;;; -------------------------------------------------------------------------------------

(defun ct-struct-field-table (ctx node)
  "The ((field . type) ...) alist of the struct type NODE in CTX, or nil."
  (let ((name (ct-resolve-type-name node)))
    (cond
      (name (cdr (assoc name (ct-ctx-structs ctx) :test #'string=)))
      ((ct-form-p node "struct")
       (let ((fields '()))
         (dolist (entry (node-children node))
           (when (node-list-p entry)
             (let ((field-name (node-symbol-name (first (node-children entry))))
                   (field-type (second (node-children entry))))
               (when field-name (push (cons field-name field-type) fields)))))
         (nreverse fields)))
      (t nil))))

(defun ct-array-type-info (ctx node)
  "The (values element-type length) of the array type NODE in CTX."
  (let ((name (ct-resolve-type-name node)))
    (cond
      (name
       (let ((entry (assoc name (ct-ctx-arrays ctx) :test #'string=)))
         (if entry (values (node-symbol-name (third entry)) (fourth entry)) (values nil nil))))
      ((ct-form-p node "array")
       (let ((element (node-symbol-name (second (node-children node))))
             (length-node (third (node-children node))))
         (values element
                 (and (ast-node-p length-node) (eq :int (ast-node-kind length-node))
                      (getf (ast-node-value length-node) :value)))))
      (t (values nil nil)))))

(defun ct-enum-type-variants (ctx node)
  "The ((variant . payload-type) ...) alist of the enum type NODE in CTX, or nil."
  (let ((name (ct-resolve-type-name node)))
    (cond
      (name (cdr (assoc name (ct-ctx-enums ctx) :test #'string=)))
      ((ct-form-p node "enum")
       (let ((variants '()))
         (dolist (entry (node-children node))
           (when (node-list-p entry)
             (let ((variant (node-symbol-name (first (node-children entry))))
                   (payload (second (node-children entry))))
               (when variant
                 (push (cons variant (or (and payload (node-symbol-name payload)) "unit"))
                       variants)))))
         (nreverse variants)))
      (t nil))))

(defun ct-eval-query (ctx node env)
  "Evaluate a type constant query NODE."
  (declare (ignore env))
  (let* ((kids (node-children node))
         (head (ct-head node))
         (args (rest kids)))
    (cond
      ((string= head "enum-tag")
       (if (/= (length args) 2)
           (ct-fail ctx "DRG-E7004" node :expected "a type and a variant"
                    :found (format nil "~D argument(s)" (length args))
                    :message "enum-tag takes a type and a variant name."
                    :repair-hint "write (enum-tag Type Variant)")
           (let ((variants (ct-enum-type-variants ctx (first args)))
                 (variant-name (node-symbol-name (second args))))
             (cond
               ((null variants)
                (ct-fail ctx "DRG-E7004" (first args) :expected "an enum type"
                         :found (print-node (first args))
                         :message "The type is not an enum declaration."
                         :repair-hint "pass a def-enum name"))
               ((null variant-name)
                (ct-fail ctx "DRG-E7004" (second args) :expected "a variant name"
                         :found (print-node (second args))
                         :message "enum-tag requires a variant name."
                         :repair-hint "write the variant as a bare symbol"))
               (t
                (let ((tag (position variant-name variants :key #'car :test #'string=)))
                  (if tag
                      (values (ct-make-value "i32" :int tag) t)
                      (ct-fail ctx "DRG-E7004" (second args) :expected "a declared variant"
                               :found variant-name
                               :message "The enum declares no such variant."
                               :repair-hint "name a variant declared by the def-enum"))))))))
      ((/= (length args) 1)
       (ct-fail ctx "DRG-E7004" node :expected "one type argument"
                :found (format nil "~D type argument(s)" (length args))
                :message "A size or length query takes one type."
                :repair-hint "write (struct-size Type)"))
      ((string= head "array-len")
       (multiple-value-bind (element length) (ct-array-type-info ctx (first args))
         (if (null element)
             (ct-fail ctx "DRG-E7004" (first args) :expected "an array type"
                      :found (print-node (first args))
                      :message "The type is not an array declaration."
                      :repair-hint "pass a def-array name or an (array T N) type")
             (values (ct-make-value "i32" :int length) t))))
      ((string= head "array-size")
       (multiple-value-bind (element length) (ct-array-type-info ctx (first args))
         (if (null element)
             (ct-fail ctx "DRG-E7004" (first args) :expected "an array type"
                      :found (print-node (first args))
                      :message "The type is not an array declaration."
                      :repair-hint "pass a def-array name or an (array T N) type")
             (multiple-value-bind (size align) (ir-scalar-size-align element)
               (if (null size)
                   (ct-fail ctx "DRG-E7004" (first args) :expected "an array with scalar elements"
                            :found element :message "The array has no deterministic scalar layout.")
                   (let* ((capped (min align *ir-max-align*))
                          (stride (* (truncate (+ size capped -1) capped) capped)))
                     (values (ct-make-value "i32" :int (* stride length)) t)))))))
      ((string= head "struct-size")
       (let ((fields (ct-struct-field-table ctx (first args))))
         (if (null fields)
             (ct-fail ctx "DRG-E7004" (first args) :expected "a struct type"
                      :found (print-node (first args))
                      :message "The type is not a struct declaration."
                      :repair-hint "pass a def-struct name")
             (multiple-value-bind (entries total align)
                 (ir-struct-layout (mapcar (lambda (field)
                                             (cons (car field)
                                                   (node-symbol-name (cdr field))))
                                           fields))
               (declare (ignore entries align))
               (if total
                   (values (ct-make-value "i32" :int total) t)
                   (ct-fail ctx "DRG-E7004" (first args) :expected "a struct with scalar fields"
                            :found "a non scalar field"
                            :message "The struct has no deterministic scalar layout."
                            :repair-hint "use scalar fields in Stage 1"))))))
      ((string= head "enum-size")
       (let ((variants (ct-enum-type-variants ctx (first args))))
         (if (null variants)
             (ct-fail ctx "DRG-E7004" (first args) :expected "an enum type"
                      :found (print-node (first args))
                      :message "The type is not an enum declaration."
                      :repair-hint "pass a def-enum name")
             (multiple-value-bind (entries offset total align) (ir-enum-layout variants)
               (declare (ignore entries offset align))
               (if total
                   (values (ct-make-value "i32" :int total) t)
                   (ct-fail ctx "DRG-E7004" (first args) :expected "an enum with scalar payloads"
                            :found "a non scalar payload"
                            :message "The enum has no deterministic scalar layout."
                            :repair-hint "use scalar payloads in Stage 1"))))))
      (t
       (ct-fail ctx "DRG-E7004" node :expected "a type constant query" :found head
                :message "Unknown type constant query.")))))

;;; -------------------------------------------------------------------------------------
;;; const-fn calls and static assertions
;;; -------------------------------------------------------------------------------------

(defun ct-call-const-fn (ctx node env)
  "Call the const-fn headed by NODE with the arguments evaluated in ENV."
  (let* ((head (ct-head node))
         (args (rest (node-children node)))
         (fn (ct-const-fn-lookup ctx head)))
    (cond
      ((null fn)
       (ct-fail ctx "DRG-E7004" node :expected "a const-fn" :found head
                :message "The const-fn is not declared in this module."
                :repair-hint "declare it with a (const-fn ...) member"))
      ((/= (length args) (length (ct-const-fn-params fn)))
       (ct-fail ctx "DRG-E7004" node
                :expected (format nil "~D argument(s)" (length (ct-const-fn-params fn)))
                :found (format nil "~D argument(s)" (length args))
                :message "A const-fn call must pass one argument per parameter."
                :repair-hint "pass one argument per parameter"))
      (t
       (unless (ct-burn ctx 1 node)
         (return-from ct-call-const-fn (values nil nil)))
       (let ((call-env '()) (ok t))
         (loop for param in (ct-const-fn-params fn)
               for arg in args
               do (multiple-value-bind (value vok) (ct-eval ctx arg env)
                    (if (or (not vok) (null value))
                        (setf ok nil)
                        (push (cons (car param) value) call-env))))
         (if (not ok)
             (values nil nil)
             (ct-eval ctx (ct-const-fn-body fn) call-env)))))))

(defun ct-check-static-assert (ctx node env)
  "Evaluate the (static-assert cond msg) NODE in ENV and record DRG-E7002 on failure."
  (let* ((kids (node-children node))
         (cond-node (second kids))
         (msg-node (third kids)))
    (cond
      ((or (null cond-node) (null msg-node))
       (ct-fail ctx "DRG-E7004" node :expected "(static-assert cond msg)"
                :found "an incomplete assertion"
                :message "A static-assert requires a condition and a string message."
                :repair-hint "write (static-assert cond msg)"))
      ((not (and (ast-node-p msg-node) (eq :string (ast-node-kind msg-node))))
       (ct-fail ctx "DRG-E7004" msg-node :expected "a string literal"
                :found (if (ast-node-p msg-node) (print-node msg-node) "not a literal")
                :message "A static-assert message must be a string literal."
                :repair-hint "write the message as a string literal"))
      (t
       (multiple-value-bind (value ok) (ct-eval ctx cond-node env)
         (cond
           ((or (not ok) (null value)) (values nil nil))
           ((not (eq (ct-value-kind value) :bool))
            (ct-fail ctx "DRG-E7004" node :expected "bool"
                     :found (or (ct-value-type value) "no type")
                     :message "A static-assert condition must have type bool."
                     :repair-hint "use a bool expression"))
           ((ct-value-value value)
            (values t t))
           (t
            (ct-diag ctx "DRG-E7002" node
                     :expected "#t" :found "#f"
                     :message (format nil "Static assertion failed: ~A" (ast-node-value msg-node))
                     :repair-hint "correct the asserted condition")
            (values nil nil))))))))

;;; -------------------------------------------------------------------------------------
;;; Static validation of const-fn bodies
;;; -------------------------------------------------------------------------------------

(defun ct-validate-expr (ctx expr scope fn leading)
  "Validate EXPR inside the const-fn FN with SCOPE names in lexical scope.
   Records DRG-E7001 for a runtime call or effectful operation, and DRG-E7004 for an
   unbound symbol or unknown form. Returns nil when the form is accepted."
  (cond
    ((null expr) nil)
    ((not (ast-node-p expr)) nil)
    ((eq (ast-node-kind expr) :symbol)
     (let ((name (node-symbol-name expr)))
       (cond
         ((null name) nil)
         ((member name scope :test #'string=) nil)
         ((ct-const-fn-lookup ctx name)
          (ct-diag ctx "DRG-E7004" expr
                   :expected "a value" :found (format nil "the function ~A" name)
                   :message (format nil "const-fn ~A uses the function ~A as a value." (ct-const-fn-name fn) name)
                   :repair-hint "call the const-fn with arguments"))
         ((member name (ct-ctx-runtime-fns ctx) :test #'string=)
          (ct-diag ctx "DRG-E7001" expr
                   :expected "a compile-time constant" :found (format nil "the runtime function ~A" name)
                   :message (format nil "const-fn ~A references the runtime function ~A."
                                    (ct-const-fn-name fn) name)
                   :repair-hint "move the reference into runtime code"))
         ((assoc name (ct-ctx-consts ctx) :test #'string=) nil)
         ((assoc name (ct-ctx-globals ctx) :test #'string=) nil)
         (t
          (ct-diag ctx "DRG-E7004" expr
                   :expected "a parameter or a module constant" :found name
                   :message (format nil "const-fn ~A reads the unbound symbol ~A." (ct-const-fn-name fn) name)
                   :repair-hint "bind it with a parameter or define it with def-const")))))
    ((eq (ast-node-kind expr) :list)
     (let ((head (ct-head expr)))
       (cond
         ((null head)
          (ct-diag ctx "DRG-E7004" expr :expected "a form headed by a symbol"
                   :found "a list without a symbol head"
                   :message "A const-fn form must be headed by a symbol."))
         ((string= head "comptime")
          (ct-validate-expr ctx (second (node-children expr)) scope fn nil))
         ((string= head "static-assert")
          (let ((msg (third (node-children expr))))
            (cond
              ((not (and (ast-node-p msg) (eq :string (ast-node-kind msg))))
               (ct-diag ctx "DRG-E7004" expr :expected "a static-assert cond msg"
                        :found "a non literal message"
                        :message "A static-assert message must be a string literal."
                        :repair-hint "write the message as a string literal"))
              ((not leading)
               (ct-diag ctx "DRG-E7004" expr
                        :expected "a leading static-assert" :found "a static-assert in expression position"
                        :message "A static-assert must lead the body of a const-fn."
                        :repair-hint "move the assertion to the leading position"))
              (t
               (ct-validate-expr ctx (second (node-children expr)) scope fn nil)))))
         ((string= head "let")
          (let* ((pairs (ct-binding-pairs (second (node-children expr))))
                 (body (third (node-children expr)))
                 (inner scope))
            (dolist (pair pairs)
              (ct-validate-expr ctx (cdr pair) inner fn nil)
              (push (car pair) inner))
            (when body (ct-validate-expr ctx body inner fn nil))))
         ((string= head "if")
          (dolist (child (rest (node-children expr)))
            (ct-validate-expr ctx child scope fn nil)))
         ((string= head "do")
          (dolist (child (rest (node-children expr)))
            (ct-validate-expr ctx child scope fn nil)))
         ((string= head "match")
          (ct-validate-expr ctx (second (node-children expr)) scope fn nil)
          (dolist (arm (cddr (node-children expr)))
            (when (node-list-p arm)
              (let* ((arm-kids (node-children arm))
                     (pattern (first arm-kids))
                     (inner scope))
                (when (and pattern (ast-node-p pattern) (node-symbol-name pattern)
                           (not (string= (node-symbol-name pattern) "_")))
                  (push (node-symbol-name pattern) inner))
                (dolist (part (rest arm-kids))
                  (ct-validate-expr ctx part inner fn nil))))))
         ((string= head "loop")
          (let* ((pairs (ct-binding-pairs (second (node-children expr))))
                 (inner scope))
            (dolist (pair pairs)
              (ct-validate-expr ctx (cdr pair) scope fn nil)
              (push (car pair) inner))
            (dolist (form (cddr (node-children expr)))
              (if (ct-form-p form "invariant")
                  (ct-validate-expr ctx (second (node-children form)) inner fn nil)
                  (ct-validate-expr ctx form inner fn nil)))))
         ((string= head "recur")
          (dolist (child (rest (node-children expr)))
            (ct-validate-expr ctx child scope fn nil)))
         ((ct-const-fn-lookup ctx head)
          (dolist (child (rest (node-children expr)))
            (ct-validate-expr ctx child scope fn nil)))
         ((member head (ct-ctx-runtime-fns ctx) :test #'string=)
          (ct-diag ctx "DRG-E7001" expr
                   :expected "a const-fn call" :found (format nil "the runtime call ~A" head)
                   :message (format nil "const-fn ~A calls runtime function ~A, which has no compile-time definition."
                                    (ct-const-fn-name fn) head)
                   :repair-hint "replace the runtime call with a const-fn or inline the computation"))
         ((member head *ct-effectful-ops* :test #'string=)
          (ct-diag ctx "DRG-E7001" expr
                   :expected '("pure") :found head
                   :message (format nil "const-fn ~A uses the non pure operation ~A."
                                    (ct-const-fn-name fn) head)
                   :repair-hint "remove the effectful operation or move it to runtime code"))
         ((ct-operator-p head)
          (dolist (child (rest (node-children expr)))
            (ct-validate-expr ctx child scope fn nil)))
         ((ct-query-p head) nil)
         (t
          (ct-diag ctx "DRG-E7004" expr
                   :expected "a parameter, a const-fn, or a module constant"
                   :found (format nil "the call ~A" head)
                   :message (format nil "const-fn ~A calls the unknown ~A." (ct-const-fn-name fn) head)
                   :repair-hint "declare a const-fn or a def-const with that name")))))
    (t nil)))

(defun ct-validate-const-fn (ctx fn)
  "Validate the const-fn FN: it must not be exported and its body must be pure and closed."
  (let ((name (ct-const-fn-name fn)))
    (cond
      ((member name (ct-ctx-exports ctx) :test #'string=)
       (ct-diag ctx "DRG-E7001" (ct-const-fn-node fn)
                :expected "a runtime definition" :found (format nil "the const-fn ~A" name)
                :message (format nil "const-fn ~A is exported, but a const-fn has no runtime definition." name)
                :repair-hint "remove it from (exports ...) or declare it with def-fn"))
      (t
       (let ((scope (mapcar #'car (ct-const-fn-params fn))))
         (ct-validate-expr ctx (ct-const-fn-body fn) scope fn nil))))))

;;; -------------------------------------------------------------------------------------
;;; Rewriting: folding comptime, rejecting runtime const-fn calls
;;; -------------------------------------------------------------------------------------

(defun ct-rewrite (ctx expr env)
  "Rewrite EXPR, folding (comptime ...) forms into literals.
   Returns the rewritten node, or nil after a diagnostic has been recorded."
  (cond
    ((not (ast-node-p expr)) expr)
    ((not (eq :list (ast-node-kind expr))) expr)
    (t
     (let ((head (ct-head expr)))
       (cond
         ((null head) expr)
         ((string= head "comptime")
          (let ((operand (second (node-children expr))))
            (if (null operand)
                (ct-fail ctx "DRG-E7004" expr :expected "(comptime expr)"
                         :found "no operand"
                         :message "A comptime form requires an operand."
                         :repair-hint "write (comptime expr)")
                (multiple-value-bind (value ok) (ct-eval ctx operand env)
                  (if (and ok value)
                      (ct-literal-node value (ct-span expr))
                      nil)))))
         ((string= head "static-assert")
          (ct-fail ctx "DRG-E7004" expr
                   :expected "a leading static-assert" :found "a static-assert in expression position"
                   :message "A static-assert must lead a declaration body."
                   :repair-hint "move the assertion to the leading position of the body")
          nil)
         ((string= head "let") (ct-rewrite-let ctx expr env))
         ((string= head "if") (ct-rewrite-children ctx expr env '(1 2 3)))
         ((string= head "do") (ct-rewrite-children ctx expr env
                                                   (loop for i from 1 below (length (node-children expr)) collect i)))
         ((string= head "recur") (ct-rewrite-children ctx expr env
                                                      (loop for i from 1 below (length (node-children expr)) collect i)))
         ((string= head "match") (ct-rewrite-match ctx expr env))
         ((string= head "loop") (ct-rewrite-loop ctx expr env))
         ((ct-const-fn-lookup ctx head)
          (ct-diag ctx "DRG-E7001" expr
                   :expected "a runtime definition" :found (format nil "the const-fn call ~A" head)
                   :message (format nil "Call to const-fn ~A from runtime code is not allowed; it has no runtime lowering." head)
                   :repair-hint "move the call into a comptime expression or declare a def-fn")
          nil)
         (t
          (ct-rewrite-children ctx expr env
                               (loop for i from 1 below (length (node-children expr)) collect i))))))))

(defun ct-rewrite-children (ctx expr env indices)
  "Rebuild EXPR with the children at INDICES rewritten in ENV."
  (let* ((kids (node-children expr))
         (new-kids (copy-list kids)))
    (dolist (index indices)
      (let ((kid (nth index kids)))
        (when kid
          (let ((new (ct-rewrite ctx kid env)))
            (if (null new)
                (return-from ct-rewrite-children nil)
                (setf (nth index new-kids) new))))))
    (make-ast-node :list new-kids (ct-span expr))))

(defun ct-rewrite-let (ctx expr env)
  "Rewrite the (let [(name type init) ...] body) form, folding constant initializers."
  (let* ((kids (node-children expr))
         (bindings-node (second kids))
         (body (third kids))
         (env env)
         (new-bindings '()))
    (cond
      ((null body)
       (ct-fail ctx "DRG-E7004" expr :expected "(let binding-list body)"
                :found "no body" :message "A let form requires a body."
                :repair-hint "write the body after the binding list"))
      ((> (length kids) 3)
       (ct-fail ctx "DRG-E7004" expr :expected "(let binding-list body)"
                :found "more than one body form"
                :message "A let form takes one body expression."
                :repair-hint "wrap the extra forms in a do"))
      (t
       (dolist (binding (if (node-list-p bindings-node) (node-children bindings-node) '()))
         (let* ((parts (node-children binding))
                (name-node (first parts))
                (type-node (second parts))
                (init-node (third parts))
                (name (node-symbol-name name-node))
                (new-init (if init-node (ct-rewrite ctx init-node env) nil)))
           (when (null new-init)
             (return-from ct-rewrite-let nil))
           (when name
             (multiple-value-bind (value ok) (ct-eval ctx new-init env)
               (when (and ok value) (setf env (ct-bind env name value)))))
           (push (make-ast-node :list (list name-node type-node new-init) (ct-span binding))
                 new-bindings)))
       (let ((new-body (ct-rewrite ctx body env)))
         (when (null new-body)
           (return-from ct-rewrite-let nil))
         (make-ast-node :list
                        (list (first kids)
                              (make-ast-node :bracket-list (nreverse new-bindings) (ct-span bindings-node))
                              new-body)
                        (ct-span expr)))))))

(defun ct-rewrite-match-arms (ctx arms env)
  "Rewrite the body and guard expressions of the literal match ARMS in ENV."
  (let ((new-arms '()))
    (dolist (arm arms)
      (let* ((arm-kids (node-children arm))
             (pattern (first arm-kids))
             (rewritten (list pattern)))
        (dolist (part (rest arm-kids))
          (let ((new (ct-rewrite ctx part env)))
            (when (null new)
              (return-from ct-rewrite-match-arms nil))
            (push new rewritten)))
        (push (make-ast-node :list (nreverse rewritten) (ct-span arm)) new-arms)))
    (nreverse new-arms)))

(defun ct-rewrite-match (ctx expr env)
  "Rewrite the literal match EXPR."
  (let ((kids (node-children expr)))
    (let ((new-scrutinee (ct-rewrite ctx (second kids) env)))
      (when (null new-scrutinee)
        (return-from ct-rewrite-match nil))
      (let ((new-arms (ct-rewrite-match-arms ctx (cddr kids) env)))
        (when (null new-arms)
          (return-from ct-rewrite-match nil))
        (make-ast-node :list (cons (first kids) (cons new-scrutinee new-arms)) (ct-span expr))))))

(defun ct-rewrite-loop (ctx expr env)
  "Rewrite the loop EXPR, folding comptime forms in bindings, invariants, and body."
  (let* ((kids (node-children expr))
         (bindings-node (second kids))
         (new-bindings '()))
    (dolist (binding (if (node-list-p bindings-node) (node-children bindings-node) '()))
      (let* ((parts (node-children binding))
             (name-node (first parts))
             (type-node (second parts))
             (init-node (third parts))
             (new-init (if init-node (ct-rewrite ctx init-node env) nil)))
        (when (null new-init)
          (return-from ct-rewrite-loop nil))
        (push (make-ast-node :list (list name-node type-node new-init) (ct-span binding))
              new-bindings)))
    (let ((new-tail '())
          (ok t))
      (dolist (form (cddr kids))
        (cond
          ((ct-form-p form "invariant")
           (let ((inv (second (node-children form))))
             (let ((new-inv (ct-rewrite ctx inv env)))
               (if new-inv
                   (push (make-ast-node :list (list (first (node-children form)) new-inv) (ct-span form))
                         new-tail)
                   (setf ok nil)))))
          (t
           (let ((new-body (ct-rewrite ctx form env)))
             (if new-body
                 (push new-body new-tail)
                 (setf ok nil))))))
      (if (not ok)
          nil
          (make-ast-node :list
                         (cons (first kids)
                               (cons (make-ast-node :bracket-list (nreverse new-bindings) (ct-span bindings-node))
                                     (nreverse new-tail)))
                         (ct-span expr))))))

;;; -------------------------------------------------------------------------------------
;;; Module processing
;;; -------------------------------------------------------------------------------------

(defun ct-module-uses-feature-p (node)
  "True when the subtree NODE contains a const-fn, comptime, or static-assert form."
  (or (ct-contains-head-p node "const-fn")
      (ct-contains-head-p node "comptime")
      (ct-contains-head-p node "static-assert")))

(defun ct-exports (module)
  "The exported names of the surface MODULE, or nil."
  (let ((exports (ct-member (cdr (node-children module)) "exports")))
    (when exports (mapcar #'node-symbol-name (cdr (node-children exports))))))

(defun ct-rewrite-def-fn (ctx member)
  "Rewrite the def-fn MEMBER, dropping leading static assertions and folding comptime."
  (let* ((kids (node-children member))
         (span (ct-span member))
         (params-style (and (>= (length kids) 3) (ct-form-p (nth 2 kids) "params"))))
    (if params-style
        (let ((ok t)
              (new-kids '()))
          (dolist (child kids)
            (cond
              ((ct-form-p child "body")
               (let ((inner (rest (node-children child))))
                 (if (= (length inner) 1)
                     (let ((new (ct-rewrite ctx (first inner) '())))
                       (if new
                           (push (make-ast-node :list (list (first (node-children child)) new) (ct-span child))
                                 new-kids)
                           (setf ok nil)))
                     (progn (setf ok nil) (push child new-kids)))))
              (t (push child new-kids))))
          (if ok (make-ast-node :list (nreverse new-kids) span) nil))
        (let* ((prefix (subseq kids 0 (min 7 (length kids))))
               (forms (nthcdr 7 kids))
               (ok t)
               (kept '()))
          (dolist (form forms)
            (cond
              ((ct-form-p form "static-assert")
               (multiple-value-bind (passed) (ct-check-static-assert ctx form '())
                 (unless passed (setf ok nil))))
              (t
               (let ((new (ct-rewrite ctx form '())))
                 (if new (push new kept) (setf ok nil))))))
          (if ok
              (make-ast-node :list (append prefix (nreverse kept)) span)
              nil)))))

(defun ct-rewrite-global (ctx member)
  "Rewrite the initializer of the def-const or def-global MEMBER."
  (let* ((kids (node-children member))
         (init (nth 3 kids)))
    (if (null init)
        member
        (let ((new-init (ct-rewrite ctx init '())))
          (if (null new-init)
              nil
              (make-ast-node :list
                             (append (subseq kids 0 3) (list new-init))
                             (ct-span member)))))))

(defun ct-process-module (ctx module)
  "Validate and rewrite the surface MODULE in CTX, returning the new module node."
  (let ((members (cddr (node-children module))))
    (ct-build-tables ctx module)
    ;; Validate every const-fn before rewriting; its body is removed afterwards.
    (dolist (member members)
      (when (ct-form-p member "const-fn")
        (let ((fn (ct-const-fn-lookup ctx (node-symbol-name (second (node-children member))))))
          (when fn (ct-validate-const-fn ctx fn)))))
    (let ((processed '()))
      (dolist (member members)
        (let ((head (ct-head member)))
          (cond
            ((string= head "const-fn") nil)
            ((string= head "static-assert")
             (let ((passed (ct-check-static-assert ctx member '())))
               (declare (ignore passed))))
            ((string= head "def-fn")
             (let ((new (ct-rewrite-def-fn ctx member)))
               (when new (push new processed))))
            ((or (string= head "def-const") (string= head "def-global"))
             (let ((new (ct-rewrite-global ctx member)))
               (when new (push new processed))))
            (t (push member processed)))))
      (make-ast-node :list
                     (cons (first (node-children module))
                           (cons (second (node-children module)) (nreverse processed)))
                     (ast-node-span module)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun comptime-eval-module (nodes)
  "Evaluate and rewrite the surface module AST NODES.
   Returns (values nodes nil) when NODES contains none of the three forms, so a module
   without comptime is byte identical. Otherwise returns (values rewritten diagnostics),
   where rewritten is nil whenever a diagnostic was recorded."
  (let ((module (find-if #'ct-module-node-p nodes)))
    (cond
      ((null module) (values nodes nil))
      ((not (ct-module-uses-feature-p module)) (values nodes nil))
      (t
       (let ((ctx (make-ct-ctx)))
         (let ((processed (ct-process-module ctx module)))
           (let ((diagnostics (nreverse (ct-ctx-diagnostics ctx))))
             (if diagnostics
                 (values nil (sort-diagnostics diagnostics))
                 (values (mapcar (lambda (node) (if (eq node module) processed node)) nodes)
                         nil)))))))))
