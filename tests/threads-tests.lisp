;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Capability-gated OS threads, atomics, mutexes, and condvars tests (#188).

(defun threads-assert-diag-code (label source expected-code)
  (multiple-value-bind (ok diags) (drogen:check-ir-source source)
    (when ok
      (error "~A: expected failure with ~A but passed" label expected-code))
    (unless (find expected-code diags :key #'drogen:diagnostic-code :test #'string=)
      (error "~A: expected ~A, got ~S"
             label expected-code (mapcar #'drogen:diagnostic-code diags)))))

(defun threads-test-effect-rank ()
  (let ((checks 0))
    (unless (equal "threads" (nth 11 drogen::*ir-effect-tags*))
      (error "threads must be at rank 11 in *ir-effect-tags*, got ~S" drogen::*ir-effect-tags*))
    (incf checks)
    (let ((idx (position "threads" drogen::*ir-fn-effect-order* :test #'string=))
          (proc-idx (position "proc" drogen::*ir-fn-effect-order* :test #'string=)))
      (unless (and idx proc-idx (= idx (1+ proc-idx)) (= idx 11))
        (error "threads must be at rank 11 right after proc (10), got ~S" idx)))
    (incf checks)
    (unless (= (length drogen::*ir-threads-builtin-names*) 24)
      (error "expected 24 threads built-ins, got ~D"
             (length drogen::*ir-threads-builtin-names*)))
    (incf checks)
    checks))

(defun threads-test-capabilities ()
  (let ((checks 0))
    ;; pure calling mutex-lock -> DRG-E3004
    (threads-assert-diag-code
     "pure mutex-lock"
     "(ir-module t/pure-mutex
        (version \"0.1\")
        (fns
          (ir-fn bad (params (m i32)) (ret i32) (effects pure) (locals (r i32))
            (body (let r i32 (mutex-lock m)) (return r))))
        (exports (bad)))"
     "DRG-E3004")
    (incf checks)
    ;; threads without alloc calling atomic-i32-new -> DRG-E3004
    (threads-assert-diag-code
     "threads no alloc"
     "(ir-module t/no-alloc
        (version \"0.1\")
        (fns
          (ir-fn bad (params (res i32)) (ret i32) (effects threads) (locals (r i32))
            (body (let r i32 (atomic-i32-new 0i32 res)) (return r))))
        (exports (bad)))"
     "DRG-E3004")
    (incf checks)
    ;; alloc without threads calling thread-spawn -> DRG-E3004
    (threads-assert-diag-code
     "alloc no threads"
     "(ir-module t/no-threads
        (version \"0.1\")
        (fns
          (ir-fn w (params (a i32)) (ret i32) (effects pure) (locals) (body (return a)))
          (ir-fn bad (params (res i32)) (ret i32) (effects alloc) (locals (r i32))
            (body (let r i32 (thread-spawn 0i32 0i32 res)) (return r))))
        (exports (bad))
        (thread-entries (w)))"
     "DRG-E3004")
    (incf checks)
    ;; declaring threads with no threads call is accepted
    (multiple-value-bind (ok diags)
        (drogen:check-ir-source
         "(ir-module t/unused-threads
            (version \"0.1\")
            (fns
              (ir-fn ok (params) (ret i32) (effects threads) (locals) (body (return 1i32))))
            (exports (ok)))")
      (unless ok
        (error "unused threads should check ok, got ~S"
               (mapcar #'drogen:diagnostic-code diags))))
    (incf checks)
    ;; unbuffered primitive needs only threads (no alloc)
    (multiple-value-bind (ok diags)
        (drogen:check-ir-source
         "(ir-module t/unbuffered
            (version \"0.1\")
            (fns
              (ir-fn ok (params (c i32) (m i32)) (ret i32) (effects threads)
                (locals (r i32))
                (body
                  (let r i32 (atomic-i32-store c 1i32 2i32))
                  (let r i32 (mutex-lock m))
                  (let r i32 (mutex-unlock m))
                  (let r i32 (condvar-signal c))
                  (let r i32 (condvar-broadcast c))
                  (let r i32 (thread-yield))
                  (return r))))
            (exports (ok)))")
      (unless ok
        (error "unbuffered threads primitives should check ok, got ~S"
               (mapcar #'drogen:diagnostic-code diags))))
    (incf checks)
    checks))

(defun threads-test-safety-diagnostics ()
  (let ((checks 0))
    ;; DRG-E3020: non-sendable (borrow i32) crossing thread-spawn
    (threads-assert-diag-code
     "E3020 borrow arg"
     "(ir-module t/e3020
        (version \"0.1\")
        (fns
          (ir-fn w (params (a i32)) (ret i32) (effects pure) (locals) (body (return a)))
          (ir-fn bad (params (b (borrow i32)) (res i32)) (ret i32) (effects alloc threads)
            (locals (r i32))
            (body (let r i32 (thread-spawn 0i32 b res)) (return r))))
        (exports (bad))
        (thread-entries (w)))"
     "DRG-E3020")
    (incf checks)
    ;; DRG-E3021: linear-memory address from alloc-bytes crossing thread-spawn
    (threads-assert-diag-code
     "E3021 alloc-bytes arg"
     "(ir-module t/e3021
        (version \"0.1\")
        (fns
          (ir-fn w (params (a i32)) (ret i32) (effects pure) (locals) (body (return a)))
          (ir-fn bad (params (res i32)) (ret i32) (effects alloc threads)
            (locals (p i32) (r i32))
            (body
              (let p i32 (alloc-bytes 8i32))
              (let r i32 (thread-spawn 0i32 p res))
              (return r))))
        (exports (bad))
        (thread-entries (w)))"
     "DRG-E3021")
    (incf checks)
    ;; DRG-E3022: thread-reachable function reads unguarded mutable global
    (threads-assert-diag-code
     "E3022 unguarded global"
     "(ir-module t/e3022-unguarded
        (version \"0.1\")
        (globals (global g i32 (init i32 0i32) (mut)))
        (fns
          (ir-fn w (params (a i32)) (ret i32) (effects pure) (locals (v i32))
            (body (let v i32 (global-get g)) (return v))))
        (exports (w))
        (thread-entries (w)))"
     "DRG-E3022")
    (incf checks)
    ;; DRG-E3022: nested with-lock on same mutex
    (threads-assert-diag-code
     "E3022 nested with-lock"
     "(ir-module t/e3022-nested
        (version \"0.1\")
        (globals (global m i32 (init i32 0i32) (mut)))
        (fns
          (ir-fn bad (params) (ret i32) (effects threads) (locals)
            (body
              (with-lock m
                (with-lock m
                  (return 0i32)))
              (return 0i32))))
        (exports (bad)))"
     "DRG-E3022")
    (incf checks)
    ;; DRG-E3023: non-i32 guard global
    (threads-assert-diag-code
     "E3023 bad guard type"
     "(ir-module t/e3023
        (version \"0.1\")
        (globals
          (global bad-m f64 (init f64 0.0f64))
          (global s i32 (init i32 0i32) (mut) (guard bad-m)))
        (fns
          (ir-fn ok (params) (ret i32) (effects pure) (locals) (body (return 0i32))))
        (exports (ok)))"
     "DRG-E3023")
    (incf checks)
    ;; DRG-E3024: entry index out of range / empty table
    (threads-assert-diag-code
     "E3024 empty table"
     "(ir-module t/e3024
        (version \"0.1\")
        (fns
          (ir-fn bad (params (res i32)) (ret i32) (effects alloc threads) (locals (r i32))
            (body (let r i32 (thread-spawn 0i32 0i32 res)) (return r))))
        (exports (bad)))"
     "DRG-E3024")
    (incf checks)
    ;; DRG-E3024: non-literal entry index
    (threads-assert-diag-code
     "E3024 non-literal entry"
     "(ir-module t/e3024-var
        (version \"0.1\")
        (fns
          (ir-fn w (params (a i32)) (ret i32) (effects pure) (locals) (body (return a)))
          (ir-fn bad (params (idx i32) (res i32)) (ret i32) (effects alloc threads) (locals (r i32))
            (body (let r i32 (thread-spawn idx 0i32 res)) (return r))))
        (exports (bad))
        (thread-entries (w)))"
     "DRG-E3024")
    (incf checks)
    ;; Valid guarded global accessed inside with-lock passes
    (multiple-value-bind (ok diags)
        (drogen:check-ir-source
         "(ir-module t/guarded-ok
            (version \"0.1\")
            (globals
              (global m i32 (init i32 0i32) (mut))
              (global c i32 (init i32 0i32) (mut) (guard m)))
            (fns
              (ir-fn w (params (a i32)) (ret i32) (effects alloc threads) (locals (v i32) (n i32))
                (body
                  (with-lock m
                    (let v i32 (global-get c))
                    (let n i32 (i32.add v a))
                    (global-set c n)
                    (return v)))))
            (exports (w))
            (thread-entries (w)))")
      (unless ok
        (error "valid guarded global should check ok, got ~S"
               (mapcar #'drogen:diagnostic-code diags))))
    (incf checks)
    checks))

(defun threads-test-backends ()
  (let ((checks 0)
        (refusal-src "(ir-module t/wasm-refusal
                        (version \"0.1\")
                        (fns
                          (ir-fn run (params (m i32)) (ret i32) (effects threads) (locals (r i32))
                            (body
                              (let r i32 (mutex-lock m))
                              (let r i32 (thread-yield))
                              (return r))))
                        (exports (run)))"))
    ;; Wasm default-deny refuses with DRG-E4001 naming first primitive (mutex-lock)
    (multiple-value-bind (bytes diags) (drogen:emit-wasm-source refusal-src)
      (when bytes
        (error "Wasm must refuse threads module by default"))
      (let ((d (find "DRG-E4001" diags :key #'drogen:diagnostic-code :test #'string=)))
        (unless d
          (error "expected DRG-E4001 from Wasm backend, got ~S"
                 (mapcar #'drogen:diagnostic-code diags)))
        (unless (equal (drogen:diagnostic-found d) "mutex-lock")
          (error "expected first primitive mutex-lock, got ~S"
                 (drogen:diagnostic-found d)))))
    (incf checks)
    ;; C99 emission produces drg_thread_dispatch and drg_mutex_lock
    (multiple-value-bind (c-src diags)
        (drogen:emit-c99-source
         "(ir-module t/c99-ok
            (version \"0.1\")
            (globals
              (global m i32 (init i32 0i32) (mut))
              (global c i32 (init i32 0i32) (mut) (guard m)))
            (fns
              (ir-fn w (params (a i32)) (ret i32) (effects alloc threads) (locals (v i32) (n i32))
                (body
                  (with-lock m
                    (let v i32 (global-get c))
                    (let n i32 (i32.add v a))
                    (global-set c n)
                    (return v))))
              (ir-fn run (params (res i32)) (ret i32) (effects alloc threads) (locals (r i32))
                (body
                  (let r i32 (thread-spawn 0i32 1i32 res))
                  (return r))))
            (exports (run))
            (thread-entries (w)))")
      (unless c-src
        (error "C99 emission failed: ~S" (mapcar #'drogen:diagnostic-message diags)))
      (unless (and (search "drg_thread_dispatch" c-src)
                   (search "drg_thread_set_dispatch" c-src)
                   (search "drg_mutex_lock" c-src)
                   (search "drg_mutex_unlock" c-src)
                   (search "drg_thread_spawn" c-src))
        (error "C99 emission missing expected thread/mutex helpers")))
    (incf checks)
    ;; Zero-impact: module with no threads emits no thread dispatch helper
    (multiple-value-bind (c-src diags)
        (drogen:emit-c99-source
         "(ir-module t/no-threads-c99
            (version \"0.1\")
            (fns
              (ir-fn add (params (x i32) (y i32)) (ret i32) (effects pure) (locals)
                (body (return (i32.add x y)))))
            (exports (add)))")
      (unless c-src
        (error "plain C99 emission failed: ~S" (mapcar #'drogen:diagnostic-message diags)))
      (when (search "drg_thread_dispatch" c-src)
        (error "plain module must not emit drg_thread_dispatch")))
    (incf checks)
    ;; Comptime rejects threads ops as effectful (DRG-E7001)
    (unless (member "thread-spawn" drogen::*ct-effectful-ops* :test #'string=)
      (error "thread-spawn must be marked effectful in comptime eval"))
    (incf checks)
    ;; Surface lowering accepts (thread-entries ...), (def-global ... (guard ...)), (with-lock ...)
    (multiple-value-bind (ir diags)
        (drogen:lower-source
         "(module t/surface-threads
            (version \"0.1\")
            (def-global m i32 0i32)
            (def-global c i32 0i32 (guard m))
            (def-fn worker ((arg i32)) -> i32 ! (alloc threads)
              (with-lock m
                (let ((v i32 c))
                  (global-set c (i32.add v arg)))
                arg))
            (exports (worker))
            (thread-entries (worker)))")
      (unless ir
        (error "surface lowering failed: ~S" (mapcar #'drogen:diagnostic-message diags)))
      (multiple-value-bind (ok cdiags) (drogen:check-ir-module ir)
        (unless ok
          (error "lowered threads module failed check: ~S"
                 (mapcar (lambda (d) (list (drogen:diagnostic-code d)
                                           (drogen:diagnostic-message d)))
                         cdiags)))))
    (incf checks)
    checks))

(defun run-threads-tests ()
  (+ (threads-test-effect-rank)
     (threads-test-capabilities)
     (threads-test-safety-diagnostics)
     (threads-test-backends)))
