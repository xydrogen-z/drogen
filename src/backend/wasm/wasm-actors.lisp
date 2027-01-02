;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Guest WebAssembly executor for isolated-arena actors, typed channels, and the
;;; deterministic cooperative scheduler (issue #187, docs/ACTORS.md).
;;;
;;; Zero host imports for scheduling, zero Wasm threads, zero shared memory: the entire
;;; actor table, channel table, bounded ring buffers, disjoint per-actor arenas, ready
;;; queue, trace buffer, and explicit pc-branch state-machine executor live inside the
;;; single 64 KiB linear memory page and Code section of the emitted module.
;;;
;;; Fixed memory layout (identical semantics to include/drogen_rt.h):
;;;   0x8000..0xBFFF  16 disjoint actor arenas, 1024 bytes each ([0,512) data, [512,1024) frame)
;;;   0xC000..0xDFFF  32 channel ring buffers, 64 * 4 = 256 bytes each
;;;   0xE000..0xE03F  scheduler header (14 i32 words)
;;;   0xE040..0xE07F  ready queue (16 i32 handles)
;;;   0xE080..0xE47F  actor table (16 slots * 64 bytes)
;;;   0xE480..0xE87F  channel table (32 slots * 32 bytes)
;;;   0xE880..0xFC7F  trace buffer (256 records * 20 bytes)

(defparameter *wa-actor-max-handles* 16)
(defparameter *wa-chan-max-handles* 32)
(defparameter *wa-chan-max-cap* 64)
(defparameter *wa-sched-quantum* 1024)
(defparameter *wa-actor-arena-base* 32768)
(defparameter *wa-actor-arena-size* 1024)
(defparameter *wa-actor-heap-limit* 512)
(defparameter *wa-actor-frame-off* 512)
(defparameter *wa-chan-ring-base* 49152)
(defparameter *wa-trace-max* 256)

;;; Scheduler header offsets (0xE000 = 57344)
(defparameter *wa-sched-base* 57344)
(defparameter *wa-off-init* 0)
(defparameter *wa-off-cur* 4)
(defparameter *wa-off-fuel* 8)
(defparameter *wa-off-quantum* 12)
(defparameter *wa-off-seed* 16)
(defparameter *wa-off-step* 20)
(defparameter *wa-off-rq-head* 24)
(defparameter *wa-off-rq-len* 28)
(defparameter *wa-off-rq-dirty* 32)
(defparameter *wa-off-last-err* 36)
(defparameter *wa-off-trace-en* 40)
(defparameter *wa-off-trace-cnt* 44)
(defparameter *wa-off-entry-cnt* 48)
(defparameter *wa-off-dl-mask* 52)

(defparameter *wa-rq-base* 57408)     ; 0xE040
(defparameter *wa-actors-base* 57472) ; 0xE080 (16 * 64 = 1024)
(defparameter *wa-chans-base* 58496)  ; 0xE480 (32 * 32 = 1024)
(defparameter *wa-trace-base* 59520)  ; 0xE880 (256 * 20 = 5120)

;;; Actor slot field offsets (stride 64)
(defparameter *wa-a-used* 0)
(defparameter *wa-a-gen* 4)
(defparameter *wa-a-state* 8)
(defparameter *wa-a-entry* 12)
(defparameter *wa-a-arg* 16)
(defparameter *wa-a-result* 20)
(defparameter *wa-a-mbox-tx* 24)
(defparameter *wa-a-mbox-rx* 28)
(defparameter *wa-a-stop-req* 32)
(defparameter *wa-a-pc* 36)
(defparameter *wa-a-wkind* 40)
(defparameter *wa-a-wtarget* 44)
(defparameter *wa-a-wptr* 48)
(defparameter *wa-a-wstat* 52)
(defparameter *wa-a-heap* 56)
(defparameter *wa-a-qleft* 60)

;;; Channel slot field offsets (stride 32)
(defparameter *wa-c-used* 0)
(defparameter *wa-c-gen* 4)
(defparameter *wa-c-cap* 8)
(defparameter *wa-c-head* 12)
(defparameter *wa-c-count* 16)
(defparameter *wa-c-tx-open* 20)
(defparameter *wa-c-rx-open* 24)
(defparameter *wa-c-stride* 28)

;;; conc-err values
(defparameter *wa-ac-again* -1)
(defparameter *wa-ac-ok* 0)
(defparameter *wa-ac-full* 1)
(defparameter *wa-ac-empty* 2)
(defparameter *wa-ac-closed* 3)
(defparameter *wa-ac-stopped* 4)
(defparameter *wa-ac-bad-handle* 5)
(defparameter *wa-ac-resource-limit* 6)
(defparameter *wa-ac-invalid-arg* 7)
(defparameter *wa-ac-arena-bounds* 8)
(defparameter *wa-ac-deadlock* 9)
(defparameter *wa-ac-fuel-exhausted* 10)

;;; Actor states, wait kinds, step return codes, trace events
(defparameter *wa-act-ready* 1)
(defparameter *wa-act-blocked* 2)
(defparameter *wa-act-terminal* 3)

(defparameter *wa-wait-none* 0)
(defparameter *wa-wait-send* 1)
(defparameter *wa-wait-recv* 2)
(defparameter *wa-wait-join* 3)

(defparameter *wa-step-done* 0)
(defparameter *wa-step-yield* 1)
(defparameter *wa-step-blocked* 2)
(defparameter *wa-step-stopped* 3)
(defparameter *wa-step-trap* 4)

(defparameter *wa-ev-spawn* 0)
(defparameter *wa-ev-run* 1)
(defparameter *wa-ev-yield* 2)
(defparameter *wa-ev-block* 3)
(defparameter *wa-ev-wake* 4)
(defparameter *wa-ev-send* 5)
(defparameter *wa-ev-recv* 6)
(defparameter *wa-ev-close* 7)
(defparameter *wa-ev-stop* 8)
(defparameter *wa-ev-term* 9)
(defparameter *wa-ev-trap* 10)
(defparameter *wa-ev-quiet* 11)

;;; Module-level compilation state
(defvar *wasm-actor-used* nil
  "True when the module declares (actor-entries ...) or references any actor built-in.")
(defvar *wasm-actor-entries* nil
  "Ordered list of actor entry function names from (actor-entries ...).")
(defvar *wasm-actor-quantum* nil
  "Optional --actor-quantum override.")
(defvar *wasm-actor-seed* nil
  "Optional --actor-seed override.")
(defvar *wasm-actor-trace* nil
  "True when --actor-trace is enabled.")
(defvar *wasm-actor-max-fuel* nil
  "Optional initial scheduler fuel budget.")
(defvar *wasm-actor-fn-indices* nil
  "Alist mapping internal guest actor helper name strings to Wasm function indices.")
(defvar *wasm-actor-step-mode* nil
  "True while lowering an actor entry function body into a resumable state machine.")

(defparameter *wa-helper-names*
  '("wa_zero"
    "wa_init"
    "wa_trace_push"
    "wa_slot_base"
    "wa_chan_base"
    "wa_arena_base"
    "wa_lookup_actor"
    "wa_lookup_tx"
    "wa_lookup_rx"
    "wa_check_ptr"
    "wa_arena_alloc"
    "wa_rq_push"
    "wa_rq_pop"
    "wa_wake_matching"
    "wa_chan_release"
    "wa_chan_alloc"
    "wa_chan_new"
    "wa_chan_send_nb"
    "wa_chan_send"
    "wa_chan_try_send"
    "wa_chan_recv_nb"
    "wa_chan_recv"
    "wa_chan_try_recv"
    "wa_chan_close_tx"
    "wa_chan_close_rx"
    "wa_chan_len"
    "wa_actor_spawn"
    "wa_actor_self"
    "wa_actor_stop"
    "wa_actor_yield"
    "wa_sched_fuel"
    "wa_actor_finish"
    "wa_actor_join_nb"
    "wa_actor_step"
    "wa_run_scheduler"
    "wa_actor_join")
  "Fixed order of guest WebAssembly actor helper functions.")

(defparameter *wa-builtin-helper-map*
  '(("chan-new" . "wa_chan_new")
    ("chan-send" . "wa_chan_send")
    ("chan-try-send" . "wa_chan_try_send")
    ("chan-recv" . "wa_chan_recv")
    ("chan-try-recv" . "wa_chan_try_recv")
    ("chan-len" . "wa_chan_len")
    ("actor-spawn" . "wa_actor_spawn")
    ("actor-self" . "wa_actor_self")
    ("actor-join" . "wa_actor_join")
    ("sched-fuel" . "wa_sched_fuel")
    ("chan-close-tx" . "wa_chan_close_tx")
    ("chan-close-rx" . "wa_chan_close_rx")
    ("actor-stop" . "wa_actor_stop")
    ("actor-yield" . "wa_actor_yield")))

(defun wa-idx (name)
  "The Wasm function index of guest actor helper NAME."
  (or (cdr (assoc name *wasm-actor-fn-indices* :test #'string=))
      (error "unknown actor helper ~A" name)))

(defun wa-builtin-index (name)
  "The Wasm function index for Core IR actor built-in NAME."
  (let ((h (cdr (assoc name *wa-builtin-helper-map* :test #'string=))))
    (and h (wa-idx h))))

(defun wa-collect-actor-entries (members)
  (let ((node (ir-member members "actor-entries"))
        (names '()))
    (when node
      (let ((kids (rest (ir-children node))))
        (when (and (= (length kids) 1) (ir-node-list-p (first kids)))
          (dolist (entry (ir-children (first kids)))
            (let ((name (ir-symbol-name entry)))
              (when name (push name names)))))))
    (nreverse names)))

(defun wa-node-references-actor-p (node)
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
         (t (some #'wa-node-references-actor-p (rest kids))))))
    (t nil)))

;;; Tiny instruction-building helpers
(defun wa-load (off)
  (list (list "i32.load" 2 off)))

(defun wa-store (off)
  (list (list "i32.store" 2 off)))

(defun wa-sget (off)
  (list (list "i32.const" (+ *wa-sched-base* off))
        (list "i32.load" 2 0)))

(defun wa-sset (off val-insns)
  (append (list (list "i32.const" (+ *wa-sched-base* off)))
          val-insns
          (list (list "i32.store" 2 0))))

(defun wa-c (n) (list (list "i32.const" n)))
(defun wa-lg (i) (list (list "local.get" i)))
(defun wa-ls (i) (list (list "local.set" i)))
(defun wa-call (name &rest arg-lists)
  (append (apply #'append arg-lists)
          (list (list "call" (wa-idx name)))))

(defun wa-field-get (base-i off)
  (list (list "local.get" base-i) (list "i32.load" 2 off)))

(defun wa-field-set (base-i off val-insns)
  (append (list (list "local.get" base-i))
          val-insns
          (list (list "i32.store" 2 off))))

(defun wa-if (cond-insns then-insns &optional else-insns (result :void))
  (append cond-insns
          (list (list "if" result))
          then-insns
          (when else-insns (cons (list "else") else-insns))
          (list (list "end"))))

(defun wa-mk-fn (name params locals ret insns)
  (make-wasm-function
   :name name
   :node nil
   :params (mapcar (lambda (p) (cons p "i32")) params)
   :locals (mapcar (lambda (l) (cons l "i32")) locals)
   :return-type ret
   :body-nodes '()
   :instructions insns
   :index (wa-idx name)))

(defun wa-build-helpers (functions)
  "Build all 36 guest Wasm actor helper functions."
  (let ((init-fuel (or *wasm-actor-max-fuel* 65536))
        (init-quantum (or *wasm-actor-quantum* *wa-sched-quantum*))
        (init-seed (or *wasm-actor-seed* 0))
        (init-trace (if *wasm-actor-trace* 1 0))
        (entry-count (length *wasm-actor-entries*)))
    (list
     ;; 0: wa_zero(ptr, bytes) -> unit
     ;; locals: i=2
     (wa-mk-fn "wa_zero" '("ptr" "bytes") '("i") "unit"
       (append
        (wa-c 0) (wa-ls 2)
        (list (list "block" :void)
              (list "loop" :void)
              (list "local.get" 2) (list "local.get" 1) (list "i32.ge_u") (list "br_if" 1)
              (list "local.get" 0) (list "local.get" 2) (list "i32.add")
              (list "i32.const" 0) (list "i32.store" 2 0)
              (list "local.get" 2) (list "i32.const" 4) (list "i32.add") (list "local.set" 2)
              (list "br" 0)
              (list "end")
              (list "end"))))

     ;; 1: wa_init() -> unit
     (wa-mk-fn "wa_init" '() '() "unit"
       (wa-if
        (append (wa-sget *wa-off-init*) (list (list "i32.eqz")))
        (append
         (wa-call "wa_zero" (wa-c *wa-sched-base*) (wa-c 3200))
         (wa-call "wa_zero" (wa-c *wa-actor-arena-base*) (wa-c (* *wa-actor-max-handles* *wa-actor-arena-size*)))
         (wa-call "wa_zero" (wa-c *wa-chan-ring-base*) (wa-c (* *wa-chan-max-handles* *wa-chan-max-cap* 4)))
         (wa-sset *wa-off-init* (wa-c 1))
         (wa-sset *wa-off-fuel* (wa-c init-fuel))
         (wa-sset *wa-off-quantum* (wa-c init-quantum))
         (wa-sset *wa-off-seed* (wa-c init-seed))
         (wa-sset *wa-off-trace-en* (wa-c init-trace))
         (wa-sset *wa-off-entry-cnt* (wa-c entry-count)))))

     ;; 2: wa_trace_push(ev_flags, actor, val) -> unit
     ;; locals: cnt=3, base=4
     (wa-mk-fn "wa_trace_push" '("ev" "actor" "val") '("cnt" "base") "unit"
       (wa-if
        (wa-sget *wa-off-trace-en*)
        (append
         (wa-sget *wa-off-trace-cnt*) (wa-ls 3)
         (wa-if
          (append (wa-lg 3) (wa-c *wa-trace-max*) (list (list "i32.lt_s")))
          (append
           (wa-c *wa-trace-base*) (wa-lg 3) (wa-c 20) (list (list "i32.mul") (list "i32.add")) (wa-ls 4)
           (wa-field-set 4 0 (wa-sget *wa-off-step*))
           (wa-field-set 4 4 (wa-lg 0))
           (wa-field-set 4 8 (wa-lg 1))
           (wa-field-set 4 12 (wa-sget *wa-off-fuel*))
           (wa-field-set 4 16 (wa-if (append (wa-lg 0) (wa-c #x100) (list (list "i32.and")))
                                     (wa-lg 2) (wa-c 0) :i32))
           (wa-sset *wa-off-trace-cnt* (append (wa-lg 3) (wa-c 1) (list (list "i32.add")))))))))

     ;; 3: wa_slot_base(slot) -> i32
     (wa-mk-fn "wa_slot_base" '("slot") '() "i32"
       (append (wa-c *wa-actors-base*) (wa-lg 0) (wa-c 64)
               (list (list "i32.mul") (list "i32.add"))))

     ;; 4: wa_chan_base(slot) -> i32
     (wa-mk-fn "wa_chan_base" '("slot") '() "i32"
       (append (wa-c *wa-chans-base*) (wa-lg 0) (wa-c 32)
               (list (list "i32.mul") (list "i32.add"))))

     ;; 5: wa_arena_base(slot) -> i32
     (wa-mk-fn "wa_arena_base" '("slot") '() "i32"
       (append (wa-c *wa-actor-arena-base*) (wa-lg 0) (wa-c *wa-actor-arena-size*)
               (list (list "i32.mul") (list "i32.add"))))

     ;; 6: wa_lookup_actor(handle) -> slot or -1
     ;; locals: idx=1, slot=2, gen=3, ab=4
     (wa-mk-fn "wa_lookup_actor" '("h") '("idx" "slot" "gen" "ab") "i32"
       (append
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.le_s")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 0) (wa-c 1) (list (list "i32.sub")) (wa-ls 1)
        (wa-lg 1) (wa-c *wa-actor-max-handles*) (list (list "i32.rem_s")) (wa-ls 2)
        (wa-lg 1) (wa-c *wa-actor-max-handles*) (list (list "i32.div_s")) (wa-ls 3)
        (wa-call "wa_slot_base" (wa-lg 2)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-a-used*) (list (list "i32.eqz")))
               (append (wa-c -1) (list (list "return"))))
        (wa-if (append (wa-field-get 4 *wa-a-gen*) (wa-lg 3) (list (list "i32.ne")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 2)))

     ;; 7: wa_lookup_tx(handle) -> slot or -1
     ;; locals: idx=1, rem=2, gen=3, cb=4
     (wa-mk-fn "wa_lookup_tx" '("h") '("idx" "rem" "gen" "cb") "i32"
       (append
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.le_s")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 0) (wa-c 1) (list (list "i32.sub")) (wa-ls 1)
        (wa-lg 1) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.rem_s")) (wa-ls 2)
        (wa-lg 1) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.div_s")) (wa-ls 3)
        (wa-if (append (wa-lg 2) (wa-c *wa-chan-max-handles*) (list (list "i32.ge_s")))
               (append (wa-c -1) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 2)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-c-used*) (list (list "i32.eqz")))
               (append (wa-c -1) (list (list "return"))))
        (wa-if (append (wa-field-get 4 *wa-c-gen*) (wa-lg 3) (list (list "i32.ne")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 2)))

     ;; 8: wa_lookup_rx(handle) -> slot or -1
     ;; locals: idx=1, rem=2, gen=3, slot=4, cb=5
     (wa-mk-fn "wa_lookup_rx" '("h") '("idx" "rem" "gen" "slot" "cb") "i32"
       (append
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.le_s")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 0) (wa-c 1) (list (list "i32.sub")) (wa-ls 1)
        (wa-lg 1) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.rem_s")) (wa-ls 2)
        (wa-lg 1) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.div_s")) (wa-ls 3)
        (wa-if (append (wa-lg 2) (wa-c *wa-chan-max-handles*) (list (list "i32.lt_s")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 2) (wa-c *wa-chan-max-handles*) (list (list "i32.sub")) (wa-ls 4)
        (wa-call "wa_chan_base" (wa-lg 4)) (wa-ls 5)
        (wa-if (append (wa-field-get 5 *wa-c-used*) (list (list "i32.eqz")))
               (append (wa-c -1) (list (list "return"))))
        (wa-if (append (wa-field-get 5 *wa-c-gen*) (wa-lg 3) (list (list "i32.ne")))
               (append (wa-c -1) (list (list "return"))))
        (wa-lg 4)))

     ;; 9: wa_check_ptr(ptr, size) -> conc-err
     ;; locals: cur=2, slot=3, base=4
     (wa-mk-fn "wa_check_ptr" '("ptr" "size") '("cur" "slot" "base") "i32"
       (append
        (wa-if (append (wa-lg 0) (list (list "i32.eqz")))
               (append (wa-c *wa-ac-invalid-arg*) (list (list "return"))))
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-arena-bounds*) (list (list "return"))))
        (wa-sget *wa-off-cur*) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c 0) (list (list "i32.gt_s")))
          (append
           (wa-call "wa_lookup_actor" (wa-lg 2)) (wa-ls 3)
           (wa-if (append (wa-lg 3) (wa-c 0) (list (list "i32.lt_s")))
                  (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
           (wa-call "wa_arena_base" (wa-lg 3)) (wa-ls 4)
           (wa-if (append (wa-lg 0) (wa-lg 4) (list (list "i32.lt_u")))
                  (append (wa-c *wa-ac-arena-bounds*) (list (list "return"))))
           (wa-if (append (wa-lg 0) (wa-lg 1) (list (list "i32.add"))
                          (wa-lg 4) (wa-c *wa-actor-arena-size*) (list (list "i32.add"))
                          (list (list "i32.gt_u")))
                  (append (wa-c *wa-ac-arena-bounds*) (list (list "return"))))
           (wa-c *wa-ac-ok*) (list (list "return"))))
        (wa-if (append (wa-lg 0) (wa-lg 1) (list (list "i32.add"))
                       (list (list "memory.size" 0)) (wa-c 65536) (list (list "i32.mul"))
                       (list (list "i32.gt_u")))
               (append (wa-c *wa-ac-arena-bounds*) (list (list "return"))))
        (wa-c *wa-ac-ok*)))

     ;; 10: wa_arena_alloc(size) -> ptr
     ;; locals: cur=1, slot=2, ab=3, base=4, aligned=5, end=6
     (wa-mk-fn "wa_arena_alloc" '("size") '("cur" "slot" "ab" "base" "aligned" "end") "i32"
       (append
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.lt_s")))
               (list (list "unreachable")))
        (wa-call "wa_init")
        (wa-sget *wa-off-cur*) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c 0) (list (list "i32.gt_s")))
          (append
           (wa-call "wa_lookup_actor" (wa-lg 1)) (wa-ls 2)
           (wa-if (append (wa-lg 2) (wa-c 0) (list (list "i32.lt_s")))
                  (list (list "unreachable")))
           (wa-call "wa_slot_base" (wa-lg 2)) (wa-ls 3)
           (wa-call "wa_arena_base" (wa-lg 2)) (wa-ls 4)
           (wa-field-get 3 *wa-a-heap*) (wa-c 7) (list (list "i32.add"))
           (wa-c -8) (list (list "i32.and")) (wa-ls 5)
           (wa-lg 5) (wa-lg 0) (list (list "i32.add")) (wa-ls 6)
           (wa-if (append (wa-lg 6) (wa-c *wa-actor-heap-limit*) (list (list "i32.gt_u")))
                  (list (list "unreachable")))
           (wa-if (append (wa-lg 6) (wa-lg 5) (list (list "i32.lt_u")))
                  (list (list "unreachable")))
           (wa-field-set 3 *wa-a-heap* (wa-lg 6))
           (wa-lg 4) (wa-lg 5) (list (list "i32.add")) (list (list "return"))))
        ;; Supervisor heap uses global 0 (clamped below 0x8000 actor arena region)
        (list (list "global.get" *wasm-arena-global-index*))
        (wa-c 7) (list (list "i32.add")) (wa-c -8) (list (list "i32.and")) (wa-ls 5)
        (wa-lg 5) (wa-lg 0) (list (list "i32.add")) (wa-ls 6)
        (wa-if (append (wa-lg 6) (wa-c *wa-actor-arena-base*) (list (list "i32.gt_u")))
               (list (list "unreachable")))
        (wa-lg 6) (list (list "global.set" *wasm-arena-global-index*))
        (wa-lg 5)))

     ;; 11: wa_rq_push(handle) -> unit
     ;; locals: len=1, tail=2
     (wa-mk-fn "wa_rq_push" '("h") '("len" "tail") "unit"
       (append
        (wa-sget *wa-off-rq-len*) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c *wa-actor-max-handles*) (list (list "i32.lt_s")))
          (append
           (wa-sget *wa-off-rq-head*) (wa-lg 1) (list (list "i32.add"))
           (wa-c *wa-actor-max-handles*) (list (list "i32.rem_u")) (wa-ls 2)
           (wa-c *wa-rq-base*) (wa-lg 2) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
           (wa-lg 0) (list (list "i32.store" 2 0))
           (wa-sset *wa-off-rq-len* (append (wa-lg 1) (wa-c 1) (list (list "i32.add"))))
           (wa-sset *wa-off-rq-dirty* (wa-c 1))))))

     ;; 12: wa_rq_pop() -> handle
     ;; locals: len=0, rot=1, r=2, h=3, tail=4, head=5
     (wa-mk-fn "wa_rq_pop" '() '("len" "rot" "r" "h" "tail" "head") "i32"
       (append
        (wa-sget *wa-off-rq-len*) (wa-ls 0)
        (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.le_s")))
               (append (wa-c 0) (list (list "return"))))
        ;; Seed rotation rule S2 (docs/ACTORS.md section 4.4)
        (wa-if (append (wa-sget *wa-off-seed*) (wa-c 0) (list (list "i32.ne"))
                       (wa-sget *wa-off-rq-dirty*) (list (list "i32.and"))
                       (wa-lg 0) (wa-c 1) (list (list "i32.gt_s")) (list (list "i32.and")))
          (append
           (wa-sget *wa-off-seed*) (wa-lg 0) (list (list "i32.rem_u")) (wa-ls 1)
           (wa-c 0) (wa-ls 2)
           (list (list "block" :void)
                 (list "loop" :void)
                 (list "local.get" 2) (list "local.get" 1) (list "i32.ge_u")
                 (list "br_if" 1))
           ;; read head
           (wa-sget *wa-off-rq-head*) (wa-ls 5)
           (wa-c *wa-rq-base*) (wa-lg 5) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
           (list (list "i32.load" 2 0)) (wa-ls 3)
           ;; advance head, decrement len
           (wa-sset *wa-off-rq-head* (append (wa-lg 5) (wa-c 1) (list (list "i32.add"))
                                             (wa-c *wa-actor-max-handles*) (list (list "i32.rem_u"))))
           (wa-sget *wa-off-rq-len*) (wa-c 1) (list (list "i32.sub")) (wa-ls 0)
           (wa-sset *wa-off-rq-len* (wa-lg 0))
           ;; push to tail
           (wa-sget *wa-off-rq-head*) (wa-lg 0) (list (list "i32.add"))
           (wa-c *wa-actor-max-handles*) (list (list "i32.rem_u")) (wa-ls 4)
           (wa-c *wa-rq-base*) (wa-lg 4) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
           (wa-lg 3) (list (list "i32.store" 2 0))
           (wa-sset *wa-off-rq-len* (append (wa-lg 0) (wa-c 1) (list (list "i32.add"))))
           (wa-lg 2) (wa-c 1) (list (list "i32.add")) (wa-ls 2)
           (list (list "br" 0)
                 (list "end")
                 (list "end"))
           (wa-sset *wa-off-rq-dirty* (wa-c 0))))
        (wa-sget *wa-off-rq-head*) (wa-ls 5)
        (wa-c *wa-rq-base*) (wa-lg 5) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
        (list (list "i32.load" 2 0)) (wa-ls 3)
        (wa-sset *wa-off-rq-head* (append (wa-lg 5) (wa-c 1) (list (list "i32.add"))
                                          (wa-c *wa-actor-max-handles*) (list (list "i32.rem_u"))))
        (wa-sset *wa-off-rq-len* (append (wa-sget *wa-off-rq-len*) (wa-c 1) (list (list "i32.sub"))))
        (wa-lg 3)))

     ;; 13: wa_wake_matching(kind, target, status) -> unit
     ;; Uses a tiny temp array in the spare tail at 0xFC80 (64 bytes = 16 i32 handles).
     ;; locals: i=3, cnt=4, ab=5, h=6, j=7, key=8, slot=9
     (wa-mk-fn "wa_wake_matching" '("kind" "target" "status")
               '("i" "cnt" "ab" "h" "j" "key" "slot") "unit"
       (let ((tarr 64640)) ; 0xFC80
         (append
          (wa-c 0) (wa-ls 3)
          (wa-c 0) (wa-ls 4)
          (list (list "block" :void) (list "loop" :void))
          (wa-lg 3) (wa-c *wa-actor-max-handles*) (list (list "i32.ge_s") (list "br_if" 1))
          (wa-call "wa_slot_base" (wa-lg 3)) (wa-ls 5)
          (wa-if (append (wa-field-get 5 *wa-a-used*)
                         (wa-field-get 5 *wa-a-state*) (wa-c *wa-act-blocked*) (list (list "i32.eq") (list "i32.and"))
                         (wa-field-get 5 *wa-a-wkind*) (wa-lg 0) (list (list "i32.eq") (list "i32.and"))
                         (wa-field-get 5 *wa-a-wtarget*) (wa-lg 1) (list (list "i32.eq") (list "i32.and")))
            (append
             (wa-field-get 5 *wa-a-gen*) (wa-c *wa-actor-max-handles*) (list (list "i32.mul"))
             (wa-lg 3) (list (list "i32.add")) (wa-c 1) (list (list "i32.add")) (wa-ls 6)
             (wa-c tarr) (wa-lg 4) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
             (wa-lg 6) (list (list "i32.store" 2 0))
             (wa-lg 4) (wa-c 1) (list (list "i32.add")) (wa-ls 4)))
          (wa-lg 3) (wa-c 1) (list (list "i32.add")) (wa-ls 3)
          (list (list "br" 0) (list "end") (list "end"))
          ;; Insertion sort ascending (rule T2)
          (wa-c 1) (wa-ls 3)
          (list (list "block" :void) (list "loop" :void))
          (wa-lg 3) (wa-lg 4) (list (list "i32.ge_s") (list "br_if" 1))
          (wa-c tarr) (wa-lg 3) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (list (list "i32.load" 2 0)) (wa-ls 8)
          (wa-lg 3) (wa-c 1) (list (list "i32.sub")) (wa-ls 7)
          (list (list "block" :void) (list "loop" :void))
          (wa-lg 7) (wa-c 0) (list (list "i32.lt_s") (list "br_if" 1))
          (wa-c tarr) (wa-lg 7) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (list (list "i32.load" 2 0)) (wa-lg 8) (list (list "i32.le_s") (list "br_if" 1))
          (wa-c tarr) (wa-lg 7) (wa-c 1) (list (list "i32.add")) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (wa-c tarr) (wa-lg 7) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (list (list "i32.load" 2 0) (list "i32.store" 2 0))
          (wa-lg 7) (wa-c 1) (list (list "i32.sub")) (wa-ls 7)
          (list (list "br" 0) (list "end") (list "end"))
          (wa-c tarr) (wa-lg 7) (wa-c 1) (list (list "i32.add")) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (wa-lg 8) (list (list "i32.store" 2 0))
          (wa-lg 3) (wa-c 1) (list (list "i32.add")) (wa-ls 3)
          (list (list "br" 0) (list "end") (list "end"))
          ;; Wake in ascending order
          (wa-c 0) (wa-ls 3)
          (list (list "block" :void) (list "loop" :void))
          (wa-lg 3) (wa-lg 4) (list (list "i32.ge_s") (list "br_if" 1))
          (wa-c tarr) (wa-lg 3) (wa-c 4) (list (list "i32.mul") (list "i32.add"))
          (list (list "i32.load" 2 0)) (wa-ls 6)
          (wa-call "wa_lookup_actor" (wa-lg 6)) (wa-ls 9)
          (wa-if (append (wa-lg 9) (wa-c 0) (list (list "i32.ge_s")))
            (append
             (wa-call "wa_slot_base" (wa-lg 9)) (wa-ls 5)
             (wa-field-set 5 *wa-a-state* (wa-c *wa-act-ready*))
             (wa-field-set 5 *wa-a-wstat* (wa-lg 2))
             (wa-call "wa_rq_push" (wa-lg 6))
             (wa-call "wa_trace_push" (wa-c *wa-ev-wake*) (wa-lg 6) (wa-c 0))))
          (wa-lg 3) (wa-c 1) (list (list "i32.add")) (wa-ls 3)
          (list (list "br" 0) (list "end") (list "end")))))

     ;; 14: wa_chan_release(slot) -> unit
     ;; locals: cb=1
     (wa-mk-fn "wa_chan_release" '("slot") '("cb") "unit"
       (append
        (wa-call "wa_chan_base" (wa-lg 0)) (wa-ls 1)
        (wa-if (append (wa-field-get 1 *wa-c-used*)
                       (wa-field-get 1 *wa-c-tx-open*) (list (list "i32.eqz") (list "i32.and"))
                       (wa-field-get 1 *wa-c-rx-open*) (list (list "i32.eqz") (list "i32.and")))
          (append
           (wa-call "wa_zero"
                    (append (wa-c *wa-chan-ring-base*)
                            (wa-lg 0) (wa-c (* *wa-chan-max-cap* 4)) (list (list "i32.mul") (list "i32.add")))
                    (wa-c (* *wa-chan-max-cap* 4)))
           (wa-field-set 1 *wa-c-used* (wa-c 0))
           (wa-field-set 1 *wa-c-cap* (wa-c 0))
           (wa-field-set 1 *wa-c-head* (wa-c 0))
           (wa-field-set 1 *wa-c-count* (wa-c 0))
           (wa-field-set 1 *wa-c-gen* (append (wa-field-get 1 *wa-c-gen*) (wa-c 1) (list (list "i32.add"))))))))

     ;; 15: wa_chan_alloc(cap, tx_out, rx_out) -> conc-err
     ;; locals: i=3, cb=4, gen=5
     (wa-mk-fn "wa_chan_alloc" '("cap" "txp" "rxp") '("i" "cb" "gen") "i32"
       (append
        (wa-if (append (wa-lg 0) (wa-c 1) (list (list "i32.lt_s"))
                       (wa-lg 0) (wa-c *wa-chan-max-cap*) (list (list "i32.gt_s") (list "i32.or")))
               (append (wa-c *wa-ac-invalid-arg*) (list (list "return"))))
        (wa-c 0) (wa-ls 3)
        (list (list "block" :void) (list "loop" :void))
        (wa-lg 3) (wa-c *wa-chan-max-handles*) (list (list "i32.ge_s") (list "br_if" 1))
        (wa-call "wa_chan_base" (wa-lg 3)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-c-used*) (list (list "i32.eqz")))
          (append
           (wa-field-get 4 *wa-c-gen*) (wa-ls 5)
           (wa-field-set 4 *wa-c-used* (wa-c 1))
           (wa-field-set 4 *wa-c-cap* (wa-lg 0))
           (wa-field-set 4 *wa-c-head* (wa-c 0))
           (wa-field-set 4 *wa-c-count* (wa-c 0))
           (wa-field-set 4 *wa-c-tx-open* (wa-c 1))
           (wa-field-set 4 *wa-c-rx-open* (wa-c 1))
           (wa-field-set 4 *wa-c-stride* (wa-c 4))
           (wa-call "wa_zero"
                    (append (wa-c *wa-chan-ring-base*)
                            (wa-lg 3) (wa-c (* *wa-chan-max-cap* 4)) (list (list "i32.mul") (list "i32.add")))
                    (wa-c (* *wa-chan-max-cap* 4)))
           (wa-lg 1) (wa-lg 5) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.mul"))
           (wa-lg 3) (list (list "i32.add")) (wa-c 1) (list (list "i32.add"))
           (list (list "i32.store" 2 0))
           (wa-lg 2) (wa-lg 5) (wa-c (* *wa-chan-max-handles* 2)) (list (list "i32.mul"))
           (wa-c *wa-chan-max-handles*) (list (list "i32.add"))
           (wa-lg 3) (list (list "i32.add")) (wa-c 1) (list (list "i32.add"))
           (list (list "i32.store" 2 0))
           (wa-c *wa-ac-ok*) (list (list "return"))))
        (wa-lg 3) (wa-c 1) (list (list "i32.add")) (wa-ls 3)
        (list (list "br" 0) (list "end") (list "end"))
        (wa-c *wa-ac-resource-limit*)))

     ;; 16: wa_chan_new(cap, tx_ptr, rx_ptr) -> conc-err
     ;; locals: rc=3
     (wa-mk-fn "wa_chan_new" '("cap" "txp" "rxp") '("rc") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 1) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-call "wa_check_ptr" (wa-lg 2) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-lg 1) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-lg 2) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-call "wa_chan_alloc" (wa-lg 0) (wa-lg 1) (wa-lg 2))))

     ;; 17: wa_chan_send_nb(tx, payload_ptr) -> conc-err or -1
     ;; locals: slot=2, rc=3, cb=4, val=5, ridx=6, addr=7
     (wa-mk-fn "wa_chan_send_nb" '("tx" "pptr") '("slot" "rc" "cb" "val" "ridx" "addr") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_lookup_tx" (wa-lg 0)) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_check_ptr" (wa-lg 1) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 2)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-c-tx-open*) (list (list "i32.eqz"))
                       (wa-field-get 4 *wa-c-rx-open*) (list (list "i32.eqz") (list "i32.or")))
               (append (wa-c *wa-ac-closed*) (list (list "return"))))
        (wa-if (append (wa-field-get 4 *wa-c-count*) (wa-field-get 4 *wa-c-cap*) (list (list "i32.ge_s")))
               (append (wa-c *wa-ac-again*) (list (list "return"))))
        (wa-lg 1) (list (list "i32.load" 2 0)) (wa-ls 5)
        (wa-field-get 4 *wa-c-head*) (wa-field-get 4 *wa-c-count*) (list (list "i32.add"))
        (wa-field-get 4 *wa-c-cap*) (list (list "i32.rem_u")) (wa-ls 6)
        (wa-c *wa-chan-ring-base*) (wa-lg 2) (wa-c (* *wa-chan-max-cap* 4)) (list (list "i32.mul") (list "i32.add"))
        (wa-lg 6) (wa-c 4) (list (list "i32.mul") (list "i32.add")) (wa-ls 7)
        (wa-lg 7) (wa-lg 5) (list (list "i32.store" 2 0))
        (wa-field-set 4 *wa-c-count* (append (wa-field-get 4 *wa-c-count*) (wa-c 1) (list (list "i32.add"))))
        (wa-call "wa_trace_push" (wa-c (logior *wa-ev-send* #x100)) (wa-sget *wa-off-cur*) (wa-lg 5))
        (wa-call "wa_wake_matching" (wa-c *wa-wait-recv*) (wa-lg 2) (wa-c *wa-ac-ok*))
        (wa-c *wa-ac-ok*)))

     ;; 18: wa_chan_send(tx, payload_ptr) -> conc-err
     ;; locals: rc=2
     (wa-mk-fn "wa_chan_send" '("tx" "pptr") '("rc") "i32"
       (append
        (wa-call "wa_chan_send_nb" (wa-lg 0) (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c *wa-ac-again*) (list (list "i32.eq")))
               (wa-c *wa-ac-deadlock*)
               (wa-lg 2) :i32)))

     ;; 19: wa_chan_try_send(tx, payload_ptr, outcome_ptr) -> conc-err
     ;; locals: rc=3
     (wa-mk-fn "wa_chan_try_send" '("tx" "pptr" "optr") '("rc") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 2) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-lg 2) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-call "wa_chan_send_nb" (wa-lg 0) (wa-lg 1)) (wa-ls 3)
        (wa-if (append (wa-lg 3) (wa-c *wa-ac-again*) (list (list "i32.eq")))
               (append (wa-c *wa-ac-full*) (list (list "return"))))
        (wa-if (append (wa-lg 3) (list (list "i32.eqz")))
               (append (wa-lg 2) (wa-c 1) (list (list "i32.store" 2 0))))
        (wa-lg 3)))

     ;; 20: wa_chan_recv_nb(rx, out_ptr) -> conc-err or -1
     ;; locals: slot=2, rc=3, cb=4, addr=5, val=6
     (wa-mk-fn "wa_chan_recv_nb" '("rx" "optr") '("slot" "rc" "cb" "addr" "val") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_lookup_rx" (wa-lg 0)) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_check_ptr" (wa-lg 1) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 2)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-c-count*) (wa-c 0) (list (list "i32.gt_s")))
          (append
           (wa-c *wa-chan-ring-base*) (wa-lg 2) (wa-c (* *wa-chan-max-cap* 4)) (list (list "i32.mul") (list "i32.add"))
           (wa-field-get 4 *wa-c-head*) (wa-c 4) (list (list "i32.mul") (list "i32.add")) (wa-ls 5)
           (wa-lg 5) (list (list "i32.load" 2 0)) (wa-ls 6)
           (wa-lg 5) (wa-c 0) (list (list "i32.store" 2 0))
           (wa-field-set 4 *wa-c-head* (append (wa-field-get 4 *wa-c-head*) (wa-c 1) (list (list "i32.add"))
                                               (wa-field-get 4 *wa-c-cap*) (list (list "i32.rem_u"))))
           (wa-field-set 4 *wa-c-count* (append (wa-field-get 4 *wa-c-count*) (wa-c 1) (list (list "i32.sub"))))
           (wa-lg 1) (wa-lg 6) (list (list "i32.store" 2 0))
           (wa-call "wa_trace_push" (wa-c (logior *wa-ev-recv* #x100)) (wa-sget *wa-off-cur*) (wa-lg 6))
           (wa-call "wa_wake_matching" (wa-c *wa-wait-send*) (wa-lg 2) (wa-c *wa-ac-ok*))
           (wa-c *wa-ac-ok*) (list (list "return"))))
        (wa-lg 1) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-if (append (wa-field-get 4 *wa-c-tx-open*) (list (list "i32.eqz"))
                       (wa-field-get 4 *wa-c-rx-open*) (list (list "i32.eqz") (list "i32.or")))
               (append (wa-c *wa-ac-closed*) (list (list "return"))))
        (wa-c *wa-ac-again*)))

     ;; 21: wa_chan_recv(rx, out_ptr) -> conc-err
     ;; locals: rc=2
     (wa-mk-fn "wa_chan_recv" '("rx" "optr") '("rc") "i32"
       (append
        (wa-call "wa_chan_recv_nb" (wa-lg 0) (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c *wa-ac-again*) (list (list "i32.eq")))
               (wa-c *wa-ac-deadlock*)
               (wa-lg 2) :i32)))

     ;; 22: wa_chan_try_recv(rx, out_ptr, outcome_ptr) -> conc-err
     ;; locals: rc=3
     (wa-mk-fn "wa_chan_try_recv" '("rx" "optr" "ocptr") '("rc") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 2) (wa-c 4)) (wa-ls 3)
        (wa-if (wa-lg 3) (append (wa-lg 3) (list (list "return"))))
        (wa-lg 2) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-call "wa_chan_recv_nb" (wa-lg 0) (wa-lg 1)) (wa-ls 3)
        (wa-if (append (wa-lg 3) (wa-c *wa-ac-again*) (list (list "i32.eq")))
               (append (wa-c *wa-ac-empty*) (list (list "return"))))
        (wa-if (append (wa-lg 3) (list (list "i32.eqz")))
               (append (wa-lg 2) (wa-c 1) (list (list "i32.store" 2 0))))
        (wa-lg 3)))

     ;; 23: wa_chan_close_tx(tx) -> conc-err
     ;; locals: slot=1, cb=2
     (wa-mk-fn "wa_chan_close_tx" '("tx") '("slot" "cb") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_lookup_tx" (wa-lg 0)) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-field-get 2 *wa-c-tx-open*) (list (list "i32.eqz")))
               (append (wa-c *wa-ac-closed*) (list (list "return"))))
        (wa-field-set 2 *wa-c-tx-open* (wa-c 0))
        (wa-call "wa_trace_push" (wa-c (logior *wa-ev-close* #x100)) (wa-sget *wa-off-cur*) (wa-lg 0))
        (wa-call "wa_wake_matching" (wa-c *wa-wait-recv*) (wa-lg 1) (wa-c *wa-ac-closed*))
        (wa-call "wa_chan_release" (wa-lg 1))
        (wa-c *wa-ac-ok*)))

     ;; 24: wa_chan_close_rx(rx) -> conc-err
     ;; locals: slot=1, cb=2
     (wa-mk-fn "wa_chan_close_rx" '("rx") '("slot" "cb") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_lookup_rx" (wa-lg 0)) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-field-get 2 *wa-c-rx-open*) (list (list "i32.eqz")))
               (append (wa-c *wa-ac-closed*) (list (list "return"))))
        (wa-field-set 2 *wa-c-rx-open* (wa-c 0))
        (wa-call "wa_trace_push" (wa-c (logior *wa-ev-close* #x100)) (wa-sget *wa-off-cur*) (wa-lg 0))
        (wa-call "wa_wake_matching" (wa-c *wa-wait-send*) (wa-lg 1) (wa-c *wa-ac-closed*))
        (wa-call "wa_chan_release" (wa-lg 1))
        (wa-c *wa-ac-ok*)))

     ;; 25: wa_chan_len(rx, res_ptr) -> conc-err
     ;; locals: rc=2, slot=3, cb=4
     (wa-mk-fn "wa_chan_len" '("rx" "rptr") '("rc" "slot" "cb") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 1) (wa-c 4)) (wa-ls 2)
        (wa-if (wa-lg 2) (append (wa-lg 2) (list (list "return"))))
        (wa-lg 1) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-call "wa_lookup_rx" (wa-lg 0)) (wa-ls 3)
        (wa-if (append (wa-lg 3) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_chan_base" (wa-lg 3)) (wa-ls 4)
        (wa-lg 1) (wa-field-get 4 *wa-c-count*) (list (list "i32.store" 2 0))
        (wa-c *wa-ac-ok*)))

     ;; 26: wa_actor_spawn(entry, cap, arg_ptr, res_ptr) -> conc-err
     ;; locals: rc=4, i=5, slot=6, ab=7, arena=8, handle=9, txp=10, rxp=11
     ;; temp mbox tx/rx words stored at 64704/64708 (0xFCC0/0xFCC4)
     (wa-mk-fn "wa_actor_spawn" '("entry" "cap" "argp" "resp")
               '("rc" "i" "slot" "ab" "arena" "handle" "tx" "rx") "i32"
       (let ((tx-tmp 64704)
             (rx-tmp 64708))
         (append
          (wa-call "wa_init")
          (wa-call "wa_check_ptr" (wa-lg 3) (wa-c 4)) (wa-ls 4)
          (wa-if (wa-lg 4) (append (wa-lg 4) (list (list "return"))))
          (wa-lg 3) (wa-c 0) (list (list "i32.store" 2 0))
          (wa-call "wa_check_ptr" (wa-lg 2) (wa-c 4)) (wa-ls 4)
          (wa-if (wa-lg 4) (append (wa-lg 4) (list (list "return"))))
          (wa-if (append (wa-lg 0) (wa-c 0) (list (list "i32.lt_s"))
                         (wa-lg 0) (wa-sget *wa-off-entry-cnt*) (list (list "i32.ge_s") (list "i32.or")))
                 (append (wa-c *wa-ac-invalid-arg*) (list (list "return"))))
          (wa-if (append (wa-lg 1) (wa-c 1) (list (list "i32.lt_s"))
                         (wa-lg 1) (wa-c *wa-chan-max-cap*) (list (list "i32.gt_s") (list "i32.or")))
                 (append (wa-c *wa-ac-invalid-arg*) (list (list "return"))))
          (wa-c -1) (wa-ls 6)
          (wa-c 0) (wa-ls 5)
          (list (list "block" :void) (list "loop" :void))
          (wa-lg 5) (wa-c *wa-actor-max-handles*) (list (list "i32.ge_s") (list "br_if" 1))
          (wa-call "wa_slot_base" (wa-lg 5)) (wa-ls 7)
          (wa-if (append (wa-field-get 7 *wa-a-used*) (list (list "i32.eqz")))
                 (append (wa-lg 5) (wa-ls 6) (list (list "br" 2))))
          (wa-lg 5) (wa-c 1) (list (list "i32.add")) (wa-ls 5)
          (list (list "br" 0) (list "end") (list "end"))
          (wa-if (append (wa-lg 6) (wa-c 0) (list (list "i32.lt_s")))
                 (append (wa-c *wa-ac-resource-limit*) (list (list "return"))))
          (wa-call "wa_chan_alloc" (wa-lg 1) (wa-c tx-tmp) (wa-c rx-tmp)) (wa-ls 4)
          (wa-if (wa-lg 4) (append (wa-lg 4) (list (list "return"))))
          (wa-c tx-tmp) (list (list "i32.load" 2 0)) (wa-ls 10)
          (wa-c rx-tmp) (list (list "i32.load" 2 0)) (wa-ls 11)
          (wa-call "wa_arena_base" (wa-lg 6)) (wa-ls 8)
          (wa-call "wa_zero" (wa-lg 8) (wa-c *wa-actor-arena-size*))
          (wa-lg 8) (wa-lg 11) (list (list "i32.store" 2 0))
          (wa-call "wa_slot_base" (wa-lg 6)) (wa-ls 7)
          (wa-field-set 7 *wa-a-used* (wa-c 1))
          (wa-field-set 7 *wa-a-state* (wa-c *wa-act-ready*))
          (wa-field-set 7 *wa-a-entry* (wa-lg 0))
          (wa-field-set 7 *wa-a-arg* (append (wa-lg 2) (list (list "i32.load" 2 0))))
          (wa-field-set 7 *wa-a-result* (wa-c 0))
          (wa-field-set 7 *wa-a-mbox-tx* (wa-lg 10))
          (wa-field-set 7 *wa-a-mbox-rx* (wa-lg 11))
          (wa-field-set 7 *wa-a-stop-req* (wa-c 0))
          (wa-field-set 7 *wa-a-pc* (wa-c 0))
          (wa-field-set 7 *wa-a-wkind* (wa-c *wa-wait-none*))
          (wa-field-set 7 *wa-a-wtarget* (wa-c 0))
          (wa-field-set 7 *wa-a-wptr* (wa-c 0))
          (wa-field-set 7 *wa-a-wstat* (wa-c *wa-ac-ok*))
          (wa-field-set 7 *wa-a-heap* (wa-c 8))
          (wa-field-set 7 *wa-a-qleft* (wa-sget *wa-off-quantum*))
          (wa-field-get 7 *wa-a-gen*) (wa-c *wa-actor-max-handles*) (list (list "i32.mul"))
          (wa-lg 6) (list (list "i32.add")) (wa-c 1) (list (list "i32.add")) (wa-ls 9)
          (wa-call "wa_rq_push" (wa-lg 9))
          (wa-lg 3) (wa-lg 9) (list (list "i32.store" 2 0))
          (wa-call "wa_trace_push" (wa-c (logior *wa-ev-spawn* #x100)) (wa-lg 9) (wa-lg 0))
          (wa-c *wa-ac-ok*))))

     ;; 27: wa_actor_self(res_ptr) -> conc-err
     ;; locals: rc=1
     (wa-mk-fn "wa_actor_self" '("rptr") '("rc") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 0) (wa-c 4)) (wa-ls 1)
        (wa-if (wa-lg 1) (append (wa-lg 1) (list (list "return"))))
        (wa-lg 0) (wa-sget *wa-off-cur*) (list (list "i32.store" 2 0))
        (wa-c *wa-ac-ok*)))

     ;; 28: wa_actor_stop(handle) -> conc-err
     ;; locals: slot=1, ab=2
     (wa-mk-fn "wa_actor_stop" '("h") '("slot" "ab") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_lookup_actor" (wa-lg 0)) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_slot_base" (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-field-get 2 *wa-a-state*) (wa-c *wa-act-terminal*) (list (list "i32.eq")))
               (append (wa-c *wa-ac-ok*) (list (list "return"))))
        (wa-field-set 2 *wa-a-stop-req* (wa-c 1))
        (wa-call "wa_trace_push" (wa-c *wa-ev-stop*) (wa-lg 0) (wa-c 0))
        (wa-if (append (wa-field-get 2 *wa-a-state*) (wa-c *wa-act-blocked*) (list (list "i32.eq")))
          (append
           (wa-field-set 2 *wa-a-state* (wa-c *wa-act-ready*))
           (wa-field-set 2 *wa-a-wstat* (wa-c *wa-ac-stopped*))
           (wa-call "wa_rq_push" (wa-lg 0))
           (wa-call "wa_trace_push" (wa-c *wa-ev-wake*) (wa-lg 0) (wa-c 0))))
        (wa-c *wa-ac-ok*)))

     ;; 29: wa_actor_yield() -> conc-err
     (wa-mk-fn "wa_actor_yield" '() '() "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_trace_push" (wa-c *wa-ev-yield*) (wa-sget *wa-off-cur*) (wa-c 0))
        (wa-c *wa-ac-ok*)))

     ;; 30: wa_sched_fuel(res_ptr) -> conc-err
     ;; locals: rc=1
     (wa-mk-fn "wa_sched_fuel" '("rptr") '("rc") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 0) (wa-c 4)) (wa-ls 1)
        (wa-if (wa-lg 1) (append (wa-lg 1) (list (list "return"))))
        (wa-lg 0) (wa-sget *wa-off-fuel*) (list (list "i32.store" 2 0))
        (wa-c *wa-ac-ok*)))

     ;; 31: wa_actor_finish(slot, handle, result, ev) -> unit
     ;; locals: ab=4
     (wa-mk-fn "wa_actor_finish" '("slot" "h" "res" "ev") '("ab") "unit"
       (append
        (wa-call "wa_slot_base" (wa-lg 0)) (wa-ls 4)
        (wa-field-set 4 *wa-a-state* (wa-c *wa-act-terminal*))
        (wa-field-set 4 *wa-a-result* (wa-lg 2))
        (wa-field-set 4 *wa-a-wkind* (wa-c *wa-wait-none*))
        (wa-if (append (wa-field-get 4 *wa-a-mbox-tx*) (wa-c 0) (list (list "i32.gt_s")))
          (append (wa-call "wa_chan_close_tx" (wa-field-get 4 *wa-a-mbox-tx*))
                  (list (list "drop"))
                  (wa-field-set 4 *wa-a-mbox-tx* (wa-c 0))))
        (wa-if (append (wa-field-get 4 *wa-a-mbox-rx*) (wa-c 0) (list (list "i32.gt_s")))
          (append (wa-call "wa_chan_close_rx" (wa-field-get 4 *wa-a-mbox-rx*))
                  (list (list "drop"))
                  (wa-field-set 4 *wa-a-mbox-rx* (wa-c 0))))
        (wa-call "wa_zero" (wa-call "wa_arena_base" (wa-lg 0)) (wa-c *wa-actor-arena-size*))
        (wa-call "wa_trace_push" (append (wa-lg 3) (wa-c #x100) (list (list "i32.or"))) (wa-lg 1) (wa-lg 2))
        (wa-call "wa_wake_matching" (wa-c *wa-wait-join*) (wa-lg 1) (wa-c *wa-ac-ok*))
        (wa-sset *wa-off-rq-dirty* (wa-c 1))))

     ;; 32: wa_actor_join_nb(handle, res_ptr) -> conc-err or -1
     ;; locals: rc=2, slot=3, ab=4
     (wa-mk-fn "wa_actor_join_nb" '("h" "rptr") '("rc" "slot" "ab") "i32"
       (append
        (wa-call "wa_init")
        (wa-call "wa_check_ptr" (wa-lg 1) (wa-c 4)) (wa-ls 2)
        (wa-if (wa-lg 2) (append (wa-lg 2) (list (list "return"))))
        (wa-lg 1) (wa-c 0) (list (list "i32.store" 2 0))
        (wa-call "wa_lookup_actor" (wa-lg 0)) (wa-ls 3)
        (wa-if (append (wa-lg 3) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_slot_base" (wa-lg 3)) (wa-ls 4)
        (wa-if (append (wa-field-get 4 *wa-a-state*) (wa-c *wa-act-terminal*) (list (list "i32.eq")))
          (append (wa-lg 1) (wa-field-get 4 *wa-a-result*) (list (list "i32.store" 2 0))
                  (wa-c *wa-ac-ok*) (list (list "return"))))
        (wa-c *wa-ac-again*)))

     ;; 33: wa_actor_step(slot) -> step-code
     ;; Dispatches to each entry's explicit pc-branch state machine (zero host calls).
     (wa-build-step-dispatcher functions)

     ;; 34: wa_run_scheduler(target_handle) -> conc-err
     ;; locals: tslot=1, tab=2, h=3, slot=4, ab=5, rc=6, i=7, mask=8, ib=9
     (wa-mk-fn "wa_run_scheduler" '("th")
               '("tslot" "tab" "h" "slot" "ab" "rc" "i" "mask" "ib") "i32"
       (append
        (wa-call "wa_lookup_actor" (wa-lg 0)) (wa-ls 1)
        (wa-if (append (wa-lg 1) (wa-c 0) (list (list "i32.lt_s")))
               (append (wa-c *wa-ac-bad-handle*) (list (list "return"))))
        (wa-call "wa_slot_base" (wa-lg 1)) (wa-ls 2)
        (list (list "block" :void) (list "loop" :void))
        (wa-field-get 2 *wa-a-state*) (wa-c *wa-act-terminal*) (list (list "i32.eq") (list "br_if" 1))
        ;; Empty ready queue -> deadlock
        (wa-if (append (wa-sget *wa-off-rq-len*) (wa-c 0) (list (list "i32.le_s")))
          (append
           (wa-c 0) (wa-ls 8)
           (wa-c 0) (wa-ls 7)
           (list (list "block" :void) (list "loop" :void))
           (wa-lg 7) (wa-c *wa-actor-max-handles*) (list (list "i32.ge_s") (list "br_if" 1))
           (wa-call "wa_slot_base" (wa-lg 7)) (wa-ls 9)
           (wa-if (append (wa-field-get 9 *wa-a-used*)
                          (wa-field-get 9 *wa-a-state*) (wa-c *wa-act-blocked*) (list (list "i32.eq") (list "i32.and")))
             (append (wa-lg 8) (wa-c 1) (wa-lg 7) (list (list "i32.shl") (list "i32.or")) (wa-ls 8)))
           (wa-lg 7) (wa-c 1) (list (list "i32.add")) (wa-ls 7)
           (list (list "br" 0) (list "end") (list "end"))
           (wa-sset *wa-off-dl-mask* (wa-lg 8))
           (wa-sset *wa-off-last-err* (wa-c *wa-ac-deadlock*))
           (wa-call "wa_trace_push" (wa-c (logior *wa-ev-quiet* #x100)) (wa-c 0) (wa-lg 8))
           (wa-c *wa-ac-deadlock*) (list (list "return"))))
        ;; Fuel check
        (wa-if (append (wa-sget *wa-off-fuel*) (wa-c 0) (list (list "i32.le_s")))
          (append (wa-sset *wa-off-last-err* (wa-c *wa-ac-fuel-exhausted*))
                  (wa-c *wa-ac-fuel-exhausted*) (list (list "return"))))
        (wa-call "wa_rq_pop") (wa-ls 3)
        (wa-call "wa_lookup_actor" (wa-lg 3)) (wa-ls 4)
        (wa-if (append (wa-lg 4) (wa-c 0) (list (list "i32.lt_s"))) (list (list "br" 1)))
        (wa-call "wa_slot_base" (wa-lg 4)) (wa-ls 5)
        (wa-if (append (wa-field-get 5 *wa-a-state*) (wa-c *wa-act-terminal*) (list (list "i32.eq")))
               (list (list "br" 1)))
        ;; Increment step, decrement fuel
        (wa-sset *wa-off-step* (append (wa-sget *wa-off-step*) (wa-c 1) (list (list "i32.add"))))
        (wa-sset *wa-off-fuel* (append (wa-sget *wa-off-fuel*) (wa-c 1) (list (list "i32.sub"))))
        ;; Cooperative stop observed at scheduling point
        (wa-if (wa-field-get 5 *wa-a-stop-req*)
          (append (wa-call "wa_actor_finish" (wa-lg 4) (wa-lg 3) (wa-c *wa-ac-stopped*) (wa-c *wa-ev-term*))
                  (list (list "br" 1))))
        (wa-sset *wa-off-cur* (wa-lg 3))
        (wa-field-set 5 *wa-a-state* (wa-c *wa-act-ready*))
        (wa-call "wa_trace_push" (wa-c (logior *wa-ev-run* #x100)) (wa-lg 3) (wa-field-get 5 *wa-a-entry*))
        (wa-call "wa_actor_step" (wa-lg 4)) (wa-ls 6)
        (wa-sset *wa-off-cur* (wa-c 0))
        (wa-if (append (wa-field-get 5 *wa-a-stop-req*)
                       (wa-lg 6) (wa-c *wa-step-done*) (list (list "i32.ne") (list "i32.and"))
                       (wa-lg 6) (wa-c *wa-step-trap*) (list (list "i32.ne") (list "i32.and")))
          (wa-call "wa_actor_finish" (wa-lg 4) (wa-lg 3) (wa-c *wa-ac-stopped*) (wa-c *wa-ev-term*))
          (wa-if (append (wa-lg 6) (wa-c *wa-step-done*) (list (list "i32.eq")))
            (wa-call "wa_actor_finish" (wa-lg 4) (wa-lg 3) (wa-field-get 5 *wa-a-result*) (wa-c *wa-ev-term*))
            (wa-if (append (wa-lg 6) (wa-c *wa-step-yield*) (list (list "i32.eq")))
              (append (wa-field-set 5 *wa-a-state* (wa-c *wa-act-ready*))
                      (wa-call "wa_rq_push" (wa-lg 3))
                      (wa-call "wa_trace_push" (wa-c *wa-ev-yield*) (wa-lg 3) (wa-c 0)))
              (wa-if (append (wa-lg 6) (wa-c *wa-step-blocked*) (list (list "i32.eq")))
                (append (wa-field-set 5 *wa-a-state* (wa-c *wa-act-blocked*))
                        (wa-sset *wa-off-rq-dirty* (wa-c 1))
                        (wa-call "wa_trace_push" (wa-c (logior *wa-ev-block* #x100))
                                 (wa-lg 3) (wa-field-get 5 *wa-a-wtarget*)))
                (wa-if (append (wa-lg 6) (wa-c *wa-step-stopped*) (list (list "i32.eq")))
                  (wa-call "wa_actor_finish" (wa-lg 4) (wa-lg 3) (wa-c *wa-ac-stopped*) (wa-c *wa-ev-term*))
                  (wa-call "wa_actor_finish" (wa-lg 4) (wa-lg 3) (wa-c -1) (wa-c *wa-ev-trap*)))))))
        (list (list "br" 0) (list "end") (list "end"))
        (wa-c *wa-ac-ok*)))

     ;; 35: wa_actor_join(handle, res_ptr) -> conc-err
     ;; locals: rc=2
     (wa-mk-fn "wa_actor_join" '("h" "rptr") '("rc") "i32"
       (append
        (wa-call "wa_actor_join_nb" (wa-lg 0) (wa-lg 1)) (wa-ls 2)
        (wa-if (append (wa-lg 2) (wa-c *wa-ac-again*) (list (list "i32.ne")))
               (append (wa-lg 2) (list (list "return"))))
        (wa-if (append (wa-sget *wa-off-cur*) (wa-c 0) (list (list "i32.ne")))
               (append (wa-c *wa-ac-deadlock*) (list (list "return"))))
        (wa-call "wa_run_scheduler" (wa-lg 0)) (wa-ls 2)
        (wa-if (wa-lg 2) (append (wa-lg 2) (list (list "return"))))
        (wa-call "wa_actor_join_nb" (wa-lg 0) (wa-lg 1)))))))

;;; -------------------------------------------------------------------------------------
;;; Resumable explicit pc-branch lowering of actor entry functions (#187)
;;; -------------------------------------------------------------------------------------

(defun wa-suspend-call-spec (node)
  "Same suspending statement detection as c99-suspend-call-spec."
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

(defun wa-collect-step-locals (fn)
  "Collect (name . type) alist of all params, declared locals, and let-bound names of FN."
  (let ((bindings '()))
    (labels ((add (n ty)
               (when (and n (not (assoc n bindings :test #'string=)))
                 (push (cons n (or ty "i32")) bindings)))
             (scan (node)
               (when (and node (ir-node-list-p node))
                 (let ((head (ir-head node))
                       (kids (ir-children node)))
                   (cond
                     ((and head (member head '("let" "const") :test #'string=))
                      (let ((rk (rest kids)))
                        (when (and rk (ir-symbol-name (first rk)))
                          (add (ir-symbol-name (first rk))
                               (if (= (length rk) 3) (ir-type-text (second rk)) "i32")))
                        (dolist (k (rest rk)) (scan k))))
                     (t (dolist (k (rest kids)) (scan k))))))))
      (dolist (p (wasm-function-params fn)) (add (car p) (cdr p)))
      (dolist (l (wasm-function-locals fn)) (add (car l) (cdr l)))
      (dolist (s (wasm-function-body-nodes fn)) (scan s))
      (nreverse bindings))))

(defun wa-save-frame-insns (frame-base-idx local-count first-local-idx)
  (loop for i from 0 below local-count
        append (list (list "local.get" frame-base-idx)
                     (list "local.get" (+ first-local-idx i))
                     (list "i32.store" 2 (+ *wa-actor-frame-off* (* i 4))))))

(defun wa-load-frame-insns (frame-base-idx local-count first-local-idx)
  (loop for i from 0 below local-count
        append (list (list "local.get" frame-base-idx)
                     (list "i32.load" 2 (+ *wa-actor-frame-off* (* i 4)))
                     (list "local.set" (+ first-local-idx i)))))

(defun wa-build-step-entry-insns (entry-fn entry-idx slot-idx ab-idx arena-idx pc-idx tmp-idx first-local-idx)
  "Emit the explicit pc-branch state-machine body for one actor entry function."
  (declare (ignore slot-idx))
  (let* ((all-bindings (wa-collect-step-locals entry-fn))
         (nlocals (length all-bindings))
         (table (loop for b in all-bindings
                      for i from 0
                      collect (cons (car b) (+ first-local-idx i))))
         ;; Split body statements into segments separated by suspending actor ops.
         (segments '())
         (cur '()))
    (dolist (stmt (wasm-function-body-nodes entry-fn))
      (multiple-value-bind (tvar op args) (wa-suspend-call-spec stmt)
        (if op
            (progn
              (push (list :stmts (nreverse cur)) segments)
              (setf cur '())
              (push (list :suspend tvar op args) segments))
            (push stmt cur))))
    (push (list :stmts (nreverse cur)) segments)
    (setf segments (nreverse segments))
    ;; Lower statements using the normal Wasm emitter with our frame local table!
    (let ((*wasm-local-table* table)
          (*wasm-local-types* all-bindings)
          (*wasm-current-return* "i32")
          (*wasm-labels* nil)
          (*wasm-loop-context* nil)
          (*wasm-actor-step-mode* (list ab-idx arena-idx))
          (pc 0)
          (body '()))
      ;; Helper to lower one non-suspending statement inside step mode
      (labels ((lower-stmts (stmts)
                 (let ((out '()))
                   (dolist (st stmts)
                     (setf out (append out (wasm-lower-instruction st))))
                   out))
               (var-local (name)
                 (and name (cdr (assoc name table :test #'string=)))))
        ;; Initialize params from actor slot when pc == 0
        (let ((init-insns
                (append
                 (when (>= nlocals 1)
                   (append (wa-field-get ab-idx *wa-a-mbox-rx*) (wa-ls first-local-idx)))
                 (when (>= nlocals 2)
                   (append (wa-field-get ab-idx *wa-a-arg*) (wa-ls (1+ first-local-idx))))))
              (restore-insns (wa-load-frame-insns arena-idx nlocals first-local-idx)))
          (setf body (append body (wa-if (wa-lg pc-idx) restore-insns init-insns))))
        ;; Emit sequential pc-dispatched segments
        (let ((seg-pc 0))
          (dolist (seg segments)
            (ecase (first seg)
              (:stmts
               (let ((insns (lower-stmts (second seg))))
                 (when insns
                   (setf body (append body
                                      (wa-if (append (wa-lg pc-idx) (wa-c seg-pc) (list (list "i32.eq")))
                                             insns))))))
              (:suspend
               (destructuring-bind (_k tvar op args) seg
                 (declare (ignore _k))
                 (incf pc)
                 (let ((next-pc pc)
                       (tidx (var-local tvar)))
                   (cond
                     ((string= op "actor-yield")
                      (setf body
                            (append body
                                    (wa-if (append (wa-lg pc-idx) (wa-c seg-pc) (list (list "i32.eq")))
                                           (append
                                            (wa-field-set ab-idx *wa-a-pc* (wa-c next-pc))
                                            (wa-save-frame-insns arena-idx nlocals first-local-idx)
                                            (wa-c *wa-step-yield*)
                                            (list (list "return"))))
                                    (wa-if (append (wa-lg pc-idx) (wa-c next-pc) (list (list "i32.eq")))
                                           (append
                                            (wa-if (wa-field-get ab-idx *wa-a-stop-req*)
                                                   (append (wa-c *wa-step-stopped*) (list (list "return"))))
                                            (when tidx (append (wa-c *wa-ac-ok*) (wa-ls tidx))))))))
                     (t
                      (let* ((nb-name (cond ((string= op "chan-send") "wa_chan_send_nb")
                                            ((string= op "chan-recv") "wa_chan_recv_nb")
                                            (t "wa_actor_join_nb")))
                             (wkind (cond ((string= op "chan-send") *wa-wait-send*)
                                          ((string= op "chan-recv") *wa-wait-recv*)
                                          (t *wa-wait-join*)))
                             (a0 (wasm-lower-atom (first args) "i32"))
                             (a1 (wasm-lower-atom (second args) "i32"))
                             (wtarget (cond ((string= op "chan-send") (wa-call "wa_lookup_tx" a0))
                                            ((string= op "chan-recv") (wa-call "wa_lookup_rx" a0))
                                            (t a0))))
                        (setf body
                              (append body
                                      ;; First attempt at seg-pc
                                      (wa-if (append (wa-lg pc-idx) (wa-c seg-pc) (list (list "i32.eq")))
                                             (append
                                              a0 a1 (list (list "call" (wa-idx nb-name))) (wa-ls tmp-idx)
                                              (wa-if (append (wa-lg tmp-idx) (wa-c *wa-ac-again*) (list (list "i32.eq")))
                                                     (append
                                                      (wa-save-frame-insns arena-idx nlocals first-local-idx)
                                                      (wa-field-set ab-idx *wa-a-wkind* (wa-c wkind))
                                                      (wa-field-set ab-idx *wa-a-wtarget* wtarget)
                                                      (wa-field-set ab-idx *wa-a-wptr* a1)
                                                      (wa-field-set ab-idx *wa-a-pc* (wa-c next-pc))
                                                      (wa-c *wa-step-blocked*)
                                                      (list (list "return")))
                                                     (append
                                                      (when tidx (append (wa-lg tmp-idx) (wa-ls tidx)))
                                                      (wa-c next-pc) (wa-ls pc-idx)))))
                                      ;; Retry on resume at next-pc (skip if we just fell through!)
                                      ;; Wait: distinguish fallthrough via tmp-idx! Use -2 sentinel for resume entry.
                                      (wa-if (append (wa-lg pc-idx) (wa-c next-pc) (list (list "i32.eq"))
                                                     (wa-lg tmp-idx) (wa-c *wa-ac-again*) (list (list "i32.eq") (list "i32.and")))
                                             (append
                                              (wa-if (wa-field-get ab-idx *wa-a-stop-req*)
                                                     (append (wa-c *wa-step-stopped*) (list (list "return"))))
                                              a0 a1 (list (list "call" (wa-idx nb-name))) (wa-ls tmp-idx)
                                              (wa-if (append (wa-lg tmp-idx) (wa-c *wa-ac-again*) (list (list "i32.eq")))
                                                     (append (wa-c *wa-step-blocked*) (list (list "return"))))
                                              (when tidx (append (wa-lg tmp-idx) (wa-ls tidx)))
                                              (wa-field-set ab-idx *wa-a-wkind* (wa-c *wa-wait-none*)))))))))
                   (setf seg-pc next-pc)))))))
        (wa-if (append (wa-field-get ab-idx *wa-a-entry*) (wa-c entry-idx) (list (list "i32.eq")))
               (append
                ;; Ensure tmp-idx starts at -1 so a resumed pc == next-pc enters the retry arm.
                (wa-c *wa-ac-again*) (wa-ls tmp-idx)
                body
                (wa-field-set ab-idx *wa-a-result* (wa-c 0))
                (wa-c *wa-step-done*)
                (list (list "return"))))))))

(defun wa-build-step-dispatcher (functions)
  "Build wa_actor_step(slot) -> step-code dispatching every entry in *wasm-actor-entries*."
  (let* ((max-locals 0)
         (entry-fns
           (loop for name in *wasm-actor-entries*
                 for fn = (find name functions :key #'wasm-function-name :test #'string=)
                 when fn do (setf max-locals (max max-locals (length (wa-collect-step-locals fn))))
                 collect fn))
         ;; Fixed locals: 0=slot, 1=ab, 2=arena, 3=pc, 4=tmp, 5..(5+max-locals-1)=frame locals
         (fixed-names '("ab" "arena" "pc" "tmp"))
         (frame-names (loop for i from 0 below max-locals collect (format nil "fv~D" i)))
         (insns
           (append
            (wa-call "wa_slot_base" (wa-lg 0)) (wa-ls 1)
            (wa-call "wa_arena_base" (wa-lg 0)) (wa-ls 2)
            (wa-field-get 1 *wa-a-pc*) (wa-ls 3)
            (loop for fn in entry-fns
                  for idx from 0
                  when fn
                  append (wa-build-step-entry-insns fn idx 0 1 2 3 4 5))
            (wa-field-set 1 *wa-a-result* (wa-c 0))
            (wa-c *wa-step-done*))))
    (wa-mk-fn "wa_actor_step" '("slot") (append fixed-names frame-names) "i32" insns)))

(defun wa-register-helper-indices (start-index)
  "Assign consecutive Wasm function indices to all guest actor helpers starting at START-INDEX."
  (setf *wasm-actor-fn-indices* nil)
  (let ((idx start-index))
    (dolist (name *wa-helper-names*)
      (push (cons name idx) *wasm-actor-fn-indices*)
      (incf idx))
    (setf *wasm-actor-fn-indices* (nreverse *wasm-actor-fn-indices*))
    idx))
