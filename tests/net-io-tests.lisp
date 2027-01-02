;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Capability gated TCP/UDP sockets and deterministic polling tests (#185).

(defun net-io-ir-source (&key (effects "net alloc")
                              (params "(addr i32) (backlog i32) (res i32)")
                              (ret "i32")
                              (call "(tcp-listen addr backlog res)")
                              (export "(entry)"))
  "Build one minimal Core IR module calling one #185 net shim."
  (format nil
          (concatenate 'string
                       "(ir-module example/net-io-test~%"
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

(defun net-io-surface-all-source ()
  "A surface module that exercises all 10 #185 net primitives."
  (format nil
          (concatenate 'string
                       "(module net-io-all~%"
                       "  (version \"0.1\")~%"
                       "  (exports run-all close-only)~%"
                       "  (imports)~%"
                       "  (def-fn run-all ((addr i32) (buf i32) (cap i32) (res i32) (entries i32) (results i32) (cnt i32)) -> i32 ! (net alloc)~%"
                       "    (let [(e0 i32 (tcp-listen addr 16i32 res))~%"
                       "          (l i32 (mem-load-i32 res))~%"
                       "          (e1 i32 (tcp-accept l res addr))~%"
                       "          (e2 i32 (tcp-connect addr res))~%"
                       "          (s i32 (mem-load-i32 res))~%"
                       "          (e3 i32 (sock-read s buf cap res))~%"
                       "          (e4 i32 (sock-write s buf cap res))~%"
                       "          (e5 i32 (udp-bind addr res))~%"
                       "          (u i32 (mem-load-i32 res))~%"
                       "          (e6 i32 (udp-send u addr buf cap res))~%"
                       "          (e7 i32 (udp-recv u buf cap res addr))~%"
                       "          (e8 i32 (poll entries 1i32 0i32 results cnt))~%"
                       "          (e9 i32 (sock-close s))]~%"
                       "      e0))~%"
                       "  (def-fn close-only ((s i32)) -> i32 ! (net)~%"
                       "    (sock-close s)))~%")))

(defun test-net-io-checker ()
  ;; Buffered/pointer-taking primitives check clean with net alloc; bare and call forms agree.
  (expect-clean-source "tcp-listen with net alloc"
                       (net-io-ir-source))
  (expect-clean-source "tcp-listen via call form"
                       (net-io-ir-source :call "(call tcp-listen addr backlog res)"))
  (expect-clean-source "tcp-accept with net alloc"
                       (net-io-ir-source :params "(l i32) (res i32) (addr i32)"
                                         :call "(tcp-accept l res addr)"))
  (expect-clean-source "tcp-connect with net alloc"
                       (net-io-ir-source :params "(addr i32) (res i32)"
                                         :call "(tcp-connect addr res)"))
  (expect-clean-source "sock-read with net alloc"
                       (net-io-ir-source :params "(s i32) (out i32) (cap i32) (res i32)"
                                         :call "(sock-read s out cap res)"))
  (expect-clean-source "sock-write with net alloc"
                       (net-io-ir-source :params "(s i32) (buf i32) (len i32) (res i32)"
                                         :call "(sock-write s buf len res)"))
  (expect-clean-source "udp-bind with net alloc"
                       (net-io-ir-source :params "(addr i32) (res i32)"
                                         :call "(udp-bind addr res)"))
  (expect-clean-source "udp-send with net alloc"
                       (net-io-ir-source :params "(s i32) (addr i32) (buf i32) (len i32) (res i32)"
                                         :call "(udp-send s addr buf len res)"))
  (expect-clean-source "udp-recv with net alloc"
                       (net-io-ir-source :params "(s i32) (out i32) (cap i32) (res i32) (addr i32)"
                                         :call "(udp-recv s out cap res addr)"))
  (expect-clean-source "poll with net alloc"
                       (net-io-ir-source :params "(e i32) (n i32) (tmo i32) (out i32) (cnt i32)"
                                         :call "(poll e n tmo out cnt)"))
  ;; sock-close takes only a handle word and needs net alone.
  (expect-clean-source "sock-close with net only"
                       (net-io-ir-source :effects "net"
                                         :params "(s i32)"
                                         :call "(sock-close s)"))
  ;; Reject missing net or missing alloc with DRG-E3004.
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "pure"))
    (expect-rejected "tcp-listen from pure is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "fs"
                                      :export "(entry (capability fs))"))
    (expect-rejected "tcp-listen from fs only is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "net"))
    (expect-rejected "tcp-listen from net without alloc is DRG-E3004" diags ok "DRG-E3004")
    (expect-true "tcp-listen missing alloc mentions alloc"
                 (some (lambda (d)
                         (let ((msg (drogen:diagnostic-message d)))
                           (and (stringp msg) (search "alloc" msg))))
                       diags)))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "alloc"))
    (expect-rejected "tcp-listen from alloc without net is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "pure"
                                      :params "(s i32)"
                                      :call "(sock-close s)"))
    (expect-rejected "sock-close from pure is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "pure net"))
    (expect-rejected "pure combined with net is DRG-E3004" diags ok "DRG-E3004"))
  ;; net is not one of the four export capability tokens; claiming one is DRG-E3004.
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :effects "net"
                                      :params "(s i32)"
                                      :call "(sock-close s)"
                                      :export "(entry (capability net))"))
    (expect-rejected "net export with bogus capability token is DRG-E3004" diags ok "DRG-E3004"))
  ;; Canonical effect rank order: net is rank 8 (last, after unsafe).
  (let ((rendered (drogen::ir-fn-type-text '("i32") "i32" '("net" "unsafe" "alloc"))))
    (expect-equal "canonical effect rank order puts unsafe at 7 and net at 8"
                  "(fn (i32) i32 (effects alloc unsafe net))"
                  rendered))
  ;; Arity and type checks.
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :call "(tcp-listen addr backlog)"))
    (expect-rejected "tcp-listen with 2 args is DRG-E3002" diags ok "DRG-E3002"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :params "(s i32)"
                                      :effects "net"
                                      :call "(sock-close s s)"))
    (expect-rejected "sock-close with 2 args is DRG-E3002" diags ok "DRG-E3002"))
  (multiple-value-bind (ok diags)
      (check-source (net-io-ir-source :params "(addr i64) (backlog i32) (res i32)"))
    (expect-rejected "tcp-listen with i64 addr-ptr is DRG-E3003" diags ok "DRG-E3003"))
  ;; Shadowing rejection.
  (multiple-value-bind (ok diags)
      (check-source
       (format nil
               "(ir-module example/shadow-poll~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn poll~%      (params (a i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return a))))~%  (exports))~%"))
    (expect-rejected "shadowing poll is DRG-E3001" diags ok "DRG-E3001")))

(defun test-net-io-lower-and-comptime ()
  (let ((src (net-io-surface-all-source)))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "net-io-all.drg")
      (expect-equal "net-io lower: zero diagnostics" 0 (length diags))
      (expect-true "net-io lower: produced IR" (not (null ir)))
      (let ((printed (drogen:print-node ir)))
        (dolist (name '("tcp-listen" "tcp-accept" "tcp-connect"
                        "sock-read" "sock-write" "udp-bind"
                        "udp-send" "udp-recv" "poll" "sock-close"))
          (expect-true (format nil "net-io lower: preserves ~A" name)
                       (and (search name printed) t))))))
  ;; Comptime rejects effectful net calls with DRG-E7001.
  (let ((src (format nil
                     "(module ct-net~%  (version \"0.1\")~%  (exports f)~%  (imports)~%  (def-fn f ((x i32)) -> i32 ! (pure)~%    (i32.add (comptime (sock-close 1i32)) x)))~%")))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "ct-net.drg")
      (expect-true "net-io comptime: no IR produced" (null ir))
      (expect-true "net-io comptime: sock-close rejected with DRG-E7001"
                   (some (lambda (d) (string= "DRG-E7001" (drogen:diagnostic-code d)))
                         diags)))))

(defun test-net-io-c99-backend ()
  (let ((src (net-io-surface-all-source)))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source src :file "net-io-all.drg")
      (expect-equal "net-io c99 lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (c-text cdiags)
          (drogen:emit-c99-module ir)
        (expect-equal "net-io c99 emit: zero diagnostics" 0 (length cdiags))
        (expect-true "net-io c99 emit: includes drogen_rt.h"
                     (c99-contains-p "#include \"drogen_rt.h\"" c-text))
        (dolist (helper '("drg_net_tcp_listen(" "drg_net_tcp_accept("
                          "drg_net_tcp_connect(" "drg_net_sock_read("
                          "drg_net_sock_write(" "drg_net_udp_bind("
                          "drg_net_udp_send(" "drg_net_udp_recv("
                          "drg_net_sock_close(" "drg_net_poll("))
          (expect-true (format nil "net-io c99 emit: calls ~A" helper)
                       (c99-contains-p helper c-text)))))))

(defun test-net-io-wasm-refusal-and-opt-in ()
  ;; Default-deny: refuse with DRG-E4001 naming the FIRST net primitive in source order.
  (let ((ir-multi
         (format nil
                 "(ir-module example/net-order~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn run~%      (params (u i32) (addr i32) (res i32))~%      (ret i32)~%      (effects net alloc)~%      (locals (a i32) (b i32))~%      (body~%        (let a i32 (udp-bind addr res))~%        (let b i32 (tcp-listen addr 16i32 res))~%        (return a))))~%  (exports (run)))~%")))
    (multiple-value-bind (bytes1 diags1)
        (drogen:emit-wasm-source ir-multi :file "net-order.drg")
      (expect-true "net wasm default-deny: no bytes" (null bytes1))
      (expect-true "net wasm default-deny: has DRG-E4001"
                   (and diags1 (string= "DRG-E4001" (drogen:diagnostic-code (first diags1)))))
      (expect-true "net wasm default-deny: names first primitive udp-bind (source order)"
                   (and diags1
                        (string= "udp-bind" (drogen:diagnostic-found (first diags1)))
                        (search "udp-bind" (drogen:diagnostic-message (first diags1)))
                        t))
      ;; Determinism across two runs.
      (multiple-value-bind (bytes2 diags2)
          (drogen:emit-wasm-source ir-multi :file "net-order.drg")
        (expect-true "net wasm default-deny repeat: no bytes" (null bytes2))
        (expect-equal "net wasm default-deny repeat: identical code"
                      (drogen:diagnostic-code (first diags1))
                      (drogen:diagnostic-code (first diags2)))
        (expect-equal "net wasm default-deny repeat: identical message"
                      (drogen:diagnostic-message (first diags1))
                      (drogen:diagnostic-message (first diags2)))))
    ;; WAT also refuses under default-deny.
    (multiple-value-bind (node rdiags)
        (drogen:read-source ir-multi :file "net-order.drg")
      (expect-equal "net wat read: zero diagnostics" 0 (length rdiags))
      (multiple-value-bind (wat wdiags)
          (drogen:emit-wat-module (first node))
        (expect-true "net wat default-deny: nil text" (null wat))
        (expect-true "net wat default-deny: DRG-E4001"
                     (and wdiags (string= "DRG-E4001" (drogen:diagnostic-code (first wdiags))))))))
  ;; Verify the moved Wasm-only fixture passes check-ir-module and fails Wasm with its expected code.
  (let* ((dir (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "net_io"))
                               (asdf:system-source-directory "drogen/tests")))
         (drg-path (merge-pathnames "neg-net-wasm-refusal.drg" dir))
         (exp-path (merge-pathnames "neg-net-wasm-refusal.expected" dir))
         (src (conformance-read-file drg-path))
         (expected (conformance-trim (conformance-read-file exp-path))))
    (expect-clean-source "neg-net-wasm-refusal passes checker" src)
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source src :file "neg-net-wasm-refusal.drg")
      (expect-true "neg-net-wasm-refusal: no bytes emitted" (null bytes))
      (expect-true "neg-net-wasm-refusal: diagnostics reported" (> (length diags) 0))
      (expect-equal "neg-net-wasm-refusal: code matches snapshot"
                    expected
                    (drogen:diagnostic-code (first diags)))))
  ;; Opt-in embedding: when *wasm-net-imports-enabled* is true, imports emit in canonical order.
  (let ((drogen::*wasm-net-imports-enabled* t)
        (expected-imports
         '("net_tcp_listen" "net_tcp_accept" "net_tcp_connect"
           "net_sock_read" "net_sock_write" "net_udp_bind"
           "net_udp_send" "net_udp_recv" "net_sock_close" "net_poll")))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source (net-io-surface-all-source) :file "net-io-all.drg")
      (expect-equal "net-io wasm opt-in lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (bytes wdiags)
          (drogen:emit-wasm-module ir)
        (expect-equal "net-io wasm opt-in emit: zero diagnostics" 0 (length wdiags))
        (expect-true "net-io wasm opt-in emit: valid magic" (wasm-magic-p bytes))
        (multiple-value-bind (sections ok) (wasm-sections bytes)
          (expect-true "net-io wasm opt-in emit: valid sections" ok)
          (let ((import-sec (and (assoc 2 sections)
                                 (wasm-section-payload bytes (assoc 2 sections))))
                (export-sec (and (assoc 7 sections)
                                 (wasm-section-payload bytes (assoc 7 sections)))))
            (expect-true "net-io wasm opt-in: has Import section" (not (null import-sec)))
            (expect-true "net-io wasm opt-in: exports memory"
                         (and export-sec
                              (search "memory" (map 'string #'code-char export-sec))))
            (let ((import-text (map 'string #'code-char import-sec))
                  (cursor 0))
              (dolist (field expected-imports)
                (let ((pos (search field import-text :start2 cursor)))
                  (expect-true (format nil "net-io wasm opt-in import order: ~A" field)
                               (not (null pos)))
                  (when pos
                    (setf cursor (+ pos (length field))))))))))))
  ;; sock-close only under opt-in emits NO memory export.
  (let ((drogen::*wasm-net-imports-enabled* t)
        (close-only-ir
         (net-io-ir-source :effects "net" :params "(s i32)" :call "(sock-close s)")))
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source close-only-ir :file "net-close-only.drg")
      (expect-equal "net-close-only opt-in wasm: zero diagnostics" 0 (length diags))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "net-close-only opt-in wasm: valid sections" ok)
        (let ((export-sec (and (assoc 7 sections)
                               (wasm-section-payload bytes (assoc 7 sections)))))
          (expect-true "net-close-only opt-in wasm: no memory export"
                       (or (null export-sec)
                           (null (search "memory"
                                         (map 'string #'code-char export-sec))))))))))

(defun run-net-io-tests ()
  (let ((*check-count* 0))
    (test-net-io-checker)
    (test-net-io-lower-and-comptime)
    (test-net-io-c99-backend)
    (test-net-io-wasm-refusal-and-opt-in)
    (format t "net-io tests passed: ~D checks~%" *check-count*)
    *check-count*))
