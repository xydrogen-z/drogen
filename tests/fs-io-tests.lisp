;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Capability gated POSIX and Win32 file descriptor and directory I/O tests (#184).

(defun fs-io-ir-source (&key (effects "fs alloc")
                             (params "(p i32) (l i32) (flags i32) (res i32)")
                             (ret "i32")
                             (call "(fs-open p l flags res)")
                             (export "(entry (capability fs))"))
  "Build one minimal Core IR module calling one #184 fs shim."
  (format nil
          (concatenate 'string
                       "(ir-module example/fs-io-test~%"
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

(defun fs-io-surface-all-source ()
  "A surface module that exercises all 11 #184 shims in canonical order."
  (concatenate 'string
               "(module fs-io-all~%"
               "  (version \"0.1\")~%"
               "  (exports run-all close-only)~%"
               "  (imports)~%"
               "  (def-fn run-all ((p i32) (l i32) (p2 i32) (l2 i32) (buf i32) (cap i32) (res i32)) -> i32 ! (fs alloc)~%"
               "    (let [(e0 i32 (fs-open p l 11i32 res))~%"
               "          (h i32 (mem-load-i32 res))~%"
               "          (e1 i32 (fs-read h buf cap res))~%"
               "          (e2 i32 (fs-write h buf cap res))~%"
               "          (e3 i32 (fs-seek h 0i32 0i32 res))~%"
               "          (e4 i32 (fs-flush h))~%"
               "          (e5 i32 (fs-close h))~%"
               "          (e6 i32 (fs-stat p l res))~%"
               "          (e7 i32 (fs-mkdir p l 7i32))~%"
               "          (e8 i32 (fs-readdir h buf cap res))~%"
               "          (e9 i32 (fs-rename p l p2 l2))~%"
               "          (e10 i32 (fs-remove p l 0i32))]~%"
               "      e0))~%"
               "  (def-fn close-only ((h i32)) -> i32 ! (fs)~%"
               "    (let [(a i32 (fs-flush h))~%"
               "          (b i32 (fs-close h))]~%"
               "      b)))~%"))

(defun test-fs-io-checker ()
  ;; Buffered shims check clean with fs alloc; bare and call forms agree.
  (expect-clean-source "fs-open with fs alloc"
                       (fs-io-ir-source))
  (expect-clean-source "fs-open via call form"
                       (fs-io-ir-source :call "(call fs-open p l flags res)"))
  (expect-clean-source "fs-read with fs alloc"
                       (fs-io-ir-source :call "(fs-read p l flags res)"))
  (expect-clean-source "fs-write with fs alloc"
                       (fs-io-ir-source :call "(fs-write p l flags res)"))
  (expect-clean-source "fs-seek with fs alloc"
                       (fs-io-ir-source :call "(fs-seek p l flags res)"))
  (expect-clean-source "fs-stat with fs alloc"
                       (fs-io-ir-source :params "(p i32) (l i32) (res i32)"
                                        :call "(fs-stat p l res)"))
  (expect-clean-source "fs-mkdir with fs alloc"
                       (fs-io-ir-source :params "(p i32) (l i32) (m i32)"
                                        :call "(fs-mkdir p l m)"))
  (expect-clean-source "fs-readdir with fs alloc"
                       (fs-io-ir-source :call "(fs-readdir p l flags res)"))
  (expect-clean-source "fs-rename with fs alloc"
                       (fs-io-ir-source :params "(p1 i32) (l1 i32) (p2 i32) (l2 i32)"
                                        :call "(fs-rename p1 l1 p2 l2)"))
  (expect-clean-source "fs-remove with fs alloc"
                       (fs-io-ir-source :params "(p i32) (l i32) (f i32)"
                                        :call "(fs-remove p l f)"))
  ;; Unbuffered shims require fs only (no alloc needed).
  (expect-clean-source "fs-flush with fs only"
                       (fs-io-ir-source :effects "fs"
                                        :params "(h i32)"
                                        :call "(fs-flush h)"))
  (expect-clean-source "fs-close with fs only"
                       (fs-io-ir-source :effects "fs"
                                        :params "(h i32)"
                                        :call "(fs-close h)"))
  ;; Reject missing fs or missing alloc with DRG-E3004.
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "pure"))
    (expect-rejected "fs-open from pure is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "io"
                                     :export "(entry (capability io))"))
    (expect-rejected "fs-open from io only is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "fs"))
    (expect-rejected "fs-open from fs without alloc is DRG-E3004" diags ok "DRG-E3004")
    (expect-true "fs-open missing alloc mentions alloc"
                 (some (lambda (d)
                         (let ((msg (drogen:diagnostic-message d)))
                           (and (stringp msg) (search "alloc" msg))))
                       diags)))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "alloc"))
    (expect-rejected "fs-open from alloc without fs is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "pure"
                                     :params "(h i32)"
                                     :call "(fs-close h)"
                                     :export "(entry)"))
    (expect-rejected "fs-close from pure is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "alloc"
                                     :params "(h i32)"
                                     :call "(fs-flush h)"
                                     :export "(entry)"))
    (expect-rejected "fs-flush from alloc only is DRG-E3004" diags ok "DRG-E3004"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :effects "fs alloc"
                                     :export "(entry)"))
    (expect-rejected "fs-open export without capability fs is DRG-E3004" diags ok "DRG-E3004"))
  ;; Arity and type checks.
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :call "(fs-open p l flags)"))
    (expect-rejected "fs-open with 3 args is DRG-E3002" diags ok "DRG-E3002"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :params "(h i32)"
                                     :effects "fs"
                                     :call "(fs-close h h)"))
    (expect-rejected "fs-close with 2 args is DRG-E3002" diags ok "DRG-E3002"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :params "(p i64) (l i32) (flags i32) (res i32)"))
    (expect-rejected "fs-open with i64 path-ptr is DRG-E3003" diags ok "DRG-E3003"))
  (multiple-value-bind (ok diags)
      (check-source (fs-io-ir-source :params "(h i32)" :effects "fs" :ret "i64"
                                     :call "(fs-close h)"))
    (expect-rejected "fs-close bound to i64 is DRG-E3003" diags ok "DRG-E3003"))
  ;; Shadowing rejection.
  (multiple-value-bind (ok diags)
      (check-source
       (format nil
               "(ir-module example/shadow-fs-open~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn fs-open~%      (params (a i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return a))))~%  (exports))~%"))
    (expect-rejected "shadowing fs-open is DRG-E3001" diags ok "DRG-E3001")))

(defun test-fs-io-lower-and-comptime ()
  (let ((src (format nil (fs-io-surface-all-source))))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "fs-io-all.drg")
      (expect-equal "fs-io lower: zero diagnostics" 0 (length diags))
      (expect-true "fs-io lower: produced IR" (not (null ir)))
      (let ((printed (drogen:print-node ir)))
        (dolist (name '("fs-open" "fs-read" "fs-write" "fs-seek" "fs-flush"
                        "fs-close" "fs-stat" "fs-mkdir" "fs-readdir"
                        "fs-rename" "fs-remove"))
          (expect-true (format nil "fs-io lower: preserves ~A" name)
                       (and (search name printed) t))))))
  ;; Comptime rejects effectful fs_* calls with DRG-E7001.
  (let ((src (format nil
                     "(module ct-fs~%  (version \"0.1\")~%  (exports f)~%  (imports)~%  (def-fn f ((x i32)) -> i32 ! (pure)~%    (i32.add (comptime (fs-close 4i32)) x)))~%")))
    (multiple-value-bind (ir diags)
        (drogen:lower-source src :file "ct-fs.drg")
      (expect-true "fs-io comptime: no IR produced" (null ir))
      (expect-true "fs-io comptime: fs-close rejected with DRG-E7001"
                   (some (lambda (d) (string= "DRG-E7001" (drogen:diagnostic-code d)))
                         diags)))))

(defun test-fs-io-c99-backend ()
  (let ((src (format nil (fs-io-surface-all-source))))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source src :file "fs-io-all.drg")
      (expect-equal "fs-io c99 lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (c-text cdiags)
          (drogen:emit-c99-module ir)
        (expect-equal "fs-io c99 emit: zero diagnostics" 0 (length cdiags))
        (expect-true "fs-io c99 emit: includes drogen_rt.h"
                     (c99-contains-p "#include \"drogen_rt.h\"" c-text))
        (dolist (helper '("drg_fs_open(" "drg_fs_read(" "drg_fs_write("
                          "drg_fs_seek(" "drg_fs_flush(" "drg_fs_close("
                          "drg_fs_stat(" "drg_fs_mkdir(" "drg_fs_readdir("
                          "drg_fs_rename(" "drg_fs_remove("))
          (expect-true (format nil "fs-io c99 emit: calls ~A" helper)
                       (c99-contains-p helper c-text)))))))

(defun test-fs-io-wasm-backend ()
  (let* ((src (format nil (fs-io-surface-all-source)))
         (expected-imports
          '("fs_open" "fs_read" "fs_write" "fs_seek" "fs_flush" "fs_close"
            "fs_stat" "fs_mkdir" "fs_readdir" "fs_rename" "fs_remove")))
    (multiple-value-bind (ir ldiags)
        (drogen:lower-source src :file "fs-io-all.drg")
      (expect-equal "fs-io wasm lower: zero diagnostics" 0 (length ldiags))
      (multiple-value-bind (bytes wdiags)
          (drogen:emit-wasm-module ir)
        (expect-equal "fs-io wasm emit: zero diagnostics" 0 (length wdiags))
        (expect-true "fs-io wasm emit: valid magic" (wasm-magic-p bytes))
        (multiple-value-bind (sections ok) (wasm-sections bytes)
          (expect-true "fs-io wasm emit: valid sections" ok)
          (let ((import-sec (and (assoc 2 sections)
                                 (wasm-section-payload bytes (assoc 2 sections))))
                (export-sec (and (assoc 7 sections)
                                 (wasm-section-payload bytes (assoc 7 sections)))))
            (expect-true "fs-io wasm emit: has Import section" (not (null import-sec)))
            (expect-true "fs-io wasm emit: exports memory"
                         (and export-sec
                              (search "memory"
                                      (map 'string #'code-char export-sec))))
            ;; Verify canonical ordering of all 11 import names.
            (let ((import-text (map 'string #'code-char import-sec))
                  (cursor 0))
              (dolist (field expected-imports)
                (let ((pos (search field import-text :start2 cursor)))
                  (expect-true (format nil "fs-io wasm import order: ~A" field)
                               (not (null pos)))
                  (when pos
                    (setf cursor (+ pos (length field))))))))))
      ;; WAT output contains all 11 env imports with expected signatures.
      (multiple-value-bind (wat wat-diags)
          (drogen:emit-wat-module ir)
        (expect-equal "fs-io wat emit: zero diagnostics" 0 (length wat-diags))
        (expect-true "fs-io wat: fs_open signature"
                     (and (search "(import \"env\" \"fs_open\" (func $fs_open (param i32 i32 i32 i32) (result i32)))"
                                  wat)
                          t))
        (expect-true "fs-io wat: fs_close signature"
                     (and (search "(import \"env\" \"fs_close\" (func $fs_close (param i32) (result i32)))"
                                  wat)
                          t))
        (expect-true "fs-io wat: fs_remove signature"
                     (and (search "(import \"env\" \"fs_remove\" (func $fs_remove (param i32 i32 i32) (result i32)))"
                                  wat)
                          t)))))
  ;; Unbuffered-only module (fs-flush + fs-close) emits NO memory export.
  (let ((close-only-ir
         (fs-io-ir-source :effects "fs" :params "(h i32)" :call "(fs-close h)")))
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source close-only-ir :file "fs-close-only.drg")
      (expect-equal "fs-close-only wasm: zero diagnostics" 0 (length diags))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "fs-close-only wasm: valid sections" ok)
        (let ((export-sec (and (assoc 7 sections)
                               (wasm-section-payload bytes (assoc 7 sections)))))
          (expect-true "fs-close-only wasm: no memory export"
                       (or (null export-sec)
                           (null (search "memory"
                                         (map 'string #'code-char export-sec)))))))))
  ;; Pure module emits NO Import section at all.
  (let ((pure-ir
         (format nil
                 "(ir-module example/pure~%  (version \"0.1\")~%  (imports)~%  (globals)~%  (types)~%  (fns~%    (ir-fn id~%      (params (x i32))~%      (ret i32)~%      (effects pure)~%      (locals)~%      (body (return x))))~%  (exports (id)))~%")))
    (multiple-value-bind (bytes diags)
        (drogen:emit-wasm-source pure-ir :file "pure.drg")
      (expect-equal "pure module: zero diagnostics" 0 (length diags))
      (multiple-value-bind (sections ok) (wasm-sections bytes)
        (expect-true "pure module: valid sections" ok)
        (expect-true "pure module: no Import section" (null (assoc 2 sections)))))))

(defun run-fs-io-tests ()
  (let ((*check-count* 0))
    (test-fs-io-checker)
    (test-fs-io-lower-and-comptime)
    (test-fs-io-c99-backend)
    (test-fs-io-wasm-backend)
    (format t "fs-io tests passed: ~D checks~%" *check-count*)
    *check-count*))
