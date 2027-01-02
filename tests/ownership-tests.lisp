;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for linear ownership and move checking (issue #180, docs/OWNERSHIP.md).
;;;
;;; Verifies positive cases (moves, borrows, reborrows, loop/recur, match, try,
;;; generics monomorphization, LIFO defer disposal parity across Wasm and C99, and
;;; Node.js Wasm execution), negative cases (use-after-move, double move, XOR borrow
;;; conflicts, move while borrowed, borrow escape across return/res/opt/global/closure,
;;; try borrowed error, match while borrowed, defer moving enclosing owner, partial
;;; move, loop double move, missing disposal effect DRG-E3004), and zero-change parity
;;; for modules without ownership types or expressions.

(defun own-source (&rest lines)
  (with-output-to-string (s)
    (dolist (line lines)
      (write-string line s)
      (write-char #\Newline s))))

(defun own-check-surface (source &key (file "ownership-test.drg"))
  "Lower and check a surface module. Returns (values ok-p ir diagnostics)."
  (multiple-value-bind (ir lower-diags) (drogen:lower-source source :file file)
    (if (or lower-diags (null ir))
        (values nil ir lower-diags)
        (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
          (values ok ir check-diags)))))

(defun own-check-ir (source &key (file "ownership-ir.drg"))
  "Check a Core IR module directly. Returns (values ok-p diagnostics)."
  (drogen:check-ir-source source :file file))

(defun own-has-code-p (diags code)
  (not (null (find-if (lambda (d) (equal code (drogen:diagnostic-code d))) diags))))

(defun own-expect-code (label code diags)
  (expect-true label (own-has-code-p diags code)))

(defun own-expect-backends (label ir)
  (multiple-value-bind (wasm wdiags) (drogen:emit-wasm-module ir)
    (expect-equal (format nil "~A: wasm emits no diagnostics" label) 0 (length wdiags))
    (expect-true (format nil "~A: wasm emits bytes" label) (and wasm (> (length wasm) 0)))
    (multiple-value-bind (c99 cdiags) (drogen:emit-c99-module ir)
      (expect-equal (format nil "~A: c99 emits no diagnostics" label) 0 (length cdiags))
      (expect-true (format nil "~A: c99 emits source" label) (and c99 (> (length c99) 0)))
      (values wasm c99))))

(defun own-node-available-p ()
  (ignore-errors
    (multiple-value-bind (out err status)
        (uiop:run-program '("node" "--version")
                          :output :string
                          :error-output :string
                          :ignore-error-status t)
      (declare (ignore out err))
      (zerop status))))

(defun own-run-wasm-node (wasm-bytes js-expr)
  (let* ((dir (uiop:temporary-directory))
         (tag (format nil "drogen-own-~D-~D" (get-universal-time) (random 1000000)))
         (wasm-path (merge-pathnames (format nil "~A.wasm" tag) dir))
         (mjs-path (merge-pathnames (format nil "~A.mjs" tag) dir)))
    (unwind-protect
         (progn
           (with-open-file (s wasm-path :direction :output
                              :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
             (write-sequence wasm-bytes s))
           (with-open-file (s mjs-path :direction :output
                              :if-exists :supersede
                              :external-format :utf-8)
             (format s "import fs from 'node:fs';~%")
             (format s "const bytes = fs.readFileSync(~S);~%" (namestring wasm-path))
             (format s "const mod = await WebAssembly.instantiate(bytes, {});~%")
             (format s "const inst = mod.instance.exports;~%")
             (format s "console.log(String(~A));~%" js-expr))
           (multiple-value-bind (out err status)
               (uiop:run-program (list "node" (namestring mjs-path))
                                 :output :string
                                 :error-output :string
                                 :ignore-error-status t)
             (declare (ignore err))
             (if (zerop status)
                 (string-trim '(#\Space #\Tab #\Newline #\Return) out)
                 nil)))
      (ignore-errors (delete-file wasm-path))
      (ignore-errors (delete-file mjs-path)))))

;;; -------------------------------------------------------------------------------------
;;; Positive cases
;;; -------------------------------------------------------------------------------------

(defun own-check-positive-moves-and-borrows ()
  ;; P01/P02: acquire/move into let binding, pass to callee, return owner.
  (let ((src (own-source
              "(module test/own-move"
              "  (version \"0.1\")"
              "  (exports relay)"
              "  (imports)"
              "  (def-fn pass ((h (own i32))) -> (own i32) ! (pure) h)"
              "  (def-fn relay ((h (own i32))) -> (own i32) ! (pure)"
              "    (let [(h2 (own i32) h)]"
              "      (pass h2))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P01/P02: move and relay accepted" ok)
      (expect-equal "own P01/P02: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (multiple-value-bind (wasm c99) (own-expect-backends "own P01/P02" ir)
          (declare (ignore c99))
          (when (own-node-available-p)
            (expect-equal "own P01/P02: wasm returns owned handle unchanged"
                          "42"
                          (own-run-wasm-node wasm "inst.relay(42)")))))))
  ;; P03: multiple shared borrows coexist; copyable shared borrow.
  (let ((src (own-source
              "(module test/own-shared"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn peek ((r (borrow i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(r1 (borrow (own i32)) (borrow h))"
              "          (r2 (borrow (own i32)) (borrow h))]"
              "      (i32.add 0i32 1i32))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own P03: overlapping shared borrows accepted" ok)
      (expect-equal "own P03: zero diagnostics" 0 (length diags))))
  ;; P04: shared borrow and exclusive borrow in separate sequential scopes.
  (let ((src (own-source
              "(module test/own-seq-borrows"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn read-h ((r (borrow (own i32)))) -> i32 ! (pure) 10i32)"
              "  (def-fn write-h ((w (borrow-mut (own i32)))) -> i32 ! (pure) 20i32)"
              "  (def-fn consume ((h (own i32))) -> i32 ! (pure) 30i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(a i32 (let [(r (borrow (own i32)) (borrow h))] (read-h r)))]"
              "      (let [(b i32 (let [(w (borrow-mut (own i32)) (borrow-mut h))] (write-h w)))]"
              "        (i32.add (i32.add a b) (consume h))))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P04: sequential shared then mut borrow then move accepted" ok)
      (expect-equal "own P04: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (multiple-value-bind (wasm c99) (own-expect-backends "own P04" ir)
          (declare (ignore c99))
          (when (own-node-available-p)
            (expect-equal "own P04: wasm returns 60"
                          "60"
                          (own-run-wasm-node wasm "inst.run(7)")))))))
  ;; Shared borrow copyability & reborrow; exclusive reborrow suspends outer borrow.
  (let ((src (own-source
              "(module test/own-reborrow"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn use-s ((r (borrow (borrow (own i32))))) -> i32 ! (pure) 1i32)"
              "  (def-fn use-m ((w (borrow-mut (borrow-mut (own i32))))) -> i32 ! (pure) 2i32)"
              "  (def-fn use-w ((w (borrow-mut (own i32)))) -> i32 ! (pure) 3i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(a i32 (let [(r (borrow (own i32)) (borrow h))]"
              "                   (let [(r2 (borrow (own i32)) r)]"
              "                     (use-s (borrow r2)))))]"
              "      (let [(b i32 (let [(w (borrow-mut (own i32)) (borrow-mut h))]"
              "                   (let [(inner i32 (use-m (borrow-mut w)))]"
              "                     (i32.add inner (use-w w)))))]"
              "        (i32.add a b)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own reborrow: shared copy+reborrow and exclusive reborrow accepted" ok)
      (expect-equal "own reborrow: zero diagnostics" 0 (length diags))))
  ;; Affine relaxation: unused owned binding disposed cleanly at scope exit.
  (let ((src (own-source
              "(module test/own-affine"
              "  (version \"0.1\")"
              "  (exports drop-unused)"
              "  (imports)"
              "  (def-fn drop-unused ((h (own i32))) -> i32 ! (pure)"
              "    (let [(unused (own i32) h)]"
              "      99i32)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own affine: unused owner accepted" ok)
      (expect-equal "own affine: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own affine" ir)))))

(defun own-check-positive-control-flow-and-generics ()
  ;; P05: loop/recur moves owned binding into next iteration.
  (let ((src (own-source
              "(module test/own-loop"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn advance ((h (own i32))) -> (own i32) ! (pure) h)"
              "  (def-fn finish ((h (own i32))) -> i32 ! (pure) 5i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (loop [(cur (own i32) h)"
              "           (i i32 0i32)]"
              "      (if (i32.lt i 3i32)"
              "          (recur (advance cur) (i32.add i 1i32))"
              "          (finish cur)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P05: loop/recur moves owned binding" ok)
      (expect-equal "own P05: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own P05" ir))))
  ;; P06: match consumes owned res once, arms move payloads.
  (let ((src (own-source
              "(module test/own-match"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn take-ok ((v (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn take-err ((e (own i32))) -> i32 ! (pure) 2i32)"
              "  (def-fn run ((r (own (res (own i32) (own i32))))) -> i32 ! (alloc)"
              "    (match r (res (own i32) (own i32))"
              "      (ok v (take-ok v))"
              "      (err e (take-err e)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P06: match consumes owned res once" ok)
      (expect-equal "own P06: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own P06" ir))))
  ;; P07: try moves owned ok payload and propagates owned err payload.
  (let ((src (own-source
              "(module test/own-try"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((r (res (own i32) (own i32)))) -> (res (own i32) (own i32)) ! (alloc)"
              "    (try r (v (own i32)) (e (own i32))"
              "      (res/ok (own i32) (own i32) v))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P07: try moves owned ok and propagates owned err" ok)
      (expect-equal "own P07: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own P07" ir))))
  ;; P08: LIFO deferred disposal order parity across Core IR, C99, and Wasm (Node.js).
  (let ((obs-src (own-source
                  "(module test/own-lifo-obs"
                  "  (version \"0.1\")"
                  "  (exports run get-log)"
                  "  (imports)"
                  "  (def-global log i32 0i32)"
                  "  (def-fn close-a ((a (own i32))) -> unit ! (alloc)"
                  "    (global-set log (i32.add (i32.mul log 10i32) 1i32)))"
                  "  (def-fn close-b ((b (own i32))) -> unit ! (alloc)"
                  "    (global-set log (i32.add (i32.mul log 10i32) 2i32)))"
                  "  (def-fn get-log () -> i32 ! (pure) log)"
                  "  (def-fn run ((a (own i32)) (b (own i32))) -> unit ! (alloc)"
                  "    (let [(u0 unit (global-set log 0i32))"
                  "          (u1 unit (defer (close-b b)))"
                  "          (u2 unit (defer (close-a a)))]"
                  "      #unit)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface obs-src)
      (expect-true "own P08: LIFO deferred moves accepted" ok)
      (expect-equal "own P08: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (let ((ir-text (drogen:print-node ir)))
          (let ((pos-a (search "(call close-a a)" ir-text))
                (pos-b (search "(call close-b b)" ir-text)))
            (expect-true "own P08: close-a runs before close-b in Core IR"
                         (and pos-a pos-b (< pos-a pos-b)))))
        (multiple-value-bind (wasm c99) (own-expect-backends "own P08" ir)
          (let ((pos-a (search "drg_fn_close_x002da(" c99))
                (pos-b (search "drg_fn_close_x002db(" c99)))
            (expect-true "own P08: close-a runs before close-b in C99"
                         (and pos-a pos-b (< pos-a pos-b))))
          (when (own-node-available-p)
            (expect-equal "own P08: wasm executes close-a then close-b (log=12)"
                          "12"
                          (own-run-wasm-node wasm "(inst.run(1, 2), inst['get-log']())")))))))
  ;; P09: deferred borrow of enclosing owner, then explicit move after inner scope exits.
  (let ((src (own-source
              "(module test/own-defer-borrow"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn peek ((r (borrow (own i32)))) -> unit ! (pure) #unit)"
              "  (def-fn close ((h (own i32))) -> i32 ! (pure) 7i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(x i32 (let [(z i32 0i32)]"
              "                   (let [(d unit (defer (peek (borrow h))))] z)))]"
              "      (i32.add x (close h)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P09: deferred borrow of enclosing owner then move accepted" ok)
      (expect-equal "own P09: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own P09" ir))))
  ;; P10: generics monomorphization preserves (own T) and (borrow T).
  (let ((src (own-source
              "(module test/own-generics"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn id [t] ((x t)) -> t ! (pure) x)"
              "  (def-fn wrap-id [t] ((x (own t))) -> (own t) ! (pure) x)"
              "  (def-fn peek [t] ((r (borrow (own t)))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> (own i32) ! (pure)"
              "    (let [(h2 (own i32) (wrap-id [i32] h))]"
              "      (id [(own i32)] h2))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own P10: generics preserve own/borrow wrappers" ok)
      (expect-equal "own P10: zero diagnostics" 0 (length diags))
      (when (and ok ir)
        (own-expect-backends "own P10" ir))))
  ;; Zero-change parity: module without ownership emits no scope markers.
  (let ((src (own-source
              "(module test/no-own"
              "  (version \"0.1\")"
              "  (exports add)"
              "  (imports)"
              "  (def-fn add ((a i32) (b i32)) -> i32 ! (pure)"
              "    (let [(s i32 (i32.add a b))] s)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (expect-true "own parity: non-ownership module accepted" ok)
      (expect-equal "own parity: zero diagnostics" 0 (length diags))
      (when ir
        (let ((text (drogen:print-node ir)))
          (expect-true "own parity: no scope-enter emitted" (null (search "scope-enter" text)))
          (expect-true "own parity: no scope-exit emitted" (null (search "scope-exit" text))))))))

;;; -------------------------------------------------------------------------------------
;;; Negative cases
;;; -------------------------------------------------------------------------------------

(defun own-check-negative-moves-and-borrows ()
  ;; N01: use after move.
  (let ((src (own-source
              "(module test/neg-uam"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn consume ((h (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(h2 (own i32) h)]"
              "      (consume h))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N01: use after move rejected" (not ok))
      (own-expect-code "own N01: DRG-E3003" "DRG-E3003" diags)))
  ;; N02: double move.
  (let ((src (own-source
              "(module test/neg-double-move"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn consume ((h (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (i32.add (consume h) (consume h))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N02: double move rejected" (not ok))
      (own-expect-code "own N02: DRG-E3003" "DRG-E3003" diags)))
  ;; No implicit coercion between (own i32) and i32.
  (let ((src (own-source
              "(module test/neg-coerce"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure) h))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own coercion: (own i32) as i32 rejected" (not ok))
      (own-expect-code "own coercion: DRG-E3003" "DRG-E3003" diags)))
  ;; N04: shared + exclusive borrow overlap in nested scopes.
  (let ((src (own-source
              "(module test/neg-xor-shared-mut"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn write-h ((w (borrow-mut (own i32)))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(r (borrow (own i32)) (borrow h))]"
              "      (let [(w (borrow-mut (own i32)) (borrow-mut h))]"
              "        (write-h w)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N04: shared+mut borrow overlap rejected" (not ok))
      (own-expect-code "own N04: DRG-E3003" "DRG-E3003" diags)))
  ;; N05: two exclusive borrows overlap in nested scopes.
  (let ((src (own-source
              "(module test/neg-xor-mut-mut"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn write-h ((w (borrow-mut (own i32)))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(w1 (borrow-mut (own i32)) (borrow-mut h))]"
              "      (let [(w2 (borrow-mut (own i32)) (borrow-mut h))]"
              "        (write-h w2)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N05: mut+mut borrow overlap rejected" (not ok))
      (own-expect-code "own N05: DRG-E3003" "DRG-E3003" diags)))
  ;; N06: move owner while borrow is live.
  (let ((src (own-source
              "(module test/neg-move-borrowed"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn consume ((h (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(r (borrow (own i32)) (borrow h))]"
              "      (consume h))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N06: move while borrowed rejected" (not ok))
      (own-expect-code "own N06: DRG-E3003" "DRG-E3003" diags)))
  ;; Reborrow rules: shared cannot reborrow as mut; mut cannot reborrow as shared;
  ;; suspended exclusive borrow cannot be used while reborrow is live.
  (let ((src (own-source
              "(module test/neg-reborrow-shared-to-mut"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(r (borrow (own i32)) (borrow h))]"
              "      (let [(w (borrow-mut (borrow (own i32))) (borrow-mut r))]"
              "        0i32))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own reborrow: shared->mut rejected" (not ok))
      (own-expect-code "own reborrow: shared->mut DRG-E3003" "DRG-E3003" diags)))
  (let ((src (own-source
              "(module test/neg-reborrow-mut-to-shared"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(w (borrow-mut (own i32)) (borrow-mut h))]"
              "      (let [(r (borrow (borrow-mut (own i32))) (borrow w))]"
              "        0i32))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own reborrow: mut->shared rejected" (not ok))
      (own-expect-code "own reborrow: mut->shared DRG-E3003" "DRG-E3003" diags))))

(defun own-check-negative-escapes-and-control-flow ()
  ;; N07: return a borrow directly.
  (let ((src (own-source
              "(module test/neg-return-borrow"
              "  (version \"0.1\")"
              "  (exports peek)"
              "  (imports)"
              "  (def-fn peek ((h (own i32))) -> (borrow (own i32)) ! (pure)"
              "    (borrow h)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N07: return borrow rejected" (not ok))
      (own-expect-code "own N07: DRG-E3003" "DRG-E3003" diags)))
  ;; Indirect return of borrow inside (res ...).
  (let ((src (own-source
              "(module test/neg-return-res-borrow"
              "  (version \"0.1\")"
              "  (exports peek)"
              "  (imports)"
              "  (def-fn peek ((h (own i32))) -> (res (borrow (own i32)) i32) ! (alloc)"
              "    (res/ok (borrow (own i32)) i32 (borrow h))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own escape: return borrow in res rejected" (not ok))
      (own-expect-code "own escape: res borrow DRG-E3003" "DRG-E3003" diags)))
  ;; N08: store a borrow in a module global (checked directly in Core IR).
  (let ((ir (own-source
             "(ir-module test/neg-global-borrow"
             "  (version \"0.1\")"
             "  (imports)"
             "  (globals (g i32 (init i32 0i32) (mut)))"
             "  (types)"
             "  (fns"
             "    (ir-fn run"
             "      (params (h (own i32)))"
             "      (ret unit)"
             "      (effects alloc)"
             "      (locals (r (borrow (own i32))))"
             "      (body"
             "        (let r (borrow (own i32)) (borrow h))"
             "        (global-set g r)"
             "        (return #unit))))"
             "  (exports (run)))")))
    (multiple-value-bind (ok diags) (own-check-ir ir)
      (expect-true "own N08: global-set with borrow rejected" (not ok))
      (own-expect-code "own N08: DRG-E3003" "DRG-E3003" diags)))
  ;; N09: capture a borrow in a closure.
  (let ((src (own-source
              "(module test/neg-closure-borrow"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((h (own i32))) -> i32 ! (alloc)"
              "    (let [(r (borrow (own i32)) (borrow h))]"
              "      (let [(f (closure [] -> i32 ! (pure))"
              "              (closure (captures (r (borrow (own i32)))) () -> i32 ! (pure) 1i32))]"
              "        (closure-call f)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N09: closure capturing borrow rejected" (not ok))
      (own-expect-code "own N09: DRG-E3003" "DRG-E3003" diags)))
  ;; N10: defer in inner scope moving enclosing-scope owner.
  (let ((src (own-source
              "(module test/neg-defer-enclosing"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn close ((h (own i32))) -> unit ! (pure) #unit)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(a (own i32) h)]"
              "      (let [(u unit (defer (close a)))]"
              "        0i32))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N10: defer moving enclosing owner rejected" (not ok))
      (own-expect-code "own N10: DRG-E3003" "DRG-E3003" diags)))
  ;; N11: two defers in same scope moving the same owner (LIFO use-after-move).
  (let ((src (own-source
              "(module test/neg-defer-double"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn close ((h (own i32))) -> unit ! (pure) #unit)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(u1 unit (defer (close h)))"
              "          (u2 unit (defer (close h)))]"
              "      0i32)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N11: two defers moving same owner rejected" (not ok))
      (own-expect-code "own N11: DRG-E3003" "DRG-E3003" diags)))
  ;; N12: try propagating borrowed error payload.
  (let ((src (own-source
              "(module test/neg-try-borrowed-err"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((r (res i32 (borrow i32)))) -> (res i32 (borrow i32)) ! (alloc)"
              "    (try r (v i32) (e (borrow i32))"
              "      (res/ok i32 (borrow i32) v))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N12: try propagating borrowed error rejected" (not ok))
      (own-expect-code "own N12: DRG-E3003" "DRG-E3003" diags)))
  ;; N13: match owned scrutinee while borrow is live.
  (let ((src (own-source
              "(module test/neg-match-borrowed"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn run ((r (own (res i32 i32)))) -> i32 ! (alloc)"
              "    (let [(b (borrow (own (res i32 i32))) (borrow r))]"
              "      (match r (res i32 i32)"
              "        (ok v v)"
              "        (err e e)))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N13: match owned scrutinee while borrowed rejected" (not ok))
      (own-expect-code "own N13: DRG-E3003" "DRG-E3003" diags)))
  ;; N14: use after deferred move in same scope.
  (let ((src (own-source
              "(module test/neg-use-after-defer"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn close ((h (own i32))) -> unit ! (pure) #unit)"
              "  (def-fn take ((h (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(u unit (defer (close h)))]"
              "      (take h))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N14: move after defer move in same scope rejected" (not ok))
      (own-expect-code "own N14: DRG-E3003" "DRG-E3003" diags)))
  ;; Loop moving outer owned binding across recur.
  (let ((src (own-source
              "(module test/neg-loop-outer-move"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn take ((h (own i32))) -> i32 ! (pure) 1i32)"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (loop [(i i32 0i32)]"
              "      (if (i32.lt i (take h))"
              "          (recur (i32.add i 1i32))"
              "          i))))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own loop: moving outer owner before recur rejected" (not ok))
      (own-expect-code "own loop: DRG-E3003" "DRG-E3003" diags))))

(defun own-check-missing-disposal-effect ()
  ;; N15: deferred disposal requires an effect the enclosing function does not declare.
  (let ((src (own-source
              "(module test/neg-disposal-effect"
              "  (version \"0.1\")"
              "  (exports run)"
              "  (imports)"
              "  (def-fn close ((h (own i32))) -> unit ! (io) (print-str \"close\"))"
              "  (def-fn run ((h (own i32))) -> i32 ! (pure)"
              "    (let [(u unit (defer (close h)))]"
              "      0i32)))")))
    (multiple-value-bind (ok ir diags) (own-check-surface src)
      (declare (ignore ir))
      (expect-true "own N15: missing disposal effect rejected" (not ok))
      (own-expect-code "own N15: DRG-E3004" "DRG-E3004" diags))))

(defun run-ownership-tests ()
  (own-check-positive-moves-and-borrows)
  (own-check-positive-control-flow-and-generics)
  (own-check-negative-moves-and-borrows)
  (own-check-negative-escapes-and-control-flow)
  (own-check-missing-disposal-effect)
  1)
