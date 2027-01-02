;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Capability gated clocks, timers, process spawning, and signals tests (#186).

(defun os-runtime-ir-source (&key (effects "clock alloc")
                                  (params "(res i32)")
                                  (ret "i32")
                                  (call "(clock-monotonic-ns res)")
                                  (export "(entry)"))
  "Build one minimal Core IR module calling one #186 clock or proc shim."
  (format nil
          (concatenate 'string
                       "(ir-module example/os-runtime-test~%"
                       "  (version \"0.1\")~%"
                       "  (imports)~%"
                       "  (globals)~%"
                       "  (types)~%"
                       "  (fns~%"
                       "    (ir-fn entry~%"
                       "      (params ~A)~%"
                       "      (ret ~A)~%"
                       "      (effects ~A)~%"
                       "      (locals (r i32))~%"
                       "      (body (let r i32 ~A) (return r))))~%"
                       "  (exports ~A))~%")
          params ret effects call export))

(defun os-runtime-surface-all-source ()
  "A surface module that exercises all 13 #186 clock and proc primitives."
  (format nil
          (concatenate 'string
                       "(module os-runtime-all~%"
                       "  (version \"0.1\")~%"
                       "  (exports run-all sleep-only proc-only)~%"
                       "  (imports)~%"
                       "  (def-fn run-all ((path i32) (plen i32) (argv i32) (alen i32) (env i32) (elen i32) (out i32) (cnt i32) (res i32)) -> i32 ! (alloc clock proc)~%"
                       "    (let [(e0 i32 (clock-monotonic-ns res))~%"
                       "          (e1 i32 (clock-wall-utc res))~%"
                       "          (e2 i32 (sleep-ns 0i64))~%"
                       "          (e3 i32 (proc-spawn path plen argv alen env elen 0i32 res))~%"
                       "          (h i32 (mem-load-i32 res))~%"
                       "          (e4 i32 (proc-stdin h res))~%"
                       "          (e5 i32 (proc-stdout h res))~%"
                       "          (e6 i32 (proc-stderr h res))~%"
                       "          (e7 i32 (proc-wait h 0i64 res))~%"
                       "          (e8 i32 (proc-kill h 0i32))~%"
                       "          (e9 i32 (proc-close h))~%"
                       "          (e10 i32 (signal-watch 1i32))~%"
                       "          (e11 i32 (signal-poll out 4i32 cnt))~%"
                       "          (e12 i32 (signal-unwatch 1i32))]~%"
                       "      e0))~%"
                       "  (def-fn sleep-only ((d i64)) -> i32 ! (clock)~%"
                       "    (sleep-ns d))~%"
                       "  (def-fn proc-only ((h i32) (s i32)) -> i32 ! (proc)~%"
                       "    (let [(k i32 (proc-kill h s))~%"
                       "          (w i32 (signal-watch s))~%"
                       "          (u i32 (signal-unwatch s))~%"
                       "          (c i32 (proc-close h))]~%"
                       "      c)))~%")))

(defun test-os-runtime-checker ()
  ;; Clock primitives.
  (expect-clean-source "clock-monotonic-ns with clock alloc"
                       (os-runtime-ir-source))
  (expect-clean-source "clock-monotonic-ns via call form"
                       (os-runtime-ir-source :call "(call clock-monotonic-ns res)"))
  (expect-clean-source "clock-wall-utc with clock alloc"
                       (os-runtime-ir-source :call "(clock-wall-utc res)"))
  (expect-clean-source "sleep-ns with clock only"
                       (os-runtime-ir-source :effects "clock"
                                             :params "(d i64)"
                                             :call "(sleep-ns d)"))
  ;; Proc primitives.
  (expect-clean-source "proc-spawn with proc alloc"
                       (os-runtime-ir-source
                        :effects "proc alloc"
                        :params "(p i32) (pl i32) (a i32) (al i32) (e i32) (el i32) (f i32) (res i32)"
                        :call "(proc-spawn p pl a al e el f res)"))
  (expect-clean-source "proc-wait with proc alloc"
                       (os-runtime-ir-source :effects "proc alloc"
                                             :params "(h i32) (tmo i64) (res i32)"
                                             :call "(proc-wait h tmo res)"))
  (expect-clean-source "proc-kill with proc only"
                       (os-runtime-ir-source :effects "proc"
                                             :params "(h i32) (s i32)"
                                             :call "(proc-kill h s)"))
  (expect-clean-source "proc-close with proc only"
                       (os-runtime-ir-source :effects "proc"
                                             :params "(h i32)"
                                             :call "(proc-close h)"))
  (expect-clean-source "proc-stdin with proc alloc"
                       (os-runtime-ir-source :effects "proc alloc"
                                             :params "(h i32) (res i32)"
                                             :call "(proc-stdin h res)"))
  (expect-clean-source "proc-stdout with proc alloc"
                       (os-runtime-ir-source :effects "proc alloc"
                                             :params "(h i32) (res i32)"
                                             :call "(proc-stdout h res)"))
  (expect-clean-source "proc-stderr with proc alloc"
                       (os-runtime-ir-source :effects "proc alloc"
                                             :params "(h i32) (res i32)"
                                             :call "(proc-stderr h res)"))
  (expect-clean-source "signal-watch with proc only"
                       (os-runtime-ir-source :effects "proc"
                                             :params "(s i32)"
                                             :call "(signal-watch s)"))
  (expect-clean-source "signal-poll with proc alloc"
                       (os-runtime-ir-source :effects "proc alloc"
                                             :params "(out i32) (cap i32) (cnt i32)"
                                             :call "(signal-poll out cap cnt)"))
  (expect-clean-source "signal-unwatch with proc only"
                       (os-runtime-ir-source :effects "proc"
                                             :params "(s i32)"
                                             :call "(signal-unwatch s)"))
  ;; DRG-E3004 rejections.
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "pure"))
    (expect-rejected "clock-monotonic-ns from pure is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "clock"))
    (expect-rejected "clock-monotonic-ns without alloc is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source
                     :effects "clock alloc"
                     :params "(p i32) (pl i32) (a i32) (al i32) (e i32) (el i32) (f i32) (res i32)"
                     :call "(proc-spawn p pl a al e el f res)"))
    (expect-rejected "proc-spawn from clock alloc is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "proc"
                                          :params "(d i64)"
                                          :call "(sleep-ns d)"))
    (expect-rejected "sleep-ns from proc is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "pure clock"))
    (expect-rejected "pure combined with clock is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "pure proc"))
    (expect-rejected "pure combined with proc is DRG-E3004" diags ok "DRG-E3004"))
  ;; Neither clock nor proc is an export capability token.
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "clock"
                                          :params "(d i64)"
                                          :call "(sleep-ns d)"
                                          :export "(entry (capability clock))"))
    (expect-rejected "clock export with bogus capability token is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "proc"
                                          :params "(h i32)"
                                          :call "(proc-close h)"
                                          :export "(entry (capability proc))"))
    (expect-rejected "proc export with bogus capability token is DRG-E3004" diags ok "DRG-E3004"))
  ;; Canonical effect rank order: net (8) < clock (9) < proc (10).
  (let ((rendered (drogen::ir-fn-type-text '("i32") "i32" '("proc" "clock" "net" "alloc"))))
    (expect-equal "canonical effect rank order puts net=8, clock=9, proc=10"
                  "(fn (i32) i32 (effects alloc net clock proc))"
                  rendered))
  ;; Arity and type checks.
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :call "(clock-monotonic-ns res res)"))
    (expect-rejected "clock-monotonic-ns with 2 args is DRG-E3002" diags ok "DRG-E3002"))
  (multiple-value-bind (ok diags)
      (check-source (os-runtime-ir-source :effects "clock"
                                          :params "(d i32)"
                                          :call "(sleep-ns d)"))
    (expect-rejected "sleep-ns with i32 duration is DRG-E3003" diags ok "DRG-E3003"))
  ;; Negative conformance fixtures under tests/conformance/fixtures/.
  (let ((dir (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "fixtures"))
                              (asdf:system-source-directory "drogen/tests"))))
    (dolist (stem '("neg-os-clock-pure" "neg-os-proc-from-clock" "neg-os-sleep-from-proc"))
      (let* ((src (conformance-read-file (merge-pathnames (concatenate 'string stem ".drg") dir)))
             (expected (conformance-trim
                        (conformance-read-file (merge-pathnames (concatenate 'string stem ".expected") dir)))))
        (multiple-value-bind (ok diags) (check-source src)
          (expect-rejected (format nil "fixture ~A is ~A" stem expected)
                           diags ok expected))))))

(defun test-os-runtime-lower-and-comptime ()
  (let ((src (os-runtime-surface-all-source)))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "os-runtime-all.drg")
      (expect-equal "os-runtime lower: zero diagnostics" 0 (length diags))
      (expect-true "os-runtime lower: produced IR" (not (null ir)))
      (let ((printed (drogen:print-node ir)))
        (dolist (name '("clock-monotonic-ns" "clock-wall-utc" "sleep-ns"
                        "proc-spawn" "proc-wait" "proc-kill" "proc-close"
                        "proc-stdin" "proc-stdout" "proc-stderr"
                        "signal-watch" "signal-poll" "signal-unwatch"))
          (expect-true (format nil "os-runtime lower: preserves ~A" name)
                       (and (search name printed) t))))))
  ;; Comptime rejects clock/proc primitives with DRG-E7001.
  (let ((src (format nil
                     "(module ct-os~%  (version \"0.1\")~%  (exports f)~%  (imports)~%  (def-fn f ((x i32)) -> i32 ! (pure)~%    (i32.add (comptime (proc-close 1i32)) x)))~%")))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "ct-os.drg")
      (expect-true "os-runtime comptime: no IR produced" (null ir))
      (expect-true "os-runtime comptime: proc-close rejected with DRG-E7001"
                   (some (lambda (d) (string= "DRG-E7001" (drogen:diagnostic-code d)))
                         diags))))
  (let ((src (format nil
                     "(module ct-clock~%  (version \"0.1\")~%  (exports f)~%  (imports)~%  (def-fn f ((x i32)) -> i32 ! (pure)~%    (i32.add (comptime (sleep-ns 0i64)) x)))~%")))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "ct-clock.drg")
      (expect-true "os-runtime comptime: sleep-ns no IR produced" (null ir))
      (expect-true "os-runtime comptime: sleep-ns rejected with DRG-E7001"
                   (some (lambda (d) (string= "DRG-E7001" (drogen:diagnostic-code d)))
                         diags)))))

(defun test-os-runtime-c99-backend ()
  (let ((src (os-runtime-surface-all-source)))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source src :file "os-runtime-all.drg")
      (expect-equal "os-runtime c99 lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (c-text cdiags)
          (drogen:emit-c99-module ir)
        (expect-equal "os-runtime c99 emit: zero diagnostics" 0 (length cdiags))
        (expect-true "os-runtime c99 emit: includes drogen_rt.h"
                     (c99-contains-p "#include \"drogen_rt.h\"" c-text))
        (dolist (helper '("drg_clock_monotonic_ns(" "drg_clock_wall_utc("
                          "drg_sleep_ns(" "drg_proc_spawn("
                          "drg_proc_wait(" "drg_proc_kill("
                          "drg_proc_close(" "drg_proc_stdin("
                          "drg_proc_stdout(" "drg_proc_stderr("
                          "drg_signal_watch(" "drg_signal_poll("
                          "drg_signal_unwatch("))
          (expect-true (format nil "os-runtime c99 emit: calls ~A" helper)
                       (c99-contains-p helper c-text)))))))

(defun test-os-runtime-wasm-refusal-and-opt-in ()
  ;; Default-deny: refuse with DRG-E4001 naming the FIRST clock/proc primitive in source order.
  (let ((ir-multi
         (format nil
                 "(ir-module example/os-order~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn run~%      (params (d i64) (res i32))~%      (ret i32)~%      (effects alloc clock)~%      (locals (a i32) (b i32))~%      (body~%        (let a i32 (sleep-ns d))~%        (let b i32 (clock-monotonic-ns res))~%        (return a))))~%  (exports (run)))~%")))
    (multiple-value-bind (bytes1 diags1)
        (drogen:emit-wasm-source ir-multi :file "os-order.drg")
      (expect-true "os wasm default-deny: no bytes" (null bytes1))
      (expect-true "os wasm default-deny: has DRG-E4001"
                   (and diags1 (string= "DRG-E4001" (drogen:diagnostic-code (first diags1)))))
      (expect-true "os wasm default-deny: names first primitive sleep-ns (source order)"
                   (and diags1
                        (string= "sleep-ns" (drogen:diagnostic-found (first diags1)))
                        (search "sleep-ns" (drogen:diagnostic-message (first diags1)))
                        t))
      ;; Determinism across two runs.
      (multiple-value-bind (bytes2 diags2)
          (drogen:emit-wasm-source ir-multi :file "os-order.drg")
        (expect-true "os wasm default-deny repeat: no bytes" (null bytes2))
        (expect-equal "os wasm default-deny repeat: identical code"
                      (drogen:diagnostic-code (first diags1))
                      (drogen:diagnostic-code (first diags2)))
        (expect-equal "os wasm default-deny repeat: identical message"
                      (drogen:diagnostic-message (first diags1))
                      (drogen:diagnostic-message (first diags2)))))
    ;; WAT also refuses under default-deny.
    (multiple-value-bind (node rdiags)
        (drogen:read-source ir-multi :file "os-order.drg")
      (expect-equal "os wat read: zero diagnostics" 0 (length rdiags))
      (multiple-value-bind (wat wdiags)
          (drogen:emit-wat-module (first node))
        (expect-true "os wat default-deny: nil text" (null wat))
        (expect-true "os wat default-deny: DRG-E4001"
                     (and wdiags (string= "DRG-E4001" (drogen:diagnostic-code (first wdiags))))))))
  ;; Verify the moved Wasm-only fixture passes check-ir-module and fails Wasm with its expected code.
  (let* ((dir (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "os_runtime"))
                               (asdf:system-source-directory "drogen/tests")))
         (drg-path (merge-pathnames "neg-os-wasm-refusal.drg" dir))
         (exp-path (merge-pathnames "neg-os-wasm-refusal.expected" dir))
         (src (conformance-read-file drg-path))
         (expected (conformance-trim (conformance-read-file exp-path))))
    (expect-clean-source "neg-os-wasm-refusal passes checker" src)
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source src :file "neg-os-wasm-refusal.drg")
      (expect-true "neg-os-wasm-refusal: no bytes emitted" (null bytes))
      (expect-true "neg-os-wasm-refusal: diagnostics reported" (> (length diags) 0))
      (expect-equal "neg-os-wasm-refusal: code matches snapshot"
                    expected
                    (drogen:diagnostic-code (first diags)))))
  ;; Opt-in embedding: when *wasm-os-imports-enabled* is true, imports emit in canonical order.
  (let ((drogen::*wasm-os-imports-enabled* t)
        (expected-imports
         '("clock_monotonic_ns" "clock_wall_utc" "sleep_ns"
           "proc_spawn" "proc_wait" "proc_kill" "proc_close"
           "proc_stdin" "proc_stdout" "proc_stderr"
           "signal_watch" "signal_poll" "signal_unwatch")))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source (os-runtime-surface-all-source) :file "os-runtime-all.drg")
      (expect-equal "os-runtime wasm opt-in lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (bytes wdiags)
          (drogen:emit-wasm-module ir)
        (expect-equal "os-runtime wasm opt-in emit: zero diagnostics" 0 (length wdiags))
        (expect-true "os-runtime wasm opt-in emit: valid magic" (wasm-magic-p bytes))
        (multiple-value-bind (sections ok) (wasm-sections bytes)
          (expect-true "os-runtime wasm opt-in emit: valid sections" ok)
          (let ((import-sec (and (assoc 2 sections)
                                 (wasm-section-payload bytes (assoc 2 sections))))
                (export-sec (and (assoc 7 sections)
                                 (wasm-section-payload bytes (assoc 7 sections)))))
            (expect-true "os-runtime wasm opt-in: has Import section" (not (null import-sec)))
            (expect-true "os-runtime wasm opt-in: exports memory"
                         (and export-sec
                              (search "memory" (map 'string #'code-char export-sec))))
            (let ((import-text (map 'string #'code-char import-sec))
                  (cursor 0))
              (dolist (field expected-imports)
                (let ((pos (search field import-text :start2 cursor)))
                  (expect-true (format nil "os-runtime wasm opt-in import order: ~A" field)
                               (not (null pos)))
                  (when pos
                    (setf cursor (+ pos (length field))))))))))))
  ;; sleep-ns only under opt-in emits NO memory export (and encodes i64 param cleanly).
  (let ((drogen::*wasm-os-imports-enabled* t)
        (sleep-only-ir
         (os-runtime-ir-source :effects "clock" :params "(d i64)" :call "(sleep-ns d)")))
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source sleep-only-ir :file "os-sleep-only.drg")
      (expect-equal "os-sleep-only opt-in wasm: zero diagnostics" 0 (length diags))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "os-sleep-only opt-in wasm: valid sections" ok)
        (let ((export-sec (and (assoc 7 sections)
                               (wasm-section-payload bytes (assoc 7 sections)))))
          (expect-true "os-sleep-only opt-in wasm: no memory export"
                       (or (null export-sec)
                           (null (search "memory"
                                         (map 'string #'code-char export-sec))))))))))

(defun run-os-runtime-tests ()
  (let ((*check-count* 0))
    (test-os-runtime-checker)
    (test-os-runtime-lower-and-comptime)
    (test-os-runtime-c99-backend)
    (test-os-runtime-wasm-refusal-and-opt-in)
    (format t "os-runtime tests passed: ~D checks~%" *check-count*)
    *check-count*))
