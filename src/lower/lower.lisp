;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Surface to Core IR lowering pass (issue #35, v0.1 subset).
;;;
;;; This stage consumes the surface Drogen AST of docs/SPEC.md section 4 after the
;;; deterministic hygienic macro expander has run, and produces exactly one flat Core IR
;;; (ir-module ...) node of docs/CORE_IR.md. Every instruction of the output is one of the
;;; forms of docs/CORE_IR.md section 4, so the module is accepted by check-ir-module and by
;;; both backends, emit-wasm-module and emit-c99-module.
;;;
;;; Lowering is total and deterministic. Every nested surface expression is flattened
;;; left to right into monotonic temporaries %t0, %t1, ... and every temporary is declared
;;; in the (locals ...) member of its function, so the result is canonical ANF with no
;;; nesting left. Identical input always produces byte identical Core IR, because the
;;; temporary counter, the local list, and the function table are per run state and never
;;; depend on hash iteration order.
;;;
;;; Surface subset of v0.1:
;;;
;;;   (module name (version "0.1") (exports name ...) (imports) decl ...)
;;;   (def-fn name ((p T) ...) -> R ! (eff ...) body)
;;;   (def-struct Name (field T) ...) with a deterministic layout (issue #61)
;;;   literals and symbol references
;;;   nested typed operators such as (i32.add (i32.mul x y) 1i32)
;;;   calls (f a1 ... aN)
;;;   the linear memory primitives (mem-load-i32 addr) and (mem-store-i32 addr value), and
;;;   every other width of the *ir-memory-ops* table of the checker
;;;   (let [(x T e) ...] body)
;;;   the two armed conditional (if c t e)
;;;   (loop [(var T init) ...] body) with (recur e1 ...) inside body (issue #46)
;;;   the (opt T) and (res T E) types, the opt/none, opt/some, res/ok, and res/err
;;;   constructors, and the explicit (try e (x T) (er E) body) propagation (issue #64)
;;;   (defer expr) lexical scope cleanup, desugared into the ordinary Core IR instructions
;;;   of its scope exit edges in LIFO order (issue #179, docs/SPEC.md section 4.10)
;;;
;;; Every other surface construct is rejected with the structured diagnostic DRG-E4001 at
;;; stage "lower". The pass never repairs a declaration silently, never infers a type that
;;; the source does not state, and returns nil instead of a partial module whenever it
;;; records a diagnostic.

;;; -------------------------------------------------------------------------------------
;;; Lowering state
;;; -------------------------------------------------------------------------------------

(defvar *lower-diagnostics* nil
  "Diagnostics recorded by the current lowering run, most recent first.")

(defvar *lower-locals* nil
  "The (name . type) locals of the function under construction, most recent first.")

(defvar *lower-temp-index* 0
  "The monotonic temporary counter of the function under construction.")

(defvar *lower-defer-frames* nil
  "The lexical defer frames of the function under construction, innermost scope first.
  Each frame is a cons whose car holds the Core IR instruction sequences registered by the
  (defer expr) forms of that lexical scope, most recent first, so the scope runs them in
  last-in-first-out order. The stack lives only while lowering and is no runtime object.
  It is nil for a module that uses no defer, which leaves every other lowering unchanged.")

(defvar *lower-ownership-used-p* nil
  "True when the surface module being lowered uses any (own ...), (borrow ...), or
  (borrow-mut ...) type or expression of issue #180. Nil for all other modules so their
  lowered Core IR stays byte identical.")

(defvar *lower-scope-index* 0
  "Monotonic lexical scope id counter for ownership-bearing modules.")

(defvar *lower-owner-depths* nil
  "Alist of (binding-name type . defer-frame-depth) for cross-scope defer move checks.")

(defvar *lower-fn-table* nil
  "An alist of surface function name to its (params ret effects) signature record.
  An imported function record of issue #69 extends the record with the target name of the
  linked function, the resolution status, and the imported module name.")

(defvar *lower-import-fn-table* nil
  "The imported function records seeded into *lower-fn-table* by the module linker of
  issue #69. Each record has the shape (key params ret effects target status module).")

(defvar *lower-import-modules* nil
  "The imported module aliases of the module under construction, or nil when the module is
  not being lowered by the multi-module linker of issue #69.")

(defvar *lower-struct-table* nil
  "An alist of surface struct name to its ((field-name . field-type) ...) field alist,
  in declaration order. It is built from the (def-struct ...) members of the module before
  any function body is lowered, so a field access can be checked against it.")

(defvar *lower-array-table* nil
  "An alist of surface array name to its (element-type . length) declaration. It is built
  from the (def-array ...) members of the module before any function body is lowered, so
  an array access can be checked against it.")

(defvar *lower-enum-table* nil
  "An alist of surface enum name to its ((variant . payload-type) ...) alist. It is built
  from the (def-enum ...) members of the module before any function body is lowered, so an
  enum access or a match arm can be checked against it.")

(defvar *lower-loop-bindings* nil
  "The Core IR types of the loop variables of the innermost enclosing surface loop, or
  nil when the form being lowered is not inside a loop body.")

(defvar *lower-const-table* nil
  "An alist of module level global name to its (name type mutable) record of issue #89,
  in declaration order. It is built from the (def-const ...) and (def-global ...) members of
  the module before any function body is lowered, so a symbol reference can be resolved to
  the global-get instruction it lowers to and a write can be checked against the mutability
  of the global it names. A def-const of Issue #89 is an immutable global and a def-global
  is a mutable one.")

(defvar *lower-unsafe-declared-p* nil
  "True when the def-fn under construction declares the unsafe effect of issue #181. The
  declaration is the only way a function acquires the capability, so a (unsafe ...) block
  lowered while this is nil is DRG-E3004 at the declaration of the enclosing function.")

(defvar *lower-unsafe-used-p* nil
  "True when the body of the def-fn under construction holds an unsafe block or a call to a
  function that declares the unsafe effect of issue #181. It records that a declared unsafe
  effect is used, so a tag that no block and no unsafe call needs is DRG-E3004.")

(declaim (ftype (function (t) t) lower-array-decl))
(declaim (ftype (function (integer t) t) lower-struct-int))

(defvar *lower-unsafe-block-depth* 0
  "The number of (unsafe ...) blocks lexically enclosing the form being lowered. An
  operation kind of docs/CAPABILITIES.md section 8.2 is inside the unsafe region exactly
  when this is greater than zero, so a raw pointer cast or an unchecked index outside a
  block is DRG-E3004. The count is dynamic, so a closure the block encloses is inside the
  region too.")

(defvar *lower-current-fn-name* nil
  "The surface name of the def-fn under construction, or nil outside one. The unsafe
  diagnostics of issue #181 name the enclosing symbol.")

(defvar *lower-current-fn-node* nil
  "The surface (def-fn ...) node of the function under construction, or nil outside one. The
  declaration level diagnostics of issue #181 are reported on its span.")

(defvar *lower-contracts-mode* :check
  "The contract lowering mode of the current lowering run: :check lowers every pre, post,
  and invariant clause into deterministic trap checks, and :strip removes every contract
  clause during lowering so the emitted artifact is byte identical to the contract free
  function. The default is :check, so a module without contract clauses is unchanged in
  either mode.")

(defvar *lower-closure-types* nil
  "The synthesized closure environment struct records of the module being lowered, newest
  first. Each record is (name fields entries total align) and becomes one (ir-type ...)
  entry of the (types ...) member of issue #88.")

(defvar *lower-closure-fns* nil
  "The lifted closure trampoline functions of the module being lowered, newest first.
  Every one of them becomes one (ir-fn ...) entry of the (fns ...) member of issue #88.")

(defvar *lower-closure-index* 0
  "The monotonic closure counter of the module being lowered. It names the environment
  struct type and the trampoline function of one closure, so the emitted module is a
  deterministic function of its source.")

(defvar *lower-closure-outer-names* nil
  "The names bound by the function whose closure body is being lowered. A body symbol that
  names one of them is an implicit capture of issue #88 and is rejected with DRG-E3001.")

(defvar *lower-callback-table* nil
  "An alist of callback name to its (name params ret effects symbol node) record for the
  module being lowered (docs/FFI.md section 9.3).")

(defvar *lower-traits-context* nil
  "The traits-context produced by traits-elaborate-pre-monomorph for the module being
  lowered, or nil when the module has no trait or dyn activity.")

(defvar *lower-dyn-traits-used* nil
  "List of trait names referenced as (dyn T) or via dyn-call in the module being lowered.")

(defvar *lower-dyn-vtables* nil
  "List of (vtable-name trait-name type-name size align wrappers) records generated by
  to-dyn coercions in the module being lowered.")

(defvar *lower-dyn-wrappers* nil
  "Alist of (wrapper-name . ir-fn-node) generated by to-dyn coercions.")

(defvar *lower-dyn-box-types* nil
  "Alist of (box-type-name . struct-record) for scalar boxing records used by dyn wrappers.")

(defvar *lower-dyn-var-types* nil
  "Alist of (var-name . concrete-surface-type) for bindings whose surface type is a
  declared struct, enum, or array (carried as i32 in Core IR) while lowering dyn modules.")

(defvar *lower-dyn-fn-param-types* nil
  "Alist of (fn-name . ((param-name . surface-type) ...)) for functions with struct/enum/array
  parameters in dyn modules.")

(defvar *lower-current-fn-effects* nil
  "Effect tags of the function currently being lowered, or nil outside a function.")

(defparameter *lower-scalar-types*
  '("unit" "bool" "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes")
  "The Core IR scalar type names the v0.1 lowering subset understands.")

(defparameter *lower-effect-tags*
  '("pure" "alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "The effect tags accepted in a surface effect set, the same set as *ir-effect-tags* of the
   checker so a surface function can declare every capability of docs/CAPABILITIES.md. The
   unsafe tag of issue #181 is at rank 7, net of issue #185 is at rank 8, clock and proc
   of issue #186 are at ranks 9 and 10, threads of issue #188 is at rank 11, and conc of
   issue #187 is at rank 12, so the canonical order of the tags a program already names
   never changes.")

(defparameter *lower-bool-result-ops*
  '("eq" "ne" "lt" "gt" "le" "ge"
    "lt-s" "le-s" "gt-s" "ge-s" "lt-u" "le-u" "gt-u" "ge-u"
    "eqz" "not")
  "The typed opcode operations whose Core IR result type is bool.")

(defparameter *lower-unsupported-expression-heads*
  '("do")
  "Surface expression heads that are outside the v0.1 lowering subset.")

(defparameter *lower-memory-primitives*
  (mapcar (lambda (spec)
            (let ((name (first spec))
                  (value-type (third spec)))
              (if (ir-memory-op-store-p spec)
                  (list name "unit" "i32" value-type)
                  (list name value-type "i32"))))
          *ir-memory-ops*)
  "The linear memory primitives of issue #54 and issue #65: the name, the result type, and
  the ordered argument types of each one, derived from the shared *ir-memory-ops* table of
  the checker so the two never disagree. They are provided by the language instead of being
  declared by def-fn, so the lowerer recognises them by name.")

(defparameter *lower-view-primitives*
  '(;; name result-type ordered argument types (issue #67)
    ("str-len" "i32" "str")
    ("bytes-len" "i32" "bytes")
    ("bytes-get" "u32" "bytes" "i32")
    ("slice-len" "i32" "(slice T)"))
  "The view primitives of issue #67 that do not depend on the element type of the
  operand. slice-get is lowered separately because its result type is the element type
  of the slice it indexes.")

(defparameter *lower-pointer-arith-primitives*
  '("ptr-add" "ptr-offset" "ptr-sub" "ptr-diff" "slice-sub")
  "The surface spellings of the pointer arithmetic and slice sub-ranging primitives of
  issue #172. ptr-add and ptr-offset lower to the one Core IR node ptr-offset that
  docs/POINTER_ARITH.md section 2.1 fixes, so the two spellings away from the form name
  are indistinguishable after lowering.")

(defparameter *lower-pointer-arith-unchecked-primitives*
  '("ptr-add-unchecked" "ptr-sub-unchecked")
  "The surface spellings of the unchecked pointer arithmetic of issue #172.
  docs/POINTER_ARITH.md section 2.7 gives the two forms and gates both behind the unsafe
  capability of issue #181, so each one is DRG-E3004 outside an (unsafe ...) block. They
  are listed apart from *lower-pointer-arith-primitives* because they build no trapping
  instruction: they lower to the 64 bit arithmetic plus one unsigned wrap that both
  backends already emit.")

(defparameter *lower-arena-primitives*
  '(;; name result-type ordered argument types (issue #66)
    ("alloc-bytes" "i32" "i32")
    ("arena-mark" "i32")
    ("arena-reset" "unit" "i32")
    ;; dynamic linear memory primitives (issue #107)
    ("mem-pages" "i32")
    ("mem-grow" "i32" "i32"))
  "The arena primitives of issue #66 and the dynamic linear memory primitives of issue #107:
  the name, the result type, and the ordered argument types of each one. Like the linear
  memory primitives they are provided by the language instead of being declared by def-fn,
  so a surface module may call (alloc-bytes n), (arena-mark), (arena-reset m), (mem-pages),
  and (mem-grow n) inside an expression or in a statement position.")

(defparameter *lower-io-primitives*
  '(;; name result-type ordered argument types (issue #74)
    ("print-str" "unit" "str")
    ("print-i64" "unit" "i64")
    ("print-f64" "unit" "f64")
    ("proc-exit" "unit" "i32"))
  "The io primitives of issue #74 that the surface lowerer recognises by name. Each one
  returns unit and requires the io effect on the calling function, so a surface module can
  write (print-str s), (print-i64 n), (print-f64 x), and (proc-exit code) inside an
  expression or in a statement position. print-i32 stays Core IR only.")

(defparameter *lower-host-primitives*
  '(;; name result-type ordered argument types (issue #75)
    ("fs-read-file" "i32" "i32" "i32" "i32" "i32")
    ("fs-write-file" "i32" "i32" "i32" "i32" "i32")
    ;; streaming file descriptor and directory I/O shims (issue #184)
    ("fs-open" "i32" "i32" "i32" "i32" "i32")
    ("fs-read" "i32" "i32" "i32" "i32" "i32")
    ("fs-write" "i32" "i32" "i32" "i32" "i32")
    ("fs-seek" "i32" "i32" "i32" "i32" "i32")
    ("fs-flush" "i32" "i32")
    ("fs-close" "i32" "i32")
    ("fs-stat" "i32" "i32" "i32" "i32")
    ("fs-mkdir" "i32" "i32" "i32" "i32")
    ("fs-readdir" "i32" "i32" "i32" "i32" "i32")
    ("fs-rename" "i32" "i32" "i32" "i32" "i32")
    ("fs-remove" "i32" "i32" "i32" "i32")
    ("env-argc" "i32")
    ("env-get-arg" "i32" "i32" "i32" "i32")
    ("env-get-var" "i32" "i32" "i32" "i32" "i32")
    ;; capability gated TCP/UDP sockets and polling (issue #185, docs/NET_IO.md)
    ("tcp-listen" "i32" "i32" "i32" "i32")
    ("tcp-accept" "i32" "i32" "i32" "i32")
    ("tcp-connect" "i32" "i32" "i32")
    ("sock-read" "i32" "i32" "i32" "i32" "i32")
    ("sock-write" "i32" "i32" "i32" "i32" "i32")
    ("udp-bind" "i32" "i32" "i32")
    ("udp-send" "i32" "i32" "i32" "i32" "i32" "i32")
    ("udp-recv" "i32" "i32" "i32" "i32" "i32" "i32")
    ("sock-close" "i32" "i32")
    ("poll" "i32" "i32" "i32" "i32" "i32" "i32")
    ;; capability gated clocks, timers, processes, and signals (issue #186, docs/OS_RUNTIME.md)
    ("clock-monotonic-ns" "i32" "i32")
    ("clock-wall-utc" "i32" "i32")
    ("sleep-ns" "i32" "i64")
    ("proc-spawn" "i32" "i32" "i32" "i32" "i32" "i32" "i32" "i32" "i32")
    ("proc-wait" "i32" "i32" "i64" "i32")
    ("proc-kill" "i32" "i32" "i32")
    ("proc-close" "i32" "i32")
    ("proc-stdin" "i32" "i32" "i32")
    ("proc-stdout" "i32" "i32" "i32")
    ("proc-stderr" "i32" "i32" "i32")
    ("signal-watch" "i32" "i32")
    ("signal-poll" "i32" "i32" "i32" "i32")
    ("signal-unwatch" "i32" "i32")
    ;; capability gated OS threads, atomics, mutexes, and condvars (issue #188, docs/THREADS.md)
    ("atomic-i32-new" "i32" "i32" "i32")
    ("atomic-i32-load" "i32" "i32" "i32" "i32")
    ("atomic-i32-store" "i32" "i32" "i32" "i32")
    ("atomic-i32-add" "i32" "i32" "i32" "i32" "i32")
    ("atomic-i32-cas" "i32" "i32" "i32" "i32" "i32" "i32" "i32")
    ("atomic-i64-new" "i32" "i64" "i32")
    ("atomic-i64-load" "i32" "i32" "i32" "i32")
    ("atomic-i64-store" "i32" "i32" "i64" "i32")
    ("atomic-i64-add" "i32" "i32" "i64" "i32" "i32")
    ("atomic-i64-cas" "i32" "i32" "i64" "i64" "i32" "i32" "i32")
    ("mutex-new" "i32" "i32")
    ("mutex-lock" "i32" "i32")
    ("mutex-try-lock" "i32" "i32" "i32")
    ("mutex-unlock" "i32" "i32")
    ("mutex-close" "i32" "i32")
    ("condvar-new" "i32" "i32")
    ("condvar-wait" "i32" "i32" "i32" "i32")
    ("condvar-wait-timeout-ns" "i32" "i32" "i32" "i64" "i32")
    ("condvar-signal" "i32" "i32")
    ("condvar-broadcast" "i32" "i32")
    ("condvar-close" "i32" "i32")
    ("thread-spawn" "i32" "i32" "i32" "i32")
    ("thread-join" "i32" "i32" "i32")
    ("thread-yield" "i32")
    ;; isolated-arena actors, typed channels, and deterministic scheduler (issue #187, docs/ACTORS.md)
    ("chan-new" "i32" "i32" "i32" "i32")
    ("chan-send" "i32" "i32" "i32")
    ("chan-try-send" "i32" "i32" "i32" "i32")
    ("chan-recv" "i32" "i32" "i32")
    ("chan-try-recv" "i32" "i32" "i32" "i32")
    ("chan-len" "i32" "i32" "i32")
    ("actor-spawn" "i32" "i32" "i32" "i32" "i32")
    ("actor-self" "i32" "i32")
    ("actor-join" "i32" "i32" "i32")
    ("sched-fuel" "i32" "i32")
    ("chan-close-tx" "i32" "i32")
    ("chan-close-rx" "i32" "i32")
    ("actor-stop" "i32" "i32")
    ("actor-yield" "i32"))
  "The fs, env, net, clock, proc, and threads host shims of issues #75, #184, #185, #186,
  and #188 that the surface lowerer recognises by name. A surface module writes them as
  the checked primitive forms of docs/CAPABILITIES.md, docs/FS_IO.md, docs/NET_IO.md,
  docs/OS_RUNTIME.md, and docs/THREADS.md, and the checker rejects a caller that does not
  declare the required effect with DRG-E3004.")

(defparameter *lower-primitives*
  (append *lower-memory-primitives* *lower-arena-primitives* *lower-view-primitives*
          *lower-io-primitives* *lower-host-primitives*)
  "Every language provided primitive the surface lowerer recognises by name.")

;;; -------------------------------------------------------------------------------------
;;; Diagnostics and node helpers
;;; -------------------------------------------------------------------------------------

(defun lower-span-of (node)
  "The source span of node when it is an AST node, otherwise nil."
  (and node (ast-node-p node) (ast-node-span node)))

(defun lower-diag (node &key expected found (message "") repair-hint (code "DRG-E4001"))
  "Record one diagnostic of stage lower and return nil.
   The default code is DRG-E4001, the code of a node outside the implemented subset. A
   form the surface subset does implement but that is malformed, such as the def-const
   and global-set forms of issue #89, passes the stable code of the matching checker
   class instead: DRG-E3002 for a wrong number of operands and DRG-E3003 for a type or
   initializer error."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "lower"
                         :span (lower-span-of node)
                         :expected expected
                         :found found
                         :message message
                         :repair-hint repair-hint)
        *lower-diagnostics*)
  nil)

(defun lower-link-diag (node code &key expected found (message "") repair-hint)
  "Record one diagnostic of stage modules from the lowering of a linked program and
   return nil. The DRG-E6xxx codes of issue #69 name a cross-module resolution failure."
  (push (make-diagnostic :severity :error
                         :code code
                         :stage "modules"
                         :span (lower-span-of node)
                         :expected expected
                         :found found
                         :message message
                         :repair-hint repair-hint)
        *lower-diagnostics*)
  nil)

(defun lower-describe (node)
  "A short deterministic description of node, for diagnostic found fields."
  (cond
    ((null node) "nothing")
    ((not (ast-node-p node)) (princ-to-string node))
    ((node-symbol-name node) (format nil "symbol ~A" (node-symbol-name node)))
    ((node-list-p node)
     (format nil "list headed by ~A"
             (or (node-symbol-name (first (node-children node))) "a non symbol")))
    (t (format nil "~(~A~) literal" (ast-node-kind node)))))

(defun lower-make (kind value source)
  "Build a node of KIND with VALUE, inheriting the span of SOURCE."
  (make-ast-node kind value (lower-span-of source)))

(defun lower-sym (name source)
  "Build a symbol node named NAME with the span of SOURCE."
  (lower-make :symbol name source))

(defun lower-form (children source)
  "Build a list node holding CHILDREN with the span of SOURCE."
  (lower-make :list children source))

(defun lower-unit (source)
  "Build the unit literal node with the span of SOURCE."
  (lower-make :unit :unit source))

(defun lower-string (text source)
  "Build a string literal node holding TEXT with the span of SOURCE."
  (lower-make :string text source))

(defun lower-fresh-temp (type source)
  "Return one fresh temporary symbol node and record it as a declared local."
  (let* ((name (format nil "%t~D" *lower-temp-index*))
         (node (lower-sym name source)))
    (setf *lower-temp-index* (1+ *lower-temp-index*))
    (push (cons name (or type "unit")) *lower-locals*)
    node))

(defun lower-bind (name type value source)
  "The Core IR binding instruction (let NAME TYPE VALUE)."
  (lower-form (list (lower-sym "let" source)
                    (lower-sym name source)
                    (lower-sym type source)
                    value)
              source))

(defun lower-return-form (atom source)
  "The Core IR terminator (return ATOM)."
  (lower-form (list (lower-sym "return" source) atom) source))

;;; -------------------------------------------------------------------------------------
;;; Defer scope cleanup (issue #179)
;;; -------------------------------------------------------------------------------------
;;;
;;; A surface (defer expr) form registers the Core IR instruction sequence of expr on the
;;; defer frame of the innermost lexical scope that contains it. Lowering adds no Core IR
;;; instruction and no runtime machinery: at every exit edge of that scope the registered
;;; sequences are emitted inline in deterministic last-in-first-out order, so both backends
;;; run the cleanup with the ordinary instructions they already emit. The deferred
;;; expression has type unit, and its effects are the effects of its own instructions, so
;;; the required set N(f) of the checker is computed over the expanded body and covers
;;; every deferred expression with no extra bookkeeping.

(defun lower-defer-frame-new ()
  "A fresh lexical defer frame. Its car holds the registered deferred instruction sequences
   in reverse registration order, so the head is the most recently registered one."
  (list nil))

(defun lower-defer-current-frame ()
  "The innermost lexical defer frame, or nil when no lexical scope is active."
  (car *lower-defer-frames*))

(defun lower-defer-register (instructions)
  "Register the instruction sequence INSTRUCTIONS as a deferred expression of the innermost
   lexical scope. Returns the frame it was registered on, or nil when there is none."
  (let ((frame (lower-defer-current-frame)))
    (when frame
      (push instructions (car frame)))
    frame))

(defun lower-defer-flush (frame)
  "The Core IR instructions of FRAME in execution order.
   The registered sequences are emitted most recent first, so the deferred expressions of
   one scope run in deterministic last-in-first-out order."
  (reduce #'append (and frame (car frame))))

(defun lower-defer-flush-all ()
  "The Core IR instructions of every active lexical defer frame, innermost scope first.
   Each frame contributes its own deferred expressions in LIFO order, and an inner scope
   contributes its cleanup before the scope that encloses it. The frames are the scopes a
   try propagation leaves, so this is the sequence a try expands before its early return.
   Returns nil when no active scope holds a deferred expression."
  (reduce #'append (mapcar #'lower-defer-flush *lower-defer-frames*)))

(defun lower-rewrite-exits (node rewrite heads)
  "Rebuild the instruction tree NODE, replacing every exit instruction whose head symbol is
   in HEADS through REWRITE. REWRITE is a function of one exit node that returns the list of
   instructions to emit in its place."
  (cond
    ((null node) '())
    ((not (node-list-p node)) (list node))
    (t
     (let ((kids (node-children node)))
       (if (member (node-symbol-name (first kids)) heads :test #'string=)
           (funcall rewrite node)
           (list
            (lower-form
             (cons (first kids)
                   (mapcan (lambda (child)
                             (if (node-list-p child)
                                 (lower-rewrite-exits child rewrite heads)
                                 (list child)))
                           (rest kids)))
             node)))))))

(defun lower-defer-insert (instructions frame heads)
  "The INSTRUCTIONS of one tail lowered scope with the deferred sequences of FRAME expanded
   before every exit edge whose head symbol is in HEADS.
   Returns INSTRUCTIONS unchanged when FRAME holds no deferred expression, so a function
   without defer lowers exactly as it did before issue #179."
  (let ((flush (lower-defer-flush frame)))
    (if (null flush)
        instructions
        (mapcan (lambda (instruction)
                  (lower-rewrite-exits instruction
                                       (lambda (exit-node)
                                         (append flush (list exit-node)))
                                       heads))
                instructions))))

;;; -------------------------------------------------------------------------------------
;;; Types and typed opcodes
;;; -------------------------------------------------------------------------------------

(defun lower-fn-type-effect-tags (node)
  "The effect tag names of the surface effect list node NODE, or nil after a diagnostic."
  (let ((entries (node-children node)))
    (when (equal "effects" (node-symbol-name (first entries)))
      (setf entries (rest entries)))
    (if (null entries)
        (progn
          (lower-diag node
                      :expected "at least one effect tag"
                      :found "an empty effect set"
                      :message "An effect set of a function type must contain at least one tag."
                      :repair-hint "write (pure) for a callback with no effects")
          nil)
        (let ((tags '())
              (ok t))
          (dolist (tag-node entries)
            (let ((name (node-symbol-name tag-node)))
              (cond
                ((null name)
                 (lower-diag tag-node
                             :expected "an effect tag"
                             :found (lower-describe tag-node)
                             :message "An effect set entry must be a bare effect tag."
                             :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
                 (setf ok nil))
                ((not (member name *lower-effect-tags* :test #'string=))
                 (lower-diag tag-node
                             :expected *lower-effect-tags*
                             :found name
                             :message (format nil "Unknown effect tag ~A." name)
                             :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
                 (setf ok nil))
                (t (push name tags)))))
          (and ok (nreverse tags))))))

(defun lower-fn-type-name (node)
  "The canonical Core IR type text of a surface function type node, or nil.
   Both the docs/SPEC.md section 3.2 spelling (fn [T...] -> R ! (eff...)) and the short
   spelling (fn (T...) R) lower to the one canonical text of ir-fn-type-text."
  (lower-callable-type-name node "fn"))

(defun lower-callable-type-name (node head)
  "The canonical Core IR type text of the surface callable type node NODE.
   HEAD is fn for the function type of issue #70 or closure for the closure type of
   issue #88. Both spell a parameter type list, a return type, and an effect set, so both
   accept the docs/SPEC.md section 3.2 spelling (HEAD [T...] -> R ! (eff...)) and the
   short spelling (HEAD (T...) R)."
  (let* ((kids (node-children node))
         (params-node (second kids)))
    (cond
      ((not (node-list-p params-node))
       (lower-diag node
                   :expected (format nil "a ~A type (~A [T...] -> R ! (eff...))" head head)
                   :found (lower-describe node)
                   :message (format nil "A ~A type must start with its parameter type list." head)
                   :repair-hint (format nil "write (~A [i32] -> i32 ! (pure))" head))
       nil)
      (t
       (let ((params '())
             (params-ok t))
         (dolist (param-node (node-children params-node))
           (let ((type (lower-type-name param-node)))
             (cond
               (type (push type params))
               (t
                (lower-diag param-node
                            :expected "a v0.1 type"
                            :found (lower-describe param-node)
                            :message "A parameter type of a function type is not a v0.1 type."
                            :repair-hint "use a scalar type such as i32"
                            :code "DRG-E3003")
                (setf params-ok nil)))))
         (setf params (nreverse params))
         (if (not params-ok)
             nil
             (let ((remaining (cddr kids)))
               (when (equal "->" (node-symbol-name (first remaining)))
                 (setf remaining (rest remaining)))
               (let* ((ret-node (first remaining))
                      (tail (rest remaining)))
                 (when (equal "!" (node-symbol-name (first tail)))
                   (setf tail (rest tail)))
                 (let ((ret (and ret-node (lower-type-name ret-node)))
                       (eff-node (first tail)))
                   (cond
                     ((null ret-node)
                      (lower-diag node
                                  :expected "a return type after ->"
                                  :found (lower-describe node)
                                  :message (format nil "A ~A type requires a return type." head)
                                  :repair-hint (format nil "write (~A [i32] -> i32 ! (pure))" head))
                      nil)
                     ((null ret) nil)
                     ((null eff-node) (lower-callable-type-text head params ret '("pure")))
                     ((not (node-list-p eff-node))
                      (lower-diag eff-node
                                  :expected "an effect set such as (pure)"
                                  :found (lower-describe eff-node)
                                  :message "The effect set of a function type must be a list of tags."
                                  :repair-hint "write (pure) after the ! marker")
                      nil)
                     (t
                      (let ((tags (lower-fn-type-effect-tags eff-node)))
                        (and tags (lower-callable-type-text head params ret tags))))))))))))))

(defun lower-callable-type-text (head params ret tags)
  "The canonical type text of one callable type of HEAD, or nil for another head."
  (cond
    ((string= head "fn") (ir-fn-type-text params ret tags))
    ((string= head "closure") (ir-closure-type-text params ret tags))
    (t nil)))

(defun lower-type-name (node)
  "The Core IR type text of a surface type node, or nil when node is not one.
   A scalar type name is one of *lower-scalar-types*. An (opt T) and a (res T E) node of
   issue #64 are the tagged union types of docs/ABI.md section 4.3, and their payload
   types are the same v0.1 scalar types. A (fn ...) node of issue #70 is the function
   type of docs/SPEC.md section 3.2."
  (let ((name (node-symbol-name node)))
    (cond
      ((and name (member name *lower-scalar-types* :test #'string=)) name)
      ((and (node-list-p node)
            (equal "fn" (node-symbol-name (first (node-children node)))))
       (lower-fn-type-name node))
      ((and (node-list-p node)
            (equal "closure" (node-symbol-name (first (node-children node)))))
       (lower-callable-type-name node "closure"))
      ((and (node-list-p node)
            (equal "dyn" (node-symbol-name (first (node-children node)))))
       (let ((kids (node-children node)))
         (if (and (= (length kids) 2) (node-symbol-name (second kids)))
             (let ((tname (node-symbol-name (second kids))))
               (lower-record-dyn-trait-used tname)
               (ir-dyn-type-text tname))
             nil)))
      ((and (node-list-p node)
            (equal "opt" (node-symbol-name (first (node-children node)))))
       (let ((payload (lower-type-name (second (node-children node)))))
         (and payload (format nil "(opt ~A)" payload))))
      ((and (node-list-p node)
            (equal "res" (node-symbol-name (first (node-children node)))))
       (let ((ok (lower-type-name (second (node-children node))))
             (err (lower-type-name (third (node-children node)))))
         (and ok err (format nil "(res ~A ~A)" ok err))))
      ((and (node-list-p node)
            (equal "callback" (node-symbol-name (first (node-children node)))))
       (let* ((kids (node-children node))
              (cb-name (and (= (length kids) 2) (node-symbol-name (second kids)))))
         (and cb-name (format nil "(callback ~A)" cb-name))))
      ((and (node-list-p node)
            (equal "slice" (node-symbol-name (first (node-children node)))))
       (let* ((kids (node-children node))
              (elem-node (second kids))
              (elem-sym (node-symbol-name elem-node))
              (element (and (= (length kids) 2)
                            (or (and elem-sym (member elem-sym '("u8" "i8") :test #'string=) elem-sym)
                                (lower-type-name elem-node)
                                (and elem-sym
                                     (assoc elem-sym *lower-struct-table* :test #'string=)
                                     elem-sym)))))
         (and element (format nil "(slice ~A)" element))))
      ((and (node-list-p node)
            (member (node-symbol-name (first (node-children node)))
                    '("ptr" "mut-ptr") :test #'string=))
       (let* ((kids (node-children node))
              (ptr-node (second kids))
              (ptr-sym (node-symbol-name ptr-node))
              (pointee (and (= (length kids) 2)
                            (or (and ptr-sym (member ptr-sym '("u8" "i8") :test #'string=) ptr-sym)
                                (lower-type-name ptr-node)
                                (and ptr-sym
                                     (assoc ptr-sym *lower-struct-table* :test #'string=)
                                     ptr-sym)))))
         (and pointee (format nil "(~A ~A)"
                              (node-symbol-name (first kids)) pointee))))
      ((and (node-list-p node)
            (member (node-symbol-name (first (node-children node)))
                    '("own" "borrow" "borrow-mut") :test #'string=))
       (let* ((kids (node-children node))
              (head (node-symbol-name (first kids)))
              (inner-node (second kids)))
         (if (/= (length kids) 2)
             (progn
               (lower-diag node
                           :expected (format nil "(~A T)" head)
                           :found (lower-describe node)
                           :message (format nil "Ownership type ~A requires exactly one payload type." head)
                           :repair-hint (format nil "write (~A i32)" head)
                           :code "DRG-E3003")
               nil)
             (let* ((inner-name (node-symbol-name inner-node))
                    (inner (or (lower-type-name inner-node)
                               (and inner-name
                                    (or (assoc inner-name *lower-struct-table* :test #'string=)
                                        (assoc inner-name *lower-array-table* :test #'string=)
                                        (assoc inner-name *lower-enum-table* :test #'string=))
                                    inner-name))))
               (if inner
                   (format nil "(~A ~A)" head inner)
                   (progn
                     (lower-diag inner-node
                                 :expected "a valid payload type"
                                 :found (lower-describe inner-node)
                                 :message (format nil "Payload type of (~A ...) is not a valid Drogen type." head)
                                 :repair-hint "use a scalar, compound, or declared struct/array/enum type"
                                 :code "DRG-E3003")
                     nil))))))
      (t nil))))

(defun lower-operator-parts (opcode)
  "Split a typed opcode such as i32.add into its type prefix and operation name."
  (let ((dot (and (stringp opcode) (position #\. opcode))))
    (if (null dot)
        (values nil nil)
        (values (subseq opcode 0 dot) (subseq opcode (1+ dot))))))

(defun lower-operator-name-p (name)
  "True when name is a typed opcode such as i32.add."
  (multiple-value-bind (prefix operation) (lower-operator-parts name)
    (and prefix (plusp (length prefix)) (plusp (length operation)))))

(defun lower-conversion-result-type (operation)
  "The result type text of a conversion operation such as to-i64-s, or nil.
   A conversion opcode is spelled (source).to-(destination)(-suffix), so the destination
   type is the three characters after the to- marker. The checker owns the normative
   conversion table and rejects any opcode that is not in it."
  (when (and (stringp operation)
             (>= (length operation) 6)
             (string= "to-" (subseq operation 0 3)))
    (subseq operation 3 6)))

(defun lower-operator-result-type (opcode)
  "The Core IR result type text of the typed opcode OPCODE."
  (multiple-value-bind (prefix operation) (lower-operator-parts opcode)
    (cond
      ((member operation *lower-bool-result-ops* :test #'string=) "bool")
      ((lower-conversion-result-type operation))
      (t prefix))))

(defun lower-implicit-capture-p (name)
  "True when NAME is a binding of the function whose closure body is being lowered.
   Such a binding is never captured implicitly of issue #88: a closure reads only the
   bindings its own (captures ...) list declares."
  (and (stringp name)
       (not (null (member name *lower-closure-outer-names* :test #'string=)))))

(defun lower-unbound-symbol-diag (node name)
  "Report the diagnostic of the surface symbol NAME that has no binding in scope, and
   return nil. A name that is bound by the enclosing function of a closure body is the
   implicit capture of issue #88, reported as DRG-E3001."
  (if (lower-implicit-capture-p name)
      (lower-diag node
                  :expected "a capture declared by this closure"
                  :found name
                  :message (format nil "The closure body reads ~A, which is not listed in its captures." name)
                  :repair-hint (format nil "add ~A to the (captures ...) list of the closure" name)
                  :code "DRG-E3001")
      (lower-diag node
                  :expected "a parameter, a let binding, or a module constant in scope"
                  :found name
                  :message (format nil "Surface symbol ~A has no binding in scope." name)
                  :repair-hint "declare it as a parameter, bind it with let, or declare it with def-const"))
  nil)

(defun lower-atom-type (node env)
  "The Core IR type text of the atom NODE in ENV, or nil when it cannot be determined."
  (case (ast-node-kind node)
    (:int (getf (ast-node-value node) :type))
    (:float (getf (ast-node-value node) :type))
    (:bool "bool")
    (:unit "unit")
    (:string "str")
    (:bytes "bytes")
    (:symbol
     (let* ((name (node-symbol-name node))
            (entry (assoc name env :test #'string=))
            (const (lower-const-lookup name)))
       (cond
         (entry (cdr entry))
         (const (second const))
         ((stringp name) (lower-unbound-symbol-diag node name)))))
    (otherwise nil)))

;;; -------------------------------------------------------------------------------------
;;; Module level constants and globals (issue #89)
;;; -------------------------------------------------------------------------------------

(defun lower-const-lookup (name)
  "The (name type mutable) record of the module global called NAME, or nil."
  (and (stringp name)
       (assoc name *lower-const-table* :test #'string=)))

(defun lower-global-get-expr (node const)
  "Lower the surface symbol NODE that names the module global CONST into one Core IR
   (let %tN T (global-get Name)) binding. Reading a global reports no effect, so a pure
   function may do it."
  (let* ((name (first const))
         (type (second const))
         (temp (lower-fresh-temp type node))
         (instruction (lower-form (list (lower-sym "global-get" node)
                                        (lower-sym name node))
                                  node)))
    (values (list (lower-bind (ast-node-value temp) type instruction node))
            temp
            type)))

(defun lower-global-set-expr (node env)
  "Lower the surface form (global-set Name value) into one Core IR global-set.
   A write mutates module state, so the checker requires the alloc effect of the calling
   function before it accepts the instruction."
  (let* ((kids (node-children node))
         (operands (rest kids))
         (name-node (first operands))
         (value-node (second operands))
         (name (node-symbol-name name-node))
         (const (lower-const-lookup name)))
    (cond
      ((/= (length operands) 2)
       (lower-diag node
                   :expected "(global-set Name value)"
                   :found (format nil "~D operands" (length operands))
                   :message "A surface global-set form takes a global name and a value."
                   :repair-hint "write (global-set Name value)"
                   :code "DRG-E3002")
       (values '() nil nil))
      ((null name)
       (lower-diag node
                   :expected "a module global name"
                   :found (lower-describe name-node)
                   :message "A surface global-set form must name a global."
                   :repair-hint "write (global-set Name value)"
                   :code "DRG-E3003")
       (values '() nil nil))
      ((null const)
       (lower-diag name-node
                   :expected "a global declared in this module"
                   :found name
                   :message (format nil "Global ~A is not declared in this module." name)
                   :repair-hint "declare it with def-global before writing it"
                   :code "DRG-E3003")
       (values '() nil nil))
      ((null (third const))
       (lower-diag name-node
                   :expected "a mutable global"
                   :found "an immutable def-const"
                   :message (format nil "Global ~A is an immutable def-const and cannot be written." name)
                   :repair-hint "declare it with def-global to make it writable"
                   :code "DRG-E3003")
       (values '() nil nil))
      (t
       (multiple-value-bind (value-instructions value-atom) (lower-expr value-node env)
         (let ((instruction (lower-form (list (lower-sym "global-set" node)
                                              (lower-sym (first const) node)
                                              value-atom)
                                        node)))
           (values (append value-instructions (list instruction))
                   (lower-unit node)
                   "unit")))))))

;;; -------------------------------------------------------------------------------------
;;; Expression lowering
;;; -------------------------------------------------------------------------------------

(declaim (ftype (function (t t &optional t) (values t t t)) lower-expr))
(declaim (ftype (function (t t) t) lower-tail))

(defun lower-scoped-expr (node env &optional wanted)
  "Lower one value expression as the body of its own lexical scope of issue #179.
   A fresh defer frame is pushed for NODE, and the deferred expressions registered while
   lowering it are emitted in LIFO order after the instructions that compute its value, so
   the value survives the cleanup. Returns (values instructions atom type)."
  (let* ((frame (lower-defer-frame-new))
         (*lower-defer-frames* (cons frame *lower-defer-frames*)))
    (multiple-value-bind (instructions atom type) (lower-expr node env wanted)
      (values (append instructions (lower-defer-flush frame)) atom type))))

(defun lower-scoped-tail (node env)
  "Lower one tail expression as the body of its own lexical scope of issue #179.
   A fresh defer frame is pushed for NODE, and the deferred sequences registered while
   lowering it are emitted before every return and every recur of the tail, because both
   edges leave the scope. Returns the terminating Core IR instruction list."
  (let* ((frame (lower-defer-frame-new))
         (*lower-defer-frames* (cons frame *lower-defer-frames*)))
    (lower-defer-insert (lower-tail node env) frame '("return" "recur"))))

(defun lower-node-uses-ownership-p (node)
  "True when surface AST NODE contains any (own ...), (borrow ...), or (borrow-mut ...)
   type or expression form."
  (cond
    ((null node) nil)
    ((node-list-p node)
     (let ((kids (node-children node)))
       (or (member (node-symbol-name (first kids))
                   '("own" "borrow" "borrow-mut") :test #'string=)
           (some #'lower-node-uses-ownership-p kids))))
    (t nil)))

(defun lower-scope-marker (head id source &optional result-atom)
  "Build a zero-cost Core IR scope boundary marker instruction.
   On scope-exit, an optional RESULT-ATOM symbol is promoted to the enclosing scope so a
   let expression can return an owned value without disposing it early."
  (let ((args (list (lower-sym head source)
                    (make-ast-node :int (list :value id :type "i32"
                                              :raw (format nil "~Di32" id))
                                   (lower-span-of source)))))
    (when (and result-atom (node-symbol-name result-atom))
      (setf args (append args (list result-atom))))
    (lower-form args source)))

(defun lower-defer-check-owner-move (atom cur-depth source)
  "Reject moving an owner owned by an enclosing scope inside a deferred expression."
  (let* ((name (and atom (node-symbol-name atom)))
         (entry (and name (assoc name *lower-owner-depths* :test #'string=))))
    (when (and entry
               (ir-type-contains-own-p (cadr entry))
               (< (cddr entry) cur-depth))
      (lower-diag (or atom source)
                  :expected "a borrow of the enclosing owner or a move of a same/inner-scope owner"
                  :found (format nil "deferred move of enclosing owner ~A" name)
                  :message (format nil "Deferred expression cannot move owner ~A owned by an enclosing scope." name)
                  :repair-hint (format nil "borrow ~A inside defer, or move ~A explicitly after the inner scope exits" name name)
                  :code "DRG-E3003"))))

(defun lower-defer-check-moves (instructions cur-depth source)
  "Scan deferred Core IR INSTRUCTIONS for moves of enclosing-scope owners."
  (dolist (inst instructions)
    (when (node-list-p inst)
      (let* ((kids (node-children inst))
             (head (node-symbol-name (first kids))))
        (cond
          ((null head) nil)
          ((member head '("borrow" "borrow-mut") :test #'string=) nil)
          ((string= head "call")
           (dolist (arg (cddr kids))
             (lower-defer-check-owner-move arg cur-depth source)))
          ((string= head "call-indirect")
           (dolist (arg (cddr kids))
             (lower-defer-check-owner-move arg cur-depth source)))
          ((string= head "global-set")
           (lower-defer-check-owner-move (third kids) cur-depth source))
          ((member head '("opt/some" "res/ok" "res/err") :test #'string=)
           (lower-defer-check-owner-move (car (last kids)) cur-depth source))
          ((string= head "let")
           (let ((rhs (if (= (length kids) 4) (fourth kids) (third kids))))
             (if (node-list-p rhs)
                 (lower-defer-check-moves (list rhs) cur-depth source)
                 (lower-defer-check-owner-move rhs cur-depth source))))
          ((member head '("if" "then" "else" "block" "loop") :test #'string=)
           (lower-defer-check-moves (rest kids) cur-depth source))
          (t nil))))))

(defun lower-borrow-expr (node env head)
  "Lower one surface (borrow expr) or (borrow-mut expr) form of issue #180."
  (let* ((kids (node-children node))
         (operand (second kids)))
    (cond
      ((/= (length kids) 2)
       (lower-diag node
                   :expected (format nil "(~A expr)" head)
                   :found (lower-describe node)
                   :message (format nil "A ~A expression takes exactly one operand." head)
                   :repair-hint (format nil "write (~A h)" head)
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (multiple-value-bind (op-instructions op-atom op-type)
           (lower-expr operand env)
         (cond
           ((or (null op-atom) (null op-type))
            (values op-instructions nil nil))
           (t
            (let* ((borrow-type (format nil "(~A ~A)" head op-type))
                   (temp (lower-fresh-temp borrow-type node))
                   (form (lower-form (list (lower-sym head node) op-atom) node))
                   (bound (lower-bind (ast-node-value temp) borrow-type form node)))
              (values (append op-instructions (list bound)) temp borrow-type)))))))))

(defun lower-with-lock-expr (node env)
  "Lower one surface (with-lock M EXPR ...) form of issue #188 into a Core IR
   (with-lock M body...) form so the checker enforces DRG-E3022 and the C99 emitter
   releases the lock on every exit edge."
  (let* ((kids (node-children node))
         (lock-node (second kids))
         (body-nodes (cddr kids)))
    (cond
      ((null lock-node)
       (lower-diag node
                   :expected "(with-lock mutex expr ...)"
                   :found "no mutex operand"
                   :message "A with-lock form requires a mutex handle expression."
                   :repair-hint "write (with-lock mutex expr ...)"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (let* ((lock-sym (and (eq :symbol (ast-node-kind lock-node))
                             (node-symbol-name lock-node)))
              (lock-const (and lock-sym (lower-const-lookup lock-sym))))
         (multiple-value-bind (lock-ins lock-atom lock-type)
             (if lock-const
                 (values '()
                         (lower-form (list (lower-sym "global-get" lock-node)
                                           (lower-sym lock-sym lock-node))
                                     lock-node)
                         (second lock-const))
                 (lower-expr lock-node env))
           (cond
             ((null lock-atom) (values lock-ins nil nil))
             ((and lock-type (not (string= lock-type "i32")))
              (lower-diag lock-node
                          :expected "i32"
                          :found lock-type
                          :message "The lock expression of with-lock must have type i32."
                          :repair-hint "pass an i32 mutex handle word"
                          :code "DRG-E3003")
              (values lock-ins nil nil))
             (t
              (let ((body-ins '())
                    (last-atom (lower-unit node))
                    (last-type "unit")
                    (ok t))
                (dolist (expr body-nodes)
                  (multiple-value-bind (eins eatom etype) (lower-expr expr env)
                    (if (null eatom)
                        (setf ok nil)
                        (progn
                          (setf body-ins (append body-ins eins))
                          (setf last-atom eatom)
                          (setf last-type etype)))))
                (if (not ok)
                    (values lock-ins nil nil)
                    (let* ((block-body (append body-ins (list last-atom)))
                           (wl-form (lower-form (cons (lower-sym "with-lock" node)
                                                      (cons lock-atom block-body))
                                                node)))
                      (if (string= last-type "unit")
                          (values (append lock-ins (list wl-form)) (lower-unit node) "unit")
                          (let ((temp (lower-fresh-temp last-type node)))
                            (values (append lock-ins
                                            (list (lower-bind (ast-node-value temp)
                                                              last-type wl-form node)))
                                    temp last-type))))))))))))))

(defun lower-defer-expr (node env)
  "Lower one surface (defer expr) form of issue #179 into no instructions of its own.
   The instruction sequence of EXPR is registered on the defer frame of the innermost
   lexical scope and emitted there at every exit edge of that scope in LIFO order. EXPR
   MUST have type unit, so a deferred expression never discards a value silently; any other
   type is DRG-E3003. Returns (values instructions atom type) with no instructions and the
   unit literal atom, because the form itself evaluates to unit."
  (let* ((kids (node-children node))
         (expr (second kids)))
    (cond
      ((or (null expr) (not (null (cddr kids))))
       (lower-diag node
                   :expected "(defer expr)"
                   :found (lower-describe node)
                   :message "A defer form takes exactly one expression."
                   :repair-hint "write (defer (release h))"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atom type) (lower-expr expr env)
         (cond
           ((null atom) (values '() nil nil))
           ((not (equal type "unit"))
            (lower-diag node
                        :expected "a deferred expression of type unit"
                        :found (or type "an expression with no type")
                        :message "A deferred expression must have type unit, because its value is never read."
                        :repair-hint "defer a unit expression such as a call to a cleanup function"
                        :code "DRG-E3003")
            (values '() nil nil))
           ((null (progn
                    (when *lower-ownership-used-p*
                      (lower-defer-check-moves instructions (length *lower-defer-frames*) node))
                    (lower-defer-register instructions)))
            (lower-diag node
                        :expected "a defer inside the body of a function"
                        :found "no active lexical scope"
                        :message "A defer form must sit inside the body of a function."
                        :repair-hint "move the defer into the body of a def-fn"
                        :code "DRG-E4001")
            (values '() nil nil))
           (t (values '() (lower-unit node) "unit"))))))))

;;; -------------------------------------------------------------------------------------
;;; The (unsafe ...) block of issue #181
;;; -------------------------------------------------------------------------------------
;;; An unsafe block is the surface form
;;;
;;;     (unsafe EXPR ...)
;;;
;;; of docs/CAPABILITIES.md section 8.3. Its body is a sequence of expressions in the same
;;; scope and with the same value and result as a (do ...) block: every expression but the
;;; last one must have type unit, because its value is never read, and the last one is the
;;; value of the block. The block is the lexical scope of the capability, so it lowers to
;;; no Core IR instruction of its own: a module that spells no unsafe block emits exactly
;;; the bytes it emitted before the extension landed.
;;;
;;; The declaration is the only way a function acquires the capability. A block inside a
;;; function that does not list unsafe in its effect set is DRG-E3004 at the declaration,
;;; reported before any expression inside the block is lowered, and a declared unsafe tag
;;; that no block and no call to an unsafe function needs is DRG-E3004 as well.

(defun lower-unsafe-body (expressions env)
  "Lower the EXPRESSION sequence of one surface (unsafe ...) block in ENV.
   Returns (values instructions atom type) of the last expression, with the instructions
   of every earlier expression emitted before it. An earlier expression that does not have
   type unit is DRG-E3003, because its value is never read."
  (let ((instructions '())
        (ok t))
    (dolist (expression (butlast expressions))
      (multiple-value-bind (part atom type) (lower-expr expression env)
        (cond
          ((null atom) (setf ok nil))
          ((not (equal type "unit"))
           (lower-diag expression
                       :expected "an expression of type unit"
                       :found (or type "an expression with no type")
                       :message "Every expression of an unsafe block but the last one ~
                                 must have type unit."
                       :repair-hint "drop the value of the earlier expression, or bind it with let"
                       :code "DRG-E3003")
           (setf ok nil))
          (t (setf instructions (append instructions part))))))
    (if (not ok)
        (values '() nil nil)
        (multiple-value-bind (part atom type) (lower-expr (car (last expressions)) env)
          (if (null atom)
              (values '() nil nil)
              (values (append instructions part) atom type))))))

(defun lower-unsafe-expr (node env)
  "Lower one surface (unsafe EXPR ...) block of issue #181 in ENV.
   Returns (values instructions atom type). An empty block is DRG-E3003, and a block inside
   a function whose effect set does not name the unsafe capability is DRG-E3004 at the
   declaration of that function."
  (let ((expressions (rest (node-children node))))
    (cond
      ((null expressions)
       (lower-diag node
                   :expected "(unsafe EXPR ...)"
                   :found "an empty unsafe block"
                   :message "An unsafe block requires at least one expression."
                   :repair-hint "write the expression the block encloses"
                   :code "DRG-E3003")
       (values '() nil nil))
      ((not *lower-unsafe-declared-p*)
       (lower-diag (or *lower-current-fn-node* node)
                   :expected '("unsafe")
                   :found "no unsafe effect declared"
                   :message (format nil "An unsafe block requires the unsafe effect, ~
                                         which ~A does not declare."
                                    (or *lower-current-fn-name* "the enclosing function"))
                   :repair-hint (format nil "declare the unsafe effect on ~A, or ~
                                             remove the unsafe block"
                                        (or *lower-current-fn-name* "the function"))
                   :code "DRG-E3004")
       (values '() nil nil))
      (t
       (setf *lower-unsafe-used-p* t)
       (let ((*lower-unsafe-block-depth* (1+ *lower-unsafe-block-depth*)))
         (lower-unsafe-body expressions env))))))

;;; -------------------------------------------------------------------------------------
;;; The unsafe operation kinds of issue #181
;;; -------------------------------------------------------------------------------------
;;; docs/CAPABILITIES.md section 8.2 fixes the closed set of operation kinds that need
;;; unsafe. This stage of #181 gives two of them a surface spelling and gates them:
;;;
;;;   (unsafe-cast T x)          the raw pointer cast, lowered to the raw-cast instruction
;;;   (unchecked-get ptr Name i) the unchecked index, the array access without the trap
;;;   (unchecked-set ptr Name i v)
;;;
;;; Both spellings are provided by the language, so they are recognised by name the way
;;; the linear memory primitives and the typed pointer primitives are. Outside an
;;; (unsafe ...) block of section 8.3 each one is DRG-E3004, and the diagnostic names the
;;; operation kind, the enclosing symbol, and the span of the form. Inside a block they
;;; lower to instructions the checker and both backends already know, so neither backend
;;; gains a new opcode and the emitted bytes of a program that uses no unsafe operation
;;; do not move by one byte.

(defun lower-unsafe-operation-allowed-p (node kind)
  "True when the operation kind KIND of docs/CAPABILITIES.md section 8.2 at NODE is
   written inside an (unsafe ...) block. Otherwise records DRG-E3004, naming the operation
   kind, the enclosing symbol, and the span of the form, and returns nil."
  (cond
    ((> *lower-unsafe-block-depth* 0) t)
    (t
     (lower-diag node
                 :expected "an enclosing (unsafe ...) block"
                 :found (format nil "the ~A outside any unsafe block" kind)
                 :message (format nil "The ~A operation of ~A is outside any unsafe ~
                                       block; the unsafe capability of docs/CAPABILITIES.md ~
                                       section 8.2 requires one."
                                  kind
                                  (or *lower-current-fn-name* "the enclosing function"))
                 :repair-hint (format nil "wrap the ~A in an (unsafe ...) block and ~
                                           declare the unsafe effect on ~A"
                                      kind
                                      (or *lower-current-fn-name* "the function"))
                 :code "DRG-E3004")
     nil)))

(defun lower-unsafe-word-type-p (type)
  "True when TYPE is one i32 word a raw pointer cast may name.
   An integer address is i32 or u32 and a typed pointer is (ptr T) or (mut-ptr T), so both
   ends of the cast are one address word of docs/ABI.md section 5.1 and the cast is the
   same width reinterpretation the raw-cast instruction of the checker accepts."
  (and (stringp type)
       (or (member type '("i32" "u32") :test #'string=)
           (ir-ptr-type-p type))))

(defun lower-unsafe-cast-expr (node env)
  "Lower one surface (unsafe-cast T x) form of issue #181 into one Core IR raw-cast.
   Returns (values instructions atom type). The target type T and the type of the operand
   must both be a word type, and the form is DRG-E3004 outside an (unsafe ...) block."
  (let* ((kids (node-children node))
         (args (rest kids)))
    (cond
      ((/= (length args) 2)
       (lower-diag node
                   :expected "(unsafe-cast TYPE value)"
                   :found (format nil "~D arguments" (length args))
                   :message "A raw pointer cast takes a target type and a value."
                   :repair-hint "write (unsafe-cast i32 p)")
       (values '() nil nil))
      (t
       (let* ((type-node (first args))
              (target (lower-type-name type-node)))
         (cond
           ((null target)
            (lower-diag type-node
                        :expected "an i32, u32, (ptr T), or (mut-ptr T) type"
                        :found (lower-describe type-node)
                        :message "The target type of unsafe-cast must be an i32 word type."
                        :repair-hint "cast between an integer address and a typed pointer"
                        :code "DRG-E3003")
            (values '() nil nil))
           ((not (lower-unsafe-word-type-p target))
            (lower-diag type-node
                        :expected "an i32, u32, (ptr T), or (mut-ptr T) type"
                        :found target
                        :message "A raw pointer cast only reinterprets one i32 address word."
                        :repair-hint "cast between an integer address and a typed pointer"
                        :code "DRG-E3003")
            (values '() nil nil))
           ((not (lower-unsafe-operation-allowed-p node "raw pointer cast"))
            (values '() nil nil))
           (t
            (multiple-value-bind (instructions atoms) (lower-argument-atoms (rest args) env)
              (let* ((value (first atoms))
                     (value-type (and value (lower-atom-type value env))))
                (cond
                  ((null value) (values instructions nil nil))
                  ((not (lower-unsafe-word-type-p value-type))
                   (lower-diag node
                               :expected "an i32, u32, (ptr T), or (mut-ptr T) value"
                               :found (or value-type "an operand with no type")
                               :message "A raw pointer cast reinterprets one i32 address word ~
                                         and accepts no other operand."
                               :repair-hint "cast an integer address or a typed pointer"
                               :code "DRG-E3003")
                   (values instructions nil nil))
                  (t
                   (let* ((instruction
                            (lower-form (list (lower-sym "raw-cast" node)
                                              (lower-sym target node)
                                              value)
                                        node))
                          (temp (lower-fresh-temp target node)))
                     (values (append instructions
                                     (list (lower-bind (ast-node-value temp) target
                                                       instruction node)))
                             temp
                             target)))))))))))))

(defun lower-unchecked-access-expr (node env kind)
  "Lower a surface (unchecked-get ptr Name idx) or (unchecked-set ptr Name idx val) form.
   KIND is :load or :store. The access is the checked array access of docs/ABI.md section
   4.2 without the bounds trap, so the address is the element pointer plus the index times
   the stride and the transfer is the mem-load or mem-store primitive of the element type.
   Both are instructions the checker and both backends already emit, so the form adds no
   new opcode to either backend, and an index that leaves the linear memory is still the
   deterministic trap both backends give every memory access. Outside an (unsafe ...)
   block the form is DRG-E3004."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (pointer-node (second kids))
         (type-node (third kids))
         (index-node (fourth kids))
         (value-node (fifth kids))
         (type-name (node-symbol-name type-node))
         (decl (and type-name (lower-array-decl type-name)))
         (wanted (if (eq kind :store) 5 4)))
    (cond
      ((/= (length kids) wanted)
       (lower-diag node
                   :expected (if (eq kind :store)
                                 "(unchecked-set ptr Name idx val)"
                                 "(unchecked-get ptr Name idx)")
                   :found (lower-describe node)
                   :message (format nil "An ~A form takes ~D operands." head (- wanted 1))
                   :repair-hint (if (eq kind :store)
                                    "write (unchecked-set ptr Vec4 idx val)"
                                    "write (unchecked-get ptr Vec4 idx)"))
       (values '() nil nil))
      ((null type-name)
       (lower-diag type-node
                   :expected "an array type name symbol"
                   :found (lower-describe type-node)
                   :message (format nil "An ~A form must name the array type." head)
                   :repair-hint "name a type declared by a def-array member")
       (values '() nil nil))
      ((null decl)
       (lower-diag type-node
                   :expected "an array declared by def-array in this module"
                   :found type-name
                   :message (format nil "The array type ~A is not declared in this module."
                                    type-name)
                   :repair-hint "declare it with (def-array name T N)")
       (values '() nil nil))
      ((not (lower-unsafe-operation-allowed-p node "unchecked index"))
       (values '() nil nil))
      (t
       (multiple-value-bind (indexed-instructions indexed-atoms)
           (lower-argument-atoms (list pointer-node index-node) env)
         (multiple-value-bind (value-instructions value-atoms)
             (if (eq kind :store)
                 (lower-argument-atoms (list value-node) env)
                 (values '() '()))
           (let* ((pointer (first indexed-atoms))
                  (index (second indexed-atoms))
                  (value (first value-atoms))
                  (element (car decl))
                  (length (cdr decl)))
             (multiple-value-bind (stride align total)
                 (ir-array-layout element length)
               (declare (ignore align total))
               (let ((spec (and stride (ir-array-memory-op element kind))))
                 (cond
                   ((or (null pointer) (null index)
                        (and (eq kind :store) (null value)))
                    (values (append indexed-instructions value-instructions) nil nil))
                   ((or (null spec) (null stride))
                    (lower-diag node
                                :expected "an array whose element type has a memory carrier"
                                :found (or element "an unknown element type")
                                :message (format nil "The element type of ~A has no memory ~
                                                   transfer of its own." type-name)
                                :repair-hint "use an array of scalar elements"
                                :code "DRG-E3003")
                    (values (append indexed-instructions value-instructions) nil nil))
                   (t
                    (let* ((instructions
                             (append indexed-instructions value-instructions))
                           (offset-temp (lower-fresh-temp "i32" node))
                           (address-temp (lower-fresh-temp "i32" node)))
                      (setf instructions
                            (append instructions
                                    (list (lower-bind
                                           (ast-node-value offset-temp) "i32"
                                           (lower-form
                                            (list (lower-sym "i32.mul" node)
                                                  index
                                                  (lower-struct-int stride node))
                                            node)
                                           node))
                                    (list (lower-bind
                                           (ast-node-value address-temp) "i32"
                                           (lower-form
                                            (list (lower-sym "i32.add" node)
                                                  pointer
                                                  offset-temp)
                                            node)
                                           node))))
                      (if (eq kind :store)
                          (values (append instructions
                                          (list (lower-form
                                                 (list (lower-sym (first spec) node)
                                                       address-temp
                                                       value)
                                                 node)))
                                  (lower-unit node)
                                  "unit")
                          (let ((temp (lower-fresh-temp element node)))
                            (values (append instructions
                                            (list (lower-bind
                                                   (ast-node-value temp) element
                                                   (lower-form
                                                    (list (lower-sym (first spec) node)
                                                          address-temp)
                                                    node)
                                                   node)))
                                    temp
                                    element)))))))))))))))

(declaim (ftype (function (t t) t) lower-fn-ref-p))
(declaim (ftype (function (t t) (values t t t)) lower-fn-ref-expr))
(declaim (ftype (function (t t t) t) lower-fn-type-name))

(defun lower-expr (node env &optional wanted)
  "Lower one surface expression in ENV.
   WANTED is the Core IR type the context expects, used only when the expression
   itself does not determine its type. Returns (values instructions atom type) where
   instructions is a list of Core IR instruction nodes that compute the value of NODE
   into the atom ATOM, and TYPE is the Core IR type text of that atom."
  (cond
    ((null node) (values '() nil nil))
    ((not (node-list-p node))
     (let* ((name (and (eq :symbol (ast-node-kind node))
                       (node-symbol-name node)))
            (const (and name (lower-const-lookup name))))
       (cond
         (const (lower-global-get-expr node const))
         ((and name (lower-fn-ref-p name env))
          (lower-fn-ref-expr node name))
         (t (values '() node (lower-atom-type node env))))))
    (t
     (let* ((kids (node-children node))
            (head (node-symbol-name (first kids))))
       (cond
         ((null head)
          (lower-diag node
                      :expected "a surface expression headed by a symbol"
                      :found (lower-describe node)
                      :message "A surface expression must start with a symbol."
                      :repair-hint "start the form with let, if, or a function name")
          (values '() nil nil))
         ((string= head "let") (lower-let node env wanted))
         ((string= head "if") (lower-if node env wanted))
         ((string= head "loop")
          (lower-diag node
                      :expected "a loop in tail position"
                      :found "a loop used as a value"
                      :message "A surface loop has no value of its own, so it must be in tail position."
                      :repair-hint "make the loop the body of the function, or move it out of the expression")
          (values '() nil nil))
         ((string= head "recur")
          (lower-diag node
                      :expected "a recur in the tail position of a loop body"
                      :found "a recur used as a value"
                      :message "A surface recur jumps back to the loop header, so it has no value and must be in tail position."
                      :repair-hint "write the recur as an arm of the conditional that ends the loop body")
          (values '() nil nil))
         ((member head *lower-unsupported-expression-heads* :test #'string=)
          (lower-diag node
                      :expected "a surface expression inside the v0.1 lowering subset"
                      :found head
                      :message (format nil "The surface form ~A is outside the v0.1 lowering subset."
                                       head)
                      :repair-hint "use literals, symbol references, typed operators, calls, let, and if")
          (values '() nil nil))
         ((lower-memory-primitive-p head) (lower-memory-primitive node env))
         ((string= head "global-set") (lower-global-set-expr node env))
         ((string= head "callback-ref") (lower-callback-ref-expr node env))
         ((string= head "slice-get") (lower-slice-get-expr node env))
         ((lower-pointer-primitive-p head env)
          (cond
            ((string= head "addr-of") (lower-addr-of-expr node env))
            ((string= head "ptr-read") (lower-ptr-read-expr node env))
            (t (lower-ptr-write-expr node env))))
         ((lower-pointer-arith-p head env)
          (if (lower-pointer-arith-unchecked-p head)
              (lower-pointer-arith-unchecked-expr node env)
              (lower-pointer-arith-expr node env)))
         ((string= head "struct-size") (lower-struct-size-expr node env))
         ((string= head "field-get") (lower-field-access-expr node env :load))
         ((string= head "field-set") (lower-field-access-expr node env :store))
         ((member head '("array-size" "array-len") :test #'string=)
          (lower-array-const-expr node env head))
         ((string= head "array-get") (lower-array-access-expr node env :load))
         ((string= head "array-set") (lower-array-access-expr node env :store))
         ((member head '("enum-size" "enum-tag") :test #'string=)
          (lower-enum-const-expr node env head))
         ((string= head "enum-set") (lower-enum-access-expr node env :set))
         ((string= head "enum-is") (lower-enum-access-expr node env :is))
         ((string= head "enum-payload") (lower-enum-access-expr node env :payload))
         ((string= head "match") (lower-match-expr node env wanted))
         ((string= head "closure") (lower-closure-expr node env))
         ((string= head "closure-call") (lower-closure-call-expr node env))
         ((string= head "to-dyn") (lower-to-dyn-expr node env))
         ((string= head "dyn-call") (lower-dyn-call-expr node env))
         ((lower-opt-res-constructor-p head) (lower-opt-or-res-constructor node env))
         ((string= head "try") (lower-try-expr node env))
         ((string= head "defer") (lower-defer-expr node env))
         ((string= head "with-lock") (lower-with-lock-expr node env))
         ((member head '("borrow" "borrow-mut") :test #'string=)
          (lower-borrow-expr node env head))
         ((string= head "unsafe") (lower-unsafe-expr node env))
         ((string= head "unsafe-cast") (lower-unsafe-cast-expr node env))
         ((string= head "unchecked-get") (lower-unchecked-access-expr node env :load))
         ((string= head "unchecked-set") (lower-unchecked-access-expr node env :store))
         ((lower-operator-name-p head) (lower-operator node env))
         (t (lower-call node env)))))))

(defun lower-argument-atoms (args env)
  "Lower ARGS of one operator or call left to right.
   Returns (values instructions atoms) with the atoms in source order."
  (let ((instructions '())
        (atoms '()))
    (dolist (arg args)
      (multiple-value-bind (arg-instructions arg-atom) (lower-expr arg env)
        (setf instructions (append instructions arg-instructions))
        (push arg-atom atoms)))
    (values instructions (nreverse atoms))))

(defun lower-operator (node env)
  "Lower a nested typed operator such as (i32.add (i32.mul x y) 1i32) into ANF."
  (let* ((kids (node-children node))
         (opcode (node-symbol-name (first kids)))
         (args (rest kids)))
    (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
      (let ((type (lower-operator-result-type opcode)))
        (cond
          ((not (member (length args) '(1 2)))
           (lower-diag node
                       :expected "a unary or binary typed operator"
                       :found (format nil "~D operands" (length args))
                       :message (format nil "The operator ~A requires one or two operands." opcode)
                       :repair-hint "supply exactly one or two operands")
           (values instructions nil nil))
          ((some #'null atoms) (values instructions nil nil))
          (t
           (let* ((temp (lower-fresh-temp type node))
                  (instruction (lower-form (cons (lower-sym opcode node) atoms) node)))
             (values (append instructions
                             (list (lower-bind (ast-node-value temp) type instruction node)))
                     temp
                     type))))))))

(defun lower-memory-primitive-p (name)
  "True when name is one of the primitive heads the surface lowerer provides, meaning a
   linear memory primitive of *ir-memory-ops*, an arena primitive of issue #66, or a view
   primitive of issue #67."
  (and (stringp name)
       (not (null (assoc name *lower-primitives* :test #'string=)))))

(defun lower-slice-get-expr (node env)
  "Lower a surface (slice-get s idx) into one Core IR slice-get instruction.
   The result type is the element type of the slice operand, so the temporary the
   instruction binds carries that element type and the checker can verify the binding."
  (let* ((kids (node-children node))
         (args (rest kids)))
    (cond
      ((/= (length args) 2)
       (lower-diag node
                   :expected "2 arguments"
                   :found (format nil "~D arguments" (length args))
                   :message "The primitive slice-get requires two arguments."
                   :repair-hint "write (slice-get xs idx)")
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((view-atom (first atoms))
                (index-atom (second atoms))
                (view-type (and view-atom (lower-atom-type view-atom env)))
                (element (and view-type (ir-slice-element-type view-type))))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null element)
              (lower-diag node
                          :expected "a slice operand"
                          :found (or view-type "an unknown type")
                          :message "The first argument of slice-get must have a slice type."
                          :repair-hint "pass a value declared with a (slice T) type")
              (values instructions nil nil))
             (t
              (let* ((instruction
                       (lower-form (list (lower-sym "slice-get" node)
                                         view-atom index-atom)
                                   node))
                     (temp (lower-fresh-temp element node)))
                (values (append instructions
                                (list (lower-bind (ast-node-value temp) element
                                                  instruction node)))
                        temp
                        element))))))))))

(defun lower-pointer-primitive-p (head env)
  "True when HEAD names one of the typed pointer primitives of issue #169.
   The three names addr-of, ptr-read, and ptr-write are provided by the language, but a
   module is free to declare a def-fn of the same name: stdlib/algo.drg, stdlib/bitset.drg,
   stdlib/btree.drg, and stdlib/collections.drg each declare a two argument addr-of over a
   flat i32 element offset. A name that the module declares as a function, or that a
   parameter or let binding of the enclosing scope shadows, stays an ordinary call, so the
   pointer primitive only applies to a name the module left alone."
  (and (stringp head)
       (member head '("addr-of" "ptr-read" "ptr-write") :test #'string=)
       (null (assoc head *lower-fn-table* :test #'string=))
       (null (assoc head env :test #'string=))))

(defun lower-addr-of-expr (node env)
  "Lower a surface (addr-of place) into one Core IR addr-of instruction.
   PLACE must be an atom whose type has a memory carrier, and the pointer type the
   instruction produces is the (mut-ptr T) of docs/SPEC.md section 3.4 for the type T of
   the place, so the temporary the instruction binds carries that pointer type and the
   checker can verify the binding."
  (let* ((kids (node-children node))
         (args (rest kids)))
    (cond
      ((/= (length args) 1)
       (lower-diag node
                   :expected "1 argument"
                   :found (format nil "~D arguments" (length args))
                   :message "The primitive addr-of requires one argument."
                   :repair-hint "write (addr-of x)")
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((place-atom (first atoms))
                (place-type (and place-atom (lower-atom-type place-atom env))))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null place-type)
              (lower-diag place-atom
                          :expected "a place that names a bound local"
                          :found (lower-describe place-atom)
                          :message "The place of addr-of must be a bound local."
                          :repair-hint "address a local bound by let or a parameter"
                          :code "DRG-E3003")
              (values instructions nil nil))
             ((null (ir-field-carrier-type place-type))
              (lower-diag place-atom
                          :expected "a place whose type has a memory carrier"
                          :found place-type
                          :message "The place of addr-of must have a type with a storage carrier."
                          :repair-hint "address a scalar place such as an i32 local"
                          :code "DRG-E3003")
              (values instructions nil nil))
             (t
              (let* ((pointer-type (format nil "(mut-ptr ~A)" place-type))
                     (instruction (lower-form (list (lower-sym "addr-of" node) place-atom)
                                              node))
                     (temp (lower-fresh-temp pointer-type node)))
                (values (append instructions
                                (list (lower-bind (ast-node-value temp) pointer-type
                                                  instruction node)))
                        temp
                        pointer-type))))))))))

(defun lower-ptr-read-expr (node env)
  "Lower a surface (ptr-read p) into one Core IR ptr-read instruction.
   The result type is the type the pointer operand points at, so the temporary the
   instruction binds carries that type. A nullable (opt (ptr T)) operand is rejected with
   DRG-E3003 here as well as in the checker, because the opt has to be eliminated through
   match or try before it is dereferenced."
  (let* ((kids (node-children node))
         (args (rest kids)))
    (cond
      ((/= (length args) 1)
       (lower-diag node
                   :expected "1 argument"
                   :found (format nil "~D arguments" (length args))
                   :message "The primitive ptr-read requires one argument."
                   :repair-hint "write (ptr-read p)")
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((pointer-atom (first atoms))
                (pointer-type (and pointer-atom (lower-atom-type pointer-atom env)))
                (pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null pointee)
              (lower-diag node
                          :expected "a (ptr T) or (mut-ptr T) operand"
                          :found (or pointer-type "an unknown type")
                          :message "The operand of ptr-read must be a typed pointer."
                          :repair-hint "declare the operand as (ptr T) or (mut-ptr T), or eliminate the opt first"
                          :code "DRG-E3003")
              (values instructions nil nil))
             (t
              (let* ((instruction (lower-form (list (lower-sym "ptr-read" node) pointer-atom)
                                              node))
                     (temp (lower-fresh-temp pointee node)))
                (values (append instructions
                                (list (lower-bind (ast-node-value temp) pointee
                                                  instruction node)))
                        temp
                        pointee))))))))))

(defun lower-ptr-write-constraints (node pointer-type value-type)
  "Report the type errors of one surface (ptr-write p value) form and return true when
   the form is well typed. Writing through an immutable (ptr T) is DRG-E3003 and so is a
   value whose type disagrees with the pointee type."
  (let ((pointee (and pointer-type (ir-ptr-pointee-type pointer-type))))
    (cond
      ((null pointee)
       (lower-diag node
                   :expected "a (mut-ptr T) operand"
                   :found (or pointer-type "an unknown type")
                   :message "The pointer operand of ptr-write must be a typed pointer."
                   :repair-hint "declare the pointer as (mut-ptr T), or eliminate the opt first"
                   :code "DRG-E3003")
       nil)
      ((not (ir-ptr-mutable-p pointer-type))
       (lower-diag node
                   :expected "(mut-ptr T)"
                   :found pointer-type
                   :message "Writing through an immutable (ptr T) is not allowed."
                   :repair-hint "declare the pointer as (mut-ptr T) or take the address with addr-of"
                   :code "DRG-E3003")
       nil)
      ((and value-type (not (string= value-type pointee)))
       (lower-diag node
                   :expected pointee
                   :found value-type
                   :message (format nil "ptr-write requires a ~A value." pointee)
                   :repair-hint (format nil "pass a ~A value" pointee)
                   :code "DRG-E3003")
       nil)
      (t t))))

(defun lower-ptr-write-expr (node env)
  "Lower a surface (ptr-write p value) into one Core IR ptr-write instruction.
   A store has type unit, so it becomes a bare instruction like a memory store and the
   form itself yields the unit literal."
  (let* ((kids (node-children node))
         (args (rest kids)))
    (cond
      ((/= (length args) 2)
       (lower-diag node
                   :expected "2 arguments"
                   :found (format nil "~D arguments" (length args))
                   :message "The primitive ptr-write requires two arguments."
                   :repair-hint "write (ptr-write p value)")
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((pointer-atom (first atoms))
                (value-atom (second atoms))
                (pointer-type (and pointer-atom (lower-atom-type pointer-atom env)))
                (value-type (and value-atom (lower-atom-type value-atom env))))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null (lower-ptr-write-constraints node pointer-type value-type))
              (values instructions nil nil))
             (t
              (let ((instruction (lower-form (list (lower-sym "ptr-write" node)
                                                  pointer-atom value-atom)
                                             node)))
                (values (append instructions (list instruction))
                        (lower-unit node)
                        "unit"))))))))))

(defun lower-pointer-arith-p (head env)
  "True when HEAD names one of the pointer arithmetic primitives of issue #172.
   Like the three typed pointer primitives of issue #169 a module is free to declare a
   def-fn of the same name, and a name the module declared or a scope binding shadows
   stays an ordinary call."
  (and (stringp head)
       (or (member head *lower-pointer-arith-primitives* :test #'string=)
           (member head *lower-pointer-arith-unchecked-primitives* :test #'string=))
       (null (assoc head *lower-fn-table* :test #'string=))
       (null (assoc head env :test #'string=))))

(defun lower-pointer-arith-unchecked-p (head)
  "True when HEAD names one of the unchecked pointer arithmetic forms of issue #172."
  (and (stringp head)
       (member head *lower-pointer-arith-unchecked-primitives* :test #'string=)))

(defun lower-pointer-arith-expr (node env)
  "Lower one pointer arithmetic primitive of issue #172 to its Core IR instruction.
   The result type of ptr-add, ptr-offset, and ptr-sub is the pointer type of the first
   operand, ptr-diff yields i64 as docs/POINTER_ARITH.md section 2.5 fixes, and slice-sub
   yields the slice type of its source view."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (args (rest kids))
         (arity (if (string= head "slice-sub") 3 2)))
    (cond
      ((/= (length args) arity)
       (lower-diag node
                   :expected (format nil "~D arguments" arity)
                   :found (format nil "~D arguments" (length args))
                   :message (format nil "The primitive ~A requires ~D arguments." head arity)
                   :repair-hint (if (= arity 3)
                                    "write (slice-sub s start end)"
                                    "write (ptr-add p n)"))
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((first-type (and (first atoms) (lower-atom-type (first atoms) env)))
                (count-type (and (second atoms) (lower-atom-type (second atoms) env)))
                (count-p (member head '("ptr-add" "ptr-offset" "ptr-sub") :test #'string=))
                (result-type (cond
                               ((string= head "ptr-diff") "i64")
                               ((string= head "slice-sub")
                                (and first-type (ir-slice-element-type first-type) first-type))
                               ((and first-type (ir-ptr-type-p first-type)) first-type)
                               (t nil)))
                (core-head (if (string= head "ptr-add") "ptr-offset" head)))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null result-type)
              (lower-diag (or (first args) node)
                          :expected (if (string= head "slice-sub")
                                        "a (slice T) operand"
                                        "a (ptr T) or (mut-ptr T) operand")
                          :found (or first-type "an unknown type")
                          :message (format nil "The first argument of ~A has no type this primitive accepts."
                                           head)
                          :repair-hint (if (string= head "slice-sub")
                                           "pass a value declared with a (slice T) type"
                                           "pass a value declared with a (ptr T) or (mut-ptr T) type")
                          :code "DRG-E3003")
              (values instructions nil nil))
             ((and count-p count-type (not (string= count-type "i32")))
              ;; The element count of the checked arithmetic is an i32 element count, the
              ;; rule of docs/POINTER_ARITH.md section 2.3, so a count of another type is
              ;; DRG-E3003 here as well as in the checker.
              (lower-diag (or (second args) node)
                          :expected "i32"
                          :found count-type
                          :message (format nil "The element count of ~A must have type i32." head)
                          :repair-hint "pass an i32 element count"
                          :code "DRG-E3003")
              (values instructions nil nil))
             (t
              (let* ((instruction (lower-form (cons (lower-sym core-head node) atoms) node))
                     (temp (lower-fresh-temp result-type node)))
                (values (append instructions
                                (list (lower-bind (ast-node-value temp) result-type
                                                  instruction node)))
                        temp
                        result-type))))))))))

(defun lower-pointer-arith-unchecked-expr (node env)
  "Lower one unchecked pointer arithmetic form of docs/POINTER_ARITH.md section 2.7.
   (ptr-add-unchecked p n) and (ptr-sub-unchecked p n) carry the unsafe effect and not
   panic, because they cannot trap: the address of section 2.3 is computed once in 64 bit
   signed arithmetic and the range check is the one step that is left out, then the 64 bit
   result is narrowed to the i32 carrier by the unsigned wrap rule of section 3.3. Both
   backends therefore produce the low 32 bits of the same arithmetic, and the emitted unit
   holds no signed overflow on the C99 side and no wrapping path before a check on the
   WebAssembly side, because there is no check left to run before.
   The form is DRG-E3004 outside an (unsafe ...) block, the fifth operation kind of
   docs/CAPABILITIES.md section 8.2. The result type is the pointer type of the operand,
   so unchecked arithmetic never acquires a mutability the operand did not have either."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (args (rest kids)))
    (cond
      ((/= (length args) 2)
       (lower-diag node
                   :expected (format nil "(~A p n)" head)
                   :found (format nil "~D arguments" (length args))
                   :message (format nil "The primitive ~A requires 2 arguments." head)
                   :repair-hint (format nil "write (~A p n)" head))
       (values '() nil nil))
      ((not (lower-unsafe-operation-allowed-p node "unchecked pointer arithmetic"))
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
         (let* ((pointer (first atoms))
                (count (second atoms))
                (pointer-type (and pointer (lower-atom-type pointer env)))
                (count-type (and count (lower-atom-type count env)))
                (step (and pointer-type (ir-ptr-element-step pointer-type)))
                (sub-p (string= head "ptr-sub-unchecked")))
           (cond
             ((some #'null atoms) (values instructions nil nil))
             ((null step)
              (lower-diag (or (first args) node)
                          :expected "a (ptr T) or (mut-ptr T) operand"
                          :found (or pointer-type "an unknown type")
                          :message (format nil "The first argument of ~A must be a typed pointer."
                                           head)
                          :repair-hint "pass a value declared with a (ptr T) or (mut-ptr T) type"
                          :code "DRG-E3003")
              (values instructions nil nil))
             ((and count-type (not (string= count-type "i32")))
              (lower-diag (or (second args) node)
                          :expected "i32"
                          :found count-type
                          :message (format nil "The element count of ~A must have type i32." head)
                          :repair-hint "pass an i32 element count"
                          :code "DRG-E3003")
              (values instructions nil nil))
             (t
              (let* ((base-word (lower-fresh-temp "i32" node))
                     (base-wide (lower-fresh-temp "i64" node))
                     (count-wide (lower-fresh-temp "i64" node))
                     (scaled (lower-fresh-temp "i64" node))
                     (address (lower-fresh-temp "i64" node))
                     (word (lower-fresh-temp "i32" node))
                     (result (lower-fresh-temp pointer-type node))
                     (step-node (lower-make :int (list :value step :type "i64") node)))
                (values
                 (append
                  instructions
                  (list
                   (lower-bind (ast-node-value base-word) "i32"
                               (lower-form (list (lower-sym "raw-cast" node)
                                                 (lower-sym "i32" node)
                                                 pointer)
                                           node)
                               node)
                   (lower-bind (ast-node-value base-wide) "i64"
                               (lower-form (list (lower-sym "i32.to-i64-s" node) base-word) node)
                               node)
                   (lower-bind (ast-node-value count-wide) "i64"
                               (lower-form (list (lower-sym "i32.to-i64-s" node) count) node)
                               node)
                   (lower-bind (ast-node-value scaled) "i64"
                               (lower-form (list (lower-sym "i64.mul" node) count-wide step-node)
                                           node)
                               node)
                   (lower-bind (ast-node-value address) "i64"
                               (lower-form (list (lower-sym (if sub-p "i64.sub" "i64.add") node)
                                                 base-wide scaled)
                                           node)
                               node)
                   (lower-bind (ast-node-value word) "i32"
                               (lower-form (list (lower-sym "i64.to-i32-wrap" node) address) node)
                               node)
                   (lower-bind (ast-node-value result) pointer-type
                               (lower-form (list (lower-sym "raw-cast" node)
                                                 (lower-sym pointer-type node)
                                                 word)
                                           node)
                               node)))
                 result
                 pointer-type))))))))))

(defun lower-memory-primitive (node env)
  "Lower a nested (mem-load-i32 addr) or (mem-store-i32 addr value) into ANF, and every
   other width of *lower-memory-primitives* the same way.
   The arguments are flattened left to right into their own instructions and atoms, so a
   nested address expression such as (i32.add p 4i32) becomes its own temporary first and
   the primitive itself is the only nesting that remains. A store returns unit and becomes
   a bare instruction; a load returns i32 and is bound to a fresh temporary."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (args (rest kids))
         (entry (assoc head *lower-primitives* :test #'string=))
         (ret (second entry))
         (argument-types (cddr entry)))
    (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
      (cond
        ((null entry) (values instructions nil nil))
        ((/= (length args) (length argument-types))
         (lower-diag node
                     :expected (format nil "~D arguments" (length argument-types))
                     :found (format nil "~D arguments" (length args))
                     :message (format nil "The primitive ~A requires ~D arguments."
                                      head (length argument-types))
                     :repair-hint (cond
                                    ((= (length argument-types) 0)
                                     (format nil "write (~A)" head))
                                    ((= (length argument-types) 1)
                                     (format nil "write (~A arg)" head))
                                    (t
                                     (format nil "write (~A addr value)" head))))
         (values instructions nil nil))
        ((some #'null atoms) (values instructions nil nil))
        (t
         (let ((instruction (lower-form (cons (lower-sym head node) atoms) node)))
           (if (equal ret "unit")
               (values (append instructions (list instruction)) (lower-unit node) "unit")
               (let ((temp (lower-fresh-temp ret node)))
                 (values (append instructions
                                 (list (lower-bind (ast-node-value temp) ret instruction node)))
                         temp
                         ret)))))))))

;;; -------------------------------------------------------------------------------------
;;; Surface struct operations (issue #61)
;;; -------------------------------------------------------------------------------------
;;;
;;; The three instructions of issue #61 are spelled the same way on the surface as in the
;;; Core IR: (field-get ptr Type field), (field-set ptr Type field value), and
;;; (struct-size Type). The type is named, never inferred, and the field label is checked
;;; against the (def-struct ...) member of the module before the form is lowered.

(defun lower-struct-fields (name)
  "The ((field-name . field-type) ...) alist of the surface struct NAME, or nil."
  (and (stringp name)
       (cdr (assoc name *lower-struct-table* :test #'string=))))

(defun lower-struct-size-expr (node env)
  "Lower a surface (struct-size Name) into one Core IR struct-size instruction.
   The result is an i32 temporary, so the constant composes with the arena primitives."
  (declare (ignore env))
  (let* ((kids (node-children node))
         (type-node (second kids))
         (name (node-symbol-name type-node)))
    (cond
      ((/= (length kids) 2)
       (lower-diag node
                   :expected "(struct-size Name)"
                   :found (lower-describe node)
                   :message "A struct-size form takes exactly one struct type name."
                   :repair-hint "write (struct-size mixed)")
       (values '() nil nil))
      ((null name)
       (lower-diag type-node
                   :expected "a struct type name symbol"
                   :found (lower-describe type-node)
                   :message "A struct-size form must name a struct type."
                   :repair-hint "write (struct-size mixed)")
       (values '() nil nil))
      ((null (lower-struct-fields name))
       (lower-diag type-node
                   :expected "a struct declared by def-struct in this module"
                   :found name
                   :message (format nil "The struct type ~A is not declared in this module." name)
                   :repair-hint "declare it with (def-struct name (field T) ...)")
       (values '() nil nil))
      (t
       (let* ((temp (lower-fresh-temp "i32" node))
              (instruction (lower-form (list (lower-sym "struct-size" node)
                                             (lower-sym name node))
                                       node)))
         (values (list (lower-bind (ast-node-value temp) "i32" instruction node))
                 temp
                 "i32"))))))

(defun lower-field-access-expr (node env kind)
  "Lower a surface (field-get ptr Type field) or (field-set ptr Type field value).
   KIND is :load or :store. The pointer and the stored value are flattened into their own
   instructions first, so the Core IR instruction the form lowers to takes atoms only."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (pointer-node (second kids))
         (type-node (third kids))
         (field-node (fourth kids))
         (value-node (fifth kids))
         (type-name (node-symbol-name type-node))
         (field-name (node-symbol-name field-node))
         (fields (and type-name (lower-struct-fields type-name)))
         (wanted (if (eq kind :store) 5 4)))
    (cond
      ((/= (length kids) wanted)
       (lower-diag node
                   :expected (if (eq kind :store)
                                 "(field-set ptr Type field value)"
                                 "(field-get ptr Type field)")
                   :found (lower-describe node)
                   :message (format nil "A ~A form takes ~D operands." head (- wanted 1))
                   :repair-hint (if (eq kind :store)
                                    "write (field-set ptr Type field value)"
                                    "write (field-get ptr Type field)"))
       (values '() nil nil))
      ((null type-name)
       (lower-diag type-node
                   :expected "a struct type name symbol"
                   :found (lower-describe type-node)
                   :message (format nil "A ~A form must name the owning struct type." head)
                   :repair-hint "write the name declared by a def-struct member")
       (values '() nil nil))
      ((null fields)
       (lower-diag type-node
                   :expected "a struct declared by def-struct in this module"
                   :found type-name
                   :message (format nil "The struct type ~A is not declared in this module." type-name)
                   :repair-hint "declare it with (def-struct name (field T) ...)")
       (values '() nil nil))
      ((null field-name)
       (lower-diag field-node
                   :expected "a field label symbol"
                   :found (lower-describe field-node)
                   :message (format nil "A ~A form must name a field." head)
                   :repair-hint "name a field declared by the owning struct")
       (values '() nil nil))
      ((null (assoc field-name fields :test #'string=))
       (lower-diag field-node
                   :expected "a declared field label"
                   :found field-name
                   :message (format nil "The struct ~A declares no field named ~A."
                                    type-name field-name)
                   :repair-hint "declare the field in the def-struct member")
       (values '() nil nil))
      (t
       (multiple-value-bind (pointer-instructions pointer-atoms)
           (lower-argument-atoms (list pointer-node) env)
         (multiple-value-bind (value-instructions value-atoms)
             (if (eq kind :store)
                 (lower-argument-atoms (list value-node) env)
                 (values '() '()))
           (let ((pointer (first pointer-atoms))
                 (value (first value-atoms)))
             (cond
               ((or (null pointer) (and (eq kind :store) (null value)))
                (values (append pointer-instructions value-instructions) nil nil))
               (t
                (let* ((field-type (cdr (assoc field-name fields :test #'string=)))
                       (form (lower-form
                              (append (list (lower-sym head node)
                                            pointer
                                            (lower-sym type-name node)
                                            (lower-sym field-name node))
                                      (if (eq kind :store) (list value) '()))
                              node))
                       (instructions (append pointer-instructions value-instructions)))
                  (if (eq kind :store)
                      (values (append instructions (list form)) (lower-unit node) "unit")
                      (let ((temp (lower-fresh-temp field-type node)))
                        (values (append instructions
                                        (list (lower-bind (ast-node-value temp)
                                                          field-type
                                                          form
                                                          node)))
                                temp
                                field-type)))))))))))))

;;; -------------------------------------------------------------------------------------
;;; Surface array operations (issue #62)
;;; -------------------------------------------------------------------------------------
;;;
;;; The four instructions of issue #62 are spelled the same way on the surface as in the
;;; Core IR: (array-size Name), (array-len Name), (array-get ptr Name idx), and
;;; (array-set ptr Name idx val). The array type is named, never inferred, and the name is
;;; checked against the (def-array ...) member of the module before the form is lowered.

(defun lower-array-decl (name)
  "The (element-type . length) of the surface array NAME, or nil."
  (and (stringp name)
       (cdr (assoc name *lower-array-table* :test #'string=))))

(defun lower-array-const-expr (node env head)
  "Lower a surface (array-size Name) or (array-len Name) into one Core IR instruction.
   Both report the i32 constant of docs/ABI.md section 4.2, so the result is an i32
   temporary that composes with the arena primitives."
  (declare (ignore env))
  (let* ((kids (node-children node))
         (type-node (second kids))
         (name (node-symbol-name type-node)))
    (cond
      ((/= (length kids) 2)
       (lower-diag node
                   :expected (format nil "(~A Name)" head)
                   :found (lower-describe node)
                   :message (format nil "An ~A form takes exactly one array type name." head)
                   :repair-hint (format nil "write (~A Vec4)" head))
       (values '() nil nil))
      ((null name)
       (lower-diag type-node
                   :expected "an array type name symbol"
                   :found (lower-describe type-node)
                   :message (format nil "An ~A form must name an array type." head)
                   :repair-hint (format nil "write (~A Vec4)" head))
       (values '() nil nil))
      ((null (lower-array-decl name))
       (lower-diag type-node
                   :expected "an array declared by def-array in this module"
                   :found name
                   :message (format nil "The array type ~A is not declared in this module." name)
                   :repair-hint "declare it with (def-array name T N)")
       (values '() nil nil))
      (t
       (let* ((temp (lower-fresh-temp "i32" node))
              (instruction (lower-form (list (lower-sym head node)
                                             (lower-sym name node))
                                       node)))
         (values (list (lower-bind (ast-node-value temp) "i32" instruction node))
                 temp
                 "i32"))))))

(defun lower-array-access-expr (node env kind)
  "Lower a surface (array-get ptr Name idx) or (array-set ptr Name idx val).
   KIND is :load or :store. The pointer, the index, and the stored value are flattened
   into their own instructions first, so the Core IR instruction takes atoms only."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (pointer-node (second kids))
         (type-node (third kids))
         (index-node (fourth kids))
         (value-node (fifth kids))
         (type-name (node-symbol-name type-node))
         (decl (and type-name (lower-array-decl type-name)))
         (wanted (if (eq kind :store) 5 4)))
    (cond
      ((/= (length kids) wanted)
       (lower-diag node
                   :expected (if (eq kind :store)
                                 "(array-set ptr Name idx val)"
                                 "(array-get ptr Name idx)")
                   :found (lower-describe node)
                   :message (format nil "An ~A form takes ~D operands." head (- wanted 1))
                   :repair-hint (if (eq kind :store)
                                    "write (array-set ptr Vec4 idx val)"
                                    "write (array-get ptr Vec4 idx)"))
       (values '() nil nil))
      ((null type-name)
       (lower-diag type-node
                   :expected "an array type name symbol"
                   :found (lower-describe type-node)
                   :message (format nil "An ~A form must name the array type." head)
                   :repair-hint "name a type declared by a def-array member")
       (values '() nil nil))
      ((null decl)
       (lower-diag type-node
                   :expected "an array declared by def-array in this module"
                   :found type-name
                   :message (format nil "The array type ~A is not declared in this module." type-name)
                   :repair-hint "declare it with (def-array name T N)")
       (values '() nil nil))
      (t
       (multiple-value-bind (indexed-instructions indexed-atoms)
           (lower-argument-atoms (list pointer-node index-node) env)
         (multiple-value-bind (value-instructions value-atoms)
             (if (eq kind :store)
                 (lower-argument-atoms (list value-node) env)
                 (values '() '()))
           (let ((pointer (first indexed-atoms))
                 (index (second indexed-atoms))
                 (value (first value-atoms)))
             (cond
               ((or (null pointer) (null index) (and (eq kind :store) (null value)))
                (values (append indexed-instructions value-instructions) nil nil))
               (t
                (let* ((element (car decl))
                       (form (lower-form
                              (append (list (lower-sym head node)
                                            pointer
                                            (lower-sym type-name node)
                                            index)
                                      (if (eq kind :store) (list value) '()))
                              node))
                       (instructions (append indexed-instructions value-instructions)))
                  (if (eq kind :store)
                      (values (append instructions (list form)) (lower-unit node) "unit")
                      (let ((temp (lower-fresh-temp element node)))
                        (values (append instructions
                                        (list (lower-bind (ast-node-value temp)
                                                          element
                                                          form
                                                          node)))
                                temp
                                element)))))))))))))

;;; -------------------------------------------------------------------------------------
;;; Surface enum operations and the exhaustive match (issue #63)
;;; -------------------------------------------------------------------------------------
;;;
;;; The six instructions of issue #63 are spelled the same way on the surface as in the
;;; Core IR: (enum-size Name), (enum-tag Name Variant), (enum-is ptr Name Variant),
;;; (enum-set ptr Name Variant [val]), (enum-payload ptr Name Variant), and the exhaustive
;;; (match ptr Name (Variant [bind] body) ...). The enum type is named, never inferred, and
;;; the name is checked against the (def-enum ...) member of the module before the form is
;;; lowered.

(defun lower-enum-variants (name)
  "The ((variant . payload-type) ...) alist of the surface enum NAME, or nil."
  (and (stringp name)
       (cdr (assoc name *lower-enum-table* :test #'string=))))

(defun lower-enum-payload-type (variants variant)
  "The payload type text of VARIANT in the enum VARIANT alist, or nil."
  (let ((entry (and variant (assoc variant variants :test #'string=))))
    (and entry (cdr entry))))

(defun lower-enum-const-expr (node env head)
  "Lower a surface (enum-size Name) or (enum-tag Name Variant) into one Core IR instruction.
   Both report a pure i32 constant, so the result is an i32 temporary that composes with
   the arena primitives."
  (declare (ignore env))
  (let* ((kids (node-children node))
         (type-node (second kids))
         (variant-node (third kids))
         (name (node-symbol-name type-node))
         (variant (node-symbol-name variant-node))
         (variants (and name (lower-enum-variants name)))
         (wanted (if (string= head "enum-tag") 3 2)))
    (cond
      ((/= (length kids) wanted)
       (lower-diag node
                   :expected (if (= wanted 3) "(enum-tag Name Variant)" "(enum-size Name)")
                   :found (lower-describe node)
                   :message (format nil "An ~A form takes ~D operands." head (1- wanted))
                   :repair-hint (if (= wanted 3)
                                    "write (enum-tag Shape Square)"
                                    "write (enum-size Shape)"))
       (values '() nil nil))
      ((null name)
       (lower-diag type-node
                   :expected "an enum type name symbol"
                   :found (lower-describe type-node)
                   :message (format nil "An ~A form must name an enum type." head)
                   :repair-hint "write (enum-size Shape)")
       (values '() nil nil))
      ((null variants)
       (lower-diag type-node
                   :expected "an enum declared by def-enum in this module"
                   :found name
                   :message (format nil "The enum type ~A is not declared in this module." name)
                   :repair-hint "declare it with (def-enum Name (Variant) ...)")
       (values '() nil nil))
      ((and (= wanted 3) (null (lower-enum-payload-type variants variant)))
       (lower-diag (or variant-node type-node)
                   :expected "a variant declared by the owning enum"
                   :found (or variant (lower-describe variant-node))
                   :message (format nil "The enum ~A declares no variant named ~A."
                                    name (or variant (lower-describe variant-node)))
                   :repair-hint "name a variant declared by the def-enum member")
       (values '() nil nil))
      (t
       (let* ((temp (lower-fresh-temp "i32" node))
              (instruction (lower-form
                            (append (list (lower-sym head node) (lower-sym name node))
                                    (if (= wanted 3) (list (lower-sym variant node)) '()))
                            node)))
         (values (list (lower-bind (ast-node-value temp) "i32" instruction node))
                 temp
                 "i32"))))))

(defun lower-enum-access-expr (node env kind)
  "Lower a surface (enum-is ptr Name Variant), (enum-payload ptr Name Variant), or
   (enum-set ptr Name Variant [val]). KIND is :is, :payload, or :set. The pointer and the
   stored payload are flattened into their own instructions first, so the Core IR
   instruction the form lowers to takes atoms only."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (pointer-node (second kids))
         (type-node (third kids))
         (variant-node (fourth kids))
         (value-node (fifth kids))
         (type-name (node-symbol-name type-node))
         (variant-name (node-symbol-name variant-node))
         (variants (and type-name (lower-enum-variants type-name)))
         (payload (lower-enum-payload-type variants variant-name))
         (store-p (eq kind :set)))
    (cond
      ((or (null type-name) (null variants))
       (lower-diag (or type-node node)
                   :expected "an enum declared by def-enum in this module"
                   :found (or type-name (lower-describe type-node))
                   :message (format nil "The enum type ~A is not declared in this module."
                                    (or type-name (lower-describe type-node)))
                   :repair-hint "declare it with (def-enum Name (Variant) ...)")
       (values '() nil nil))
      ((null payload)
       (lower-diag (or variant-node node)
                   :expected "a variant declared by the owning enum"
                   :found (or variant-name (lower-describe variant-node))
                   :message (format nil "The enum ~A declares no variant named ~A."
                                    type-name (or variant-name (lower-describe variant-node)))
                   :repair-hint "name a variant declared by the def-enum member")
       (values '() nil nil))
      ((and (eq kind :payload) (string= payload "unit"))
       (lower-diag node
                   :expected "a variant that carries a payload"
                   :found variant-name
                   :message (format nil "The variant ~A carries no payload to read." variant-name)
                   :repair-hint "name a variant whose declaration carries a type")
       (values '() nil nil))
      ((and store-p (/= (length kids) (if (string= payload "unit") 4 5)))
       (lower-diag node
                   :expected (if (string= payload "unit")
                                 "(enum-set ptr Name Variant)"
                                 "(enum-set ptr Name Variant val)")
                   :found (lower-describe node)
                   :message (if (string= payload "unit")
                                (format nil "The variant ~A carries no payload, so enum-set stores the tag alone." variant-name)
                                (format nil "The variant ~A carries a ~A payload that enum-set must store." variant-name payload))
                   :repair-hint (if (string= payload "unit")
                                    "write (enum-set ptr Name Variant) without a value"
                                    "write (enum-set ptr Name Variant value)"))
       (values '() nil nil))
      ((and (not store-p) (/= (length kids) 4))
       (lower-diag node
                   :expected (format nil "(~A ptr Name Variant)" head)
                   :found (lower-describe node)
                   :message (format nil "An ~A form takes a pointer, an enum type name, and a variant name." head)
                   :repair-hint (format nil "write (~A ptr Shape Square)" head))
       (values '() nil nil))
      (t
       (multiple-value-bind (pointer-instructions pointer-atoms)
           (lower-argument-atoms (list pointer-node) env)
         (multiple-value-bind (value-instructions value-atoms)
             (if (and store-p (not (string= payload "unit")))
                 (lower-argument-atoms (list value-node) env)
                 (values '() '()))
           (let ((pointer (first pointer-atoms))
                 (value (first value-atoms)))
             (cond
               ((or (null pointer)
                    (and store-p (not (string= payload "unit")) (null value)))
                (values (append pointer-instructions value-instructions) nil nil))
               (t
                (let* ((form (lower-form
                              (append (list (lower-sym head node)
                                            pointer
                                            (lower-sym type-name node)
                                            (lower-sym variant-name node))
                                      (if value (list value) '()))
                              node))
                       (instructions (append pointer-instructions value-instructions)))
                  (if store-p
                      (values (append instructions (list form)) (lower-unit node) "unit")
                      (let* ((result (if (eq kind :is) "bool" payload))
                             (temp (lower-fresh-temp result node)))
                        (values (append instructions
                                        (list (lower-bind (ast-node-value temp)
                                                          result
                                                          form
                                                          node)))
                                temp
                                result)))))))))))))

;;; -------------------------------------------------------------------------------------
;;; Wildcard, literal, and guarded match arms (issue #178)
;;; -------------------------------------------------------------------------------------
;;;
;;; Three additions to the surface match of issue #63, all of which lower onto Core IR that
;;; already exists, so neither backend changes:
;;;
;;;   (_ body)                        a wildcard arm that matches every remaining value
;;;   (0i32 body)                     a literal pattern on a bool or an integer value
;;;   (Variant bind (when g) body)    a guard that runs after the structural test matched
;;;
;;; A literal pattern and a guard both lower to the typed equality operators of
;;; docs/CORE_IR.md section 4.5 inside one chain of if instructions, and an enum pattern
;;; lowers to the enum-is and enum-payload instructions the enum path already uses. The
;;; flat Core IR match instruction stays the lowering of every enum match that uses none
;;; of the three, so the Core IR of a program that existed before this issue is byte for
;;; byte the Core IR it lowered to before.

(defun lower-match-guard-form-p (node)
  "True when NODE is the surface guard list (when expr) of a match arm (issue #178)."
  (and (node-list-p node)
       (equal "when" (node-symbol-name (first (node-children node))))))

(defun lower-match-arm-guarded-p (arm)
  "True when one surface match arm carries a guard (issue #178).
   The guard sits in second position of an arm that binds nothing and in third position
   of an arm written (Pattern bind (when expr) body)."
  (and (node-list-p arm)
       (let ((kids (node-children arm)))
         (or (lower-match-guard-form-p (second kids))
             (lower-match-guard-form-p (third kids))))))

(defun lower-wildcard-name-p (name)
  "True when NAME is the wildcard pattern _ of issue #178."
  (and (stringp name) (string= name "_")))

(defun lower-pattern-key (node)
  "A canonical description of one surface pattern node, for the reachability check (#178).
   Two patterns that write the same shape produce keys that are EQUAL, so an arm that
   repeats the whole pattern of an earlier unguarded arm is recognised as unreachable."
  (cond
    ((null node) nil)
    ((node-list-p node) (mapcar #'lower-pattern-key (node-children node)))
    ((node-symbol-name node) (node-symbol-name node))
    ((eq (ast-node-kind node) :int) (list :int (getf (ast-node-value node) :value)))
    (t (list (ast-node-kind node) (ast-node-value node)))))

(defparameter *lower-literal-match-types* '("i32" "i64" "u32" "u64" "bool")
  "The scrutinee types a surface literal match accepts (issue #178).")

(defstruct lower-arm
  "One arm of a surface match lowered into a chain of Core IR tests (issue #178).
   STEPS holds the structural tests of the arm in the order they run, each one a
   (instructions atom) pair, and is empty for the arm that tests nothing. COVERS names the
   constructor the arm fully covers, or nil when its pattern tests a literal inside that
   constructor and therefore matches only part of it. KEY is a canonical description of
   the whole pattern of the arm, which the reachability check of
   lower-chain-reachability-diag compares so that two arms that write the same pattern are
   recognised as one."
  (name nil)
  (key nil)
  (covers nil)
  (steps '())
  (setup-instructions '())
  (guard-instructions '())
  (guard-atom nil)
  (body-instructions '())
  (body-atom nil)
  (body-type nil))

(defun lower-chain-if (atom then-instructions else-instructions source)
  "The Core IR (if ATOM (then ...) (else ...)) node of one step of a match chain."
  (lower-form
   (list (lower-sym "if" source)
         atom
         (lower-form (cons (lower-sym "then" source) then-instructions) source)
         (lower-form (cons (lower-sym "else" source) else-instructions) source))
   source))

(defun lower-chain-steps (steps then-instructions else-instructions source)
  "The Core IR instructions of the structural steps of one match arm (issue #178).
   Each STEP is an (INSTRUCTIONS ATOM) pair, where INSTRUCTIONS compute the bool ATOM the
   step tests, and the steps are emitted in order as nested if instructions whose else
   branch is ELSE-INSTRUCTIONS, the rest of the match chain. The instructions of a step
   therefore run only on the path where every earlier step of the same arm passed, so a
   payload or field read never runs for a variant its tag test already rejected and a
   failed step falls through to the next arm. An empty STEP list yields THEN-INSTRUCTIONS
   unchanged, which is the arm that tests nothing."
  (let ((step (first steps)))
    (if (null step)
        then-instructions
        (append (first step)
                (list (lower-chain-if (second step)
                                      (lower-chain-steps (rest steps) then-instructions
                                                         else-instructions source)
                                      else-instructions
                                      source))))))

(defun lower-chain-instructions (arms result-name result-type source)
  "The Core IR instructions of the if chain over ARMS, in source order (issue #178).
   RESULT-NAME and RESULT-TYPE name the temporary every arm binds its value to in value
   position, and are nil in tail position. The result is nil when ARMS is empty, which the
   callers have already reported as a non-exhaustive match. An arm with no structural step
   is a wildcard arm, and the chain ends there."
  (let ((arm (first arms)))
    (if (null arm)
        '()
        (let* ((rest-of-chain (lower-chain-instructions (rest arms) result-name result-type
                                                        source))
               (body (if result-name
                         (append (lower-arm-body-instructions arm)
                                 (list (lower-bind result-name result-type
                                                   (lower-arm-body-atom arm) source)))
                         (lower-arm-body-instructions arm)))
               (branch (append (lower-arm-setup-instructions arm)
                               (if (lower-arm-guard-atom arm)
                                   (append (lower-arm-guard-instructions arm)
                                           (list (lower-chain-if (lower-arm-guard-atom arm)
                                                                 body rest-of-chain source)))
                                   body))))
          (if (null (lower-arm-steps arm))
              branch
              (lower-chain-steps (lower-arm-steps arm) branch rest-of-chain source))))))

(defun lower-literal-test (pattern scrut-type scrut-atom)
  "The (values instructions atom) of one literal pattern test (issue #178).
   The test is the typed equality operator of the scrutinee type applied to the scrutinee
   and the literal, bound to one fresh bool temporary."
  (let* ((temp (lower-fresh-temp "bool" pattern))
         (instruction (lower-form (list (lower-sym (format nil "~A.eq" scrut-type) pattern)
                                        scrut-atom
                                        pattern)
                                  pattern)))
    (values (list (lower-bind (ast-node-value temp) "bool" instruction pattern))
            temp)))

(defun lower-literal-pattern-p (node)
  "True when NODE is an int or bool literal in pattern position (issue #178)."
  (and node
       (not (node-list-p node))
       (not (null (member (ast-node-kind node) '(:int :bool) :test #'eq)))))

(defun lower-struct-arm-head-p (node)
  "True when NODE is the symbol struct that opens a struct pattern arm (issue #178).
   A struct pattern arm is written (struct Name ((field pattern) ...) body), so the arm
   starts with the symbol struct and the pattern it writes is the first three elements of
   the arm rather than its first element alone."
  (let ((name (node-symbol-name node)))
    (and name (string= name "struct"))))

(defun lower-match-arm-parts (arm)
  "The (values pattern sub guard body-node) of one surface match arm (issue #178).
   PATTERN is the first element of the arm node, written as a variant name, a struct
   pattern, a literal, or the wildcard _. SUB is the raw sub-pattern element of the arm as
   the source wrote it, a binding name, a literal, or a nested pattern list, and is nil
   when the arm carries none. GUARD is the (when expr) list of the arm and BODY-NODE its
   body; both are nil when absent. An arm written (Pattern body) carries no sub-pattern, an
   arm written (Pattern sub body) carries SUB, an arm written (Pattern (when expr) body)
   guards the arm, and an arm written (Pattern sub (when expr) body) carries both. An arm
   written (struct Name ((field pattern) ...) body) writes its pattern over the first three
   elements of the arm itself, so PATTERN is those three elements assembled back into one
   (struct Name pairs) node, which is the shape lower-struct-pattern-plan reads, and a
   guard, when the arm writes one, sits between that pattern and the body."
  (let* ((kids (node-children arm))
         (count (length kids))
         (first-node (first kids))
         (second-node (second kids)))
    (cond
      ((and (lower-struct-arm-head-p first-node) (<= 4 count 5))
       (let ((guard (and (lower-match-guard-form-p (fourth kids)) (fourth kids))))
         (values (lower-form (list first-node second-node (third kids)) arm)
                 nil
                 guard
                 (if guard (fifth kids) (fourth kids)))))
      ((= count 4)
       (if (lower-match-guard-form-p (third kids))
           (values (first kids) second-node (third kids) (fourth kids))
           (values (first kids) nil nil nil)))
      ((= count 3)
       (if (lower-match-guard-form-p second-node)
           (values (first kids) nil second-node (third kids))
           (values (first kids) second-node nil (third kids))))
      ((= count 2)
       (if (lower-match-guard-form-p second-node)
           (values (first kids) nil second-node nil)
           (values (first kids) nil nil second-node)))
      (t (values (first kids) nil nil nil)))))

(defun lower-match-arm-nested-p (arm)
  "True when one surface match arm carries a nested sub-pattern (issue #178).
   The sub-pattern is the element between the pattern and the body of an arm, written as
   anything but a plain binding name: a literal, a pattern list, or any other node. A plain
   enum match of that shape cannot use the flat Core IR match instruction, because that
   instruction binds a payload and never tests one, so the arm sends its match to the chain
   of lower-match-chain, which either tests the sub-pattern or reports it. An arm written
   (Pattern body) carries no sub-pattern, so its body is never read as one, and a struct
   pattern arm carries its fields inside the pattern, so it is never nested either."
  (multiple-value-bind (pattern sub guard body-node) (lower-match-arm-parts arm)
    (declare (ignore pattern guard body-node))
    (and sub (not (node-symbol-name sub)))))

(defun lower-literal-pattern-test (node type-text value-atom)
  "The (values instructions atom ok-p) of one literal pattern at a position of TYPE-TEXT.
   NODE is the literal sub-pattern and VALUE-ATOM the Core IR atom of the position it
   tests. The literal must have the type of its own position, so a 0i32 literal never
   tests an i64 payload; a disagreement is DRG-E3003 at stage lower. The test is the typed
   equality operator of the position type applied to the position atom and the literal,
   which is the operator every literal pattern of issue #178 already lowers onto."
  (let ((literal-type (lower-atom-type node '())))
    (cond
      ((null literal-type)
       (lower-diag node
                   :code "DRG-E3003"
                   :expected (format nil "a literal pattern of type ~A" type-text)
                   :found (lower-describe node)
                   :message (format nil "A literal pattern must be a literal of the position type ~A." type-text)
                   :repair-hint (format nil "write a ~A literal, a binding name, or _" type-text))
       (values '() nil nil))
      ((not (string= literal-type type-text))
       (lower-diag node
                   :code "DRG-E3003"
                   :expected (format nil "a literal pattern of type ~A" type-text)
                   :found literal-type
                   :message (format nil "The literal pattern has type ~A where the position it tests has type ~A."
                                    literal-type type-text)
                   :repair-hint (format nil "write a ~A literal, a binding name, or _" type-text))
       (values '() nil nil))
      (t
       (multiple-value-bind (instructions atom)
           (lower-literal-test node type-text value-atom)
         (values instructions atom t))))))

(defun lower-enum-payload-atom (pattern variant-name type-name payload pointer-atom)
  "The (values instructions atom) that read one enum payload into a fresh temporary.
   The read is the enum-payload instruction of issue #63, which traps when the tag
   disagrees, so the caller emits it as the first instruction of the step that follows the
   tag test of its own arm and never before it."
  (let* ((temp (lower-fresh-temp payload pattern))
         (instruction (lower-form (list (lower-sym "enum-payload" pattern)
                                        pointer-atom
                                        (lower-sym type-name pattern)
                                        (lower-sym variant-name pattern))
                                  pattern)))
    (values (list (lower-bind (ast-node-value temp) payload instruction pattern))
            temp)))

(defun lower-field-atom (pattern struct-name field-name field-type pointer-atom)
  "The (values instructions atom) that read one struct field into a fresh temporary.
   The read is the field-get instruction of issue #61, which both backends already emit,
   so a struct pattern adds no instruction and no runtime helper to either of them."
  (let* ((temp (lower-fresh-temp field-type pattern))
         (instruction (lower-form (list (lower-sym "field-get" pattern)
                                        pointer-atom
                                        (lower-sym struct-name pattern)
                                        (lower-sym field-name pattern))
                                  pattern)))
    (values (list (lower-bind (ast-node-value temp) field-type instruction pattern))
            temp)))

(defun lower-struct-pattern-pairs (pairs fields struct-name)
  "The (values named ok-p) of the (field pattern) pairs of one struct pattern (#178).
   NAMED is the ((field . pattern-node) ...) alist in the order the pattern writes the
   pairs, or nil after a diagnostic was reported: a pair that is not a (field pattern)
   list pair, a field the struct does not declare, and a field named twice are each
   DRG-E4001 at stage lower, which is the code an unknown field or a duplicate name has
   in the table of docs/PATTERNS.md section 4.3."
  (let ((named '())
        (ok t))
    (dolist (pair (node-children pairs))
      (let* ((kids (node-children pair))
             (field (and (node-list-p pair) (node-symbol-name (first kids))))
             (sub (second kids)))
        (cond
          ((or (not (node-list-p pair)) (/= (length kids) 2))
           (lower-diag (or pair pairs)
                       :expected "a (field pattern) pair"
                       :found (lower-describe pair)
                       :message "A struct pattern lists its fields as (field pattern) pairs."
                       :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)))" struct-name))
           (setf ok nil))
          ((null field)
           (lower-diag pair
                       :expected "a field label symbol"
                       :found (lower-describe (first kids))
                       :message "A struct pattern field must be named by a symbol."
                       :repair-hint "write (x 0i32)")
           (setf ok nil))
          ((null (assoc field fields :test #'string=))
           (lower-diag pair
                       :expected (mapcar #'first fields)
                       :found field
                       :message (format nil "The struct ~A declares no field named ~A." struct-name field)
                       :repair-hint "name a field the def-struct member declares")
           (setf ok nil))
          ((assoc field named :test #'string=)
           (lower-diag pair
                       :expected "a distinct field name"
                       :found field
                       :message (format nil "The field ~A is named twice in one struct pattern." field)
                       :repair-hint "remove the duplicate (field pattern) pair")
           (setf ok nil))
          ((null sub)
           (lower-diag pair
                       :expected "a (field pattern) pair"
                       :found (lower-describe pair)
                       :message "A struct pattern field takes a sub-pattern."
                       :repair-hint "write (x 0i32), (x v), or (x _)")
           (setf ok nil))
          (t (push (cons field sub) named)))))
    (values (nreverse named) ok)))

(defun lower-struct-pattern-plan (node struct-name pointer-atom)
  "The (values steps setup bindings covers ok-p) of one surface struct pattern (#178).
   NODE is the (struct Name ((field pattern) ...)) pattern, STRUCT-NAME the struct type the
   match scrutinee names, and POINTER-ATOM the atom that holds the pointer to the value.
   Every named field of the pattern is read with one field-get instruction, in the order
   the struct declares its fields, so two patterns that name the same fields in a
   different order emit the same instructions, and a field the pattern does not name, or
   names with the wildcard _, is never read at all. STEPS holds the literal field tests of
   the pattern in that order, each with the field read it needs inside the same step so
   that the read runs only after the earlier tests of the arm passed. SETUP holds the
   bindings of the fields written as a name, BINDINGS the (name . type) alist they add to
   the arm environment, and each of those names is recorded in *lower-locals* so both
   backends give it a slot, COVERS is STRUCT-NAME when the pattern tests no literal at all,
   because that pattern matches every value of the struct, and OK-P is nil after a
   diagnostic was reported."
  (let* ((kids (node-children node))
         (type-node (second kids))
         (type (node-symbol-name type-node))
         (pairs (third kids))
         (fields (lower-struct-fields struct-name))
         (steps '())
         (setup '())
         (bindings '())
         (covers struct-name)
         (ok t))
    (cond
      ((/= (length kids) 3)
       (lower-diag node
                   :expected (format nil "(struct ~A ((field pattern) ...))" struct-name)
                   :found (lower-describe node)
                   :message "A struct pattern takes its struct type name and its field pairs."
                   :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)))" struct-name))
       (values '() '() '() nil nil))
      ((null type)
       (lower-diag (or type-node node)
                   :expected "a struct type name symbol"
                   :found (lower-describe type-node)
                   :message "A struct pattern must name its struct type."
                   :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)))" struct-name))
       (values '() '() '() nil nil))
      ((not (string= type struct-name))
       (lower-diag type-node
                   :expected (format nil "the struct type ~A the scrutinee names" struct-name)
                   :found type
                   :message (format nil "The struct pattern names ~A where the scrutinee has type ~A."
                                    type struct-name)
                   :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)))" struct-name))
       (values '() '() '() nil nil))
      ((not (node-list-p pairs))
       (lower-diag node
                   :expected (format nil "(struct ~A ((field pattern) ...))" struct-name)
                   :found (lower-describe pairs)
                   :message "A struct pattern lists its fields as (field pattern) pairs."
                   :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)))" struct-name))
       (values '() '() '() nil nil))
      (t
       (multiple-value-bind (named named-ok) (lower-struct-pattern-pairs pairs fields struct-name)
         (if (not named-ok)
             (values '() '() '() nil nil)
             (progn
               (dolist (field fields)
                 (let* ((field-name (first field))
                        (field-type (rest field))
                        (entry (assoc field-name named :test #'string=))
                        (sub (cdr entry)))
                   (cond
                     ((or (null entry) (lower-wildcard-name-p (node-symbol-name sub)))
                      nil)
                     ((node-symbol-name sub)
                      (multiple-value-bind (instructions atom)
                          (lower-field-atom node struct-name field-name field-type pointer-atom)
                        (push (cons (node-symbol-name sub) field-type) *lower-locals*)
                        (setf setup (append setup
                                            instructions
                                            (list (lower-bind (node-symbol-name sub)
                                                              field-type atom node))))
                        (push (cons (node-symbol-name sub) field-type) bindings)))
                     ((lower-literal-pattern-p sub)
                      (multiple-value-bind (instructions atom)
                          (lower-field-atom node struct-name field-name field-type pointer-atom)
                        (multiple-value-bind (test-instructions test-atom test-ok)
                            (lower-literal-pattern-test sub field-type atom)
                          (if (not test-ok)
                              (setf ok nil)
                              (setf steps (append steps
                                                  (list (list (append instructions
                                                                      test-instructions)
                                                              test-atom)))
                                    covers nil)))))
                     (t
                      (lower-diag sub
                                  :code "DRG-E3003"
                                  :expected (format nil "a _ wildcard, a binding name, or a ~A literal" field-type)
                                  :found (lower-describe sub)
                                  :message (format nil "A nested pattern sits in a field of the scalar type ~A, which has no inner pattern position." field-type)
                                  :repair-hint "write a binding name, a literal of the field type, or _")
                      (setf ok nil)))))
               (if (not ok)
                   (values '() '() '() nil nil)
                   (values steps setup (nreverse bindings) covers t)))))))))

(defun lower-pattern-index-atom (index source)
  "An i32 integer literal node holding INDEX, for the element read of a tuple pattern."
  (lower-make :int (list :value index :type "i32") source))

(defun lower-tuple-element-atom (pattern array-name element-type index pointer-atom)
  "The (values instructions atom) that read one element of a tuple pattern (#178).
   The read is the array-get instruction of issue #60, which both backends already emit,
   with the index as a literal, so a tuple pattern adds no instruction and no runtime
   helper to either of them."
  (let* ((temp (lower-fresh-temp element-type pattern))
         (instruction (lower-form (list (lower-sym "array-get" pattern)
                                        pointer-atom
                                        (lower-sym array-name pattern)
                                        (lower-pattern-index-atom index pattern))
                                  pattern)))
    (values (list (lower-bind (ast-node-value temp) element-type instruction pattern))
            temp)))

(defun lower-tuple-pattern-plan (node array-name element-type length pointer-atom)
  "The (values steps setup bindings covers ok-p) of one (tuple p1 ... pn) pattern (#178).
   NODE is the tuple pattern, ARRAY-NAME the fixed size aggregate the scrutinee has,
   ELEMENT-TYPE its element type, and LENGTH its number of elements. The elements of the
   pattern are matched in index order, left to right, and each one reads its element with
   one array-get instruction that sits inside the same step as the test it feeds, so the
   read of an element runs only after the tests of the earlier elements passed. COVERS is
   ARRAY-NAME when the pattern tests no literal at all, because such a pattern matches
   every value of the aggregate, and OK-P is nil after a diagnostic was reported."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (subs (rest kids))
         (steps '())
         (setup '())
         (bindings '())
         (covers array-name)
         (ok t))
    (cond
      ((not (equal head "tuple"))
       (lower-diag node
                   :expected (format nil "a tuple pattern of ~D sub-patterns" length)
                   :found (lower-describe node)
                   :message "A tuple pattern starts with the symbol tuple."
                   :repair-hint (format nil "write (tuple p1 ...) holding one sub-pattern per element of ~A"
                                        array-name))
       (values '() '() '() nil nil))
      ((/= (length subs) length)
       (lower-diag node
                   :code "DRG-E3002"
                   :expected length
                   :found (length subs)
                   :message (format nil "The tuple pattern has ~D sub-pattern~:P where the aggregate ~A has ~D element~:P."
                                    (length subs) array-name length)
                   :repair-hint (format nil "write one sub-pattern per element of ~A" array-name))
       (values '() '() '() nil nil))
      (t
       (loop for sub in subs
             for index from 0
             do (let ((sub-name (node-symbol-name sub)))
                  (cond
                    ((lower-wildcard-name-p sub-name) nil)
                    (sub-name
                     (multiple-value-bind (instructions atom)
                         (lower-tuple-element-atom node array-name element-type index
                                                   pointer-atom)
                       (push (cons sub-name element-type) *lower-locals*)
                       (setf setup (append setup
                                           instructions
                                           (list (lower-bind sub-name element-type atom node)))
                             bindings (append bindings (list (cons sub-name element-type))))))
                    ((lower-literal-pattern-p sub)
                     (multiple-value-bind (instructions atom)
                         (lower-tuple-element-atom node array-name element-type index
                                                   pointer-atom)
                       (multiple-value-bind (test-instructions test-atom test-ok)
                           (lower-literal-pattern-test sub element-type atom)
                         (if (not test-ok)
                             (setf ok nil)
                             (setf steps (append steps
                                                 (list (list (append instructions
                                                                     test-instructions)
                                                             test-atom)))
                                   covers nil)))))
                    (t
                     (lower-diag sub
                                 :code "DRG-E3003"
                                 :expected (format nil "a _ wildcard, a binding name, or a ~A literal" element-type)
                                 :found (lower-describe sub)
                                 :message (format nil "The element type ~A of ~A has no inner pattern position."
                                                  element-type array-name)
                                 :repair-hint "write a binding name, a literal of the element type, or _")
                     (setf ok nil)))))
       (if (not ok)
           (values '() '() '() nil nil)
           (values steps setup bindings covers t))))))

(defun lower-chain-variant-mode-p (mode)
  "True when MODE names a scrutinee whose arms name variants or constructors (#178).
   An enum, an (opt T), and a (res T E) are the three constructor carrying scrutinees of
   issue #178, so an arm of any of the three covers one constructor of its scrutinee."
  (not (null (member mode '(:enum :opt :res) :test #'eq))))

(defun lower-enum-test (pattern name type-name pointer-atom)
  "The (values instructions atom) of one enum pattern test of a match chain (issue #178).
   The test is (enum-is pointer Name Variant) bound to one fresh bool temporary."
  (let* ((temp (lower-fresh-temp "bool" pattern))
         (instruction (lower-form (list (lower-sym "enum-is" pattern)
                                        pointer-atom
                                        (lower-sym type-name pattern)
                                        (lower-sym name pattern))
                                  pattern)))
    (values (list (lower-bind (ast-node-value temp) "bool" instruction pattern))
            temp)))

(defun lower-enum-bind (pattern variant bind payload type-name pointer-atom)
  "The Core IR instructions that bind the payload of one arm to BIND (issue #178).
   VARIANT is the canonical variant name the arm covers, which is the name the arm wrote
   for a declared enum and the variant of the tagged union for an opt or res pattern. The
   payload is read with the enum-payload instruction of issue #63, which both backends
   already emit."
  (let ((instruction (lower-form (list (lower-sym "enum-payload" pattern)
                                       pointer-atom
                                       (lower-sym type-name pattern)
                                       (lower-sym variant pattern))
                                 pattern)))
    (list (lower-bind bind payload instruction pattern))))

(defun lower-chain-arm-body (arm body-node env wanted tail-p)
  "The (values instructions atom type ok-p) of the body of one match chain arm."
  (cond
    ((null body-node)
     (lower-diag arm
                 :expected "a match arm (Pattern [bind] [(when guard)] body)"
                 :found (lower-describe arm)
                 :message "A match arm requires a body expression."
                 :repair-hint "write a body expression after the pattern")
     (values '() nil nil nil))
    (tail-p (values (lower-scoped-tail body-node env) nil "unit" t))
    (t
     (multiple-value-bind (instructions atom type) (lower-scoped-expr body-node env wanted)
       (if (null atom)
           (values instructions nil nil nil)
           (values instructions atom (or type wanted) t))))))

(defun lower-chain-guard (env guard-form)
  "The (values instructions atom ok-p) of the guard of one match chain arm (issue #178).
   GUARD-FORM is the (when expr) list of the arm, or nil when the arm is unguarded."
  (cond
    ((null guard-form) (values '() nil t))
    ((/= (length (node-children guard-form)) 2)
     (lower-diag guard-form
                 :code "DRG-E3002"
                 :expected "a guard (when expr) holding one expression"
                 :found (lower-describe guard-form)
                 :message "A match arm guard takes exactly one expression."
                 :repair-hint "write the guard as (when (i32.gt v 0i32))")
     (values '() nil nil))
    (t
     (multiple-value-bind (instructions atom type)
         (lower-expr (second (node-children guard-form)) env)
       (declare (ignore type))
       (if (null atom)
           (values instructions nil nil)
           (values instructions atom t))))))

(defparameter *lower-opt-res-pattern-names*
  '(("opt/none" . "none") ("none" . "none")
    ("opt/some" . "some") ("some" . "some")
    ("res/ok" . "ok") ("ok" . "ok")
    ("res/err" . "err") ("err" . "err"))
  "The canonical variant name of every opt and res pattern constructor (#178).")

(defun lower-opt-res-pattern-variant (name)
  "The canonical variant name of one opt or res pattern spelling, or nil (#178).
   The surface opt and res patterns are written (opt/some p), (opt/none), (res/ok p), and
   (res/err p), and MAY also be written with the bare variant names some, none, ok, and
   err. Both spellings name one variant of the tagged union of docs/CORE_IR.md section
   4.5.4, whose discriminants are the ones ir-opt-res-variants fixes."
  (let ((entry (and (stringp name)
                    (assoc name *lower-opt-res-pattern-names* :test #'string=))))
    (and entry (cdr entry))))

(defun lower-match-compound-scrutinee (type-node)
  "The (values mode type-text variants) of a compound scrutinee type node (#178).
   An (opt T) node names the tagged union whose variants are none and some, and a
   (res T E) node names the one whose variants are err and ok, in discriminant order, so
   a match on either of them is the same two constructor type an enum is. Returns nil
   when TYPE-NODE is not one of the two."
  (let ((head (and (node-list-p type-node)
                   (node-symbol-name (first (node-children type-node))))))
    (cond
      ((equal head "opt")
       (let ((payload (lower-type-name (second (node-children type-node))))
             (text (lower-type-name type-node)))
         (and payload text
              (values :opt text
                      (list (cons "none" "unit") (cons "some" payload))))))
      ((equal head "res")
       (let ((ok (lower-type-name (second (node-children type-node))))
             (err (lower-type-name (third (node-children type-node))))
             (text (lower-type-name type-node)))
         (and ok err text
              (values :res text
                      (list (cons "err" err) (cons "ok" ok))))))
      (t nil))))

(defun lower-match-head (node env)
  "The (values mode instructions atom type-name variants arms scrut-type) of one surface
   match form. MODE is :enum for the (match ptr Name arm ...) form of issue #63, where the
   atom is the pointer to the enum; :struct for the same form when Name is a struct the
   module declares with def-struct, where the atom is the pointer to the struct; :tuple
   for the same form when Name is an array the module declares with def-array, where the
   atom is the pointer to the array and VARIANTS holds the element type and the length;
   :literal for the (match value arm ...) form of issue #178, which is recognized by an
   arm list in the type position and where the atom is the matched value and SCRUT-TYPE
   its type; and :opt or :res for the (match value (opt T) arm ...) and (match value
   (res T E) arm ...) forms of the opt and res patterns of issue #178, where the atom is
   the pointer to the tagged union and VARIANTS holds its two variants."
  (let* ((kids (node-children node))
         (scrutinee-node (second kids))
         (type-node (third kids))
         (compound (let ((list (multiple-value-list
                                (lower-match-compound-scrutinee type-node))))
                     (and (first list) list)))
         (literal-p (and (node-list-p type-node) (null compound)))
         (arms (if literal-p (cddr kids) (cdddr kids)))
         (type-name (and (not (node-list-p type-node)) (node-symbol-name type-node)))
         (variants (and type-name (lower-enum-variants type-name)))
         (struct-fields (and type-name (lower-struct-fields type-name)))
         ;; A tuple match reads the element type and the element count of the fixed size
         ;; aggregate its scrutinee has, which is the (element-type . length) pair
         ;; lower-array-decl reports, so that pair is what a tuple arm lowering carries.
         (array-decl (and type-name (lower-array-decl type-name))))
    (cond
      ((< (length kids) 3)
       (lower-diag node
                   :expected "(match ptr Name (Variant [bind] body) ...)"
                   :found (lower-describe node)
                   :message "A surface match takes a pointer, an enum, struct, or array type name, and its arms."
                   :repair-hint "write (match ptr Shape (Square v v))")
       (values nil '() nil nil nil nil nil))
      ((and (not literal-p) (null compound) (null variants) (null struct-fields)
            (null array-decl))
       (lower-diag (or type-node node)
                   :expected "an enum declared by def-enum, a struct declared by def-struct, or an array declared by def-array"
                   :found (or type-name (lower-describe type-node))
                   :message (format nil "The type ~A is not declared by an enum, a struct, or an array member in this module."
                                    (or type-name (lower-describe type-node)))
                   :repair-hint "declare it with (def-enum Name (Variant) ...), (def-struct Name (field T) ...), or (def-array Name T N)")
       (values nil '() nil nil nil nil nil))
      (t
       (multiple-value-bind (instructions atom scrut-type)
           (lower-expr scrutinee-node env)
         (values (cond
                   (compound (first compound))
                   (literal-p :literal)
                   (variants :enum)
                   (struct-fields :struct)
                   (t :tuple))
                 instructions atom
                 (or type-name (second compound))
                 (or variants (third compound) array-decl)
                 arms scrut-type))))))

(defun lower-match-arm-records (node env variants arms wanted tail-p)
  "Lower every arm of one surface enum match that carries no guard (issue #63).
   Returns (values records ok-p) where each record is (variant bind instructions atom type)
   in source order and BIND is `_` when the arm binds nothing. An arm written (_ body)
   matches every remaining variant at once, which the wildcard variant `_` of the Core IR
   match instruction of issue #178 already expresses."
  (declare (ignore node))
  (let ((records '())
        (ok t))
    (dolist (arm arms)
      (multiple-value-bind (pattern sub guard body-node) (lower-match-arm-parts arm)
        (declare (ignore guard))
        (let* ((variant (let ((raw (node-symbol-name pattern)))
                          (or (lower-opt-res-pattern-variant raw) raw)))
               (bind (and sub (node-symbol-name sub)))
               (payload (and variant (lower-enum-payload-type variants variant)))
               (wildcard (lower-wildcard-name-p variant)))
          (cond
            ((null variant)
             (lower-diag arm
                         :expected "a match arm (Variant [bind] body)"
                         :found (lower-describe arm)
                         :message "A match arm must name its variant."
                         :repair-hint "write (Variant body), (Variant bind body), or (_ body)")
             (setf ok nil))
            ((and wildcard bind)
             (lower-diag arm
                         :expected "(_ body)"
                         :found (format nil "the extra element ~A" bind)
                         :message "The wildcard arm matches every remaining variant and binds nothing."
                         :repair-hint "write the wildcard arm as (_ body)")
             (setf ok nil))
            ((and (not wildcard) (null payload))
             (lower-diag arm
                         :expected "a variant declared by the owning enum"
                         :found variant
                         :message (format nil "The enum declares no variant named ~A." variant)
                         :repair-hint "name a variant declared by the def-enum member, or (_ body)")
             (setf ok nil))
            ((null body-node)
             (lower-diag arm
                         :expected "a match arm (Variant [bind] body)"
                         :found (lower-describe arm)
                         :message "A match arm requires a body expression."
                         :repair-hint "write (Variant body) or (Variant bind body)")
             (setf ok nil))
            ((and (not wildcard) bind (not (lower-wildcard-name-p bind))
                  (string= payload "unit"))
             (lower-diag arm
                         :expected "a variant that carries a payload"
                         :found variant
                         :message (format nil "The variant ~A carries no payload, so ~A cannot bind one." variant bind)
                         :repair-hint "write the arm as (Variant body) when the variant carries no payload")
             (setf ok nil))
            (t
             (let ((arm-env env)
                   (record-variant (or variant "_")))
               (when (and bind (not wildcard))
                 (push (cons bind payload) *lower-locals*)
                 (setf arm-env (cons (cons bind payload) env)))
               (if tail-p
                   (let ((instructions (lower-scoped-tail body-node arm-env)))
                     (push (list record-variant (or bind "_") instructions nil "unit") records))
                   (multiple-value-bind (body-instructions body-atom body-type)
                       (lower-scoped-expr body-node arm-env wanted)
                     (if (null body-atom)
                         (setf ok nil)
                         (push (list record-variant (or bind "_")
                                     body-instructions body-atom body-type)
                               records))))))))))
    (values (nreverse records) ok)))

(defun lower-chain-arm-payload-steps (pattern sub payload name type-name pointer-atom)
  "The (values steps setup covers ok-p) of the payload pattern of one enum arm (#178).
   The arm the caller is lowering already passed its variant tag test, which is the first
   step. SUB is the payload sub-pattern of the arm, written as the wildcard _, a binding
   name, a literal of the payload type, or nothing at all, and PAYLOAD is the payload type
   the enum declares for the variant NAME. A binding reads the payload with one
   enum-payload instruction that runs after the tag test passed, and the wildcard reads
   nothing at all. A literal turns into one more step: the read of the payload and the
   typed equality test on it, in that order, so neither runs on a path the tag test
   rejected. STEPS holds those extra steps, SETUP the payload binding, COVERS is NAME when
   the payload pattern matches every payload of the variant, and OK-P is nil after a
   diagnostic was reported."
  (let ((sub-name (node-symbol-name sub)))
    (cond
      ((null sub)
       (values '() '() name t))
      ((lower-wildcard-name-p sub-name)
       (values '() '() name t))
      (sub-name
       (push (cons sub-name payload) *lower-locals*)
       (values '()
               (lower-enum-bind pattern name sub-name payload type-name pointer-atom)
               name
               t))
      ((lower-literal-pattern-p sub)
       (multiple-value-bind (payload-instructions payload-atom)
           (lower-enum-payload-atom pattern name type-name payload pointer-atom)
         (multiple-value-bind (test-instructions test-atom test-ok)
             (lower-literal-pattern-test sub payload payload-atom)
           (if (not test-ok)
               (values '() '() nil nil)
               (values (list (list (append payload-instructions test-instructions)
                                   test-atom))
                       '()
                       nil
                       t)))))
      (t
       (lower-diag sub
                   :code "DRG-E3003"
                   :expected (format nil "a _ wildcard, a binding name, or a ~A literal" payload)
                   :found (lower-describe sub)
                   :message (format nil "The payload of the variant ~A has the scalar type ~A, which has no inner pattern position." name payload)
                   :repair-hint "write the payload pattern as a binding name, a literal of the payload type, or _")
       (values '() '() nil nil)))))

(defun lower-chain-arm (arm env mode variants type-name pointer-atom scrut-type wanted tail-p)
  "The (values record ok-p) of one arm of a match chain (issue #178).
   MODE is :literal for a match on a scalar value, where POINTER-ATOM is the scrutinee atom
   and SCRUT-TYPE its type, :enum for an enum match, where TYPE-NAME and VARIANTS describe
   the enum and POINTER-ATOM is the pointer to the value, and :struct for a struct match,
   where TYPE-NAME is the struct the module declares and POINTER-ATOM the pointer to the
   value. The structural tests of the arm are collected as STEPS in the order they run,
   the reads the pattern binds are collected as SETUP, and COVERS names the constructor
   the arm fully covers for the exhaustiveness check of lower-chain-coverage-diag."
  (multiple-value-bind (pattern sub guard body-node) (lower-match-arm-parts arm)
    (let ((name (or (and (member mode '(:opt :res) :test #'eq)
                         (lower-opt-res-pattern-variant (node-symbol-name pattern)))
                    (node-symbol-name pattern)))
          (steps '())
          (covers nil)
          (setup-instructions '())
          (arm-env env)
          (ok t))
      (cond
        ((null pattern)
         (lower-diag arm
                     :expected "a match arm (Pattern [sub] [(when guard)] body)"
                     :found (lower-describe arm)
                     :message "A match arm must name a pattern."
                     :repair-hint "write (Variant body), (0i32 body), or (_ body)")
         (setf ok nil))
        ((lower-wildcard-name-p name)
         (when sub
           (lower-diag arm
                       :expected "(_ body)"
                       :found (format nil "the extra element ~A" (lower-describe sub))
                       :message "The wildcard arm matches every remaining value and binds nothing."
                       :repair-hint "write the wildcard arm as (_ body)")
           (setf ok nil)))
        ((eq mode :literal)
         (cond
           (sub
            (lower-diag arm
                        :expected "a literal pattern arm (literal body)"
                        :found (format nil "the extra element ~A" (lower-describe sub))
                        :message "A literal pattern binds nothing, so its arm takes no binding."
                        :repair-hint "write the arm as (0i32 body)")
            (setf ok nil))
           ((not (lower-literal-pattern-p pattern))
            (lower-diag arm
                        :expected "a literal pattern such as 0i32 or #t, or the wildcard _"
                        :found (lower-describe pattern)
                        :message "A literal match arm names a literal value or _."
                        :repair-hint "write the arm as (0i32 body) or (_ body)")
            (setf ok nil))
           (t
            (multiple-value-bind (instructions atom)
                (lower-literal-test pattern scrut-type pointer-atom)
              (setf steps (list (list instructions atom)))))))
        ((eq mode :struct)
         (cond
           ((not (node-list-p pattern))
            (lower-diag arm
                        :expected (format nil "(struct ~A ((field pattern) ...)) or _" type-name)
                        :found (lower-describe pattern)
                        :message "A struct match arm writes a struct pattern or the wildcard _."
                        :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)) body) or (_ body)" type-name))
            (setf ok nil))
           ((and sub (not (lower-wildcard-name-p (node-symbol-name sub))))
            (lower-diag arm
                        :expected "(_ body)"
                        :found (lower-describe sub)
                        :message "A struct pattern carries its fields inside the pattern, so the arm takes no sub-pattern of its own."
                        :repair-hint (format nil "write (struct ~A ((x 0i32) (y y)) body)" type-name))
            (setf ok nil))
           (t
            (multiple-value-bind (arm-steps arm-setup arm-bindings arm-covers arm-ok)
                (lower-struct-pattern-plan pattern type-name pointer-atom)
              (setf steps arm-steps
                    setup-instructions arm-setup
                    arm-env (append arm-bindings env)
                    covers arm-covers
                    ok arm-ok)))))
        ((eq mode :tuple)
         (cond
           ((not (node-list-p pattern))
            (lower-diag arm
                        :expected (format nil "a ((tuple p1 ...)) pattern of ~D sub-patterns, or _"
                                          (cdr variants))
                        :found (lower-describe pattern)
                        :message "A tuple match arm writes a tuple pattern or the wildcard _."
                        :repair-hint (format nil "write ((tuple a b) body) or (_ body) for the aggregate ~A"
                                             type-name))
            (setf ok nil))
           ((and sub (not (lower-wildcard-name-p (node-symbol-name sub))))
            (lower-diag arm
                        :expected "(_ body)"
                        :found (lower-describe sub)
                        :message "A tuple pattern carries its sub-patterns inside the pattern, so the arm takes no sub-pattern of its own."
                        :repair-hint (format nil "write ((tuple a b) body) for the aggregate ~A" type-name))
            (setf ok nil))
           (t
            (multiple-value-bind (arm-steps arm-setup arm-bindings arm-covers arm-ok)
                (lower-tuple-pattern-plan pattern type-name (car variants) (cdr variants)
                                          pointer-atom)
              (setf steps arm-steps
                    setup-instructions arm-setup
                    arm-env (append arm-bindings env)
                    covers arm-covers
                    ok arm-ok)))))
        (t
         (let ((payload (lower-enum-payload-type variants name)))
           (cond
             ((null payload)
              (lower-diag arm
                          :expected "a variant declared by the owning enum"
                          :found (or name (lower-describe pattern))
                          :message (format nil "The enum declares no variant named ~A."
                                           (or name (lower-describe pattern)))
                          :repair-hint "name a variant declared by the def-enum member, or (_ body)")
              (setf ok nil))
             ((and (node-symbol-name sub)
                   (not (lower-wildcard-name-p (node-symbol-name sub)))
                   (string= payload "unit"))
              (lower-diag arm
                          :expected "a variant that carries a payload"
                          :found name
                          :message (format nil "The variant ~A carries no payload, so ~A cannot bind one."
                                           name (node-symbol-name sub))
                          :repair-hint "write the arm as (Variant body) when the variant carries no payload")
              (setf ok nil))
             (t
              (multiple-value-bind (instructions atom)
                  (lower-enum-test pattern name type-name pointer-atom)
                (setf steps (list (list instructions atom))))
              (multiple-value-bind (extra-steps extra-setup extra-covers extra-ok)
                  (lower-chain-arm-payload-steps pattern sub payload name type-name pointer-atom)
                (setf steps (append steps extra-steps)
                      setup-instructions extra-setup
                      covers extra-covers
                      ok extra-ok)
                (when (and extra-ok (node-symbol-name sub)
                           (not (lower-wildcard-name-p (node-symbol-name sub))))
                  (setf arm-env (cons (cons (node-symbol-name sub) payload) env)))))))))
      (if (not ok)
          (values nil nil)
          (multiple-value-bind (body-instructions body-atom body-type body-ok)
              (lower-chain-arm-body arm body-node arm-env wanted tail-p)
            (multiple-value-bind (guard-instructions guard-atom guard-ok)
                (lower-chain-guard arm-env guard)
              (if (not (and body-ok guard-ok))
                  (values nil nil)
                  (values (make-lower-arm :name name
                                          :key (list (lower-pattern-key pattern)
                                                     (lower-pattern-key sub))
                                          :covers covers
                                          :steps steps
                                          :setup-instructions setup-instructions
                                          :guard-instructions guard-instructions
                                          :guard-atom guard-atom
                                          :body-instructions body-instructions
                                          :body-atom body-atom
                                          :body-type body-type)
                          t))))))))

(defun lower-chain-covered-names (records)
  "The constructor names the unguarded arms of a match chain fully cover (issue #178).
   A guarded arm covers nothing, because its guard can fail at runtime, so it is left out.
   An arm whose nested pattern tests a literal covers part of its constructor only, so the
   arm compiler leaves its COVERS slot empty and the arm covers nothing here."
  (let ((names '()))
    (dolist (record records)
      (when (and (null (lower-arm-guard-atom record)) (lower-arm-covers record))
        (push (lower-arm-covers record) names)))
    (nreverse names)))

(defun lower-chain-fallback-p (records)
  "True when the last arm of a match chain is an unguarded wildcard arm (issue #178).
   The chain is then total: every value it does not test reaches that arm, because a
   guarded arm cannot discharge a case and a chain has no other fallthrough. The trailing
   arm is also the only arm that leaves the last structural test without an else branch,
   which is the shape both backends lower without a placeholder value."
  (let ((last-record (car (last records))))
    (and last-record
         (null (lower-arm-steps last-record))
         (null (lower-arm-guard-atom last-record)))))

(defun lower-chain-missing-names (mode variants label covered)
  "The constructors of the scrutinee that COVERED does not hold (#178).
   An enum, an (opt T), and a (res T E) name the variants of VARIANTS in discriminant
   order, a struct or a fixed size aggregate names itself when no unguarded arm matches
   every value of it, and a literal match is listed empty because the literals of an
   integer or bool type never enumerate the values of the type; a literal match is
   complete only through the trailing wildcard arm."
  (cond
    ((lower-chain-variant-mode-p mode)
     (let ((names '()))
       (dolist (variant variants)
         (unless (member (first variant) covered :test #'string=)
           (push (first variant) names)))
       (nreverse names)))
    ((member mode '(:struct :tuple) :test #'eq)
     (if (member label covered :test #'string=) '() (list label)))
    (t '())))

(defun lower-chain-reachability-diag (node records)
  "Report DRG-E3010 on the first arm of a match chain that no value can reach (#178).
   An unguarded arm is unreachable when an earlier unguarded arm already matched every
   value it can match: when an earlier unguarded arm was the bare wildcard _, when this
   arm repeats the whole pattern of an earlier unguarded arm, or when the constructor it
   names is already fully covered by an earlier unguarded arm. A guarded arm is always a
   reachable test, so it is neither reported itself nor counted as covering anything.
   Only the first offending arm in source order is reported, and the function returns t
   when one diagnostic was reported."
  (let ((wild nil)
        (covers '())
        (keys '())
        (reported nil))
    (dolist (record records)
      (let* ((guarded (not (null (lower-arm-guard-atom record))))
             (key (lower-arm-key record))
             (cover (lower-arm-covers record))
             ;; The bare wildcard arm is the one that tests nothing and covers no named
             ;; constructor, so every value that no earlier arm took reaches it.
             (bare (and (null (lower-arm-steps record)) (null cover))))
        (cond
          (reported nil)
          ((and (not guarded) wild)
           (lower-diag node
                       :code "DRG-E3010"
                       :expected "an arm that some value still reaches"
                       :found (or (lower-arm-name record) "_")
                       :message "The arm follows an unguarded wildcard arm, so no value ever reaches it."
                       :repair-hint "remove the arm, or move it above the wildcard arm")
           (setf reported t))
          ((and (not guarded) (member key keys :test #'equal))
           (lower-diag node
                       :code "DRG-E3010"
                       :expected "a distinct match arm per pattern"
                       :found (or (lower-arm-name record) "_")
                       :message "The arm repeats the pattern of an earlier unguarded arm, so no value ever reaches it."
                       :repair-hint "remove the duplicate arm or merge the two bodies")
           (setf reported t))
          ((and (not guarded) cover (member cover covers :test #'string=))
           (lower-diag node
                       :code "DRG-E3010"
                       :expected "a distinct match arm per pattern"
                       :found cover
                       :message (format nil "The arm repeats the constructor ~A that an earlier unguarded arm already covers." cover)
                       :repair-hint "remove the duplicate arm or move it above the covering arm")
           (setf reported t))
          (t
           (unless guarded
             (when bare (setf wild t))
             (when cover (push cover covers))
             (push key keys))))))
    reported))

(defun lower-chain-coverage-diag (node mode variants label records)
  "Report DRG-E3005 when a chain match has no unguarded wildcard arm to fall back on.
   A guarded arm covers nothing, so a match whose only arm for a value is guarded is
   reported like a match with no arm for it. An unguarded arm whose nested pattern tests a
   literal covers part of its constructor only, so it does not discharge that constructor
   either and the diagnostic names it as missing. The guard is lowered away before the
   checker sees the arms, so this check runs at stage lower with the code the checker
   reports for the flat enum match of issue #63. Returns t when one diagnostic was
   reported."
  (cond
    ((lower-chain-fallback-p records) nil)
    (t
     (let* ((covered (lower-chain-covered-names records))
            (missing (lower-chain-missing-names mode variants label covered)))
       (cond
         ((null missing)
          (lower-diag node
                      :code "DRG-E3005"
                      :expected "a final unguarded wildcard arm (_ body)"
                      :found (and covered (car (last covered)))
                      :message (format nil "The match on ~A has no unguarded arm to fall back on; add a final wildcard arm (_ body)."
                                       label)
                      :repair-hint "add a final arm (_ body)"))
         ((lower-chain-variant-mode-p mode)
          (lower-diag node
                      :code "DRG-E3005"
                      :expected (mapcar #'first variants)
                      :found covered
                      :message (format nil "The match on ~A does not cover every variant; missing variant~P ~{~A~^, ~}."
                                       label (length missing) missing)
                      :repair-hint (format nil "add an unguarded arm for ~{~A~^, ~}, or add a wildcard (_ body)"
                                           missing)))
         (t
          (lower-diag node
                      :code "DRG-E3005"
                      :expected (list label)
                      :found covered
                      :message (format nil "The match on ~A does not cover every value; missing ~{~A~^, ~}."
                                       label missing)
                      :repair-hint (format nil "add an unguarded arm for ~{~A~^, ~}, or add a wildcard (_ body)"
                                           missing))))
       t))))

(defun lower-match-chain (node env wanted tail-p mode scrut-instructions scrut-atom
                          type-name variants arms label)
  "Lower a surface match that uses a wildcard arm, a literal pattern, a nested sub-pattern,
   a guard, or a struct scrutinee into one chain of Core IR tests (issue #178). Returns
   (values instructions atom type), with a nil atom in tail position. Every structural
   test is the typed equality operator of the position type, one enum-is instruction, or
   one enum-is instruction followed by the payload test of its own arm, and every guard is
   an if taken only after the structural tests of its own arm passed, so neither backend
   changes. The chain needs an unguarded wildcard arm or unguarded arms that cover every
   constructor of the scrutinee, which lower-chain-coverage-diag enforces."
  (cond
    ((and (eq mode :literal)
          (null (member label *lower-literal-match-types* :test #'string=)))
     (lower-diag node
                 :code "DRG-E3003"
                 :expected "a scrutinee of type bool, i32, i64, u32, or u64"
                 :found (or label "an unknown type")
                 :message (format nil "The value matched by a literal match has type ~A, which no literal pattern of issue #178 can test."
                                  (or label "of an unknown type"))
                 :repair-hint "match a bool or an integer value, or match an enum with (match ptr Name ...)")
     (values scrut-instructions nil nil))
    (t
     (let ((records '())
           (ok t))
       (dolist (arm arms)
         (multiple-value-bind (record arm-ok)
             (lower-chain-arm arm env mode variants type-name scrut-atom label wanted tail-p)
           (if arm-ok
               (push record records)
               (setf ok nil))))
       (setf records (nreverse records))
       (cond
         ((not ok) (values scrut-instructions nil nil))
         ((lower-chain-reachability-diag node records)
          (values scrut-instructions nil nil))
         ((lower-chain-coverage-diag node mode variants label records)
          (values scrut-instructions nil nil))
         (t
          (let ((type (or (and records (lower-arm-body-type (first records))) wanted)))
            (cond
              (tail-p
               (values (append scrut-instructions
                               (lower-chain-instructions records nil nil node))
                       nil
                       "unit"))
              ((null type) (values scrut-instructions nil nil))
              (t
               (let* ((temp (lower-fresh-temp type node))
                      (name (ast-node-value temp)))
                 (values (append scrut-instructions
                                 (lower-chain-instructions records name type node))
                         temp
                         type)))))))))))

(defun lower-match-expr (node env wanted)
  "Lower a surface match in value position. A match that names one enum and uses no guard
   and no nested sub-pattern lowers to one Core IR match instruction, exactly as it did
   before issue #178; a match that uses a wildcard arm, a literal pattern, a nested
   sub-pattern, a guard, or a struct scrutinee lowers to the chain of if instructions of
   lower-match-chain instead. Every arm assigns its value to one fresh temporary, exactly
   like the value position if of lower-if, so the match itself stays a statement form."
  (multiple-value-bind (mode pointer-instructions pointer-atom type-name variants arms
                        scrut-type)
      (lower-match-head node env)
    (cond
      ((null pointer-atom) (values pointer-instructions nil nil))
      ((null arms)
       (lower-diag node
                   :expected "at least one match arm"
                   :found "no arm"
                   :message "A surface match requires at least one arm."
                   :repair-hint "add an arm for every variant of the enum")
       (values pointer-instructions nil nil))
      ((or (not (lower-chain-variant-mode-p mode))
           (some #'lower-match-arm-guarded-p arms)
           (some #'lower-match-arm-nested-p arms))
       (lower-match-chain node env wanted nil mode pointer-instructions pointer-atom
                          type-name variants arms (or type-name scrut-type)))
      (t
       (multiple-value-bind (records ok)
           (lower-match-arm-records node env variants arms wanted nil)
         (cond
           ((or (not ok) (some (lambda (record) (null (fifth record))) records))
            (values pointer-instructions nil nil))
           (t
            (let* ((type (or (fifth (first records)) wanted (fifth (first records))))
                   (temp (lower-fresh-temp type node))
                   (name (ast-node-value temp))
                   (arm-nodes '()))
              (dolist (record records)
                (push (lower-form
                       (append (list (lower-sym (first record) node)
                                     (lower-sym (second record) node))
                               (third record)
                               (list (lower-bind name type (fourth record) node)))
                       node)
                      arm-nodes))
              (values (append pointer-instructions
                              (list (lower-form
                                     (cons (lower-sym "match" node)
                                           (cons pointer-atom
                                                 (cons (lower-sym type-name node)
                                                       (nreverse arm-nodes))))
                                     node)))
                      temp
                      type)))))))))

(defun lower-tail-match (node env)
  "Lower a surface match whose arms all return, so the match ends the function.
   Every arm is lowered in tail position, so each one ends with its own terminator. The
   two lowerings of lower-match-expr apply here as well (issue #178)."
  (multiple-value-bind (mode pointer-instructions pointer-atom type-name variants arms
                        scrut-type)
      (lower-match-head node env)
    (cond
      ((null pointer-atom) pointer-instructions)
      ((null arms)
       (lower-diag node
                   :expected "at least one match arm"
                   :found "no arm"
                   :message "A surface match requires at least one arm."
                   :repair-hint "add an arm for every variant of the enum")
       pointer-instructions)
      ((or (not (lower-chain-variant-mode-p mode))
           (some #'lower-match-arm-guarded-p arms)
           (some #'lower-match-arm-nested-p arms))
       (nth-value 0 (lower-match-chain node env nil t mode pointer-instructions pointer-atom
                                       type-name variants arms (or type-name scrut-type))))
      (t
       (multiple-value-bind (records ok)
           (lower-match-arm-records node env variants arms nil t)
         (if (not ok)
             pointer-instructions
             (let ((arm-nodes '()))
               (dolist (record records)
                 (push (lower-form
                        (append (list (lower-sym (first record) node)
                                      (lower-sym (second record) node))
                                (third record))
                        node)
                       arm-nodes))
               (append pointer-instructions
                       (list (lower-form
                              (cons (lower-sym "match" node)
                                    (cons pointer-atom
                                          (cons (lower-sym type-name node)
                                                (nreverse arm-nodes))))
                              node))))))))))

;;; -------------------------------------------------------------------------------------
;;; Optional and result values (issue #64)
;;; -------------------------------------------------------------------------------------
;;;
;;; A surface (opt T) value and a surface (res T E) value lower onto the tagged union of
;;; docs/ABI.md section 4.3 through the four Core IR constructors of issue #64:
;;;
;;;   (opt/none T)      -> (let %t (opt T)   (opt/none T))
;;;   (opt/some T v)    -> (let %t (opt T)   (opt/some T v))
;;;   (res/ok T E v)    -> (let %t (res T E) (res/ok T E v))
;;;   (res/err T E v)   -> (let %t (res T E) (res/err T E v))
;;;
;;; and a surface (try e (x T) (er E) body) lowers onto one Core IR try form whose failing
;;; variant returns the value the enclosing function was handed:
;;;
;;;   (try %e (x T) (er E) <body> (let %r R %body))
;;;
;;; The two bindings x and er are declared as function locals, exactly like a let binding,
;;; and the value the body produces is bound to one fresh temporary by the last instruction
;;; of the try body, so the rest of the function reads an ordinary atom.

(defparameter *lower-opt-res-constructors*
  '("opt/none" "opt/some" "res/ok" "res/err")
  "The four surface constructors of issue #64.")

(defun lower-opt-res-constructor-p (name)
  "True when NAME is one of the four surface opt or res constructors of issue #64."
  (and (stringp name)
       (not (null (member name *lower-opt-res-constructors* :test #'string=)))))

(defun lower-opt-res-constructor-form (node head ok err)
  "The Core IR constructor form of one surface constructor without its payload value."
  (cond
    ((string= head "opt/none")
     (list (lower-sym "opt/none" node) (lower-sym ok node)))
    ((string= head "opt/some")
     (list (lower-sym "opt/some" node) (lower-sym ok node)))
    ((string= head "res/ok")
     (list (lower-sym "res/ok" node) (lower-sym ok node) (lower-sym err node)))
    (t (list (lower-sym "res/err" node) (lower-sym ok node) (lower-sym err node)))))

(defun lower-opt-or-res-constructor (node env)
  "Lower one surface opt or res constructor into ANF.
   Returns (values instructions atom type) where TYPE is the canonical (opt T) or
   (res T E) text of the value the constructor builds."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (res-p (member head '("res/ok" "res/err") :test #'string=))
         (ok-node (second kids))
         (err-node (and res-p (third kids)))
         (value-node (cond
                       ((string= head "opt/none") nil)
                       ((string= head "opt/some") (third kids))
                       (t (fourth kids))))
         (ok (lower-type-name ok-node))
         (err (and res-p (lower-type-name err-node))))
    (cond
      ((or (null ok) (and res-p (null err)))
       (lower-diag node
                   :expected "a scalar payload type"
                   :found (lower-describe (if (null ok) ok-node err-node))
                   :message "The payload type of an optional or result value must be a v0.1 scalar type."
                   :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64")
       (values '() nil nil))
      (t
       (let* ((type (if res-p
                        (format nil "(res ~A ~A)" ok err)
                        (format nil "(opt ~A)" ok)))
              (temp (lower-fresh-temp type node))
              (form (lower-opt-res-constructor-form node head ok err))
              (expected (cond
                          ((string= head "opt/some") ok)
                          ((string= head "res/ok") ok)
                          ((string= head "res/err") err)
                          (t nil))))
         (multiple-value-bind (value-instructions value-atom value-type)
             (if value-node (lower-expr value-node env) (values '() nil nil))
           (cond
             ((and value-node (null value-atom))
              (values '() nil nil))
             ((and expected value-type (not (string= expected value-type)))
              (lower-diag value-node
                          :expected expected
                          :found value-type
                          :message (format nil "The payload of ~A has type ~A where ~A is required."
                                           head value-type expected)
                          :repair-hint (format nil "supply a ~A payload value" expected))
              (values '() nil nil))
             (t
              (let ((instruction (lower-form
                                  (list (lower-sym "let" node)
                                        temp
                                        (lower-sym type node)
                                        (lower-form (if value-atom
                                                        (append form (list value-atom))
                                                        form)
                                                    node))
                                  node)))
                (values (append value-instructions (list instruction)) temp type))))))))))

(defun lower-try-clause (node clause label)
  "The (values name type) of one (name Type) binding of a surface try form."
  (let* ((parts (and (node-list-p clause) (node-children clause)))
         (name (and parts (node-symbol-name (first parts))))
         (type (and parts (lower-type-name (second parts)))))
    (cond
      ((and name type) (values name type))
      (t
       (lower-diag (or clause node)
                   :expected (format nil "a try ~A binding (name Type)" label)
                   :found (lower-describe clause)
                   :message (format nil "The ~A binding of a surface try must name a variable and a scalar type." label)
                   :repair-hint (format nil "write (~A ~A)" (or name "value") (or type "i32")))
       (values nil nil)))))

(defun lower-try-expr (node env)
  "Lower (try e (x T) (er E) body) into the explicit Core IR try form of issue #64.
   Returns (values instructions atom type). The operand is lowered once into an atom, the
   two bindings become function locals, and the value the body produces is bound to one
   fresh temporary by the last instruction of the try body, so the rest of the function
   reads it through an ordinary atom. A failing tag returns the operand out of the
   enclosing function, so when any active lexical scope holds a deferred expression the
   try form carries a leading (flush ...) section of those exits, which both backends emit
   before that early return (issue #179, docs/CORE_IR.md section 4.8)."
  (let* ((kids (node-children node))
         (expr-node (second kids))
         (ok-clause (third kids))
         (err-clause (fourth kids))
         (body (fifth kids))
         (extra (cddddr (cdr kids)))
         (enclosing-flush (lower-defer-flush-all)))
    (cond
      ((or (null expr-node) (null ok-clause) (null err-clause) (null body) extra)
       (lower-diag node
                   :expected "(try e (x T) (er E) body)"
                   :found (lower-describe node)
                   :message "A surface try form takes an operand, two bindings, and one body expression."
                   :repair-hint "write (try value (x i32) (er i32) body)")
       (values '() nil nil))
      (t
       (multiple-value-bind (expr-instructions expr-atom expr-type)
           (lower-expr expr-node env)
         (declare (ignore expr-type))
         (multiple-value-bind (ok-name ok-type) (lower-try-clause node ok-clause "ok")
           (multiple-value-bind (err-name err-type) (lower-try-clause node err-clause "error")
             (cond
               ((or (null expr-atom) (null ok-name) (null err-name))
                (values '() nil nil))
               (t
                (push (cons ok-name ok-type) *lower-locals*)
                (push (cons err-name err-type) *lower-locals*)
                (let ((inner-env (cons (cons ok-name ok-type)
                                       (cons (cons err-name err-type) env))))
                  (multiple-value-bind (body-instructions body-atom body-type)
                      (lower-scoped-expr body inner-env)
                    (cond
                      ((or (null body-atom) (null body-type))
                       (values '() nil nil))
                      (t
                       (let* ((result-temp (lower-fresh-temp body-type node))
                              (bound (lower-bind (node-symbol-name result-temp)
                                                 body-type
                                                 body-atom
                                                 node)))
                         (values
                          (append
                           expr-instructions
                           (list
                            (lower-form
                             (append
                              (list (lower-sym "try" node)
                                    expr-atom
                                    (lower-form (list (lower-sym ok-name node)
                                                      (lower-sym ok-type node))
                                                node)
                                    (lower-form (list (lower-sym err-name node)
                                                      (lower-sym err-type node))
                                                node))
                              (when enclosing-flush
                                (list (lower-form
                                       (cons (lower-sym "flush" node) enclosing-flush)
                                       node)))
                              body-instructions
                              (list bound))
                             node)))
                          result-temp body-type)))))))))))))))

(defun lower-match-form-p (node)
  "True when node is a surface (match ...) form."
  (and (node-list-p node)
       (equal "match" (node-symbol-name (first (node-children node))))))

(defun lower-fn-ref-p (name env)
  "True when the surface symbol NAME is a function reference of issue #70.
   A symbol that names a declared function and is not shadowed by a parameter or let
   binding of the same name is a first class reference to that function."
  (and (stringp name)
       (null (assoc name env :test #'string=))
       (not (null (assoc name *lower-fn-table* :test #'string=)))))

(defun lower-fn-signature-type (signature)
  "The canonical function type text of one *lower-fn-table* record."
  (ir-fn-type-text (mapcar #'second (first signature))
                   (second signature)
                   (third signature)))

(defun lower-fn-ref-expr (node name)
  "Lower the surface symbol NODE that references the function NAME into one Core IR
   (let %tN (fn ...) (fn-ref NAME)) binding."
  (let ((signature (cdr (assoc name *lower-fn-table* :test #'string=))))
    (cond
      ((null signature)
       (lower-diag node
                   :expected "a function declared by def-fn in this module"
                   :found name
                   :message (format nil "Function reference ~A is not a surface function of this module." name)
                   :repair-hint "declare the function with def-fn in the same module")
       (values '() nil nil))
      ((eq (fifth signature) :unexported)
       (lower-link-diag node "DRG-E6003"
                        :expected (format nil "a function exported by module ~A"
                                          (sixth signature))
                        :found name
                        :message (format nil "The function ~A is declared by module ~A but not exported."
                                         name (sixth signature))
                        :repair-hint (format nil "export ~A in module ~A" name (sixth signature)))
       (values '() nil nil))
      ((eq (fifth signature) :ambiguous)
       (lower-link-diag node "DRG-E6004"
                        :expected "an unambiguous imported function"
                        :found name
                        :message (format nil "The imported name ~A matches exports of several imported modules."
                                         name)
                        :repair-hint (format nil "qualify the reference as module/~A" name))
       (values '() nil nil))
      (t
       (let* ((type (lower-fn-signature-type signature))
              (temp (lower-fresh-temp type node))
              (instruction (lower-form (list (lower-sym "fn-ref" node)
                                             (lower-sym name node))
                                       node)))
         (values (list (lower-bind (ast-node-value temp) type instruction node))
                 temp
                 type))))))

(defun lower-indirect-call (node callee-name callee-type env)
  "Lower a surface call of a let or parameter binding of function type into one Core IR
   (call-indirect callee arg ...) instruction."
  (let* ((kids (node-children node))
         (args (rest kids))
         (callee-atom (lower-sym callee-name node)))
    (multiple-value-bind (instructions atoms) (lower-argument-atoms args env)
      (multiple-value-bind (params ret effects ok) (ir-fn-type-parts callee-type)
        (declare (ignore params effects))
        (let ((call (lower-form (cons (lower-sym "call-indirect" node)
                                      (cons callee-atom atoms))
                                node)))
          (cond
            ((not ok)
             (lower-diag node
                         :expected "a binding of function type"
                         :found callee-type
                         :message (format nil "The call target ~A is not of function type." callee-name)
                         :repair-hint "declare the parameter with a (fn ...) type")
             (values instructions nil nil))
            ((some #'null atoms) (values instructions nil nil))
            ((equal ret "unit")
             (values (append instructions (list call)) (lower-unit node) "unit"))
            (t
             (let ((temp (lower-fresh-temp ret node)))
               (values (append instructions
                               (list (lower-bind (ast-node-value temp) ret call node)))
                       temp
                       ret)))))))))

;;; -------------------------------------------------------------------------------------
;;; Explicit closures (issue #88)
;;; -------------------------------------------------------------------------------------
;;;
;;; A closure declares every binding it captures together with its type:
;;;
;;;   (closure (captures (k i32)) ((x i32)) -> i32 ! (pure)
;;;     (i32.add x k))
;;;
;;; Nothing is captured implicitly: a body that mentions a binding of the enclosing
;;; function which is not listed in (captures ...) is rejected with DRG-E3001.
;;;
;;; Lowering lifts the body into a top level trampoline function that takes the environment
;;; pointer followed by the declared parameters, and loads every capture from its
;;; deterministic offset in that record. The creation site allocates the record out of the
;;; arena of issue #66, stores the table slot of the trampoline at offset 0, and stores
;;; every captured value at its offset. The record is laid out by the shared
;;; ir-struct-layout helper of issue #61, so the creation site, the trampoline, and both
;;; backends reach the offsets of docs/ABI.md section 6.7.

(defparameter *lower-closure-env-param* "%env"
  "The name of the environment pointer parameter of a lifted closure trampoline. The
   leading percent puts it out of the reach of a surface binding name.")

(defparameter *lower-closure-slot-field* "fn-slot"
  "The field label of the function slot of a closure environment record.")

(defun lower-closure-form-p (node)
  "True when node is a surface (closure ...) form."
  (and (node-list-p node)
       (equal "closure" (node-symbol-name (first (node-children node))))))

(defun lower-closure-captures (node env)
  "The (values captures ok) of one surface (captures (name type) ...) member.
   Every capture must name a binding of the enclosing scope ENV and repeat its type
   exactly, so a capture list states the whole environment of the closure."
  (let ((kids (and (node-list-p node) (node-children node))))
    (cond
      ((or (null kids) (not (equal "captures" (node-symbol-name (first kids)))))
       (lower-diag (or node node)
                   :expected "a capture list (captures (name type) ...)"
                   :found (lower-describe node)
                   :message "A closure form must declare its captured bindings."
                   :repair-hint "write (captures (k i32)) after the closure keyword"
                   :code "DRG-E3002")
       (values nil nil))
      (t
       (let ((captures '())
             (ok t))
         (dolist (entry (rest kids))
           (let* ((parts (and (node-list-p entry) (node-children entry)))
                  (name (node-symbol-name (first parts)))
                  (type (lower-type-name (second parts)))
                  (bound (and name (assoc name env :test #'string=))))
             (cond
               ((/= (length parts) 2)
                (lower-diag entry
                            :expected "a capture (name type)"
                            :found (lower-describe entry)
                            :message "A capture is a list of a name and its declared type."
                            :repair-hint "write each capture as (k i32)"
                            :code "DRG-E3002")
                (setf ok nil))
               ((null name)
                (lower-diag entry
                            :expected "a capture name symbol"
                            :found (lower-describe (first parts))
                            :message "A capture must start with a binding name."
                            :repair-hint "write each capture as (k i32)"
                            :code "DRG-E3003")
                (setf ok nil))
               ((null type)
                (lower-diag (second parts)
                            :expected "a v0.1 scalar capture type"
                            :found (lower-describe (second parts))
                            :message (format nil "The capture ~A is not declared with a scalar type." name)
                            :repair-hint "use bool, i32, u32, i64, u64, f32, or f64"
                            :code "DRG-E3003")
                (setf ok nil))
               ((string= name *lower-closure-slot-field*)
                (lower-diag entry
                            :expected "a capture name distinct from the slot field"
                            :found name
                            :message (format nil "The capture name ~A is reserved for the closure slot."
                                             name)
                            :repair-hint "rename the captured binding"
                            :code "DRG-E3003")
                (setf ok nil))
               ((assoc name captures :test #'string=)
                (lower-diag entry
                            :expected "a distinct capture name"
                            :found name
                            :message (format nil "The binding ~A is captured twice." name)
                            :repair-hint "remove the duplicate capture"
                            :code "DRG-E3003")
                (setf ok nil))
               ((null bound)
                (lower-diag entry
                            :expected "a binding of the enclosing function"
                            :found name
                            :message (format nil "The capture ~A has no binding in the enclosing function." name)
                            :repair-hint "capture a parameter or a let binding of the enclosing function"
                            :code "DRG-E3001")
                (setf ok nil))
               ((not (string= (cdr bound) type))
                (lower-diag entry
                            :expected (cdr bound)
                            :found type
                            :message (format nil "The capture ~A is declared ~A but the enclosing binding has type ~A."
                                             name type (cdr bound))
                            :repair-hint (format nil "declare the capture as (~A ~A)" name (cdr bound))
                            :code "DRG-E3003")
                (setf ok nil))
               (t (push (cons name type) captures)))))
         (values (nreverse captures) ok))))))

(defun lower-closure-body-params (params)
  "The names bound by the parameter list PARAMS of one closure."
  (mapcar #'first params))

(defun lower-closure-trampoline-effects (effects)
  "The effect set of the lifted trampoline of a closure declared with EFFECTS.
   Reading the environment record is a memory access, so the checker requires the alloc
   effect of a field-get; the effect set of the closure type itself stays the declared one,
   so no caller is ever asked for alloc."
  (ir-fn-type-canonical-effects
   (remove-if (lambda (tag) (string= tag "pure")) (cons "alloc" effects))))

(defun lower-closure-trampoline (node fn-name env-name params ret effects captures body
                                   outer-names)
  "Build the (ir-fn ...) node of the lifted trampoline function of one closure.
   The trampoline takes the environment pointer followed by the declared parameters, loads
   every capture out of the environment record at its deterministic offset, and then runs
   the declared body with the parameters and the captures in scope. Reading the record is a
   memory access, so the trampoline declares the alloc effect the checker requires of a
   field-get; the effect set of the closure type itself is the declared one, so no caller
   is asked for alloc. OUTER-NAMES are the bindings of the enclosing function, so a body
   that reads one of them without listing it in the capture list is rejected with
   DRG-E3001."
  (let* ((*lower-locals* nil)
         (effects (lower-closure-trampoline-effects effects))
         (*lower-temp-index* 0)
         (*lower-loop-bindings* nil)
         ;; a trampoline is its own function boundary, so it owns one defer frame and
         ;; never registers a defer of the enclosing function (issue #179)
         (defer-frame (lower-defer-frame-new))
         (*lower-defer-frames* (list defer-frame))
         (env (append (mapcar (lambda (param) (cons (first param) (second param))) params)
                      captures))
         (*lower-closure-outer-names* outer-names)
         (loads '()))
    (dolist (capture captures)
      (push (cons (first capture) (cdr capture)) *lower-locals*)
      (push (lower-bind (first capture) (cdr capture)
                        (lower-form (list (lower-sym "field-get" node)
                                          (lower-sym *lower-closure-env-param* node)
                                          (lower-sym env-name node)
                                          (lower-sym (first capture) node))
                                    node)
                        node)
            loads))
    (let* ((instructions (append (nreverse loads)
                                 (lower-defer-insert (lower-tail body env)
                                                     defer-frame
                                                     '("return")))))
      (lower-form
       (list (lower-sym "ir-fn" node)
             (lower-sym fn-name node)
             (lower-form
              (cons (lower-sym "params" node)
                    (cons (lower-form (list (lower-sym *lower-closure-env-param* node)
                                            (lower-sym "i32" node))
                                      node)
                          (mapcar (lambda (param)
                                    (lower-form (list (lower-sym (first param) node)
                                                      (lower-sym (second param) node))
                                                node))
                                  params)))
              node)
             (lower-form (list (lower-sym "ret" node) (lower-sym ret node)) node)
             (lower-form (cons (lower-sym "effects" node)
                               (mapcar (lambda (tag) (lower-sym tag node)) effects))
                         node)
             (lower-form (cons (lower-sym "locals" node)
                               (mapcar (lambda (local)
                                         (lower-form (list (lower-sym (car local) node)
                                                           (lower-sym (cdr local) node))
                                                     node))
                                       (nreverse *lower-locals*)))
                         node)
             (lower-form (cons (lower-sym "body" node) instructions) node))
       node))))

(defun lower-closure-expr (node env)
  "Lower one surface closure form into the Core IR of its environment record.
   The value of the form is the i32 pointer of one freshly allocated environment record
   of docs/ABI.md section 6.7, carrying the table slot of the lifted trampoline at offset
   0 and every captured value at its own offset. Returns (values instructions atom type)
   where TYPE is the canonical closure type text."
  (let* ((kids (node-children node))
         (captures-node (second kids))
         (params-node (third kids))
         (arrow-node (fourth kids))
         (ret-node (fifth kids))
         (bang-node (sixth kids))
         (effects-node (seventh kids))
         (body-node (eighth kids)))
    (cond
      ((/= (length kids) 8)
       (lower-diag node
                   :expected "(closure (captures (name type) ...) ((p T) ...) -> R ! (effects) body)"
                   :found (format nil "~D parts" (length kids))
                   :message "A closure form takes a capture list, a parameter list, a return type, an effect set, and a body."
                   :repair-hint "write (closure (captures (k i32)) ((x i32)) -> i32 ! (alloc) (i32.add x k))"
                   :code "DRG-E3002")
       (values '() nil nil))
      ((not (equal "->" (node-symbol-name arrow-node)))
       (lower-diag node
                   :expected "the closure signature (captures ...) ((p T) ...) -> T ! (effects) body"
                   :found (lower-describe node)
                   :message "A closure signature requires -> before the return type."
                   :repair-hint "write (closure (captures (k i32)) ((x i32)) -> i32 ! (alloc) body)"
                   :code "DRG-E3002")
       (values '() nil nil))
      ((not (equal "!" (node-symbol-name bang-node)))
       (lower-diag node
                   :expected "the closure signature (captures ...) ((p T) ...) -> T ! (effects) body"
                   :found (lower-describe node)
                   :message "A closure signature requires ! before the effect set."
                   :repair-hint "write (closure (captures (k i32)) ((x i32)) -> i32 ! (alloc) body)"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (multiple-value-bind (captures captures-ok) (lower-closure-captures captures-node env)
         (let ((params (and (node-list-p params-node) (lower-parse-params params-node)))
               (ret (and ret-node (lower-type-name ret-node)))
               (effects (and (node-list-p effects-node)
                             (lower-parse-effect-set effects-node))))
           (cond
             ((not captures-ok) (values '() nil nil))
             ((null params-node)
              (lower-diag node
                          :expected "a closure parameter list of (name type) pairs"
                          :found (lower-describe node)
                          :message "A closure form requires a parameter list."
                          :repair-hint "write the parameters as ((x i32))"
                          :code "DRG-E3002")
              (values '() nil nil))
             ((and (null params) (node-children params-node)) (values '() nil nil))
             ((null ret-node)
              (lower-diag node
                          :expected "a return type"
                          :found (lower-describe node)
                          :message "A closure form requires a return type."
                          :repair-hint "write -> i32 after the parameter list"
                          :code "DRG-E3002")
              (values '() nil nil))
             ((null ret)
              (lower-diag ret-node
                          :expected "a v0.1 scalar return type"
                          :found (lower-describe ret-node)
                          :message "The return type of the closure is not a v0.1 scalar type."
                          :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64"
                          :code "DRG-E3003")
              (values '() nil nil))
             ((null effects-node)
              (lower-diag node
                          :expected "an effect set"
                          :found (lower-describe node)
                          :message "A closure form requires an effect set."
                          :repair-hint "write the effect set after the ! marker"
                          :code "DRG-E3002")
              (values '() nil nil))
             ((null effects) (values '() nil nil))
             ((null body-node)
              (lower-diag node
                          :expected "a body expression"
                          :found "no body"
                          :message "A closure form requires a body expression."
                          :repair-hint "write the body expression after the effect set"
                          :code "DRG-E3002")
              (values '() nil nil))
             (t (lower-closure-build node env params ret effects body-node captures)))))))))

(defun lower-closure-build (node env params ret effects body captures)
  "Lower the closure NODE of the parsed PARAMS, RET, EFFECTS, BODY, and CAPTURES."
  (let* ((clash (find-if (lambda (name)
                           (member name (lower-closure-body-params params) :test #'string=))
                         (mapcar #'car captures))))
    (cond
      ((not (null clash))
       (lower-diag node
                   :expected "a capture name distinct from the parameter names"
                   :found clash
                   :message (format nil "The name ~A is both a parameter and a capture of the closure."
                                    clash)
                   :repair-hint "rename the parameter or the capture"
                   :code "DRG-E3003")
       (values '() nil nil))
      (t
       (let* ((trampoline-effects (lower-closure-trampoline-effects effects))
              ;; the trampoline of the closure takes the environment pointer first, so the
              ;; function reference stored at offset 0 of the record has the signature of
              ;; the lifted function and not the one of the closure type.
              (slot-type (ir-fn-type-text (cons "i32" (mapcar #'second params)) ret
                                          trampoline-effects))
              (type (ir-closure-type-text (mapcar #'second params) ret effects))
              (fields (cons (cons *lower-closure-slot-field* slot-type) captures)))
         (multiple-value-bind (entries total align) (ir-struct-layout fields)
           (cond
             ((null total)
              (lower-diag node
                          :expected "capture types with a deterministic layout"
                          :found (mapcar #'cdr captures)
                          :message "A closure captures only values with a scalar carrier."
                          :repair-hint "capture bool, i32, u32, i64, u64, f32, or f64 values"
                          :code "DRG-E3003")
              (values '() nil nil))
             (t (lower-closure-site node env params ret effects body captures
                                    slot-type type fields entries total align)))))))))

(defun lower-closure-site (node env params ret effects body captures
                           slot-type type fields entries total align)
  "Build the creation site of one closure and record its trampoline and environment type."
  (let* ((index *lower-closure-index*)
         (fn-name (format nil "%clos-fn-~D" index))
         (env-name (format nil "%clos-env-~D" index)))
    (setf *lower-closure-index* (1+ index))
    (push (list env-name fields entries total align) *lower-closure-types*)
    (let* ((saved-locals *lower-locals*)
           (saved-temp *lower-temp-index*)
           (saved-loops *lower-loop-bindings*)
           (saved-outer *lower-closure-outer-names*)
           (trampoline (lower-closure-trampoline node fn-name env-name params ret effects
                                                 captures body (mapcar #'car env))))
      (setf *lower-locals* saved-locals
            *lower-temp-index* saved-temp
            *lower-loop-bindings* saved-loops
            *lower-closure-outer-names* saved-outer)
      (push trampoline *lower-closure-fns*)
      (let* ((slot-temp (lower-fresh-temp slot-type node))
             (slot-name (ast-node-value slot-temp))
             (closure-temp (lower-fresh-temp type node))
             (closure-name (ast-node-value closure-temp))
             (instructions
               (list (lower-bind slot-name slot-type
                                 (lower-form (list (lower-sym "fn-ref" node)
                                                   (lower-sym fn-name node))
                                             node)
                                 node))))
        ;; Every captured value becomes one operand of the closure-make instruction, in
        ;; the order the capture list declares them, so the record layout and the
        ;; operand order of the instruction agree by construction.
        (let ((atoms '())
              (ok t))
          (dolist (capture captures)
            (multiple-value-bind (value-instructions value-atoms)
                (lower-argument-atoms (list (lower-sym (first capture) node)) env)
              (setf instructions (append instructions value-instructions))
              (if (null (first value-atoms))
                  (setf ok nil)
                  (push (first value-atoms) atoms))))
          (when ok
            (let ((form (lower-form
                         (append (list (lower-sym "closure-make" node)
                                       (lower-sym env-name node)
                                       (lower-sym type node)
                                       (lower-sym slot-name node))
                                 (nreverse atoms))
                         node)))
              (setf instructions
                    (append instructions
                            (list (lower-bind closure-name type form node)))))))
        (values instructions closure-temp type)))))

(defun lower-closure-call-expr (node env)
  "Lower one surface (closure-call c arg ...) form into one Core IR call-indirect.
   The operand c must be a binding of closure type, so the call loads the function slot out
   of the environment record and passes the record pointer as the environment argument."
  (let* ((kids (node-children node))
         (callee-node (second kids))
         (args (cddr kids)))
    (cond
      ((null callee-node)
       (lower-diag node
                   :expected "(closure-call c arg ...)"
                   :found (lower-describe node)
                   :message "A closure-call requires a closure operand."
                   :repair-hint "write (closure-call c arg ...)"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (multiple-value-bind (callee-instructions callee callee-type)
           (lower-expr callee-node env)
         (multiple-value-bind (arg-instructions arg-atoms) (lower-argument-atoms args env)
           (progn
             (multiple-value-bind (params ret effects ok) (ir-closure-type-parts callee-type)
               (declare (ignore params effects))
               (cond
                 ((null callee) (values (append callee-instructions arg-instructions) nil nil))
                 ((not ok)
                  (lower-diag callee-node
                              :expected "a closure type such as (closure [i32] -> i32 ! (pure))"
                              :found (or callee-type "an unknown type")
                              :message "The target of closure-call is not of closure type."
                              :repair-hint "declare the operand with a (closure ...) type"
                              :code "DRG-E3003")
                  (values (append callee-instructions arg-instructions) nil nil))
                 ((some #'null arg-atoms)
                  (values (append callee-instructions arg-instructions) nil nil))
                 (t
                  (let ((call (lower-form (cons (lower-sym "call-indirect" node)
                                                (cons callee arg-atoms))
                                          node)))
                    (if (equal ret "unit")
                        (values (append callee-instructions arg-instructions (list call))
                                (lower-unit node) "unit")
                        (let ((temp (lower-fresh-temp ret node)))
                          (values (append callee-instructions arg-instructions
                                          (list (lower-bind (ast-node-value temp) ret call node)))
                                  temp
                                  ret))))))))))))))

(defun lower-callback-ref-expr (node env)
  "Lower a surface (callback-ref cb-name fn-name) expression into ANF."
  (declare (ignore env))
  (let* ((kids (node-children node))
         (cb-node (second kids))
         (fn-node (third kids))
         (cb-name (node-symbol-name cb-node))
         (fn-name (node-symbol-name fn-node)))
    (cond
      ((/= (length kids) 3)
       (lower-diag node
                   :expected "(callback-ref cb-name fn-name)"
                   :found (lower-describe node)
                   :message "A callback-ref takes a callback declaration name and a top-level function name."
                   :repair-hint "write (callback-ref cb-name fn-name)"
                   :code "DRG-E3002")
       (values '() nil nil))
      ((or (null cb-name) (null fn-name))
       (lower-diag node
                   :expected "two symbol names"
                   :found (lower-describe node)
                   :message "A callback-ref requires symbol names for the callback and target function."
                   :repair-hint "write (callback-ref cb-name fn-name)"
                   :code "DRG-E3003")
       (values '() nil nil))
      ((null (assoc cb-name *lower-callback-table* :test #'string=))
       (lower-diag cb-node
                   :expected "a declared callback name"
                   :found cb-name
                   :message (format nil "Callback ~A is not declared in this module." cb-name)
                   :repair-hint "declare the callback with (def-callback ...)"
                   :code "DRG-E3003")
       (values '() nil nil))
      (t
       (let* ((type (format nil "(callback ~A)" cb-name))
              (temp (lower-fresh-temp type node))
              (instr (lower-form (list (lower-sym "callback-ref" node)
                                       (lower-sym cb-name cb-node)
                                       (lower-sym fn-name fn-node))
                                 node)))
         (values (list (lower-bind (ast-node-value temp) type instr node))
                 temp
                 type))))))

(defun lower-call-args-for-extern (args param-types env)
  "Lower arguments for an extern call. When a parameter expects (callback cb-name) and
   the surface argument is a bare top-level function symbol (not shadowed in ENV and not
   an extern), lower it directly to (callback-ref cb-name fn-name) with no closure capture."
  (let ((instructions '())
        (atoms '()))
    (loop for arg in args
          for expected in (append param-types (make-list (max 0 (- (length args) (length param-types)))))
          do (let* ((cb-name (and expected (ir-callback-type-name expected)))
                    (sym (and cb-name (node-symbol-name arg)))
                    (shadowed (and sym (assoc sym env :test #'string=)))
                    (sig (and sym (not shadowed) (cdr (assoc sym *lower-fn-table* :test #'string=)))))
               (cond
                 ((and cb-name sym sig (not (eq (fifth sig) :extern)))
                  (let* ((type expected)
                         (temp (lower-fresh-temp type arg))
                         (instr (lower-form (list (lower-sym "callback-ref" arg)
                                                  (lower-sym cb-name arg)
                                                  (lower-sym sym arg))
                                            arg)))
                    (setf instructions (append instructions
                                               (list (lower-bind (ast-node-value temp) type instr arg))))
                    (push temp atoms)))
                 (t
                  (multiple-value-bind (arg-ins atom) (lower-expr arg env expected)
                    (setf instructions (append instructions arg-ins))
                    (push atom atoms))))))
    (values instructions (nreverse atoms))))

(defun lower-record-dyn-trait-used (trait-name)
  "Record TRAIT-NAME in *lower-dyn-traits-used* when dyn elaboration is active."
  (when (and trait-name (traits-context-has-dyn-p *lower-traits-context*))
    (unless (member trait-name *lower-dyn-traits-used* :test #'string=)
      (push trait-name *lower-dyn-traits-used*))))

(defun lower-dyn-aggregate-type-p (name)
  "True when NAME is a declared struct, array, or enum in the current module."
  (and (stringp name)
       (or (not (null (assoc name *lower-struct-table* :test #'string=)))
           (not (null (assoc name *lower-array-table* :test #'string=)))
           (not (null (assoc name *lower-enum-table* :test #'string=))))))

(defun lower-dyn-binding-type (type-node)
  "Return (values core-ir-type surface-type) for a parameter or let binding type node.
   In dyn modules, declared struct/enum/array names map to Core IR i32 while keeping
   their concrete surface type name for to-dyn lookup."
  (let ((core (lower-type-name type-node)))
    (if core
        (values core core)
        (let ((sym (node-symbol-name type-node)))
          (if (and (traits-context-has-dyn-p *lower-traits-context*)
                   sym
                   (lower-dyn-aggregate-type-p sym))
              (values "i32" sym)
              (values nil nil))))))

(defun lower-dyn-type-size-align (type-name)
  "Return (values size align kind) for concrete TYPE-NAME, where KIND is
   :scalar, :struct, :array, :enum, or nil."
  (cond
    ((assoc type-name *lower-struct-table* :test #'string=)
     (let ((fields (cdr (assoc type-name *lower-struct-table* :test #'string=))))
       (multiple-value-bind (entries total align) (ir-struct-layout fields)
         (declare (ignore entries))
         (values total align :struct))))
    ((assoc type-name *lower-array-table* :test #'string=)
     (let ((spec (cdr (assoc type-name *lower-array-table* :test #'string=))))
       (multiple-value-bind (stride align total) (ir-array-layout (car spec) (cdr spec))
         (declare (ignore stride))
         (values total align :array))))
    ((assoc type-name *lower-enum-table* :test #'string=)
     (let ((variants (cdr (assoc type-name *lower-enum-table* :test #'string=))))
       (multiple-value-bind (entries poffset total align) (ir-enum-layout variants)
         (declare (ignore entries poffset))
         (values total align :enum))))
    (t
     (multiple-value-bind (size align) (ir-scalar-size-align type-name)
       (if size
           (values size align :scalar)
           (values nil nil nil))))))

(defun lower-ensure-dyn-box-type (scalar-type node)
  "Ensure a single-field struct %dyn-box-<SCALAR-TYPE> exists in *lower-dyn-box-types*
   and return its name. Using stack-field-get/set lets pure dyn wrappers read the boxed
   value without requiring the alloc effect."
  (let* ((box-name (format nil "%dyn-box-~A" scalar-type))
         (existing (assoc box-name *lower-dyn-box-types* :test #'string=)))
    (declare (ignore node))
    (if existing
        box-name
        (let ((fields (list (cons "val" scalar-type))))
          (multiple-value-bind (entries total align) (ir-struct-layout fields)
            (when total
              (push (cons box-name (list box-name fields entries total align))
                    *lower-dyn-box-types*)
              box-name))))))

(defun lower-dyn-build-wrapper (trait-def impl-rec type-name kind node)
  "Generate wrapper ir-fn nodes for every method of TRAIT-DEF implemented by IMPL-REC
   for concrete TYPE-NAME, registering them in *lower-dyn-wrappers* (idempotent).
   Returns the ordered list of wrapper names matching method declaration order."
  (let* ((tname (traits-trait-def-name trait-def))
         (tp (first (traits-trait-def-type-params trait-def)))
         (prefix (traits-impl-record-mangled-prefix impl-rec))
         (wrapper-names '()))
    (dolist (sig (traits-trait-def-methods trait-def))
      (let* ((mname (traits-method-sig-name sig))
             (wname (format nil "dyn__~A__~A__~A" tname type-name mname))
             (impl-fn (concatenate 'string prefix mname))
             (raw-params (rest (traits-method-sig-params sig)))
             (params (mapcar (lambda (p)
                               (list (first p)
                                     (if (string= (second p) tp)
                                         (if (eq kind :scalar) type-name "i32")
                                         (second p))))
                             raw-params))
             (ret (traits-method-sig-return-type sig))
             (effects (traits-method-sig-effects sig)))
        (push wname wrapper-names)
        (unless (assoc wname *lower-dyn-wrappers* :test #'string=)
          (let* ((data-param (lower-sym "%data_ptr" node))
                 (locals '())
                 (body-insts '())
                 (recv-atom nil))
            (cond
              ((eq kind :scalar)
               (let ((box-name (lower-ensure-dyn-box-type type-name node))
                     (self-sym (lower-sym "%self" node)))
                 (push (cons "%self" type-name) locals)
                 (push (lower-bind "%self" type-name
                                   (lower-form (list (lower-sym "stack-field-get" node)
                                                     data-param
                                                     (lower-sym box-name node)
                                                     (lower-sym "val" node))
                                               node)
                                   node)
                       body-insts)
                 (setf recv-atom self-sym)))
              (t
               (setf recv-atom data-param)))
            (let ((call-form (lower-form
                              (append (list (lower-sym "call" node)
                                            (lower-sym impl-fn node)
                                            recv-atom)
                                      (mapcar (lambda (p) (lower-sym (first p) node))
                                              params))
                              node)))
              (if (string= ret "unit")
                  (progn
                    (push call-form body-insts)
                    (push (lower-return-form (lower-unit node) node) body-insts))
                  (progn
                    (push (cons "%res" ret) locals)
                    (push (lower-bind "%res" ret call-form node) body-insts)
                    (push (lower-return-form (lower-sym "%res" node) node) body-insts))))
            (let ((fn-node
                    (lower-form
                     (list (lower-sym "ir-fn" node)
                           (lower-sym wname node)
                           (lower-form
                            (cons (lower-sym "params" node)
                                  (cons (lower-form (list (lower-sym "%data_ptr" node)
                                                          (lower-sym "i32" node))
                                                    node)
                                        (mapcar (lambda (p)
                                                  (lower-form (list (lower-sym (first p) node)
                                                                    (lower-sym (second p) node))
                                                              node))
                                                params)))
                            node)
                           (lower-form (list (lower-sym "ret" node) (lower-sym ret node)) node)
                           (lower-form (cons (lower-sym "effects" node)
                                             (mapcar (lambda (e) (lower-sym e node)) effects))
                                       node)
                           (lower-form (cons (lower-sym "locals" node)
                                             (mapcar (lambda (loc)
                                                       (lower-form (list (lower-sym (car loc) node)
                                                                         (lower-sym (cdr loc) node))
                                                                   node))
                                                     (nreverse locals)))
                                       node)
                           (lower-form (cons (lower-sym "body" node) (nreverse body-insts)) node))
                     node)))
              (push (cons wname fn-node) *lower-dyn-wrappers*))))))
    (nreverse wrapper-names)))

(defun lower-to-dyn-expr (node env)
  "Lower surface (to-dyn (dyn T) expr) into allocate + copy + vtable-ref + dyn-make."
  (let* ((kids (node-children node))
         (target-node (second kids))
         (expr-node (third kids)))
    (cond
      ((/= (length kids) 3)
       (lower-diag node
                   :expected "(to-dyn (dyn Trait) expr)"
                   :found (format nil "~D operands" (1- (length kids)))
                   :message "A to-dyn coercion takes exactly two operands."
                   :repair-hint "write (to-dyn (dyn Trait) expr)"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (let ((dyn-type (lower-type-name target-node)))
         (multiple-value-bind (tname dyn-ok) (ir-dyn-type-parts dyn-type)
           (if (not dyn-ok)
               (progn
                 (lower-diag target-node
                             :expected "(dyn Trait)"
                             :found (lower-describe target-node)
                             :message "The target type of to-dyn must be (dyn Trait)."
                             :repair-hint "write (to-dyn (dyn Trait) expr)"
                             :code "DRG-E3003")
                 (values '() nil nil))
               (let ((trait-def (traits-context-lookup-trait *lower-traits-context* tname)))
                 (when (null trait-def)
                   (lower-diag target-node
                               :expected "a declared object-safe trait"
                               :found tname
                               :message (format nil "Unknown trait ~A in to-dyn." tname)
                               :repair-hint "declare the trait with def-trait"
                               :code "DRG-E3003")
                   (return-from lower-to-dyn-expr (values '() nil nil)))
                 (lower-record-dyn-trait-used tname)
                 (multiple-value-bind (expr-insts expr-atom expr-type)
                     (lower-expr expr-node env)
                   (let* ((sym-name (and (ast-node-p expr-node)
                                         (eq (ast-node-kind expr-node) :symbol)
                                         (node-symbol-name expr-node)))
                          (surface-type (or (and sym-name
                                                 (cdr (assoc sym-name *lower-dyn-var-types*
                                                             :test #'string=)))
                                            expr-type)))
                     (cond
                       ((null expr-atom) (values expr-insts nil nil))
                       ((ir-dyn-type-p surface-type)
                        (lower-diag expr-node
                                    :expected "a concrete implementing type"
                                    :found surface-type
                                    :message (format nil "Cannot coerce trait object ~A into ~A; object-to-object coercion is disallowed."
                                                     surface-type dyn-type)
                                    :repair-hint "coerce from the original concrete value"
                                    :code "DRG-E3003")
                        (values expr-insts nil nil))
                       ((and *lower-current-fn-effects*
                             (not (member "alloc" *lower-current-fn-effects* :test #'string=)))
                        (lower-diag node
                                    :expected "effect alloc"
                                    :found *lower-current-fn-effects*
                                    :message "A to-dyn coercion allocates a value copy and descriptor, so the enclosing function must declare the alloc effect."
                                    :repair-hint "add alloc to the enclosing function's effect set"
                                    :code "DRG-E3004")
                        (values expr-insts nil nil))
                       (t
                        (let ((impl-rec (traits-context-lookup-impl
                                         *lower-traits-context* trait-def surface-type)))
                          (if (null impl-rec)
                              (progn
                                (lower-diag expr-node
                                            :expected (format nil "a type implementing trait ~A" tname)
                                            :found (or surface-type "an unknown type")
                                            :message (format nil "Type ~A does not implement trait ~A."
                                                             (or surface-type "?") tname)
                                            :repair-hint (format nil "add (def-impl ~A ~A ...)"
                                                                 tname (or surface-type "T"))
                                            :code "DRG-E3003")
                                (values expr-insts nil nil))
                              (multiple-value-bind (size align kind)
                                  (lower-dyn-type-size-align surface-type)
                                (if (null size)
                                    (progn
                                      (lower-diag expr-node
                                                  :expected "a concrete scalar, struct, array, or enum type"
                                                  :found surface-type
                                                  :message (format nil "Type ~A has no deterministic memory layout for to-dyn."
                                                                   surface-type)
                                                  :repair-hint "use a scalar, struct, array, or enum type"
                                                  :code "DRG-E3003")
                                      (values expr-insts nil nil))
                                    (let* ((vtable-name (format nil "vtable__~A__~A" tname surface-type))
                                           (wrapper-names (lower-dyn-build-wrapper
                                                           trait-def impl-rec surface-type kind node)))
                                      (unless (assoc vtable-name *lower-dyn-vtables* :test #'string=)
                                        (push (list vtable-name tname surface-type size align wrapper-names)
                                              *lower-dyn-vtables*))
                                      (let* ((data-temp (lower-fresh-temp "i32" node))
                                             (data-name (ast-node-value data-temp))
                                             (vt-temp (lower-fresh-temp "i32" node))
                                             (vt-name (ast-node-value vt-temp))
                                             (obj-temp (lower-fresh-temp dyn-type node))
                                             (obj-name (ast-node-value obj-temp))
                                             (copy-insts
                                               (cond
                                                 ((eq kind :scalar)
                                                  (let ((box-name (lower-ensure-dyn-box-type
                                                                   surface-type node)))
                                                    (list (lower-form
                                                           (list (lower-sym "stack-field-set" node)
                                                                 (lower-sym data-name node)
                                                                 (lower-sym box-name node)
                                                                 (lower-sym "val" node)
                                                                 expr-atom)
                                                           node))))
                                                 ((member kind '(:struct :array))
                                                  (list (lower-form
                                                         (list (lower-sym "stack-copy" node)
                                                               (lower-sym data-name node)
                                                               expr-atom
                                                               (lower-sym surface-type node))
                                                         node)))
                                                 (t
                                                  ;; Enum copy in 4-byte i32 words (enum sizes are multiples of 4).
                                                  (let ((words '()))
                                                    (loop for off from 0 below size by 4
                                                          for src-ptr = (lower-fresh-temp "i32" node)
                                                          for dst-ptr = (lower-fresh-temp "i32" node)
                                                          for wtemp = (lower-fresh-temp "i32" node)
                                                          do (push (lower-bind (ast-node-value src-ptr) "i32"
                                                                               (lower-form (list (lower-sym "i32.add" node)
                                                                                                 expr-atom
                                                                                                 (make-ast-node :int (list :value off :type "i32")
                                                                                                                (ast-node-span node)))
                                                                                           node)
                                                                               node)
                                                                   words)
                                                             (push (lower-bind (ast-node-value dst-ptr) "i32"
                                                                               (lower-form (list (lower-sym "i32.add" node)
                                                                                                 (lower-sym data-name node)
                                                                                                 (make-ast-node :int (list :value off :type "i32")
                                                                                                                (ast-node-span node)))
                                                                                           node)
                                                                               node)
                                                                   words)
                                                             (push (lower-bind (ast-node-value wtemp) "i32"
                                                                               (lower-form (list (lower-sym "mem-load-i32" node)
                                                                                                 (lower-sym (ast-node-value src-ptr) node))
                                                                                           node)
                                                                               node)
                                                                   words)
                                                             (push (lower-form (list (lower-sym "mem-store-i32" node)
                                                                                     (lower-sym (ast-node-value dst-ptr) node)
                                                                                     (lower-sym (ast-node-value wtemp) node))
                                                                               node)
                                                                   words))
                                                    (nreverse words)))))
                                             (alloc-inst
                                               (lower-bind data-name "i32"
                                                           (lower-form (list (lower-sym "alloc-bytes" node)
                                                                             (make-ast-node :int (list :value size :type "i32")
                                                                                            (ast-node-span node)))
                                                                       node)
                                                           node))
                                             (vt-inst
                                               (lower-bind vt-name "i32"
                                                           (lower-form (list (lower-sym "vtable-ref" node)
                                                                             (lower-sym vtable-name node))
                                                                       node)
                                                           node))
                                             (make-inst
                                               (lower-bind obj-name dyn-type
                                                           (lower-form (list (lower-sym "dyn-make" node)
                                                                             (lower-sym dyn-type node)
                                                                             (lower-sym data-name node)
                                                                             (lower-sym vt-name node))
                                                                       node)
                                                           node)))
                                        (values (append expr-insts
                                                        (list alloc-inst)
                                                        copy-insts
                                                        (list vt-inst make-inst))
                                                obj-temp
                                                dyn-type)))))))))))))))))))

(defun lower-dyn-call-expr (node env)
  "Lower surface (dyn-call Trait method obj arg ...) into Core IR (dyn-call ...)."
  (let* ((kids (node-children node))
         (trait-node (second kids))
         (method-node (third kids))
         (obj-node (fourth kids))
         (args (cddddr kids))
         (tname (node-symbol-name trait-node))
         (mname (node-symbol-name method-node)))
    (cond
      ((< (length kids) 4)
       (lower-diag node
                   :expected "(dyn-call Trait method obj arg ...)"
                   :found (format nil "~D operands" (1- (length kids)))
                   :message "A dyn-call requires a trait name, method name, and object operand."
                   :repair-hint "write (dyn-call Trait method obj arg ...)"
                   :code "DRG-E3002")
       (values '() nil nil))
      (t
       (let* ((trait-def (and tname (traits-context-lookup-trait *lower-traits-context* tname)))
              (sig (and trait-def mname (traits-find-sig trait-def mname))))
         (cond
           ((null trait-def)
            (lower-diag trait-node
                        :expected "a declared object-safe trait"
                        :found (or tname (lower-describe trait-node))
                        :message (format nil "Unknown trait ~A in dyn-call." (or tname "?"))
                        :repair-hint "declare the trait with def-trait"
                        :code "DRG-E3003")
            (values '() nil nil))
           ((null sig)
            (lower-diag method-node
                        :expected (format nil "a method declared by trait ~A" tname)
                        :found (or mname (lower-describe method-node))
                        :message (format nil "Trait ~A has no method ~A." tname (or mname "?"))
                        :repair-hint "name a method declared by the trait"
                        :code "DRG-E3003")
            (values '() nil nil))
           (t
            (lower-record-dyn-trait-used tname)
            (multiple-value-bind (obj-insts obj-atom obj-type) (lower-expr obj-node env)
              (multiple-value-bind (arg-insts arg-atoms) (lower-argument-atoms args env)
                (let ((expected-obj (ir-dyn-type-text tname))
                      (ret (traits-method-sig-return-type sig)))
                  (cond
                    ((null obj-atom) (values (append obj-insts arg-insts) nil nil))
                    ((not (equal obj-type expected-obj))
                     (lower-diag obj-node
                                 :expected expected-obj
                                 :found (or obj-type "an unknown type")
                                 :message (format nil "dyn-call receiver for trait ~A has type ~A, expected ~A."
                                                  tname (or obj-type "?") expected-obj)
                                 :repair-hint (format nil "pass a value of type ~A" expected-obj)
                                 :code "DRG-E3003")
                     (values (append obj-insts arg-insts) nil nil))
                    ((some #'null arg-atoms) (values (append obj-insts arg-insts) nil nil))
                    (t
                     (let ((call (lower-form
                                  (append (list (lower-sym "dyn-call" node)
                                                (lower-sym tname node)
                                                (lower-sym mname node)
                                                obj-atom)
                                          arg-atoms)
                                  node)))
                       (if (string= ret "unit")
                           (values (append obj-insts arg-insts (list call))
                                   (lower-unit node) "unit")
                           (let ((temp (lower-fresh-temp ret node)))
                             (values (append obj-insts arg-insts
                                             (list (lower-bind (ast-node-value temp) ret call node)))
                                     temp
                                     ret))))))))))))))))

(defun lower-dyn-traits-member (node)
  "Build the Core IR (traits ...) member from *lower-dyn-traits-used*, sorted by trait name."
  (let ((names (sort (copy-list *lower-dyn-traits-used*) #'string<))
        (entries '()))
    (dolist (tname names)
      (let ((tdef (traits-context-lookup-trait *lower-traits-context* tname)))
        (when tdef
          (let ((tp (first (traits-trait-def-type-params tdef)))
                (method-forms '()))
            (dolist (sig (traits-trait-def-methods tdef))
              (let ((mname (traits-method-sig-name sig))
                    (params (mapcar (lambda (p)
                                      (if (and tp (string= (second p) tp)) "i32" (second p)))
                                    (rest (traits-method-sig-params sig))))
                    (ret (traits-method-sig-return-type sig))
                    (effects (traits-method-sig-effects sig)))
                (push (lower-form
                       (list (lower-sym "method" node)
                             (lower-sym mname node)
                             (lower-form (cons (lower-sym "params" node)
                                               (mapcar (lambda (pt) (lower-sym pt node)) params))
                                         node)
                             (lower-form (list (lower-sym "ret" node) (lower-sym ret node)) node)
                             (lower-form (cons (lower-sym "effects" node)
                                               (mapcar (lambda (e) (lower-sym e node)) effects))
                                         node))
                       node)
                      method-forms)))
            (push (lower-form (append (list (lower-sym "trait" node) (lower-sym tname node))
                                      (nreverse method-forms))
                              node)
                  entries)))))
    (lower-form (cons (lower-sym "traits" node) (nreverse entries)) node)))

(defun lower-dyn-vtables-member (node)
  "Build the Core IR (vtables ...) member from *lower-dyn-vtables*, sorted by vtable name."
  (let ((sorted (sort (copy-list *lower-dyn-vtables*) #'string< :key #'first))
        (entries '()))
    (dolist (vt sorted)
      (destructuring-bind (vname tname sname size align wrappers) vt
        (push (lower-form
               (list (lower-sym "vtable" node)
                     (lower-sym vname node)
                     (lower-form (list (lower-sym "trait" node) (lower-sym tname node)) node)
                     (lower-form (list (lower-sym "type" node) (lower-sym sname node)) node)
                     (lower-form (list (lower-sym "size" node)
                                       (make-ast-node :int (list :value size :type "i32")
                                                      (ast-node-span node)))
                                 node)
                     (lower-form (list (lower-sym "align" node)
                                       (make-ast-node :int (list :value align :type "i32")
                                                      (ast-node-span node)))
                                 node)
                     (lower-form (cons (lower-sym "wrappers" node)
                                       (mapcar (lambda (w) (lower-sym w node)) wrappers))
                                 node))
               node)
              entries)))
    (lower-form (cons (lower-sym "vtables" node) (nreverse entries)) node)))

(defun lower-dyn-wrapper-nodes ()
  "Return generated wrapper ir-fn nodes sorted lexicographically by wrapper name."
  (mapcar #'cdr (sort (copy-list *lower-dyn-wrappers*) #'string< :key #'car)))

(defun lower-call (node env)
  "Lower a surface call (name arg ...) into ANF."
  (let* ((kids (node-children node))
         (name-node (first kids))
         (name (node-symbol-name name-node))
         (args (rest kids))
         (binding (and name (assoc name env :test #'string=))))
    (when (and binding (nth-value 3 (ir-fn-type-parts (cdr binding))))
      (return-from lower-call (lower-indirect-call node name (cdr binding) env)))
    (let* ((signature (cdr (assoc name *lower-fn-table* :test #'string=)))
           (status (fifth signature))
           (extern-p (eq status :extern))
           (param-types (and signature (mapcar #'second (first signature)))))
      (multiple-value-bind (instructions atoms)
          (if extern-p
              (lower-call-args-for-extern args param-types env)
              (lower-argument-atoms args env))
        (let* ((ret (second signature))
               (target (fourth signature))
               (target-node (if target (lower-sym target name-node) name-node))
               (call (lower-form (cons (lower-sym "call" node) (cons target-node atoms)) node)))
          (when (and signature (member "unsafe" (third signature) :test #'string=))
            (setf *lower-unsafe-used-p* t))
          (cond
            ((null signature)
             (if (lower-implicit-capture-p name)
                 (lower-diag name-node
                             :expected "a capture declared by this closure"
                             :found name
                             :message (format nil "The closure body calls ~A, which is not listed in its captures." name)
                             :repair-hint (format nil "add ~A to the (captures ...) list of the closure" name)
                             :code "DRG-E3001")
                 (lower-diag name-node
                             :expected "a function declared by def-fn in this module"
                             :found name
                             :message (format nil "Call target ~A is not a surface function of this module."
                                              name)
                             :repair-hint "declare the callee with def-fn in the same module"))
             (values instructions nil nil))
            ((eq status :unexported)
             (lower-link-diag name-node "DRG-E6003"
                              :expected (format nil "a function exported by module ~A"
                                                (sixth signature))
                              :found name
                              :message (format nil "The function ~A is declared by module ~A but not exported."
                                               name (sixth signature))
                              :repair-hint (format nil "export ~A in module ~A or call an exported function"
                                                   name (sixth signature)))
             (values instructions nil nil))
            ((eq status :ambiguous)
             (lower-link-diag name-node "DRG-E6004"
                              :expected "an unambiguous imported function"
                              :found name
                              :message (format nil "The imported name ~A matches exports of several imported modules."
                                               name)
                              :repair-hint (format nil "qualify the call as module/~A" name))
             (values instructions nil nil))
            ((some #'null atoms) (values instructions nil nil))
            ((equal ret "unit")
             (values (append instructions (list call)) (lower-unit node) "unit"))
            (t
             (let ((temp (lower-fresh-temp ret node)))
               (values (append instructions
                               (list (lower-bind (ast-node-value temp) ret call node)))
                       temp
                       ret)))))))))

(defun lower-let-clause (clause env)
  "Lower one surface let clause (name type expr).
   Returns (values instructions name type atom surface-type), with name nil when the clause was
   rejected and a diagnostic recorded."
  (let* ((parts (node-children clause))
         (name (node-symbol-name (first parts)))
         (type-node (second parts))
         (value-node (cond ((= (length parts) 3) (third parts))
                           ((= (length parts) 2) (second parts))
                           (t nil))))
    (multiple-value-bind (type-name surface-type)
        (if (= (length parts) 3)
            (lower-dyn-binding-type type-node)
            (values nil nil))
      (cond
        ((null name)
         (lower-diag clause
                     :expected "a binding (name type expr)"
                     :found (lower-describe clause)
                     :message "A let binding must start with a name symbol."
                     :repair-hint "write each binding as (name type expr)")
         nil)
        ((null value-node)
         (lower-diag clause
                     :expected "a binding (name type expr)"
                     :found (lower-describe clause)
                     :message "A let binding requires a value expression."
                     :repair-hint "write each binding as (name type expr)")
         nil)
        (t
         (multiple-value-bind (value-instructions atom type)
             (lower-expr value-node env type-name)
           (let ((declared (or type-name type)))
             (if (or (null declared) (null atom))
                 (progn
                   (unless (null atom)
                     (lower-diag clause
                                 :expected "a binding with a v0.1 scalar type"
                                 :found (lower-describe (second parts))
                                 :message "The type of this let binding cannot be determined."
                                 :repair-hint "annotate the binding with a scalar type such as i32"))
                   nil)
                 (values value-instructions name declared atom surface-type)))))))))

(defun lower-let (node env wanted)
  "Lower (let [(x T e) ...] body) into sequential Core IR bindings plus the body."
  (let* ((kids (node-children node))
         (bindings-node (second kids))
         (body (cddr kids)))
    (if (or (null bindings-node) (not (node-list-p bindings-node)))
        (progn
          (lower-diag node
                      :expected "(let [(name type expr) ...] body)"
                      :found (lower-describe bindings-node)
                      :message "A surface let requires a binding list."
                      :repair-hint "write (let [(x i32 1i32)] body)")
          (values '() nil nil))
        (let ((instructions '())
              (current env)
              (*lower-dyn-var-types* *lower-dyn-var-types*)
              (*lower-owner-depths* *lower-owner-depths*)
              (scope-id (when *lower-ownership-used-p*
                          (incf *lower-scope-index*)))
              (decl-depth (length *lower-defer-frames*)))
          (dolist (clause (node-children bindings-node))
            (multiple-value-bind (value-instructions name type atom surface-type)
                (lower-let-clause clause current)
              (when name
                (setf instructions
                      (append instructions
                              value-instructions
                              (list (lower-bind name type atom clause))))
                (push (cons name type) *lower-locals*)
                (when (and surface-type (not (string= surface-type type)))
                  (push (cons name surface-type) *lower-dyn-var-types*))
                (when *lower-ownership-used-p*
                  (push (cons name (cons type decl-depth)) *lower-owner-depths*))
                (setf current (cons (cons name type) current)))))
          (cond
            ((null body)
             (lower-diag node
                         :expected "a let body expression"
                         :found "no body"
                         :message "A surface let requires a body expression."
                         :repair-hint "write (let [(x i32 1i32)] x)")
             (values instructions nil nil))
            (t
             ;; the body of a let is its own lexical scope, so the deferred expressions its
             ;; bindings registered in the enclosing scope are not part of it (issue #179)
             (multiple-value-bind (body-instructions atom type)
                 (lower-scoped-expr (first body) current wanted)
               (if scope-id
                   (values (append (list (lower-scope-marker "scope-enter" scope-id node))
                                   instructions
                                   body-instructions
                                   (list (lower-scope-marker "scope-exit" scope-id node atom)))
                           atom type)
                   (values (append instructions body-instructions) atom type)))))))))

(defun lower-if (node env wanted)
  "Lower a two armed (if cond then else) into one temporary assigned by a Core IR if."
  (let ((kids (node-children node)))
    (if (or (null (second kids)) (null (third kids)) (null (fourth kids)))
        (progn
          (lower-diag node
                      :expected "(if cond then else)"
                      :found (lower-describe node)
                      :message "A surface if requires a condition, a then arm, and an else arm."
                      :repair-hint "write (if cond then-expr else-expr)")
          (values '() nil nil))
        (multiple-value-bind (condition-instructions condition-atom)
            (lower-expr (second kids) env)
          (multiple-value-bind (then-instructions then-atom then-type)
              (lower-scoped-expr (third kids) env wanted)
            (multiple-value-bind (else-instructions else-atom else-type)
                (lower-scoped-expr (fourth kids) env wanted)
              (let ((type (or then-type else-type wanted)))
                (if (or (null type) (null condition-atom)
                        (null then-atom) (null else-atom))
                    (values condition-instructions nil nil)
                    (let* ((temp (lower-fresh-temp type node))
                           (name (ast-node-value temp))
                           (if-node
                             (lower-form
                              (list (lower-sym "if" node)
                                    condition-atom
                                    (lower-form
                                     (append (list (lower-sym "then" node))
                                             then-instructions
                                             (list (lower-bind name type then-atom node)))
                                     node)
                                    (lower-form
                                     (append (list (lower-sym "else" node))
                                             else-instructions
                                             (list (lower-bind name type else-atom node)))
                                     node))
                              node)))
                      (values (append condition-instructions (list if-node)) temp type))))))))))

(defun lower-if-form-p (node)
  "True when node is a surface (if ...) form."
  (and (node-list-p node)
       (equal "if" (node-symbol-name (first (node-children node))))))

(defun lower-loop-form-p (node)
  "True when node is a surface (loop ...) form."
  (and (node-list-p node)
       (equal "loop" (node-symbol-name (first (node-children node))))))

(defun lower-recur-form-p (node)
  "True when node is a surface (recur ...) form."
  (and (node-list-p node)
       (equal "recur" (node-symbol-name (first (node-children node))))))

(defun lower-loop-local-name (name env)
  "A local slot name for the loop variable name that cannot collide with a parameter, an
   earlier local, or an earlier loop variable of the same function."
  (let ((base (or name "v")))
    (if (and name
             (null (assoc name env :test #'string=))
             (null (assoc name *lower-locals* :test #'string=)))
        base
        (loop for index from 0
              for candidate = (format nil "~A%loop~D" base index)
              unless (or (assoc candidate env :test #'string=)
                         (assoc candidate *lower-locals* :test #'string=))
                return candidate))))

(defun lower-loop-clause (clause env)
  "Lower one surface loop binding (name type init).
   Returns (values instructions name type atom), with name nil when the binding was
   rejected and a diagnostic recorded."
  (let* ((parts (node-children clause))
         (name (node-symbol-name (first parts)))
         (declared (lower-type-name (second parts)))
         (value-node (and (= (length parts) 3) (third parts))))
    (cond
      ((null name)
       (lower-diag clause
                   :expected "a loop binding (name type init)"
                   :found (lower-describe clause)
                   :message "A loop binding must start with a name symbol."
                   :repair-hint "write each loop binding as (name type init)")
       nil)
      ((null value-node)
       (lower-diag clause
                   :expected "a loop binding (name type init)"
                   :found (lower-describe clause)
                   :message "A loop binding requires a type and an initializer."
                   :repair-hint "write each loop binding as (name type init)")
       nil)
      (t
       (multiple-value-bind (value-instructions atom type)
           (lower-expr value-node env declared)
         (let ((type-name (or declared type)))
           (if (or (null type-name) (null atom))
               (progn
                 (when (null type-name)
                   (lower-diag clause
                               :expected "a loop binding with a v0.1 scalar type"
                               :found (lower-describe (second parts))
                               :message "The type of this loop binding cannot be determined."
                               :repair-hint "annotate the binding with a scalar type such as i32"))
                 nil)
               (values value-instructions name type-name atom))))))))

(defun lower-loop-header-node (bindings source)
  "The Core IR loop header node holding the lowered BINDINGS of one loop."
  (lower-form
   (mapcar (lambda (binding)
             (lower-form (list (lower-sym (first binding) source)
                               (lower-sym (second binding) source)
                               (third binding))
                         source))
           bindings)
   source))

(defun lower-tail-loop (node env)
  "Lower one surface (loop [(name type init) ...] body) in tail position.
   The initializers are flattened left to right into temporaries, the loop variables
   become declared locals of the function, and the body is lowered in tail position so
   its (recur ...) forms target this loop header. Leading (invariant ...) clauses of the
   loop body are lowered to checks at the loop header in :check mode and dropped in
   :strip mode."
  (let* ((kids (node-children node))
         (bindings-node (second kids))
         (body-forms (cddr kids)))
    (multiple-value-bind (invariants others forms-ok)
        (lower-collect-contract-forms body-forms '("invariant"))
      (let ((body others))
        (cond
          ((or (null bindings-node) (not (node-list-p bindings-node)))
           (lower-diag node
                       :expected "(loop [(name type init) ...] body)"
                       :found (lower-describe bindings-node)
                       :message "A surface loop requires a binding list."
                       :repair-hint "write (loop [(i i32 0i32)] body)")
           '())
          ((null (node-children bindings-node))
           (lower-diag bindings-node
                       :expected "at least one loop binding"
                       :found "an empty loop header"
                       :message "A surface loop requires at least one loop variable."
                       :repair-hint "write (loop [(i i32 0i32)] body)")
           '())
          ((not forms-ok) '())
          ((null body)
           (lower-diag node
                       :expected "a loop body expression"
                       :found "no body"
                       :message "A surface loop requires a body expression."
                       :repair-hint "write (loop [(i i32 0i32)] body)")
           '())
          ((rest body)
           (lower-diag (second body)
                       :expected "a single loop body expression"
                       :found "more than one body form"
                       :message "A surface loop takes exactly one body expression."
                       :repair-hint "wrap the loop body in a let or an if")
           '())
          (t
           (let ((instructions '())
                 (loop-bindings '())
                 (ok t))
             (dolist (clause (node-children bindings-node))
               (multiple-value-bind (init-instructions name type atom)
                   (lower-loop-clause clause env)
                 (if (null name)
                     (setf ok nil)
                     (let ((local (lower-loop-local-name name env)))
                       (setf instructions (append instructions init-instructions))
                       (push (cons local type) *lower-locals*)
                       (push (list local type atom) loop-bindings)))))
             (if (not ok)
                 instructions
                 (let* ((loop-bindings (nreverse loop-bindings))
                        (body-env (append (mapcar (lambda (binding)
                                                    (cons (first binding) (second binding)))
                                                  loop-bindings)
                                          env))
                        (*lower-loop-bindings* (mapcar #'second loop-bindings))
                        ;; the loop body is its own lexical scope, so a (defer expr) in it
                        ;; is expanded before every return and every recur of the body
                        (body-instructions (lower-scoped-tail (first body) body-env)))
                   (when (and (eq *lower-contracts-mode* :check) invariants)
                     (multiple-value-bind (inv-instructions inv-ok)
                         (lower-contract-checks invariants body-env node)
                       (declare (ignore inv-ok))
                       (setf body-instructions
                             (append inv-instructions body-instructions))))
                   (append instructions
                           (list (lower-form
                                  (cons (lower-sym "loop" node)
                                        (cons (lower-loop-header-node loop-bindings node)
                                              body-instructions))
                                  node))))))))))))

(defun lower-tail-recur (node env)
  "Lower one surface (recur expr ...) in tail position into the Core IR recur.
   Every argument is flattened left to right so the values of the next iteration are
   computed before any loop variable is assigned."
  (let* ((children (node-children node))
         (args (rest children))
         (arity (length *lower-loop-bindings*)))
    (cond
      ((null *lower-loop-bindings*)
       (lower-diag node
                   :expected "an enclosing loop"
                   :found "a recur outside any loop"
                   :message "A surface recur must appear inside the body of a loop."
                   :repair-hint "move the recur into a loop body")
       '())
      ((/= (length args) arity)
       (lower-diag node
                   :expected (format nil "~D recur arguments" arity)
                   :found (format nil "~D arguments" (length args))
                   :message (format nil "This recur supplies ~D arguments but the enclosing loop declares ~D variables."
                                    (length args) arity)
                   :repair-hint (format nil "pass exactly ~D arguments to recur" arity))
       '())
      (t
       (let ((instructions '())
             (atoms '()))
         (dolist (arg args)
           (multiple-value-bind (arg-instructions arg-atom) (lower-expr arg env)
             (setf instructions (append instructions arg-instructions))
             (push arg-atom atoms)))
         (if (some #'null atoms)
             instructions
             (append instructions
                     (list (lower-form (cons (lower-sym "recur" node) (nreverse atoms))
                                       node)))))))))

(defun lower-tail (node env)
  "Lower one surface expression in tail position into terminating Core IR instructions."
  (cond
    ((lower-if-form-p node) (lower-tail-if node env))
    ((lower-loop-form-p node) (lower-tail-loop node env))
    ((lower-recur-form-p node) (lower-tail-recur node env))
    ((lower-match-form-p node) (lower-tail-match node env))
    (t
     (multiple-value-bind (instructions atom) (lower-expr node env)
       (if (null atom)
           instructions
           (append instructions (list (lower-return-form atom node))))))))

(defun lower-tail-if (node env)
  "Lower a surface if whose arms both return, so the if itself terminates the function."
  (let ((kids (node-children node)))
    (if (or (null (second kids)) (null (third kids)) (null (fourth kids)))
        (progn
          (lower-diag node
                      :expected "(if cond then else)"
                      :found (lower-describe node)
                      :message "A surface if requires a condition, a then arm, and an else arm."
                      :repair-hint "write (if cond then-expr else-expr)")
          '())
        (multiple-value-bind (condition-instructions condition-atom)
            (lower-expr (second kids) env)
          (let ((then-instructions (lower-scoped-tail (third kids) env))
                (else-instructions (lower-scoped-tail (fourth kids) env)))
            (append condition-instructions
                    (list (lower-form
                           (list (lower-sym "if" node)
                                 condition-atom
                                 (lower-form (cons (lower-sym "then" node)
                                                   then-instructions)
                                             node)
                                 (lower-form (cons (lower-sym "else" node)
                                                   else-instructions)
                                             node))
                           node))))))))

;;; -------------------------------------------------------------------------------------
;;; Executable contract annotations (issue #77)
;;; -------------------------------------------------------------------------------------
;;;
;;; A function body may carry any number of leading (pre expr) and (post expr) clauses,
;;; and a loop body may carry any number of leading (invariant expr) clauses. Every
;;; predicate has type bool. In :check mode a pre clause is checked at function entry, a
;;; post clause is checked before every return with result bound to the returned value,
;;; and an invariant is checked at the loop header, so it runs on entry and on every
;;; recur. A violated check emits the deterministic i32.div-s trap, which requires the
;;; panic effect in the enclosing declaration. In :strip mode every clause is dropped
;;; before lowering and the emitted artifact is byte identical to the contract free
;;; function.

(defparameter *lower-contract-clause-heads* '("pre" "post" "invariant")
  "The surface heads of the executable contract clauses of issue #77.")

(defun lower-contract-clause-head (node)
  "The contract clause head of NODE, or nil when NODE is not a contract clause."
  (and (node-list-p node)
       (let ((head (node-symbol-name (first (node-children node)))))
         (and head
              (member head *lower-contract-clause-heads* :test #'string=)
              head))))

(defun lower-contract-clause-p (node)
  "True when NODE is a (pre ...), (post ...), or (invariant ...) clause."
  (not (null (lower-contract-clause-head node))))

(defun lower-parse-contract-clause (node allowed)
  "Parse one contract clause into the record (head expr node), or nil after a diagnostic.
   ALLOWED is the list of clause heads legal at this position. A clause whose head is not
   allowed, or that does not carry exactly one predicate expression, is DRG-E3003."
  (let* ((head (lower-contract-clause-head node))
         (kids (node-children node))
         (expr (second kids)))
    (cond
      ((not (member head allowed :test #'string=))
       (lower-diag node
                   :expected (format nil "a contract clause headed by ~{~A~^ or ~}" allowed)
                   :found head
                   :message (format nil "The ~A contract clause is not allowed here." head)
                   :repair-hint (format nil "write one of ~{~A~^, ~}" allowed)
                   :code "DRG-E3003")
       nil)
      ((or (/= (length kids) 2) (null expr))
       (lower-diag node
                   :expected (format nil "(~A predicate)" head)
                   :found (lower-describe node)
                   :message "A contract clause takes exactly one predicate expression."
                   :repair-hint (format nil "write (~A bool-expr)" head)
                   :code "DRG-E3003")
       nil)
      (t (list head expr node)))))

(defun lower-collect-contract-forms (forms allowed)
  "Split FORMS into contract clause records and body expressions.
   Returns (values contracts others ok), where ok is nil when a contract clause was
   rejected and a diagnostic was recorded."
  (let ((contracts '())
        (others '())
        (ok t))
    (dolist (form forms)
      (if (lower-contract-clause-p form)
          (let ((record (lower-parse-contract-clause form allowed)))
            (if record (push record contracts) (setf ok nil)))
          (push form others)))
    (values (nreverse contracts) (nreverse others) ok)))

(defun lower-contract-predicate (record env)
  "Lower the predicate of one contract clause RECORD in ENV.
   Returns (values instructions condition ok). ok is nil when the predicate was
   rejected, including a predicate whose Core IR type is not bool."
  (let* ((head (first record))
         (expr (second record))
         (clause-node (third record)))
    (declare (ignore head))
    (multiple-value-bind (instructions atom type) (lower-expr expr env)
      (cond
        ((or (null atom) (null type))
         (values instructions nil nil))
        ((not (string= type "bool"))
         (lower-diag clause-node
                     :expected "a bool contract predicate"
                     :found type
                     :message (format nil "A contract predicate must have type bool, not ~A." type)
                     :repair-hint "use a bool expression such as (i32.ge a b)"
                     :code "DRG-E3003")
         (values instructions nil nil))
        (t (values instructions atom t))))))

(defun lower-contract-check-form (condition source)
  "The Core IR trap check of one bool CONDITION.
   The check is (if CONDITION (then (let %t i32 0i32)) (else (let %t i32 (i32.div-s 1i32 0i32)))).
   Both arms have type i32, so the check is an expression statement that leaves the
   value stack balanced, and a false condition traps deterministically on both backends."
  (let* ((ok-temp (lower-fresh-temp "i32" source))
         (trap-temp (lower-fresh-temp "i32" source))
         (zero (lower-struct-int 0 source))
         (one (lower-struct-int 1 source))
         (then-arm (lower-form
                    (list (lower-sym "then" source)
                          (lower-bind (ast-node-value ok-temp) "i32" zero source))
                    source))
         (trap-expr (lower-form (list (lower-sym "i32.div-s" source) one zero) source))
         (else-arm (lower-form
                    (list (lower-sym "else" source)
                          (lower-bind (ast-node-value trap-temp) "i32" trap-expr source))
                    source)))
    (lower-form (list (lower-sym "if" source) condition then-arm else-arm) source)))

(defun lower-contract-checks (records env source)
  "Lower every contract clause of RECORDS to instruction and trap check pairs.
   Returns (values instructions ok), where ok is nil when one predicate was rejected."
  (let ((instructions '())
        (ok t))
    (dolist (record records)
      (multiple-value-bind (instrs condition good)
          (lower-contract-predicate record env)
        (setf instructions (append instructions instrs))
        (if good
            (setf instructions (append instructions
                                       (list (lower-contract-check-form condition source))))
            (setf ok nil))))
    (values instructions ok)))

(defun lower-rewrite-returns (node rewrite)
  "Rebuild the instruction tree NODE, replacing every (return ...) through REWRITE.
   REWRITE is a function of one return node that returns a list of instructions."
  (cond
    ((null node) '())
    ((not (node-list-p node)) (list node))
    (t
     (let ((kids (node-children node)))
       (if (equal "return" (node-symbol-name (first kids)))
           (funcall rewrite node)
           (list
            (lower-form
             (cons (first kids)
                   (mapcan (lambda (child)
                             (if (node-list-p child)
                                 (lower-rewrite-returns child rewrite)
                                 (list child)))
                           (rest kids)))
             node)))))))

;;; -------------------------------------------------------------------------------------
;;; Function declarations
;;; -------------------------------------------------------------------------------------

(defun lower-member-of (members head)
  "The first member of MEMBERS whose head symbol is HEAD, or nil."
  (find-if (lambda (member)
             (and (node-list-p member)
                  (equal head (node-symbol-name (first (node-children member))))))
           members))

(defun lower-member-form-p (member heads)
  "True when MEMBER is a list form headed by one of the symbols in HEADS."
  (and (node-list-p member)
       (not (null (member (node-symbol-name (first (node-children member)))
                          heads
                          :test #'string=)))))

(defun lower-def-fn-form-p (node)
  "True when node is a surface (def-fn ...) declaration."
  (and (node-list-p node)
       (equal "def-fn" (node-symbol-name (first (node-children node))))))

(defun lower-parse-params (node &optional fn-name)
  "The ((name type) ...) pairs of a surface parameter list, or nil after a diagnostic."
  (if (not (node-list-p node))
      (progn
        (lower-diag node
                    :expected "a parameter list of (name type) pairs"
                    :found (lower-describe node)
                    :message "A function signature requires a parameter list."
                    :repair-hint "write the parameters as ((a i32) (b i32))")
        nil)
      (let ((result '())
            (surface-entries '())
            (ok t))
        (dolist (entry (node-children node))
          (let* ((parts (node-children entry))
                 (name (node-symbol-name (first parts))))
            (multiple-value-bind (type surface-type) (lower-dyn-binding-type (second parts))
              (cond
                ((or (null name) (null type))
                 (lower-diag entry
                             :expected "a parameter (name type)"
                             :found (lower-describe entry)
                             :message "A parameter must be a list of a name and a v0.1 scalar type."
                             :repair-hint "write each parameter as (name i32)")
                 (setf ok nil))
                (t
                 (when (and fn-name surface-type (not (string= surface-type type)))
                   (push (cons name surface-type) surface-entries))
                 (push (list name type) result))))))
        (when (and fn-name surface-entries)
          (push (cons fn-name (nreverse surface-entries)) *lower-dyn-fn-param-types*))
        (if ok (nreverse result) nil))))

(defun lower-parse-effect-set (node)
  "The effect tags of a surface effect set, or nil after a diagnostic."
  (let ((tags '())
        (ok t))
    (if (null (node-children node))
        (progn
          (lower-diag node
                      :expected "at least one effect tag"
                      :found "an empty effect set"
                      :message "An effect set must contain at least one tag."
                      :repair-hint "write (pure) for a function with no effects")
          nil)
        (progn
          (dolist (tag-node (node-children node))
            (let ((name (node-symbol-name tag-node)))
              (cond
                ((null name)
                 (lower-diag tag-node
                             :expected "an effect tag"
                             :found (lower-describe tag-node)
                             :message "An effect set entry must be a bare effect tag."
                             :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
                 (setf ok nil))
                ((not (member name *lower-effect-tags* :test #'string=))
                 (lower-diag tag-node
                             :expected *lower-effect-tags*
                             :found name
                             :message (format nil "Unknown effect tag ~A." name)
                             :repair-hint "write one of pure, alloc, io, ffi, panic, fs, env, unsafe")
                 (setf ok nil))
                (t (push name tags)))))
          (if ok (nreverse tags) nil)))))

(defun lower-finish-def-fn (name params-node ret-node effects-node body-forms node)
  "Validate the parts of a surface def-fn and return its record, or nil.
   BODY-FORMS holds any leading (pre ...) and (post ...) clauses followed by the body
   expression. The record is the list (name params ret effects contracts body node)."
  (let ((params (and params-node (lower-parse-params params-node name)))
        (ret (and ret-node (lower-type-name ret-node)))
        (effects (and effects-node
                      (node-list-p effects-node)
                      (lower-parse-effect-set effects-node))))
    (cond
      ((null params-node)
       (lower-diag node
                   :expected "a parameter list of (name type) pairs"
                   :found (lower-describe node)
                   :message "A def-fn declaration requires a parameter list."
                   :repair-hint "write the parameters as ((a i32) (b i32))")
       nil)
      ;; an explicitly empty parameter list () is a zero argument function; the test
      ;; wrapper of issue #80 is one. A rejected list of parameters is nil too, but it
      ;; carries children, so only the empty list is accepted here.
      ((and (null params) (node-children params-node)) nil)
      ((null ret-node)
       (lower-diag node
                   :expected "a return type"
                   :found (lower-describe node)
                   :message "A def-fn declaration requires a return type."
                   :repair-hint "write -> i32 after the parameter list")
       nil)
      ((null ret)
       (lower-diag ret-node
                   :expected "a v0.1 scalar return type"
                   :found (lower-describe ret-node)
                   :message "The return type of the function is not a v0.1 scalar type."
                   :repair-hint "use one of unit, bool, i32, i64, u32, u64, f32, f64")
       nil)
      ((null effects-node)
       (lower-diag node
                   :expected "an effect set"
                   :found (lower-describe node)
                   :message "A def-fn declaration requires an effect set."
                   :repair-hint "write the effect set after the ! marker")
       nil)
      ((not (node-list-p effects-node))
       (lower-diag effects-node
                   :expected "an effect set such as (pure)"
                   :found (lower-describe effects-node)
                   :message "An effect set must be a list of effect tags."
                   :repair-hint "write (pure) after the ! marker")
       nil)
      ((null effects) nil)
      (t
       (multiple-value-bind (contracts others ok)
           (lower-collect-contract-forms body-forms '("pre" "post"))
         (cond
           ((not ok) nil)
           ((null others)
            (lower-diag node
                        :expected "a body expression"
                        :found "no body"
                        :message "A def-fn declaration requires a body expression."
                        :repair-hint "write the body expression after the effect set")
            nil)
           ((rest others)
            (lower-diag (second others)
                        :expected "a single body expression"
                        :found "more than one body form"
                        :message "A def-fn declaration takes exactly one body expression."
                        :repair-hint "wrap the body in a let or an if")
            nil)
           (t (list name params ret effects contracts (first others) node))))))))

(defun lower-member-body (body-member rest-kids)
  "The body expression of a member style def-fn.
   It is the second element of an explicit (body ...) member, or else the first form of
   REST-KIDS that is not a params, ret, effects, or contract clause member."
  (if body-member
      (second (node-children body-member))
      (find-if-not (lambda (member)
                     (or (lower-member-form-p member '("params" "ret" "effects"))
                         (lower-contract-clause-p member)))
                   rest-kids)))

(defun lower-parse-def-fn (node)
  "Parse one surface (def-fn ...) declaration into a record, or nil.
   Both the docs/SPEC.md section 4.3 signature and a member style convenience form
   with (ret ...) and (effects ...) members are accepted."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (rest-kids (cddr kids))
         (params-member (lower-member-of rest-kids "params")))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "a function name symbol"
                   :found (lower-describe name-node)
                   :message "A def-fn declaration must start with a function name."
                   :repair-hint "write (def-fn name ((p i32)) -> i32 ! (pure) body)")
       nil)
      (params-member
       (let* ((ret-member (lower-member-of rest-kids "ret"))
              (effects-member (lower-member-of rest-kids "effects"))
              (body-member (lower-member-of rest-kids "body"))
              (body (lower-member-body body-member rest-kids))
              (contracts (remove-if-not #'lower-contract-clause-p rest-kids)))
         (lower-finish-def-fn name
                              (second (node-children params-member))
                              (and ret-member (second (node-children ret-member)))
                              effects-member
                              (append contracts (list body))
                              node)))
      (t
       (let ((arrow-node (second rest-kids))
             (bang-node (fourth rest-kids)))
         (cond
           ((not (equal "->" (node-symbol-name arrow-node)))
            (lower-diag node
                        :expected "the signature ((p T) ...) -> T ! (effects) body"
                        :found (lower-describe node)
                        :message "A def-fn signature requires -> before the return type."
                        :repair-hint "write (def-fn name ((p i32)) -> i32 ! (pure) body)")
            nil)
           ((not (equal "!" (node-symbol-name bang-node)))
            (lower-diag node
                        :expected "the signature ((p T) ...) -> T ! (effects) body"
                        :found (lower-describe node)
                        :message "A def-fn signature requires ! before the effect set."
                        :repair-hint "write (def-fn name ((p i32)) -> i32 ! (pure) body)")
            nil)
           (t
            (lower-finish-def-fn name
                                 (first rest-kids)
                                 (third rest-kids)
                                 (fifth rest-kids)
                                 (cdr (cddddr rest-kids))
                                 node))))))))

(defun lower-build-ir-fn (record)
  "Build the (ir-fn ...) node of one parsed surface function record.
   In :check mode the leading (pre ...) clauses become entry checks and every (post ...)
   clause becomes a check before each return with result bound to the returned value. In
   :strip mode every contract clause is ignored, so the function lowers exactly as if it
   carried no clause."
  (let* ((name (first record))
         (params (second record))
         (ret (third record))
         (effects (fourth record))
         (contracts (fifth record))
         (body (sixth record))
         (node (seventh record)))
    (let* ((*lower-locals* nil)
          (*lower-temp-index* 0)
          (*lower-loop-bindings* nil)
          ;; the body of a function is its own lexical scope for defer, and a defer of it
          ;; runs before every return of the lowered body (issue #179)
          (defer-frame (lower-defer-frame-new))
          (*lower-defer-frames* (list defer-frame))
          (*lower-owner-depths* (when *lower-ownership-used-p*
                                  (mapcar (lambda (param)
                                            (cons (first param) (cons (second param) 1)))
                                          params)))
          (env (mapcar (lambda (param) (cons (first param) (second param))) params))
          (check-p (eq *lower-contracts-mode* :check))
          (pre-records (and check-p
                            (remove-if-not (lambda (record)
                                             (string= (first record) "pre"))
                                           contracts)))
          (post-records (and check-p
                             (remove-if-not (lambda (record)
                                              (string= (first record) "post"))
                                            contracts)))
          (pre-instructions '())
          (pre-ok t)
          (post-instructions '())
          (post-ok t)
          (post-env nil))
      (when pre-records
        (multiple-value-setq (pre-instructions pre-ok)
          (lower-contract-checks pre-records env node)))
      (when post-records
        (unless (or (assoc "result" env :test #'string=)
                    (assoc "result" *lower-locals* :test #'string=))
          (push (cons "result" ret) *lower-locals*))
        (setf post-env (cons (cons "result" ret) env))
        (multiple-value-setq (post-instructions post-ok)
          (lower-contract-checks post-records post-env node)))
      (let* ((unsafe-declared (not (null (member "unsafe" effects :test #'string=))))
             (*lower-unsafe-declared-p* unsafe-declared)
             (*lower-unsafe-used-p* nil)
             (*lower-current-fn-name* name)
             (*lower-current-fn-node* node)
             (*lower-current-fn-effects* effects)
             (*lower-dyn-var-types* (cdr (assoc name *lower-dyn-fn-param-types* :test #'string=)))
             (body-instructions (lower-defer-insert (lower-tail body env)
                                                    defer-frame
                                                    '("return")))
             (final-instructions
               (if post-records
                   (mapcan (lambda (instruction)
                             (lower-rewrite-returns
                              instruction
                              (lambda (return-node)
                                (let ((value-node (second (node-children return-node))))
                                  (append (list (lower-bind "result" ret
                                                            (or value-node
                                                                (lower-unit return-node))
                                                            return-node))
                                          post-instructions
                                          (list (lower-return-form
                                                 (lower-sym "result" return-node)
                                                 return-node)))))))
                           body-instructions)
                   body-instructions))
             (instructions (append pre-instructions final-instructions)))
        (declare (ignore pre-ok post-ok))
        ;; A declared unsafe tag that no unsafe block and no call to an unsafe function
        ;; needs is DRG-E3004, the same way the other capabilities of docs/CAPABILITIES.md
        ;; are only declared when the body uses them.
        (when (and unsafe-declared (not *lower-unsafe-used-p*))
          (lower-diag node
                      :expected "an unsafe block or a call to an unsafe function"
                      :found "no unsafe operation"
                      :message (format nil "Function ~A declares the unsafe effect but ~
                                            its body holds no unsafe block and no call to ~
                                            an unsafe function."
                                       name)
                      :repair-hint "remove the unsafe tag from the effect set"
                      :code "DRG-E3004"))
        (lower-form
         (list (lower-sym "ir-fn" node)
               (lower-sym name node)
               (lower-form (cons (lower-sym "params" node)
                                 (mapcar (lambda (param)
                                           (lower-form (list (lower-sym (first param) node)
                                                             (lower-sym (second param) node))
                                                       node))
                                         params))
                           node)
               (lower-form (list (lower-sym "ret" node) (lower-sym ret node)) node)
               (lower-form (cons (lower-sym "effects" node)
                                 (mapcar (lambda (tag) (lower-sym tag node)) effects))
                           node)
               (lower-form (cons (lower-sym "locals" node)
                                 (mapcar (lambda (local)
                                           (lower-form (list (lower-sym (car local) node)
                                                             (lower-sym (cdr local) node))
                                                       node))
                                         (nreverse *lower-locals*)))
                           node)
               (lower-form (cons (lower-sym "body" node) instructions) node))
         node)))))

(defun lower-type-to-ir-node (type-text source)
  "Convert a canonical type text TYPE-TEXT into its Core IR AST node.
   Simple scalar and struct names become bare symbols (preserving byte-identical Core IR
   for existing v0.1 modules); compound forms such as (ptr i32) or (callback compare)
   become nested list nodes."
  (if (and (stringp type-text)
           (> (length type-text) 1)
           (char= (char type-text 0) #\()
           (char= (char type-text (1- (length type-text))) #\)))
      (let ((parts (ir-canonical-type-parts (subseq type-text 1 (1- (length type-text))))))
        (lower-form (mapcar (lambda (part) (lower-type-to-ir-node part source)) parts)
                    source))
      (lower-sym type-text source)))

(defun lower-extern-type-name (node)
  "The type text of a surface extern or callback parameter/return type node.
   Accepts scalars, view descriptors, (ptr T), (mut-ptr T), (opt (ptr T)), (slice T),
   (callback name), declared struct names, and byte lanes inside pointers/slices."
  (let ((sym (node-symbol-name node)))
    (cond
      ((and sym (member sym *lower-scalar-types* :test #'string=)) sym)
      ((and sym (assoc sym *lower-struct-table* :test #'string=)) sym)
      ((and (node-list-p node)
            (equal "callback" (node-symbol-name (first (node-children node))))
            (= (length (node-children node)) 2))
       (let ((target (node-symbol-name (second (node-children node)))))
         (and target (format nil "(callback ~A)" target))))
      ((and (node-list-p node)
            (member (node-symbol-name (first (node-children node)))
                    '("ptr" "mut-ptr" "slice") :test #'string=)
            (= (length (node-children node)) 2))
       (let* ((head (node-symbol-name (first (node-children node))))
              (inner-node (second (node-children node)))
              (inner-sym (node-symbol-name inner-node))
              (inner (or (and inner-sym (member inner-sym '("u8" "i8") :test #'string=) inner-sym)
                         (lower-extern-type-name inner-node))))
         (and inner (format nil "(~A ~A)" head inner))))
      ((and (node-list-p node)
            (equal "opt" (node-symbol-name (first (node-children node))))
            (= (length (node-children node)) 2))
       (let ((inner (lower-extern-type-name (second (node-children node)))))
         (and inner (format nil "(opt ~A)" inner))))
      (t (lower-type-name node)))))

(defun lower-parse-extern-params (node)
  "The ((name type) ...) pairs of a surface def-extern or def-callback parameter list."
  (if (not (node-list-p node))
      (progn
        (lower-diag node
                    :expected "a parameter list of (name type) pairs"
                    :found (lower-describe node)
                    :message "A signature requires a parameter list."
                    :repair-hint "write the parameters as ((a i32) (b i32))"
                    :code "DRG-E3003")
        nil)
      (let ((result '())
            (ok t))
        (dolist (entry (node-children node))
          (let* ((parts (node-children entry))
                 (name (node-symbol-name (first parts)))
                 (type-node (second parts))
                 (type (and type-node (lower-extern-type-name type-node))))
            (cond
              ((or (null name) (null type))
               (lower-diag entry
                           :expected "a parameter (name type) with a C ABI type"
                           :found (lower-describe entry)
                           :message "A parameter must be a list of a name and a C ABI type."
                           :repair-hint "use a scalar, view, pointer, nullable pointer, C-compatible struct, or callback type"
                           :code "DRG-E3003")
               (setf ok nil))
              (t (push (list name type) result)))))
        (if ok (nreverse result) nil))))

(defun lower-struct-fields-alist ()
  "Return *lower-struct-table* in the ((name . ((field . type) ...)) ...) shape
   expected by ir-c-abi-type-p."
  *lower-struct-table*)

(defun lower-def-callback-form-p (node)
  "True when node is a surface (def-callback ...) declaration."
  (and (node-list-p node)
       (equal "def-callback" (node-symbol-name (first (node-children node))))))

(defun lower-parse-def-callback (node)
  "Parse one surface (def-callback ...) declaration into (name params ret effects symbol node)."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (rest-kids (cddr kids))
         (params-node (first rest-kids))
         (arrow-node (second rest-kids))
         (ret-node (third rest-kids))
         (bang-node (fourth rest-kids))
         (effects-node (fifth rest-kids))
         (symbol-node (sixth rest-kids))
         (extra (nthcdr 6 rest-kids)))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "a callback name symbol"
                   :found (lower-describe name-node)
                   :message "A def-callback declaration must start with a name."
                   :repair-hint "write (def-callback name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((not (equal "->" (node-symbol-name arrow-node)))
       (lower-diag node
                   :expected "the signature ((p T) ...) -> T ! (ffi)"
                   :found (lower-describe node)
                   :message "A def-callback signature requires -> before the return type."
                   :repair-hint "write (def-callback name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((not (equal "!" (node-symbol-name bang-node)))
       (lower-diag node
                   :expected "the signature ((p T) ...) -> T ! (ffi)"
                   :found (lower-describe node)
                   :message "A def-callback signature requires ! before the effect set."
                   :repair-hint "write (def-callback name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((null params-node)
       (lower-diag node
                   :expected "a parameter list of (name type) pairs"
                   :found (lower-describe node)
                   :message "A def-callback declaration requires a parameter list."
                   :repair-hint "write the parameters as ((a i32) (b i32))"
                   :code "DRG-E3003") nil)
      (t
       (let ((params (lower-parse-extern-params params-node))
             (ret (and ret-node (lower-extern-type-name ret-node)))
             (effects (and effects-node
                           (node-list-p effects-node)
                           (lower-parse-effect-set effects-node)))
             (fields-table (lower-struct-fields-alist)))
         (cond
           ((and (null params) (node-children params-node)) nil)
           ((null ret-node)
            (lower-diag node
                        :expected "a return type"
                        :found (lower-describe node)
                        :message "A def-callback declaration requires a return type."
                        :repair-hint "write -> i32 after the parameter list"
                        :code "DRG-E3003") nil)
           ((null ret)
            (lower-diag ret-node
                        :expected "a C ABI return type"
                        :found (lower-describe ret-node)
                        :message "The return type of the callback is not a C ABI type."
                        :repair-hint "use a scalar ABI type, view descriptor, typed pointer, C-compatible struct, or unit"
                        :code "DRG-E3003") nil)
           ((null effects-node)
            (lower-diag node
                        :expected "an effect set"
                        :found "no effect set"
                        :message "A def-callback declaration requires an effect set."
                        :repair-hint "write ! (ffi) after the return type"
                        :code "DRG-E3004") nil)
           ((not (node-list-p effects-node))
            (lower-diag effects-node
                        :expected "an effect set such as (ffi)"
                        :found (lower-describe effects-node)
                        :message "An effect set must be a list of effect tags."
                        :repair-hint "write (ffi) after the ! marker"
                        :code "DRG-E3003") nil)
           ((null effects) nil)
           ((not (member "ffi" effects :test #'string=))
            (lower-diag effects-node
                        :expected '("ffi")
                        :found effects
                        :message (format nil "Callback ~A must declare the ffi effect." name)
                        :repair-hint "declare the callback with ! (ffi)"
                        :code "DRG-E3004") nil)
           ((and symbol-node (not (eq :string (ast-node-kind symbol-node))))
            (lower-diag symbol-node
                        :expected "a C symbol string"
                        :found (lower-describe symbol-node)
                        :message "The optional callback C symbol must be a string literal."
                        :repair-hint "write a quoted C symbol such as \"c_compare\""
                        :code "DRG-E3003") nil)
           (extra
            (lower-diag node
                        :expected "the optional C symbol string as the last element"
                        :found (format nil "~D extra elements" (length extra))
                        :message "A def-callback declaration takes at most one trailing C symbol."
                        :repair-hint "remove the extra elements"
                        :code "DRG-E3002") nil)
           (t
            (let ((ok t))
              (dolist (param params)
                (unless (ir-c-abi-type-p (second param)
                                         :allow-callback nil
                                         :allow-struct t
                                         :allow-unit nil
                                         :fields-table fields-table
                                         :callbacks-table *lower-callback-table*)
                  (lower-diag params-node
                              :expected "a C ABI callback parameter type"
                              :found (second param)
                              :message (format nil "Callback parameter ~A has type ~A, which is not a C ABI callback type."
                                               (first param) (second param))
                              :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, or C-compatible struct"
                              :code "DRG-E3003")
                  (setf ok nil)))
              (unless (ir-c-abi-type-p ret
                                       :allow-callback nil
                                       :allow-struct t
                                       :allow-unit t
                                       :fields-table fields-table
                                       :callbacks-table *lower-callback-table*)
                (lower-diag ret-node
                            :expected "a C ABI callback return type"
                            :found ret
                            :message (format nil "Callback return type ~A is not a C ABI callback type." ret)
                            :repair-hint "use a scalar ABI type, view descriptor, typed pointer, C-compatible struct, or unit"
                            :code "DRG-E3003")
                (setf ok nil))
              (when ok
                (list name params ret effects
                      (if symbol-node
                          (ast-node-value symbol-node)
                          (ir-default-extern-symbol name))
                      node))))))))))

(defun lower-build-ir-callback (record)
  "Build the Core IR (callback ...) node of one parsed surface callback record."
  (destructuring-bind (name params ret effects symbol node) record
    (lower-form
     (list (lower-sym "callback" node)
           (lower-sym name node)
           (lower-form (cons (lower-sym "params" node)
                             (mapcar (lambda (param)
                                       (lower-form (list (lower-sym (first param) node)
                                                         (lower-type-to-ir-node (second param) node))
                                                   node))
                                     params))
                       node)
           (lower-form (list (lower-sym "ret" node) (lower-type-to-ir-node ret node)) node)
           (lower-form (cons (lower-sym "effects" node)
                             (mapcar (lambda (tag) (lower-sym tag node)) effects))
                       node)
           (lower-form (list (lower-sym "symbol" node)
                             (lower-string symbol node))
                       node))
     node)))

(defun lower-def-extern-form-p (node)
  "True when node is a surface (def-extern ...) declaration."
  (and (node-list-p node)
       (equal "def-extern" (node-symbol-name (first (node-children node))))))

(defun lower-parse-def-extern (node)
  "Parse one surface (def-extern ...) declaration into a record, or nil.
   The record is the list (name params ret effects symbol node), where symbol is the C
   symbol string named by the optional trailing string or else the default sanitized name
   of docs/FFI.md. A missing ffi effect tag is reported as DRG-E3004."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (rest-kids (cddr kids))
         (params-node (first rest-kids))
         (arrow-node (second rest-kids))
         (ret-node (third rest-kids))
         (bang-node (fourth rest-kids))
         (effects-node (fifth rest-kids))
         (symbol-node (sixth rest-kids))
         (extra (nthcdr 6 rest-kids)))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "an extern name symbol"
                   :found (lower-describe name-node)
                   :message "A def-extern declaration must start with a name."
                   :repair-hint "write (def-extern name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((not (equal "->" (node-symbol-name arrow-node)))
       (lower-diag node
                   :expected "the signature ((p T) ...) -> T ! (ffi)"
                   :found (lower-describe node)
                   :message "A def-extern signature requires -> before the return type."
                   :repair-hint "write (def-extern name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((not (equal "!" (node-symbol-name bang-node)))
       (lower-diag node
                   :expected "the signature ((p T) ...) -> T ! (ffi)"
                   :found (lower-describe node)
                   :message "A def-extern signature requires ! before the effect set."
                   :repair-hint "write (def-extern name ((p i32)) -> i32 ! (ffi))"
                   :code "DRG-E3003") nil)
      ((null params-node)
       (lower-diag node
                   :expected "a parameter list of (name type) pairs"
                   :found (lower-describe node)
                   :message "A def-extern declaration requires a parameter list."
                   :repair-hint "write the parameters as ((a i32) (b i32))"
                   :code "DRG-E3003") nil)
      (t
       (let ((params (lower-parse-extern-params params-node))
             (ret (and ret-node (lower-extern-type-name ret-node)))
             (effects (and effects-node
                           (node-list-p effects-node)
                           (lower-parse-effect-set effects-node)))
             (fields-table (lower-struct-fields-alist)))
         (cond
           ((and (null params) (node-children params-node)) nil)
           ((null ret-node)
            (lower-diag node
                        :expected "a return type"
                        :found (lower-describe node)
                        :message "A def-extern declaration requires a return type."
                        :repair-hint "write -> i32 after the parameter list"
                        :code "DRG-E3003") nil)
           ((null ret)
            (lower-diag ret-node
                        :expected "a C ABI return type"
                        :found (lower-describe ret-node)
                        :message "The return type of the extern is not a C ABI type."
                        :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, C-compatible struct, or unit"
                        :code "DRG-E3003") nil)
           ((null effects-node)
            (lower-diag node
                        :expected "an effect set"
                        :found "no effect set"
                        :message "A def-extern declaration requires an effect set."
                        :repair-hint "write ! (ffi) after the return type"
                        :code "DRG-E3004") nil)
           ((not (node-list-p effects-node))
            (lower-diag effects-node
                        :expected "an effect set such as (ffi)"
                        :found (lower-describe effects-node)
                        :message "An effect set must be a list of effect tags."
                        :repair-hint "write (ffi) after the ! marker"
                        :code "DRG-E3003") nil)
           ((null effects) nil)
           ((not (member "ffi" effects :test #'string=))
            (lower-diag effects-node
                        :expected '("ffi")
                        :found effects
                        :message (format nil "Extern ~A must declare the ffi effect." name)
                        :repair-hint "declare the extern with ! (ffi)"
                        :code "DRG-E3004") nil)
           ((and symbol-node (not (eq :string (ast-node-kind symbol-node))))
            (lower-diag symbol-node
                        :expected "a C symbol string"
                        :found (lower-describe symbol-node)
                        :message "The optional extern C symbol must be a string literal."
                        :repair-hint "write a quoted C symbol such as \"c_ext_add\""
                        :code "DRG-E3003") nil)
           (extra
            (lower-diag node
                        :expected "the optional C symbol string as the last element"
                        :found (format nil "~D extra elements" (length extra))
                        :message "A def-extern declaration takes at most one trailing C symbol."
                        :repair-hint "remove the extra elements"
                        :code "DRG-E3002") nil)
           (t
            (let ((ok t))
              (dolist (param params)
                (unless (ir-c-abi-type-p (second param)
                                         :allow-callback t
                                         :allow-struct t
                                         :allow-unit nil
                                         :fields-table fields-table
                                         :callbacks-table *lower-callback-table*)
                  (lower-diag params-node
                              :expected "a C ABI type"
                              :found (second param)
                              :message (format nil "Extern parameter ~A has type ~A, which is not a C ABI type."
                                               (first param) (second param))
                              :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, C-compatible struct, or declared callback"
                              :code "DRG-E3003")
                  (setf ok nil)))
              (unless (ir-c-abi-type-p ret
                                       :allow-callback nil
                                       :allow-struct t
                                       :allow-unit t
                                       :fields-table fields-table
                                       :callbacks-table *lower-callback-table*)
                (lower-diag ret-node
                            :expected "a C ABI return type"
                            :found ret
                            :message (format nil "Extern return type ~A is not a C ABI type." ret)
                            :repair-hint "use a scalar ABI type, view descriptor, typed pointer, nullable pointer, C-compatible struct, or unit"
                            :code "DRG-E3003")
                (setf ok nil))
              (when ok
                (list name params ret effects
                      (if symbol-node
                          (ast-node-value symbol-node)
                          (ir-default-extern-symbol name))
                      node))))))))))

(defun lower-build-ir-extern (record)
  "Build the Core IR (extern ...) node of one parsed surface extern record."
  (destructuring-bind (name params ret effects symbol node) record
    (lower-form
     (list (lower-sym "extern" node)
           (lower-sym name node)
           (lower-form (cons (lower-sym "params" node)
                             (mapcar (lambda (param)
                                       (lower-form (list (lower-sym (first param) node)
                                                         (lower-type-to-ir-node (second param) node))
                                                   node))
                                     params))
                       node)
           (lower-form (list (lower-sym "ret" node) (lower-type-to-ir-node ret node)) node)
           (lower-form (cons (lower-sym "effects" node)
                             (mapcar (lambda (tag) (lower-sym tag node)) effects))
                       node)
           (lower-form (list (lower-sym "symbol" node)
                             (lower-string symbol node))
                       node))
     node)))

;;; -------------------------------------------------------------------------------------
;;; Module lowering
;;; -------------------------------------------------------------------------------------

;;; -------------------------------------------------------------------------------------
;;; Surface struct declarations (issue #61)
;;; -------------------------------------------------------------------------------------
;;;
;;; The surface spelling of a struct is the top level module member
;;;
;;;   (def-struct Point (x i32) (y i32))
;;;
;;; It lowers to exactly one entry of the Core IR (types ...) member:
;;;
;;;   (ir-type Point
;;;     (struct (x i32) (y i32))
;;;     (layout (size 8) (align 4) (fields (x 0) (y 4))))
;;;
;;; so the declaration states its type and its bytes in the same place, and the layout is
;;; the deterministic one of docs/CORE_IR.md section 3.3 and docs/ABI.md section 4.1. Every
;;; field is written by the source, so the layout can never be inferred silently.

(defun lower-def-struct-form-p (node)
  "True when node is a surface (def-struct ...) member."
  (and (node-list-p node)
       (equal "def-struct" (node-symbol-name (first (node-children node))))))

(defun lower-def-struct-fields (member rest-kids)
  "The ((field-name . field-type) ...) alist of one (def-struct ...) member, or nil.
   A field whose name is not a symbol, whose type is not a scalar type of the v0.1 subset,
   or whose name is declared twice is rejected with DRG-E4001 at stage lower."
  (let ((fields '())
        (ok t))
    (dolist (entry rest-kids)
      (let* ((pair (node-children entry))
             (name (node-symbol-name (first pair)))
             (type-node (second pair))
             (type (or (lower-type-name type-node)
                       (and (node-symbol-name type-node)
                            (assoc (node-symbol-name type-node) *lower-struct-table* :test #'string=)
                            (node-symbol-name type-node)))))
        (cond
          ((not (node-list-p entry))
           (lower-diag entry
                       :expected "a field declaration (name type)"
                       :found (lower-describe entry)
                       :message "A def-struct member lists its fields as (name type) pairs."
                       :repair-hint "write (def-struct Point (x i32) (y i32))")
           (setf ok nil))
          ((null name)
           (lower-diag entry
                       :expected "a field name symbol"
                       :found (lower-describe (first pair))
                       :message "A field declaration must start with a field name."
                       :repair-hint "write (x i32)")
           (setf ok nil))
          ((null type)
           (lower-diag entry
                       :expected "a scalar field type"
                       :found (lower-describe (second pair))
                       :message (format nil "The field ~A is not declared with a scalar type." name)
                       :repair-hint "use bool, i32, u32, i64, u64, f32, or f64")
           (setf ok nil))
          ((assoc name fields :test #'string=)
           (lower-diag entry
                       :expected "a distinct field name"
                       :found name
                       :message (format nil "The field ~A is declared twice in ~A."
                                        name (or (node-symbol-name (second (node-children member)))
                                                 "this struct"))
                       :repair-hint "remove the duplicate field declaration")
           (setf ok nil))
          (t (push (cons name type) fields)))))
    (and ok (nreverse fields))))

(defun lower-def-struct-record (member)
  "Parse one (def-struct Name (field T) ...) member into a record, or nil.
   The record is (name fields entries total align) where entries and the size come from
   the shared layout helper of the checker, so the declared layout can never disagree with
   the offsets a field access reaches."
  (let* ((kids (node-children member))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (fields (lower-def-struct-fields member (cddr kids))))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "a struct name symbol"
                   :found (lower-describe name-node)
                   :message "A def-struct declaration must name the struct."
                   :repair-hint "write (def-struct Point (x i32) (y i32))")
       nil)
      ((null fields)
       (lower-diag member
                   :expected "at least one field declaration"
                   :found (format nil "~D valid fields" (length fields))
                   :message (format nil "The struct ~A declares no usable field." name)
                   :repair-hint "declare at least one (name type) field")
       nil)
      (t
       (multiple-value-bind (entries total align) (ir-struct-layout fields)
         (when (null total)
           (multiple-value-bind (c-entries c-total c-align)
               (ir-c-abi-struct-layout fields (lower-struct-fields-alist))
             (setf entries c-entries total c-total align c-align)))
         (if (null total)
             (progn
               (lower-diag member
                           :expected "fields of a scalar type"
                           :found name
                           :message (format nil "The struct ~A has no deterministic layout." name)
                           :repair-hint "use bool, i32, u32, i64, u64, f32, or f64 fields")
               nil)
             (list name fields entries total align)))))))

;;; -------------------------------------------------------------------------------------
;;; Surface array declarations (issue #62)
;;; -------------------------------------------------------------------------------------
;;;
;;; The surface spelling of a fixed-size array is the top level module member
;;;
;;;   (def-array Vec4 i32 4)
;;;
;;; It lowers to exactly one entry of the Core IR (types ...) member:
;;;
;;;   (ir-type Vec4
;;;     (array i32 4)
;;;     (layout (size 16) (align 4) (stride 4)))
;;;
;;; so the declaration states its element type, its length, and its bytes in one place,
;;; and the layout is the deterministic one of docs/ABI.md section 4.2.

(defun lower-def-array-form-p (node)
  "True when node is a surface (def-array ...) member."
  (and (node-list-p node)
       (equal "def-array" (node-symbol-name (first (node-children node))))))

(defun lower-int-literal (node)
  "The integer value of the literal node NODE, or nil when it is not an integer literal."
  (and node
       (ast-node-p node)
       (eq :int (ast-node-kind node))
       (let ((value (getf (ast-node-value node) :value)))
         (and (integerp value) value))))

(defun lower-def-array-record (member)
  "Parse one (def-array Name T N) member into a record, or nil.
   The record is (name element length stride align total) where the stride and the size
   come from the shared ir-array-layout helper of the checker, so the declared layout can
   never disagree with the arithmetic an array access emits."
  (let* ((kids (node-children member))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (element-node (third kids))
         (length-node (fourth kids))
         (element (lower-type-name element-node))
         (length (lower-int-literal length-node)))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "an array name symbol"
                   :found (lower-describe name-node)
                   :message "A def-array declaration must name the array type."
                   :repair-hint "write (def-array Vec4 i32 4)")
       nil)
      ((or (/= (length kids) 4) (null element))
       (lower-diag member
                   :expected "(def-array Name T N) with a scalar element type"
                   :found (lower-describe member)
                   :message (format nil "The array ~A is not declared with a scalar element type." name)
                   :repair-hint "use bool, i32, u32, i64, u64, f32, or f64 as the element type")
       nil)
      ((or (null length) (<= length 0))
       (lower-diag length-node
                   :expected "a positive integer length"
                   :found (lower-describe length-node)
                   :message (format nil "The array ~A must declare a positive element count." name)
                   :repair-hint "write a positive integer length such as 4")
       nil)
      (t
       (multiple-value-bind (stride align total) (ir-array-layout element length)
         (if (null stride)
             (progn
               (lower-diag member
                           :expected "an element type with a scalar layout"
                           :found element
                           :message (format nil "The array ~A has no deterministic layout." name)
                           :repair-hint "use bool, i32, u32, i64, u64, f32, or f64")
               nil)
             (list name element length stride align total)))))))

;;; -------------------------------------------------------------------------------------
;;; Surface enum declarations (issue #63)
;;; -------------------------------------------------------------------------------------
;;;
;;; The surface spelling of a tagged union is the top level module member
;;;
;;;   (def-enum Shape (Empty) (Square i32) (RectWide i64))
;;;
;;; It lowers to exactly one entry of the Core IR (types ...) member:
;;;
;;;   (ir-type Shape
;;;     (enum (Empty) (Square i32) (RectWide i64))
;;;     (layout (size 16) (align 8)))
;;;
;;; so the declaration states its variants, its tag order, and its bytes in one place, and
;;; the layout is the deterministic one of docs/ABI.md section 4.3. The tag of a variant is
;;; its zero based position in declaration order, so the layout can never be inferred
;;; silently.

(defun lower-def-enum-form-p (node)
  "True when node is a surface (def-enum ...) member."
  (and (node-list-p node)
       (equal "def-enum" (node-symbol-name (first (node-children node))))))

(defun lower-def-enum-variants (member rest-kids)
  "The ((variant . payload-type) ...) alist of one (def-enum ...) member, or nil.
   A variant whose name is not a symbol, whose payload is not a scalar type of the v0.1
   subset, that carries more than one payload type, or that is declared twice is rejected
   with DRG-E4001 at stage lower."
  (let ((variants '())
        (ok t))
    (dolist (entry rest-kids)
      (let* ((pair (node-children entry))
             (name (node-symbol-name (first pair)))
             (payload-node (second pair))
             (payload (if payload-node (lower-type-name payload-node) "unit")))
        (cond
          ((not (node-list-p entry))
           (lower-diag entry
                       :expected "a variant declaration (Name) or (Name T)"
                       :found (lower-describe entry)
                       :message "A def-enum member lists its variants as (Name) or (Name T)."
                       :repair-hint "write (def-enum Shape (Empty) (Square i32))")
           (setf ok nil))
          ((null name)
           (lower-diag entry
                       :expected "a variant name symbol"
                       :found (lower-describe (first pair))
                       :message "A variant declaration must start with a variant name."
                       :repair-hint "write (Square i32)")
           (setf ok nil))
          ((rest (cddr pair))
           (lower-diag entry
                       :expected "at most one payload type"
                       :found (lower-describe entry)
                       :message (format nil "The variant ~A declares more than one payload type." name)
                       :repair-hint "write at most one payload type: a variant carries one or none")
           (setf ok nil))
          ((and payload-node (null payload))
           (lower-diag entry
                       :expected "a scalar payload type"
                       :found (lower-describe payload-node)
                       :message (format nil "The payload of variant ~A is not a v0.1 scalar type." name)
                       :repair-hint "use bool, i32, u32, i64, u64, f32, or f64, or write no payload")
           (setf ok nil))
          ((assoc name variants :test #'string=)
           (lower-diag entry
                       :expected "a distinct variant name"
                       :found name
                       :message (format nil "The variant ~A is declared twice in ~A."
                                        name (or (node-symbol-name (second (node-children member)))
                                                 "this enum"))
                       :repair-hint "remove the duplicate variant declaration")
           (setf ok nil))
          (t (push (cons name payload) variants)))))
    (and ok (nreverse variants))))

(defun lower-def-enum-record (member)
  "Parse one (def-enum Name (Variant) ...) member into a record, or nil.
   The record is (name variants entries offset total align) where the tag, the payload
   offset, and the size come from the shared ir-enum-layout helper of the checker, so the
   declared layout can never disagree with the offsets an enum access reaches."
  (let* ((kids (node-children member))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (variants (lower-def-enum-variants member (cddr kids))))
    (cond
      ((null name)
       (lower-diag name-node
                   :expected "an enum name symbol"
                   :found (lower-describe name-node)
                   :message "A def-enum declaration must name the enum type."
                   :repair-hint "write (def-enum Shape (Empty) (Square i32))")
       nil)
      ((null variants)
       (lower-diag member
                   :expected "at least one variant declaration"
                   :found (format nil "~D valid variants" (length variants))
                   :message (format nil "The enum ~A declares no usable variant." name)
                   :repair-hint "declare at least one (Variant) or (Variant T) entry")
       nil)
      (t
       (multiple-value-bind (entries offset total align) (ir-enum-layout variants)
         (if (null total)
             (progn
               (lower-diag member
                           :expected "variants carrying a scalar payload"
                           :found name
                           :message (format nil "The enum ~A has no deterministic layout." name)
                           :repair-hint "use bool, i32, u32, i64, u64, f32, or f64 payloads")
               nil)
             (list name variants entries offset total align)))))))

(defun lower-enum-type-form (record source)
  "The Core IR (ir-type ...) declaration of one enum RECORD."
  (destructuring-bind (name variants entries offset total align) record
    (declare (ignore entries offset))
    (lower-form
     (list (lower-sym "ir-type" source)
           (lower-sym name source)
           (lower-form
            (cons (lower-sym "enum" source)
                  (mapcar (lambda (variant)
                            (if (string= (cdr variant) "unit")
                                (lower-form (list (lower-sym (car variant) source)) source)
                                (lower-form (list (lower-sym (car variant) source)
                                                  (lower-sym (cdr variant) source))
                                            source)))
                          variants))
            source)
           (lower-form
            (list (lower-sym "layout" source)
                  (lower-form
                   (list (lower-sym "size" source)
                         (lower-struct-int total source))
                   source)
                  (lower-form
                   (list (lower-sym "align" source)
                         (lower-struct-int align source))
                   source))
            source))
     source)))

(defun lower-struct-int (value source)
  "An i32 integer literal node holding VALUE with the span of SOURCE."
  (lower-make :int (list :value value :type "i32") source))

(defun lower-struct-type-form (record source)
  "The Core IR (ir-type ...) declaration of one struct RECORD."
  (destructuring-bind (name fields entries total align) record
    (declare (ignore fields))
    (lower-form
     (list (lower-sym "ir-type" source)
           (lower-sym name source)
           (lower-form
            (cons (lower-sym "struct" source)
                  (mapcar (lambda (entry)
                            (lower-form
                             (list (lower-sym (first entry) source)
                                   (lower-type-to-ir-node (second entry) source))
                             source))
                          entries))
            source)
           (lower-form
            (list (lower-sym "layout" source)
                  (lower-form
                   (list (lower-sym "size" source)
                         (lower-struct-int total source))
                   source)
                  (lower-form
                   (list (lower-sym "align" source)
                         (lower-struct-int align source))
                   source)
                  (lower-form
                   (cons (lower-sym "fields" source)
                         (mapcar (lambda (entry)
                                   (lower-form
                                    (list (lower-sym (first entry) source)
                                          (lower-struct-int (third entry) source))
                                    source))
                                 entries))
                   source))
            source))
     source)))

(defun lower-array-type-form (record source)
  "The Core IR (ir-type ...) declaration of one array RECORD."
  (destructuring-bind (name element length stride align total) record
    (lower-form
     (list (lower-sym "ir-type" source)
           (lower-sym name source)
           (lower-form
            (list (lower-sym "array" source)
                  (lower-sym element source)
                  (lower-struct-int length source))
            source)
           (lower-form
            (list (lower-sym "layout" source)
                  (lower-form
                   (list (lower-sym "size" source)
                         (lower-struct-int total source))
                   source)
                  (lower-form
                   (list (lower-sym "align" source)
                         (lower-struct-int align source))
                   source)
                  (lower-form
                   (list (lower-sym "stride" source)
                         (lower-struct-int stride source))
                   source))
            source))
     source)))

(defun lower-types-member (declarations source)
  "The Core IR (types ...) member of the surface struct and array DECLARATIONS.
   Each declaration is a (kind . record) pair in module declaration order, so the
   emitted types member is deterministic and keeps that order."
  (lower-form
   (cons (lower-sym "types" source)
         (mapcar (lambda (declaration)
                   (case (car declaration)
                     (:array (lower-array-type-form (cdr declaration) source))
                     (:enum (lower-enum-type-form (cdr declaration) source))
                     (t (lower-struct-type-form (cdr declaration) source))))
                 declarations))
   source))

(defun lower-module-form-p (node)
  "True when node is a surface (module ...) form."
  (and (node-list-p node)
       (equal "module" (node-symbol-name (first (node-children node))))))

(defun lower-export-entry (entry node)
  "The Core IR export entry of one surface export name, or nil."
  (cond
    ((node-symbol-name entry)
     (let* ((name (node-symbol-name entry))
            (signature (cdr (assoc name *lower-fn-table* :test #'string=)))
            (effects (third signature))
            (capability (cond ((member "io" effects :test #'string=) "io")
                              ((member "ffi" effects :test #'string=) "ffi")
                              ((member "fs" effects :test #'string=) "fs")
                              ((member "env" effects :test #'string=) "env")
                              (t nil))))
       (if capability
           (lower-form (list entry
                             (lower-form (list (lower-sym "capability" node)
                                               (lower-sym capability node))
                                         node))
                       node)
           (lower-form (list entry) node))))
    ((node-list-p entry) entry)
    (t
     (lower-diag entry
                 :expected "an exported function name"
                 :found (lower-describe entry)
                 :message "An export entry must name a declared function."
                 :repair-hint "write (exports name ...)")
     nil)))

(defun lower-exports-member (node source)
  "The Core IR (exports ...) member of the surface (exports ...) member NODE."
  (let ((entries '()))
    (dolist (entry (if node (rest (node-children node)) '()))
      (let ((converted (lower-export-entry entry source)))
        (when converted (push converted entries))))
    (lower-form (cons (lower-sym "exports" source) (nreverse entries)) source)))

;;; -------------------------------------------------------------------------------------
;;; Surface module constants and globals (issue #89)
;;; -------------------------------------------------------------------------------------
;;;
;;; The surface spells the two module level bindings as
;;;
;;;   (def-const name T value)    an immutable constant of docs/SPEC.md section 4.3
;;;   (def-global name T value)   a mutable global that a global-set may write
;;;
;;; Both lower to one (global Name T (init T literal)) entry of the Core IR (globals ...)
;;; member, and a def-global adds the (mut) marker of docs/CORE_IR.md section 2.2 so the
;;; checker accepts a global-set of it. Reading either one is a bare symbol reference in
;;; surface source, which lowers to the explicit (let %tN T (global-get Name)) instruction
;;; that reports no effect.
;;; -------------------------------------------------------------------------------------

(defun lower-def-global-form-p (node)
  "True when node is a surface (def-const ...) or (def-global ...) member."
  (and (node-list-p node)
       (not (null (member (node-symbol-name (first (node-children node)))
                          '("def-const" "def-global")
                          :test #'string=)))))

(defun lower-global-literal-type (node)
  "The Core IR type text of the literal node, or nil when node is not a literal.
   A global initializer has to be evaluated at module construction time, so only literals
   are accepted."
  (case (and node (ast-node-kind node))
    (:int (getf (ast-node-value node) :type))
    (:float (getf (ast-node-value node) :type))
    (:bool "bool")
    (:unit "unit")
    (:string "str")
    (:bytes "bytes")
    (otherwise nil)))

(defun lower-def-global-record (node)
  "Parse one (def-const name T value) or (def-global name T value [(guard M)]) member into
   the record (name type mutable member value-node guard-name), or nil on diagnostic."
  (let* ((kids (node-children node))
         (head (node-symbol-name (first kids)))
         (mutable (equal head "def-global"))
         (operands (rest kids))
         (name-node (first operands))
         (type-node (second operands))
         (value-node (third operands))
         (guard-node (fourth operands))
         (name (node-symbol-name name-node))
         (type (lower-type-name type-node))
         (literal-type (lower-global-literal-type value-node))
         (guard-name nil))
    (cond
      ((not (or (= (length operands) 3)
                (and mutable (= (length operands) 4)
                     (node-list-p guard-node)
                     (equal "guard" (node-symbol-name (first (node-children guard-node)))))))
       (lower-diag node
                   :expected (format nil "(~A name type literal)" head)
                   :found (format nil "~D operands" (length operands))
                   :message (format nil "A ~A declaration takes a name, a type, and an initializer."
                                    head)
                   :repair-hint (format nil "write (~A limit i32 42i32)" head)
                   :code "DRG-E3002")
       nil)
      ((null name)
       (lower-diag name-node
                   :expected "a global name symbol"
                   :found (lower-describe name-node)
                   :message (format nil "A ~A declaration must start with a name." head)
                   :repair-hint (format nil "write (~A limit i32 42i32)" head)
                   :code "DRG-E3003")
       nil)
      ((null type)
       (lower-diag type-node
                   :expected "a scalar type such as i32, i64, u32, f64, or bool"
                   :found (lower-describe type-node)
                   :message (format nil "The declared type of ~A is not a v0.1 scalar type." name)
                   :repair-hint "declare the global with a scalar type such as i32"
                   :code "DRG-E3003")
       nil)
      ((null literal-type)
       (lower-diag value-node
                   :expected "a constant literal initializer"
                   :found (lower-describe value-node)
                   :message (format nil "The initializer of ~A must be a constant literal." name)
                   :repair-hint (format nil "initialize ~A with a literal such as 42i32" name)
                   :code "DRG-E3003")
       nil)
      ((not (string= type literal-type))
       (lower-diag value-node
                   :expected type
                   :found literal-type
                   :message (format nil "The initializer of ~A has type ~A where ~A is declared."
                                    name literal-type type)
                   :repair-hint (format nil "initialize ~A with a ~A literal" name type)
                   :code "DRG-E3003")
       nil)
      (t
       (when guard-node
         (let ((gkids (node-children guard-node)))
           (setf guard-name (and (= (length gkids) 2) (node-symbol-name (second gkids))))
           (when (null guard-name)
             (lower-diag guard-node
                         :expected "(guard MutexGlobal)"
                         :found (lower-describe guard-node)
                         :message (format nil "The guard marker of ~A must name one mutex global." name)
                         :repair-hint "write (guard MutexGlobal)"
                         :code "DRG-E3003")
             (return-from lower-def-global-record nil))))
       (list name type mutable node value-node guard-name)))))

(defun lower-global-entry (record source)
  "The Core IR (global Name T (init T literal) [(mut)] [(guard M)]) entry of one RECORD."
  (destructuring-bind (name type mutable member value-node &optional guard-name) record
    (declare (ignore member))
    (let ((entries (list (lower-sym "global" source)
                         (lower-sym name source)
                         (lower-sym type source)
                         (lower-form (list (lower-sym "init" source)
                                           (lower-sym type source)
                                           value-node)
                                     source))))
      (when mutable
        (setf entries (append entries (list (lower-form (list (lower-sym "mut" source))
                                                        source)))))
      (when guard-name
        (setf entries (append entries (list (lower-form (list (lower-sym "guard" source)
                                                              (lower-sym guard-name source))
                                                        source)))))
      (lower-form entries source))))

(defvar *lower-traits-context-sink* nil
  "When bound to a single-argument function by src/modules/loader.lisp, invoked with
   the traits-context produced while lowering a module so cross-module coherence and
   impl visibility can reuse the validated impl records.")

(defvar *lower-tables-sink* nil
  "When bound to a two-argument function by src/modules/loader.lisp, invoked with
   (struct-table enum-table) produced while lowering a module so downstream modules
   can reference cross-module generic struct/enum specializations without duplicate types.")

(defvar *lower-external-structs* nil
  "External struct layout entries ((name . fields) ...) supplied by the linker (#177).")

(defvar *lower-external-enums* nil
  "External enum layout entries ((name . variants) ...) supplied by the linker (#177).")

(defun lower-module-node (node)
  "Lower one surface (module ...) node into one Core IR (ir-module ...) node."
  (let* ((kids (node-children node))
         (name-node (second kids))
         (name (node-symbol-name name-node))
         (members (cddr kids))
         (version-node nil)
         (exports-node nil)
         (actor-entries-node nil)
         (thread-entries-node nil)
         (records '())
         (declarations '())
         (arrays '())
         (enums '())
         (globals '())
         (externs '())
         (callbacks '())
         (table '()))
    (when (null name)
      (lower-diag name-node
                  :expected "a module name symbol"
                  :found (lower-describe name-node)
                  :message "A surface module must name itself with a symbol."
                  :repair-hint "write (module name (version \"0.1\") ...)")
      (return-from lower-module-node nil))
    ;; Pre-collect struct, array, enum declarations so def-callback, def-extern, and
    ;; def-fn can reference structs declared anywhere in the module.
    (dolist (member members)
      (when (lower-def-struct-form-p member)
        (let ((record (lower-def-struct-record member)))
          (when record
            (push (cons :struct record) declarations)
            (push (cons (first record) (second record)) *lower-struct-table*))))
      (when (lower-def-array-form-p member)
        (let ((record (lower-def-array-record member)))
          (when record
            (push (cons :array record) declarations)
            (push (cons (first record) (cons (second record) (third record))) arrays))))
      (when (lower-def-enum-form-p member)
        (let ((record (lower-def-enum-record member)))
          (when record
            (push (cons :enum record) declarations)
            (push (cons (first record) (second record)) enums)))))
    (setf declarations (nreverse declarations))
    (setf *lower-struct-table*
          (append (mapcar (lambda (declaration)
                            (cons (first (cdr declaration)) (second (cdr declaration))))
                          (remove-if-not (lambda (declaration) (eq (car declaration) :struct))
                                         declarations))
                  *lower-external-structs*))
    (setf *lower-array-table* (nreverse arrays))
    (setf *lower-enum-table* (append (nreverse enums) *lower-external-enums*))
    (when *lower-tables-sink*
      (funcall *lower-tables-sink* *lower-struct-table* *lower-enum-table*))
    ;; Collect callbacks before externs and functions so (callback name) resolves in any order.
    (dolist (member members)
      (when (lower-def-callback-form-p member)
        (let ((record (lower-parse-def-callback member)))
          (when record
            (if (assoc (first record) callbacks :test #'string=)
                (lower-diag (sixth record)
                            :expected "a unique callback name"
                            :found (first record)
                            :message (format nil "The callback name ~A is already declared in this module."
                                             (first record))
                            :repair-hint "rename the callback or remove the duplicate declaration"
                            :code "DRG-E3003")
                (push record callbacks))))))
    (setf callbacks (nreverse callbacks))
    (setf *lower-callback-table* callbacks)
    (let ((fields-table (lower-struct-fields-alist)))
      (dolist (member members)
        (when (lower-def-fn-form-p member)
          (let ((record (lower-parse-def-fn member)))
            (when record
              (push record records)
              (push (cons (first record)
                          (list (second record) (third record) (fourth record)))
                    table))))
        (when (lower-def-extern-form-p member)
          (let ((record (lower-parse-def-extern member)))
            (when record
              (let* ((ext-name (first record))
                     (ext-params (second record))
                     (ext-ret (third record))
                     (ext-effects (fourth record))
                     (sret-p (ir-c-abi-struct-p ext-ret fields-table))
                     (eff-params (if sret-p (cons (list "_sret" ext-ret) ext-params) ext-params))
                     (eff-ret (if sret-p "unit" ext-ret)))
                (push record externs)
                (push (list ext-name eff-params eff-ret ext-effects
                            ext-name :extern nil)
                      table)))))
        (when (lower-def-global-form-p member)
          (let ((record (lower-def-global-record member)))
            (when record
              (push record globals))))))
    (setf globals (nreverse globals))
    (setf externs (nreverse externs))
    (let ((seen '()))
      (dolist (record globals)
        (cond
          ((assoc (first record) records :test #'string=)
           (lower-diag (fourth record)
                       :expected "a distinct module level name"
                       :found (first record)
                       :message (format nil "The name ~A is already declared by def-fn in this module."
                                        (first record))
                       :repair-hint "rename the constant or the function"
                       :code "DRG-E3003"))
          ((member (first record) seen :test #'string=)
           (lower-diag (fourth record)
                       :expected "a distinct module level name"
                       :found (first record)
                       :message (format nil "The name ~A is declared by two module globals."
                                        (first record))
                       :repair-hint "rename one of the two globals or remove it"
                       :code "DRG-E3003"))
          (t (push (first record) seen)))))
    (setf *lower-const-table* (mapcar (lambda (record)
                                        (list (first record) (second record) (third record)))
                                      globals))
    (setf records (nreverse records))
    (setf *lower-fn-table* (append (nreverse table) *lower-import-fn-table*))
    (dolist (member members)
      (let ((head (and (node-list-p member)
                       (node-symbol-name (first (node-children member))))))
        (cond
          ((null head)
           (lower-diag member
                       :expected "a module member headed by a symbol"
                       :found (lower-describe member)
                       :message "A surface module member must be a list headed by a symbol."
                       :repair-hint "use version, exports, imports, or def-fn"))
          ((string= head "version") (setf version-node member))
          ((string= head "exports") (setf exports-node member))
          ((string= head "actor-entries") (setf actor-entries-node member))
          ((string= head "thread-entries") (setf thread-entries-node member))
          ((string= head "imports")
           (when (and (rest (node-children member))
                      (null *lower-import-modules*))
             (lower-diag member
                         :expected "(imports)"
                         :found (lower-describe member)
                         :message "Imports are outside the v0.1 lowering subset."
                         :repair-hint "write an empty (imports) member")))
          ;; A (def-test name expr) member carries a built-in test of issue #80. It is
          ;; stripped here, so check, build, and run emit artifacts that carry no test
          ;; code: src/test-runner.lisp is the only consumer of the blocks, and the
          ;; lowered module of a tested source is the module without the blocks.
          ((member head '("def-fn" "def-extern" "def-callback" "def-struct" "def-array"
                          "def-enum" "def-const" "def-global" "def-test")
                   :test #'string=)
           nil)
          (t
           (lower-diag member
                       :expected '("version" "exports" "imports" "def-fn" "def-extern"
                                   "def-callback" "def-struct" "def-array" "def-enum"
                                   "def-const" "def-global" "def-test")
                       :found head
                       :message (format nil "The surface member ~A is outside the v0.1 lowering subset."
                                        head)
                       :repair-hint "use version, exports, imports, def-fn, def-extern, def-callback, def-struct, def-array, def-enum, def-const, def-global, or def-test")))))
    (let* ((*lower-ownership-used-p* (lower-node-uses-ownership-p node))
           (*lower-scope-index* 0)
           (user-fn-nodes (append (mapcar #'lower-build-ir-fn records)
                                  (nreverse *lower-closure-fns*)))
           (fn-nodes (if *lower-dyn-wrappers*
                         (append user-fn-nodes (lower-dyn-wrapper-nodes))
                         user-fn-nodes))
           (closure-declarations (mapcar (lambda (record) (cons :struct record))
                                         (nreverse *lower-closure-types*)))
           (dyn-box-declarations (when *lower-dyn-box-types*
                                   (mapcar (lambda (pair) (cons :struct (cdr pair)))
                                           (sort (copy-list *lower-dyn-box-types*)
                                                 #'string< :key #'car))))
           (all-declarations (append declarations closure-declarations dyn-box-declarations))
           (types-member (if all-declarations
                             (lower-types-member all-declarations node)
                             (lower-form (list (lower-sym "types" node)) node)))
           (traits-member (when *lower-dyn-traits-used*
                            (lower-dyn-traits-member node)))
           (vtables-member (when *lower-dyn-vtables*
                             (lower-dyn-vtables-member node)))
           (externs-member (when externs
                             (lower-form (cons (lower-sym "externs" node)
                                               (mapcar #'lower-build-ir-extern externs))
                                         node)))
           (callbacks-member (when callbacks
                               (lower-form (cons (lower-sym "callbacks" node)
                                                 (mapcar #'lower-build-ir-callback callbacks))
                                           node)))
           (version-member (or version-node
                               (lower-form (list (lower-sym "version" node)
                                                 (lower-string "0.1" node))
                                           node))))
      (let ((head-forms (list (lower-sym "ir-module" node)
                              (lower-sym name node)
                              version-member
                              (lower-form (list (lower-sym "imports" node)) node))))
        (lower-form
         (append head-forms
                 (if externs-member (list externs-member) '())
                 (if callbacks-member (list callbacks-member) '())
                 (list (lower-form (cons (lower-sym "globals" node)
                                         (mapcar (lambda (record) (lower-global-entry record node))
                                                 globals))
                                   node)
                       types-member)
                 (if traits-member (list traits-member) '())
                 (if vtables-member (list vtables-member) '())
                 (list (lower-form (cons (lower-sym "fns" node) fn-nodes) node)
                       (lower-exports-member exports-node node))
                 (if actor-entries-node (list actor-entries-node) '())
                 (if thread-entries-node (list thread-entries-node) '()))
         node)))))

;;; -------------------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------------------

(defun lower-module (nodes &key import-fn-table import-modules
                              import-traits private-traits
                              import-impls import-types module-name
                              extra-generic-requests external-generic-types
                              external-generics external-structs external-enums
                              (contracts *lower-contracts-mode*))
  "Lower surface Drogen module AST NODES into one Core IR (ir-module ...) node.
   Macros are expanded first by the deterministic expander of stage expander, so the
   lowering always sees the same expanded tree. Returns (values ir-node diagnostics).
   ir-node is nil whenever any diagnostic was recorded, so a rejected module never
   yields a partial Core IR tree. IMPORT-FN-TABLE and IMPORT-MODULES are supplied by the
   multi-module linker of issue #69 to resolve qualified and unqualified references into
   the imported modules; both default to nil, which keeps a single module lowering
   unchanged. IMPORT-TRAITS, PRIVATE-TRAITS, IMPORT-IMPLS, IMPORT-TYPES, and MODULE-NAME
   are supplied by the linker for cross-module traits and coherence (#173).
   EXTRA-GENERIC-REQUESTS, EXTERNAL-GENERIC-TYPES, EXTERNAL-GENERICS, EXTERNAL-STRUCTS,
   and EXTERNAL-ENUMS are supplied by the linker for cross-module generics (#177).
   CONTRACTS is :check or :strip and selects whether contract clauses lower to trap
   checks or are removed; it defaults to the enclosing *lower-contracts-mode*."
  (let ((*lower-diagnostics* nil)
        (*lower-contracts-mode* contracts)
        (*lower-locals* nil)
        (*lower-temp-index* 0)
        (*lower-fn-table* nil)
        (*lower-import-fn-table* import-fn-table)
        (*lower-import-modules* import-modules)
        (*lower-struct-table* nil)
        (*lower-array-table* nil)
        (*lower-enum-table* nil)
        (*lower-external-structs* external-structs)
        (*lower-external-enums* external-enums)
        (*lower-const-table* nil)
        (*lower-loop-bindings* nil)
        (*lower-defer-frames* nil)
        (*lower-closure-types* nil)
        (*lower-closure-fns* nil)
        (*lower-closure-index* 0)
        (*lower-closure-outer-names* nil)
        (*lower-callback-table* nil)
        (*lower-traits-context* nil)
        (*lower-dyn-traits-used* nil)
        (*lower-dyn-vtables* nil)
        (*lower-dyn-wrappers* nil)
        (*lower-dyn-box-types* nil)
        (*lower-dyn-var-types* nil)
        (*lower-dyn-fn-param-types* nil)
        (*lower-current-fn-effects* nil))
    (multiple-value-bind (expanded trace expander-diagnostics) (expand-module nodes)
      (declare (ignore trace))
      (if expander-diagnostics
          (values nil expander-diagnostics)
          ;; Stage 2 traits & bounded generics (#173): validate def-trait, def-impl,
          ;; orphan/coherence rules, bounded generic params [t: eq hash], unqualified
          ;; trait calls, and effect propagation before monomorphization. Modules with
          ;; no traits, impls, bounds, or imported trait references come back eq.
          (multiple-value-bind (traits-prepared traits-ctx traits-pre-diags)
              (traits-elaborate-pre-monomorph expanded
                                              :import-fn-table import-fn-table
                                              :import-traits import-traits
                                              :private-traits private-traits
                                              :import-impls import-impls
                                              :import-types import-types
                                              :module-name module-name)
            (if traits-pre-diags
                (values nil traits-pre-diags)
                (progn
                  (when (and traits-ctx *lower-traits-context-sink*)
                    (funcall *lower-traits-context-sink* traits-ctx))
                  ;; Deterministic monomorphization of issues #87 and #177 runs on the
                  ;; surface AST right before lowering. Non-generic modules come back eq.
                  (multiple-value-bind (monomorphic generic-diagnostics)
                      (monomorphize-module
                       traits-prepared
                       :exempt-decl-names (and traits-ctx
                                               (traits-emitted-fn-names traits-ctx))
                       :extra-requests extra-generic-requests
                       :external-types external-generic-types
                       :external-generics external-generics)
                    (if generic-diagnostics
                        (values nil generic-diagnostics)
                        ;; Rewrite remaining qualified trait calls produced when
                        ;; monomorphization substituted bounded type parameters.
                        ;; Returns monomorphic eq when traits-ctx is nil.
                        (multiple-value-bind (traited traits-post-diags)
                            (traits-rewrite-post-monomorph monomorphic traits-ctx)
                          (if traits-post-diags
                              (values nil traits-post-diags)
                              ;; Associated function elaboration of issue #175.
                              (multiple-value-bind (elaborated assoc-diagnostics)
                                  (assoc-fn-elaborate-module traited
                                                             :import-fn-table import-fn-table)
                                (if assoc-diagnostics
                                    (values nil assoc-diagnostics)
                                    ;; Compile-time evaluation of issue #176.
                                    (multiple-value-bind (folded comptime-diagnostics)
                                        (comptime-eval-module elaborated)
                                      (if comptime-diagnostics
                                          (values nil comptime-diagnostics)
                                          (let ((*lower-traits-context* traits-ctx))
                                            (lower-monomorphic-module folded)))))))))))))))))

(defun lower-monomorphic-module (expanded)
  "Lower the monomorphized surface AST EXPANDED into one Core IR (ir-module ...) node.
   Returns (values ir-node diagnostics). It is the second half of lower-module, split out
   so the generic pass of issue #87 sits between the expander and the lowering."
  (let ((modules (remove-if-not #'lower-module-form-p expanded))
        (others (remove-if #'lower-module-form-p expanded)))
    (cond
      ((null modules)
       (lower-diag nil
                   :expected "one (module ...) form"
                   :found "no surface module form"
                   :message "Lowering requires exactly one surface module form."
                   :repair-hint "wrap the program in (module name (version \"0.1\") ...)")
       (values nil (nreverse *lower-diagnostics*)))
      ((rest modules)
       (lower-diag (second modules)
                   :expected "one (module ...) form"
                   :found "more than one surface module form"
                   :message "Lowering accepts exactly one surface module form."
                   :repair-hint "remove the extra module form")
       (values nil (nreverse *lower-diagnostics*)))
      (t
       (dolist (other others)
         (lower-diag other
                     :expected "a surface module form"
                     :found (lower-describe other)
                     :message "A top level form outside the module is not lowered."
                     :repair-hint "remove the form or move it inside the module"))
       (let ((ir (lower-module-node (first modules))))
         (if *lower-diagnostics*
             (values nil (nreverse *lower-diagnostics*))
             (values ir nil)))))))

(defun lower-source (source &key (file "<input>") (contracts *lower-contracts-mode*))
  "Read surface SOURCE text, expand its macros, and lower it to Core IR.
   Returns (values ir-node diagnostics). Reader diagnostics of stage reader and expander
   diagnostics of stage expander are returned as recorded. CONTRACTS is forwarded to
   lower-module."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (if reader-diagnostics
        (values nil reader-diagnostics)
        (lower-module nodes :contracts contracts))))
