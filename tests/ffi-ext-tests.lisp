;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Comprehensive tests for extended FFI (#182): C-compatible structs by value and sret,
;;; typed and nullable pointers, slice/string view descriptors, explicit NUL copy helpers,
;;; def-callback trampolines, strict C99 emission, Wasm determinism + Node execution,
;;; negative diagnostics (DRG-E3002/E3003/E3004), and scalar-only byte-identity.

(defun fe-source (&rest lines)
  (format nil "~{~A~%~}" lines))

(defun fe-has-code-p (diags code)
  (some (lambda (d) (string= code (drogen:diagnostic-code d))) diags))

(defun fe-contains-p (needle haystack)
  (and (stringp needle) (stringp haystack) (not (null (search needle haystack)))))

(defun fe-lower-and-check (label source)
  (multiple-value-bind (ir lower-diags) (drogen:lower-source source :file "ffi-ext-test.drg")
    (expect-equal (format nil "~A: lower diagnostics" label) 0 (length lower-diags))
    (expect-true (format nil "~A: lowers to Core IR" label) (not (null ir)))
    (when ir
      (multiple-value-bind (ok check-diags) (drogen:check-ir-module ir)
        (expect-true (format nil "~A: ir checks clean" label) ok)
        (expect-equal (format nil "~A: checker diagnostics" label) 0 (length check-diags))))
    ir))

(defun fe-emit-both (label ir)
  (multiple-value-bind (wasm w-diags) (drogen:emit-wasm-module ir)
    (expect-equal (format nil "~A: wasm diagnostics" label) 0 (length w-diags))
    (expect-true (format nil "~A: wasm bytes produced" label)
                 (and (vectorp wasm) (wasm-magic-p wasm)))
    (multiple-value-bind (wasm2 w-diags2) (drogen:emit-wasm-module ir)
      (expect-equal (format nil "~A: wasm second run diagnostics" label) 0 (length w-diags2))
      (expect-true (format nil "~A: wasm deterministic" label) (equalp wasm wasm2)))
    (multiple-value-bind (wat wat-diags) (drogen:emit-wat-module ir)
      (expect-equal (format nil "~A: wat diagnostics" label) 0 (length wat-diags))
      (multiple-value-bind (c99 c-diags) (drogen:emit-c99-module ir)
        (expect-equal (format nil "~A: c99 diagnostics" label) 0 (length c-diags))
        (expect-true (format nil "~A: c99 text produced" label)
                     (and (stringp c99) (> (length c99) 0)))
        (multiple-value-bind (c99-2 c-diags2) (drogen:emit-c99-module ir)
          (expect-equal (format nil "~A: c99 second run diagnostics" label) 0 (length c-diags2))
          (expect-true (format nil "~A: c99 deterministic" label) (string= c99 c99-2)))
        (values wasm wat c99)))))

(defun fe-test-structs-and-sret ()
  (let* ((source (fe-source
                  "(module ffi-structs"
                  "  (version \"0.1\")"
                  "  (exports sum-pt make-pt)"
                  "  (imports)"
                  "  (def-extern ext-point-sum ((p point)) -> i32 ! (ffi) \"c_point_sum\")"
                  "  (def-extern ext-make-point ((x i32) (y i32)) -> point ! (ffi) \"c_make_point\")"
                  "  (def-extern ext-nested-sum ((n nested)) -> i32 ! (ffi) \"c_nested_sum\")"
                  "  (def-struct point (x i32) (y i32))"
                  "  (def-struct nested (p point) (tag u32))"
                  "  (def-fn sum-pt ((p i32)) -> i32 ! (ffi)"
                  "    (ext-point-sum p))"
                  "  (def-fn make-pt ((dst i32) (x i32) (y i32)) -> unit ! (ffi)"
                  "    (ext-make-point dst x y)))"))
         (ir (fe-lower-and-check "ffi structs" source)))
    (when ir
      (multiple-value-bind (wasm wat c99) (fe-emit-both "ffi structs" ir)
        (declare (ignore wasm))
        (expect-true "ffi structs wat: struct param import is i32"
                     (fe-contains-p "(import \"env\" \"c_point_sum\" (func $c_point_sum (param i32) (result i32)))"
                                    wat))
        (expect-true "ffi structs wat: sret import prepends i32 and has no result"
                     (fe-contains-p "(import \"env\" \"c_make_point\" (func $c_make_point (param i32 i32 i32)))"
                                    wat))
        (expect-true "ffi structs wat: exports memory for host"
                     (fe-contains-p "(export \"memory\" (memory 0))" wat))
        (expect-true "ffi structs c99: struct param prototype"
                     (fe-contains-p "extern int32_t c_point_sum(int32_t drg_v_p);" c99))
        (expect-true "ffi structs c99: sret prototype"
                     (fe-contains-p "extern void c_make_point(int32_t _drg_sret, int32_t drg_v_x, int32_t drg_v_y);" c99))))))

(defun fe-test-pointers-and-nullable ()
  (let* ((source (fe-source
                  "(module ffi-ptrs"
                  "  (version \"0.1\")"
                  "  (exports read-p write-p check-opt copy-cstr)"
                  "  (imports)"
                  "  (def-struct point (x i32) (y i32))"
                  "  (def-extern ext-read ((p (ptr point))) -> i32 ! (ffi) \"c_read_point\")"
                  "  (def-extern ext-write ((p (mut-ptr point)) (v i32)) -> unit ! (ffi) \"c_write_point\")"
                  "  (def-extern ext-opt ((p (opt (ptr point)))) -> i32 ! (ffi) \"c_opt_point\")"
                  "  (def-extern ext-opt-mut ((p (opt (mut-ptr i32)))) -> i32 ! (ffi) \"c_opt_mut\")"
                  "  (def-extern drg-cstr-copy ((s str)) -> (mut-ptr u8) ! (ffi) \"drg_cstr_from_str\")"
                  "  (def-extern drg-cstr-rel ((p (mut-ptr u8))) -> unit ! (ffi) \"drg_cstr_free\")"
                  "  (def-fn read-p ((p (ptr point))) -> i32 ! (ffi) (ext-read p))"
                  "  (def-fn write-p ((p (mut-ptr point)) (v i32)) -> unit ! (ffi) (ext-write p v))"
                  "  (def-fn check-opt ((p (opt (ptr point)))) -> i32 ! (ffi) (ext-opt p))"
                  "  (def-fn copy-cstr ((s str)) -> i32 ! (ffi)"
                  "    (let ((buf (mut-ptr u8) (drg-cstr-copy s)))"
                  "      (let ((_ unit (drg-cstr-rel buf)))"
                  "        0i32))))"))
         (ir (fe-lower-and-check "ffi ptrs" source)))
    (when ir
      (multiple-value-bind (wasm wat c99) (fe-emit-both "ffi ptrs" ir)
        (declare (ignore wasm))
        (expect-true "ffi ptrs wat: typed ptr param is i32"
                     (fe-contains-p "(import \"env\" \"c_read_point\" (func $c_read_point (param i32) (result i32)))" wat))
        (expect-true "ffi ptrs wat: nullable ptr param is i32"
                     (fe-contains-p "(import \"env\" \"c_opt_point\" (func $c_opt_point (param i32) (result i32)))" wat))
        (expect-true "ffi ptrs wat: cstr copy returns i32"
                     (fe-contains-p "(import \"env\" \"drg_cstr_from_str\" (func $drg_cstr_from_str (param i32) (result i32)))" wat))
        (expect-true "ffi ptrs c99: read prototype"
                     (fe-contains-p "extern int32_t c_read_point(int32_t drg_v_p);" c99))
        (expect-true "ffi ptrs c99: write prototype"
                     (fe-contains-p "extern void c_write_point(int32_t drg_v_p, int32_t drg_v_v);" c99))
        (expect-true "ffi ptrs c99: cstr copy prototype"
                     (fe-contains-p "extern int32_t drg_cstr_from_str(int32_t drg_v_s);" c99))
        (expect-true "ffi ptrs c99: cstr free prototype"
                     (fe-contains-p "extern void drg_cstr_free(int32_t drg_v_p);" c99))))))

(defun fe-test-views-and-descriptors ()
  (let* ((source (fe-source
                  "(module ffi-views"
                  "  (version \"0.1\")"
                  "  (exports str-check bytes-check slice-check struct-view-check)"
                  "  (imports)"
                  "  (def-struct entry (label str) (id u32))"
                  "  (def-extern ext-str-len ((s str)) -> u32 ! (ffi) \"c_str_len\")"
                  "  (def-extern ext-bytes-sum ((b bytes)) -> i32 ! (ffi) \"c_bytes_sum\")"
                  "  (def-extern ext-slice-sum ((xs (slice i32))) -> i32 ! (ffi) \"c_slice_sum\")"
                  "  (def-extern ext-slice-u8 ((bs (slice u8))) -> i32 ! (ffi) \"c_slice_u8\")"
                  "  (def-extern ext-entry-id ((e entry)) -> u32 ! (ffi) \"c_entry_id\")"
                  "  (def-fn str-check ((s str)) -> u32 ! (ffi) (ext-str-len s))"
                  "  (def-fn bytes-check ((b bytes)) -> i32 ! (ffi) (ext-bytes-sum b))"
                  "  (def-fn slice-check ((xs (slice i32))) -> i32 ! (ffi) (ext-slice-sum xs))"
                  "  (def-fn struct-view-check ((e i32)) -> u32 ! (ffi) (ext-entry-id e)))"))
         (ir (fe-lower-and-check "ffi views" source)))
    (when ir
      (multiple-value-bind (wasm wat c99) (fe-emit-both "ffi views" ir)
        (declare (ignore wasm))
        (expect-true "ffi views wat: str import is i32 descriptor offset"
                     (fe-contains-p "(import \"env\" \"c_str_len\" (func $c_str_len (param i32) (result i32)))" wat))
        (expect-true "ffi views wat: slice import is i32 descriptor offset"
                     (fe-contains-p "(import \"env\" \"c_slice_sum\" (func $c_slice_sum (param i32) (result i32)))" wat))
        (expect-true "ffi views c99: str prototype"
                     (fe-contains-p "extern uint32_t c_str_len(int32_t drg_v_s);" c99))
        (expect-true "ffi views c99: slice prototype"
                     (fe-contains-p "extern int32_t c_slice_sum(int32_t drg_v_xs);" c99)))))
  ;; Verify include/drogen_rt.h carries the required view descriptor and NUL copy helpers.
  (let* ((root (asdf:system-source-directory :drogen))
         (rt-path (merge-pathnames "include/drogen_rt.h" root))
         (rt (uiop:read-file-string rt-path :external-format :utf-8)))
    (dolist (token '("typedef struct drg_fat_ptr"
                     "drg_utf8_valid"
                     "drg_fat_ptr_read"
                     "drg_fat_ptr_write"
                     "drg_fat_ptr_validate_str"
                     "drg_fat_ptr_validate_slice"
                     "drg_cstr_from_str"
                     "drg_cstr_free"
                     "drg_opt_ptr_is_some"
                     "drg_opt_ptr_unwrap"))
      (expect-true (format nil "drogen_rt.h defines ~A" token)
                   (fe-contains-p token rt)))))

(defun fe-test-callbacks ()
  (let* ((source (fe-source
                  "(module ffi-cb"
                  "  (version \"0.1\")"
                  "  (exports run-sort run-default)"
                  "  (imports)"
                  "  (def-callback compare ((a i32) (b i32)) -> i32 ! (ffi) \"my_cmp\")"
                  "  (def-callback notify ((code i32)) -> unit ! (ffi))"
                  "  (def-extern ext-sort ((xs (ptr i32)) (n u32) (cmp (callback compare))) -> i32 ! (ffi) \"c_sort\")"
                  "  (def-extern ext-notify ((n i32) (cb (callback notify))) -> unit ! (ffi) \"c_notify\")"
                  "  (def-extern ext-noop () -> unit ! (ffi) \"c_noop\")"
                  "  (def-fn asc ((a i32) (b i32)) -> i32 ! (ffi) (i32.sub a b))"
                  "  (def-fn on-event ((code i32)) -> unit ! (ffi) (ext-noop))"
                  "  (def-fn run-sort ((xs (ptr i32)) (n u32)) -> i32 ! (ffi)"
                  "    (ext-sort xs n asc))"
                  "  (def-fn run-default ((n i32)) -> unit ! (ffi)"
                  "    (ext-notify n (callback-ref notify on-event))))"))
         (ir (fe-lower-and-check "ffi callbacks" source)))
    (when ir
      (let ((ir-text (drogen:print-node ir)))
        (expect-true "ffi callbacks ir: emits callbacks member"
                     (fe-contains-p "(callbacks" ir-text))
        (expect-true "ffi callbacks ir: explicit symbol preserved"
                     (fe-contains-p "(symbol \"my_cmp\")" ir-text))
        (expect-true "ffi callbacks ir: default symbol uses drg_ext_ prefix"
                     (fe-contains-p "(symbol \"drg_ext_notify\")" ir-text))
        (expect-true "ffi callbacks ir: bare fn arg lowers to callback-ref"
                     (fe-contains-p "(callback-ref compare asc)" ir-text)))
      (multiple-value-bind (wasm wat c99) (fe-emit-both "ffi callbacks" ir)
        (declare (ignore wasm))
        (expect-true "ffi callbacks wat: exports indirect function table"
                     (fe-contains-p "(export \"__indirect_function_table\" (table 0))" wat))
        (expect-true "ffi callbacks c99: emits explicit callback typedef"
                     (fe-contains-p "typedef int32_t (*drg_cb_my_x005fcmp_t)(int32_t drg_v_a, int32_t drg_v_b);" c99))
        (expect-true "ffi callbacks c99: emits default void callback typedef"
                     (fe-contains-p "typedef void (*drg_cb_drg_x005fext_x005fnotify_t)(int32_t drg_v_code);" c99))
        (expect-true "ffi callbacks c99: extern uses callback typedef"
                     (fe-contains-p "extern int32_t c_sort(int32_t drg_v_xs, uint32_t drg_v_n, drg_cb_my_x005fcmp_t drg_v_cmp);" c99))
        (expect-true "ffi callbacks c99: forward-declares static trampoline before bodies"
                     (fe-contains-p "DRG_MAYBE_UNUSED static int32_t drg_cb_tramp_compare_asc(int32_t drg_v_a, int32_t drg_v_b);" c99))
        (expect-true "ffi callbacks c99: emits static returning trampoline"
                     (fe-contains-p "DRG_MAYBE_UNUSED static int32_t drg_cb_tramp_compare_asc(int32_t drg_v_a, int32_t drg_v_b) {" c99))
        (expect-true "ffi callbacks c99: trampoline calls drg_fn_asc"
                     (fe-contains-p "return drg_fn_asc(drg_v_a, drg_v_b);" c99))
        (expect-true "ffi callbacks c99: emits static void trampoline"
                     (fe-contains-p "DRG_MAYBE_UNUSED static void drg_cb_tramp_notify_on_x002devent(int32_t drg_v_code) {" c99))
        (expect-true "ffi callbacks c99: call site passes trampoline pointer"
                     (fe-contains-p "c_sort(drg_v_xs, drg_v_n," c99))))))

(defun fe-test-negative-diagnostics ()
  (labels ((expect-lower-err (label code source)
             (multiple-value-bind (ir diags) (drogen:lower-source source :file "ffi-neg.drg")
               (expect-true (format nil "ffi neg ~A: rejected" label) (null ir))
               (expect-true (format nil "ffi neg ~A: reports ~A (got ~S)"
                                    label code (mapcar #'drogen:diagnostic-code diags))
                            (fe-has-code-p diags code))))
           (expect-check-err (label code ir-source)
             (multiple-value-bind (ok diags) (drogen:check-ir-source ir-source :file "ffi-neg.drg")
               (expect-true (format nil "ffi neg ir ~A: rejected" label) (not ok))
               (expect-true (format nil "ffi neg ir ~A: reports ~A (got ~S)"
                                    label code (mapcar #'drogen:diagnostic-code diags))
                            (fe-has-code-p diags code)))))
    ;; Non-pointer (opt i32)
    (expect-lower-err "opt i32 param" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-extern bad ((x (opt i32))) -> i32 ! (ffi)))"))
    ;; (res i32 i32)
    (expect-lower-err "res param" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-extern bad ((x (res i32 i32))) -> i32 ! (ffi)))"))
    ;; (fn ...) closure/function value rejected at boundary
    (expect-lower-err "fn type param" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-extern bad ((f (fn [i32] -> i32 ! (pure)))) -> i32 ! (ffi)))"))
    ;; (closure ...) rejected at boundary
    (expect-lower-err "closure type param" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-extern bad ((f (closure [i32] -> i32 ! (pure)))) -> i32 ! (ffi)))"))
    ;; enum rejected
    (expect-lower-err "enum param" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-enum color (red) (blue))"
                                 "  (def-extern bad ((c color)) -> i32 ! (ffi)))"))
    ;; struct containing non-C-compatible field rejected
    (expect-lower-err "struct with opt i32 field" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-struct bad-s (x (opt i32)))"
                                 "  (def-extern bad ((s bad-s)) -> i32 ! (ffi)))"))
    ;; unknown callback name
    (expect-lower-err "unknown callback" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-extern bad ((cb (callback missing))) -> i32 ! (ffi)))"))
    ;; callback in return position rejected
    (expect-lower-err "callback return" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-callback cb ((a i32)) -> i32 ! (ffi))"
                                 "  (def-extern bad ((a i32)) -> (callback cb) ! (ffi)))"))
    ;; duplicate callback name
    (expect-lower-err "duplicate callback" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-callback cb ((a i32)) -> i32 ! (ffi))"
                                 "  (def-callback cb ((a i64)) -> i64 ! (ffi)))"))
    ;; callback missing ffi effect -> DRG-E3004
    (expect-lower-err "callback missing ffi" "DRG-E3004"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-callback cb ((a i32)) -> i32 ! (pure)))"))
    ;; callback parameter with (callback ...) nested rejected
    (expect-lower-err "callback nested callback" "DRG-E3003"
                      (fe-source "(module m (version \"0.1\") (exports) (imports)"
                                 "  (def-callback c1 ((a i32)) -> i32 ! (ffi))"
                                 "  (def-callback c2 ((f (callback c1))) -> i32 ! (ffi)))"))
    ;; pure caller calling extended extern -> DRG-E3004
    (expect-check-err "pure caller of str extern" "DRG-E3004"
                      (fe-source "(ir-module m (version \"0.1\") (imports)"
                                 "  (externs (extern ext-s (params (s str)) (ret u32) (effects ffi) (symbol \"c_s\")))"
                                 "  (fns (ir-fn f (params (s str)) (ret u32) (effects pure) (locals)"
                                 "    (body (return (call ext-s s))))))"))
    ;; sret call missing destination argument -> DRG-E3002
    (expect-check-err "sret missing dst" "DRG-E3002"
                      (fe-source "(ir-module m (version \"0.1\") (imports)"
                                 "  (externs (extern mk (params (x i32) (y i32)) (ret point) (effects ffi) (symbol \"c_mk\")))"
                                 "  (types (ir-type point (struct (x i32) (y i32))))"
                                 "  (fns (ir-fn f (params (x i32) (y i32)) (ret unit) (effects ffi) (locals)"
                                 "    (body (call mk x y) (return (const unit 0i32))))))"))
    ;; callback target signature mismatch -> DRG-E3003
    (expect-check-err "callback signature mismatch" "DRG-E3003"
                      (fe-source "(ir-module m (version \"0.1\") (imports)"
                                 "  (externs (extern reg (params (cb (callback cmp))) (ret unit) (effects ffi) (symbol \"c_reg\")))"
                                 "  (callbacks (callback cmp (params (a i32) (b i32)) (ret i32) (effects ffi) (symbol \"c_cmp\")))"
                                 "  (fns"
                                 "    (ir-fn bad-fn (params (a i64)) (ret i32) (effects ffi) (locals) (body (return 0i32)))"
                                 "    (ir-fn f (params) (ret unit) (effects ffi) (locals)"
                                 "      (body (let t (callback cmp) (callback-ref cmp bad-fn))"
                                 "            (call reg t)"
                                 "            (return (const unit 0i32))))))"))
    ;; (ptr i32) passed where (mut-ptr i32) required -> DRG-E3003
    (expect-check-err "const ptr for mut-ptr" "DRG-E3003"
                      (fe-source "(ir-module m (version \"0.1\") (imports)"
                                 "  (externs (extern wr (params (p (mut-ptr i32))) (ret unit) (effects ffi) (symbol \"c_wr\")))"
                                 "  (fns (ir-fn f (params (p (ptr i32))) (ret unit) (effects ffi) (locals)"
                                 "    (body (call wr p) (return (const unit 0i32))))))"))
    ;; (opt (ptr i32)) passed where (ptr i32) required -> DRG-E3003
    (expect-check-err "nullable ptr for non-null ptr" "DRG-E3003"
                      (fe-source "(ir-module m (version \"0.1\") (imports)"
                                 "  (externs (extern rd (params (p (ptr i32))) (ret i32) (effects ffi) (symbol \"c_rd\")))"
                                 "  (fns (ir-fn f (params (p (opt (ptr i32)))) (ret i32) (effects ffi) (locals)"
                                 "    (body (return (call rd p))))))"))))

(defun fe-test-scalar-byte-identity ()
  (let* ((source (fe-source
                  "(module ffi-scalar"
                  "  (version \"0.1\")"
                  "  (exports mix)"
                  "  (imports)"
                  "  (def-extern ext-mix ((a i32) (b i32)) -> i32 ! (ffi) \"drogen_c_mix\")"
                  "  (def-fn mix ((a i32) (b i32)) -> i32 ! (ffi)"
                  "    (ext-mix a b)))"))
         (ir (fe-lower-and-check "ffi scalar byte identity" source)))
    (when ir
      (let ((ir-text (drogen:print-node ir)))
        (expect-true "ffi scalar: no callbacks member" (not (fe-contains-p "(callbacks" ir-text))))
      (multiple-value-bind (wasm wat c99) (fe-emit-both "ffi scalar" ir)
        (declare (ignore wasm))
        (expect-true "ffi scalar wat: no memory export"
                     (not (fe-contains-p "(export \"memory\"" wat)))
        (expect-true "ffi scalar wat: no table export"
                     (not (fe-contains-p "__indirect_function_table" wat)))
        (expect-true "ffi scalar wat: exact import"
                     (fe-contains-p "(import \"env\" \"drogen_c_mix\" (func $drogen_c_mix (param i32 i32) (result i32)))" wat))
        (expect-true "ffi scalar c99: no callback typedefs"
                     (not (fe-contains-p "typedef" c99)))
        (expect-true "ffi scalar c99: exact prototype"
                     (fe-contains-p "extern int32_t drogen_c_mix(int32_t drg_v_a, int32_t drg_v_b);" c99))))))

(defun fe-test-node-wasm-exec ()
  "Run a real end-to-end extended FFI Wasm module under Node.js when available."
  (let* ((node-check (ignore-errors
                       (uiop:run-program '("node" "--version") :output :string :ignore-error-status t)))
         (node-ok (and node-check (plusp (length node-check)))))
    (when node-ok
      (let* ((source (fe-source
                      "(module ffi-exec"
                      "  (version \"0.1\")"
                      "  (exports call-struct-sum call-sret call-cb-apply call-str-len call-slice-sum)"
                      "  (imports)"
                      "  (def-struct point (x i32) (y i32))"
                      "  (def-callback binop ((a i32) (b i32)) -> i32 ! (ffi) \"js_binop\")"
                      "  (def-extern ext-pt-sum ((p point)) -> i32 ! (ffi) \"pt_sum\")"
                      "  (def-extern ext-pt-make ((x i32) (y i32)) -> point ! (ffi) \"pt_make\")"
                      "  (def-extern ext-apply ((a i32) (b i32) (cb (callback binop))) -> i32 ! (ffi) \"apply_cb\")"
                      "  (def-extern ext-str-len ((s str)) -> u32 ! (ffi) \"str_len_desc\")"
                      "  (def-extern ext-slice-sum ((xs (slice i32))) -> i32 ! (ffi) \"slice_sum_desc\")"
                      "  (def-fn weighted ((a i32) (b i32)) -> i32 ! (ffi) (i32.add (i32.mul a 10i32) b))"
                      "  (def-fn call-struct-sum ((p i32)) -> i32 ! (ffi) (ext-pt-sum p))"
                      "  (def-fn call-sret ((dst i32) (x i32) (y i32)) -> unit ! (ffi) (ext-pt-make dst x y))"
                      "  (def-fn call-cb-apply ((a i32) (b i32)) -> i32 ! (ffi) (ext-apply a b weighted))"
                      "  (def-fn call-str-len ((s str)) -> u32 ! (ffi) (ext-str-len s))"
                      "  (def-fn call-slice-sum ((xs (slice i32))) -> i32 ! (ffi) (ext-slice-sum xs)))"))
             (ir (fe-lower-and-check "ffi exec" source)))
        (when ir
          (multiple-value-bind (wasm diags) (drogen:emit-wasm-module ir)
            (expect-equal "ffi exec: wasm diagnostics" 0 (length diags))
            (uiop:with-temporary-file (:pathname wasm-path :type "wasm" :keep nil)
              (drogen:write-wasm-file wasm wasm-path)
              (let ((script
                      (fe-source
                       "const fs = require('fs');"
                       "const bytes = fs.readFileSync(process.argv[1]);"
                       "const mod = new WebAssembly.Module(bytes);"
                       "let mem, tbl;"
                       "const env = {"
                       "  pt_sum(p) { const v = new DataView(mem.buffer); return v.getInt32(p, true) + v.getInt32(p + 4, true); },"
                       "  pt_make(dst, x, y) { const v = new DataView(mem.buffer); v.setInt32(dst, x, true); v.setInt32(dst + 4, y, true); },"
                       "  apply_cb(a, b, slot) { return tbl.get(slot)(a, b); },"
                       "  str_len_desc(fat) { const v = new DataView(mem.buffer); return v.getUint32(fat + 4, true); },"
                       "  slice_sum_desc(fat) { const v = new DataView(mem.buffer); const ptr = v.getUint32(fat, true); const len = v.getUint32(fat + 4, true); let s = 0; for (let i = 0; i < len; i++) s += v.getInt32(ptr + i * 4, true); return s; },"
                       "};"
                       "const inst = new WebAssembly.Instance(mod, { env });"
                       "mem = inst.exports.memory;"
                       "tbl = inst.exports.__indirect_function_table;"
                       "const dv = new DataView(mem.buffer);"
                       "inst.exports['call-sret'](64, 17, 25);"
                       "if (inst.exports['call-struct-sum'](64) !== 42) process.exit(2);"
                       "if (inst.exports['call-cb-apply'](4, 7) !== 47) process.exit(3);"
                       "const u8 = new Uint8Array(mem.buffer);"
                       "u8[128] = 65; u8[129] = 0; u8[130] = 66; u8[131] = 67;"
                       "dv.setUint32(144, 128, true); dv.setUint32(148, 4, true);"
                       "if (inst.exports['call-str-len'](144) !== 4) process.exit(4);"
                       "dv.setInt32(192, 10, true); dv.setInt32(196, 20, true); dv.setInt32(200, 12, true);"
                       "dv.setUint32(216, 192, true); dv.setUint32(220, 3, true);"
                       "if (inst.exports['call-slice-sum'](216) !== 42) process.exit(5);"
                       "console.log('OK');")))
                (multiple-value-bind (out err code)
                    (uiop:run-program (list "node" "-e" script (uiop:native-namestring wasm-path))
                                      :output :string :error-output :string :ignore-error-status t)
                  (declare (ignore err))
                  (expect-equal "ffi exec node exit code" 0 code)
                  (expect-true "ffi exec node output" (fe-contains-p "OK" out)))))))))))

(defun run-ffi-ext-tests ()
  (let ((*check-count* 0))
    (fe-test-structs-and-sret)
    (fe-test-pointers-and-nullable)
    (fe-test-views-and-descriptors)
    (fe-test-callbacks)
    (fe-test-negative-diagnostics)
    (fe-test-scalar-byte-identity)
    (fe-test-node-wasm-exec)
    *check-count*))
