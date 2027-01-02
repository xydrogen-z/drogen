;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for bounds-check elimination, escape analysis, arena-to-stack promotion,
;;; and --opt-report JSON output (issue #190).

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun oa-ast (form)
  "Build a canonical AST node for a Core IR test form."
  (let ((*test-offset* 0))
    (ot-ast form)))

(defun oa-fn-report (report name)
  "Find the function report plist named NAME in REPORT."
  (find name (getf report :functions)
        :key (lambda (f) (getf f :name))
        :test #'string=))

(defun oa-contains-p (needle haystack)
  (and (stringp needle) (stringp haystack)
       (not (null (search needle haystack :test #'char=)))))

(defun oa-check-clean (label module)
  (multiple-value-bind (ok diags) (drogen:check-ir-module module)
    (expect-equal (format nil "opt-analysis: ~A: zero checker diagnostics" label)
                  0 (length diags))
    (expect-true (format nil "opt-analysis: ~A: checker accepts module" label) ok)))

(defun oa-run-wasm-js (wasm-bytes script-body)
  "Instantiate WASM-BYTES in Node.js and execute SCRIPT-BODY, returning stdout string."
  (let* ((dir (uiop:temporary-directory))
         (wasm (merge-pathnames "drogen-oa-test.wasm" dir))
         (script (merge-pathnames "drogen-oa-driver.mjs" dir)))
    (unwind-protect
         (progn
           (with-open-file (s wasm :direction :output :element-type '(unsigned-byte 8)
                              :if-exists :supersede :if-does-not-exist :create)
             (write-sequence wasm-bytes s))
           (with-open-file (s script :direction :output :external-format :utf-8
                              :if-exists :supersede :if-does-not-exist :create)
             (format s "import fs from \"node:fs\";~%")
             (format s "const bytes = fs.readFileSync(~S);~%" (namestring wasm))
             (format s "const { instance } = await WebAssembly.instantiate(bytes, {});~%")
             (format s "const e = instance.exports;~%")
             (write-string script-body s))
           (st-normalize-newlines
            (uiop:run-program (list "node" (namestring script))
                              :output :string
                              :error-output :string
                              :ignore-error-status t)))
      (when (probe-file wasm) (ignore-errors (delete-file wasm)))
      (when (probe-file script) (ignore-errors (delete-file script))))))

;;; -------------------------------------------------------------------------------------
;;; BCE fixtures
;;; -------------------------------------------------------------------------------------

(defparameter *oa-bce-elide-fixture*
  '(ir-module example/bce-elide
    (version "0.1")
    (imports)
    (globals)
    (types
     (ir-type vec4
       (array i32 4)
       (layout (size 16) (align 4) (stride 4))))
    (fns
     (ir-fn const-read (params) (ret i32) (effects alloc)
       (locals (%p i32) (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (array-set %p vec4 (:i32 0) (:i32 10))
        (array-set %p vec4 (:i32 3) (:i32 32))
        (let %t0 i32 (array-get %p vec4 (:i32 0)))
        (let %t1 i32 (array-get %p vec4 (:i32 3)))
        (let %t2 i32 (i32.add %t0 %t1))
        (return %t2)))
     (ir-fn branch-read (params (idx i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%c bool) (%t0 i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (array-set %p vec4 (:i32 2) (:i32 77))
        (let %c bool (i32.lt-u idx (:i32 4)))
        (if %c
            (then
             (let %t0 i32 (array-get %p vec4 idx))
             (return %t0))
            (else
             (return (:i32 -1))))))
     (ir-fn loop-sum (params) (ret i32) (effects alloc)
       (locals (%p i32) (%i i32) (%sum i32) (%n i32) (%c bool) (%v i32) (%next i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (array-set %p vec4 (:i32 0) (:i32 1))
        (array-set %p vec4 (:i32 1) (:i32 2))
        (array-set %p vec4 (:i32 2) (:i32 3))
        (array-set %p vec4 (:i32 3) (:i32 4))
        (let %i i32 (:i32 0))
        (let %sum i32 (:i32 0))
        (let %n i32 (array-len vec4))
        (loop $l0
          (let %c bool (i32.lt-s %i %n))
          (if %c
              (then
               (let %v i32 (array-get %p vec4 %i))
               (let %sum i32 (i32.add %sum %v))
               (let %next i32 (i32.add %i (:i32 1)))
               (let %i i32 %next)
               (br $l0))
              (else)))
        (return %sum))))
    (exports (const-read) (branch-read) (loop-sum))))

(defun oa-check-bce-elision ()
  (let ((mod (oa-ast *oa-bce-elide-fixture*)))
    (oa-check-clean "bce-elide input" mod)
    (multiple-value-bind (opt report) (drogen:optimize-ir-bce-escape mod :level :O1)
      (oa-check-clean "bce-elide output" opt)
      (let ((cr (oa-fn-report report "const-read"))
            (br (oa-fn-report report "branch-read"))
            (lr (oa-fn-report report "loop-sum")))
        (expect-equal "bce: const-read sees 4 checks" 4 (getf cr :checks-seen))
        (expect-equal "bce: const-read elides 4 constants" 4 (getf cr :elided-constant))
        (expect-equal "bce: const-read keeps 0" 0 (getf cr :kept))
        (expect-equal "bce: branch-read sees 2 checks" 2 (getf br :checks-seen))
        (expect-equal "bce: branch-read elides 1 const" 1 (getf br :elided-constant))
        (expect-equal "bce: branch-read elides 1 range" 1 (getf br :elided-range))
        (expect-equal "bce: branch-read keeps 0" 0 (getf br :kept))
        (expect-equal "bce: loop-sum sees 5 checks" 5 (getf lr :checks-seen))
        (expect-equal "bce: loop-sum elides 4 constants" 4 (getf lr :elided-constant))
        (expect-equal "bce: loop-sum elides 1 IV range" 1 (getf lr :elided-range))
        (expect-equal "bce: loop-sum keeps 0" 0 (getf lr :kept)))
      ;; Verify effects are strictly preserved and bounds-checks were rewritten in C99
      ;; on a module using the C99-supported control-flow subset (const-read + branch-read).
      (let ((c99-mod
             (oa-ast
              '(ir-module example/bce-c99
                (version "0.1") (imports) (globals)
                (types (ir-type vec4 (array i32 4)
                                (layout (size 16) (align 4) (stride 4))))
                (fns
                 (ir-fn const-read (params) (ret i32) (effects alloc)
                   (locals (%p i32) (%t0 i32) (%t1 i32) (%t2 i32))
                   (body
                    (let %p i32 (alloc-bytes 16))
                    (array-set %p vec4 (:i32 0) (:i32 10))
                    (array-set %p vec4 (:i32 3) (:i32 32))
                    (let %t0 i32 (array-get %p vec4 (:i32 0)))
                    (let %t1 i32 (array-get %p vec4 (:i32 3)))
                    (let %t2 i32 (i32.add %t0 %t1))
                    (return %t2)))
                 (ir-fn branch-read (params (idx i32)) (ret i32) (effects alloc)
                   (locals (%p i32) (%c bool) (%t0 i32))
                   (body
                    (let %p i32 (alloc-bytes 16))
                    (array-set %p vec4 (:i32 2) (:i32 77))
                    (let %c bool (i32.lt-u idx (:i32 4)))
                    (if %c
                        (then (let %t0 i32 (array-get %p vec4 idx)) (return %t0))
                        (else (return (:i32 -1)))))))
                (exports (const-read) (branch-read))))))
        (multiple-value-bind (copt crep) (drogen:optimize-ir-bce-escape c99-mod :level :O1)
          (declare (ignore crep))
          (oa-check-clean "bce-c99 output" copt)
          (multiple-value-bind (c99 cdiags) (drogen:emit-c99-module copt)
            (expect-equal "bce: c99 emit clean" 0 (length cdiags))
            (expect-true "bce: c99 drops all drg_array_addr checks"
                         (not (oa-contains-p "drg_array_addr(" c99))))))
      ;; Check Wasm execution matches :O0 exactly.
      (when (cli-test-program-on-path-p "node")
        (multiple-value-bind (w0 d0) (drogen:emit-wasm-module mod)
          (multiple-value-bind (w1 d1) (drogen:emit-wasm-module opt)
            (expect-equal "bce: wasm O0 clean" 0 (length d0))
            (expect-equal "bce: wasm O1 clean" 0 (length d1))
            (let ((js (format nil
                              "console.log(e[\"const-read\"]());~%~
                               console.log(e[\"branch-read\"](2));~%~
                               console.log(e[\"branch-read\"](9));~%~
                               console.log(e[\"branch-read\"](-1));~%")))
              (expect-equal "bce: O1 wasm matches O0"
                            (oa-run-wasm-js w0 js)
                            (oa-run-wasm-js w1 js)))))))))

;;; -------------------------------------------------------------------------------------
;;; Trap preservation fixtures (section 6.3)
;;; -------------------------------------------------------------------------------------

(defparameter *oa-traps-fixture*
  '(ir-module example/bce-traps
    (version "0.1")
    (imports)
    (globals)
    (types
     (ir-type vec4
       (array i32 4)
       (layout (size 16) (align 4) (stride 4))))
    (fns
     (ir-fn impure-touch (params) (ret i32) (effects alloc) (locals)
       (body (return (:i32 0))))
     (ir-fn trap-late-index (params (n i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%i i32) (%c bool) (%v i32) (%next i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (let %i i32 (:i32 0))
        (let %v i32 (:i32 0))
        (loop $l0
          (let %c bool (i32.lt-s %i n))
          (if %c
              (then
               (let %v i32 (array-get %p vec4 %i))
               (let %next i32 (i32.add %i (:i32 1)))
               (let %i i32 %next)
               (br $l0))
              (else)))
        (return %v)))
     (ir-fn trap-negative-index (params (idx i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%v i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (let %v i32 (array-get %p vec4 idx))
        (return %v)))
     (ir-fn trap-arm-leak (params (idx i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%c bool) (%v i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (let %c bool (i32.lt-u idx (:i32 4)))
        (if %c
            (then
             (return (:i32 1)))
            (else
             (let %v i32 (array-get %p vec4 idx))
             (return %v)))))
     (ir-fn trap-after-store (params (s (slice i32)) (idx i32) (addr i32)) (ret i32)
       (effects alloc)
       (locals (%len i32) (%c bool) (%v i32))
       (body
        (let %len i32 (slice-len s))
        (let %c bool (i32.lt-u idx %len))
        (mem-store-i32 addr (:i32 0))
        (if %c
            (then
             (let %v i32 (slice-get s idx))
             (return %v))
            (else (return (:i32 0))))))
     (ir-fn trap-after-call (params (s (slice i32)) (idx i32)) (ret i32)
       (effects alloc)
       (locals (%len i32) (%c bool) (%d i32) (%v i32))
       (body
        (let %len i32 (slice-len s))
        (let %c bool (i32.lt-u idx %len))
        (let %d i32 (call impure-touch))
        (if %c
            (then
             (let %v i32 (slice-get s idx))
             (return %v))
            (else (return (:i32 0))))))
     (ir-fn trap-wrap (params) (ret i32) (effects alloc)
       (locals (%p i32) (%i i32) (%j i32) (%v i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (let %i i32 (:i32 2147483647))
        (let %j i32 (i32.add %i (:i32 1)))
        (let %v i32 (array-get %p vec4 %j))
        (return %v)))
     (ir-fn trap-div-zero (params (d i32)) (ret i32) (effects alloc panic)
       (locals (%p i32) (%v i32) (%q i32))
       (body
        (let %p i32 (alloc-bytes 16))
        (let %v i32 (array-get %p vec4 (:i32 0)))
        (let %q i32 (i32.div-s %v d))
        (return %q))))
    (exports (trap-late-index) (trap-negative-index) (trap-arm-leak)
             (trap-wrap) (trap-div-zero))))

(defun oa-check-traps-preserved ()
  (let ((mod (oa-ast *oa-traps-fixture*)))
    (oa-check-clean "traps input" mod)
    (multiple-value-bind (opt report) (drogen:optimize-ir-bce-escape mod :level :O2)
      (oa-check-clean "traps output" opt)
      (dolist (name '("trap-late-index" "trap-negative-index" "trap-arm-leak"
                      "trap-after-store" "trap-after-call" "trap-wrap"))
        (let ((fr (oa-fn-report report name)))
          (expect-equal (format nil "trap: ~A elided_constant is 0" name)
                        0 (getf fr :elided-constant))
          (expect-equal (format nil "trap: ~A elided_range is 0" name)
                        0 (getf fr :elided-range))
          (expect-true (format nil "trap: ~A keeps its check" name)
                       (>= (getf fr :kept) 1))))
      ;; trap-div-zero elides its constant array-get[0] while keeping i32.div-s trap.
      (let ((dz (oa-fn-report report "trap-div-zero")))
        (expect-equal "trap: trap-div-zero elides constant array-get"
                      1 (getf dz :elided-constant)))
      ;; Verify via Node.js that every real trap STILL traps at :O2!
      (when (cli-test-program-on-path-p "node")
        (multiple-value-bind (bytes diags) (drogen:emit-wasm-module opt)
          (expect-equal "trap: wasm emit clean" 0 (length diags))
          (dolist (call-expr '("e[\"trap-late-index\"](5)"
                               "e[\"trap-negative-index\"](-1)"
                               "e[\"trap-arm-leak\"](4)"
                               "e[\"trap-wrap\"]()"
                               "e[\"trap-div-zero\"](0)"))
            (let ((out (oa-run-wasm-js
                        bytes
                        (format nil
                                "try { console.log(~A); } catch (err) { console.log(String(err)); }~%"
                                call-expr))))
              (expect-true (format nil "trap: ~A still traps at O2" call-expr)
                           (oa-contains-p "RuntimeError" out)))))))))

;;; -------------------------------------------------------------------------------------
;;; Escape analysis and arena-to-stack promotion (section 6.4 and 6.5)
;;; -------------------------------------------------------------------------------------

(defparameter *oa-escape-fixture*
  '(ir-module example/escape-suite
    (version "0.1")
    (imports)
    (globals (global gptr i32 (init i32 0) (mut)))
    (types
     (ir-type point
       (struct (x i32) (y i32))
       (layout (size 8) (align 4) (fields (x 0) (y 4))))
     (ir-type outer
       (struct (p i32))
       (layout (size 4) (align 4) (fields (p 0))))
     (ir-type bigbuf
       (array i32 160)
       (layout (size 640) (align 4) (stride 4))))
    (fns
     (ir-fn take-i32 (params (x i32)) (ret i32) (effects pure)
       (locals)
       (body (return x)))
     (ir-fn promote-struct (params (a i32) (b i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (field-set %p point x a)
        (field-set %p point y b)
        (let %t0 i32 (field-get %p point x))
        (let %t1 i32 (field-get %p point y))
        (let %t2 i32 (i32.add %t0 %t1))
        (return %t2)))
     (ir-fn promote-two (params (a i32) (b i32)) (ret i32) (effects alloc)
       (locals (%p i32) (%q i32) (%t0 i32) (%t1 i32) (%t2 i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (let %q i32 (alloc point (align 4)))
        (field-set %p point x a)
        (field-set %q point y b)
        (let %t0 i32 (field-get %p point x))
        (let %t1 i32 (field-get %q point y))
        (let %t2 i32 (i32.add %t0 %t1))
        (return %t2)))
     (ir-fn arena-busy-fn (params (a i32)) (ret i32) (effects alloc)
       (locals (%m i32) (%p i32) (%t0 i32))
       (body
        (let %m i32 (arena-mark))
        (let %p i32 (alloc point (align 4)))
        (field-set %p point x a)
        (let %t0 i32 (field-get %p point x))
        (return %t0)))
     (ir-fn escape-return (params) (ret i32) (effects alloc)
       (locals (%p i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (return %p)))
     (ir-fn escape-arg (params) (ret i32) (effects alloc)
       (locals (%p i32) (%t0 i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (let %t0 i32 (call take-i32 %p))
        (return %t0)))
     (ir-fn escape-compare (params) (ret i32) (effects alloc)
       (locals (%p i32) (%c bool))
       (body
        (let %p i32 (alloc point (align 4)))
        (let %c bool (i32.eq %p (:i32 0)))
        (if %c (then (return (:i32 1))) (else (return (:i32 0))))))
     (ir-fn escape-global (params) (ret i32) (effects alloc)
       (locals (%p i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (global-set gptr %p)
        (return (:i32 0))))
     (ir-fn escape-store-prop (params) (ret i32) (effects alloc)
       (locals (%p i32) (%o i32))
       (body
        (let %p i32 (alloc point (align 4)))
        (let %o i32 (alloc outer (align 4)))
        (field-set %o outer p %p)
        (return %o)))
     (ir-fn escape-frame-cap (params) (ret i32) (effects alloc)
       (locals (%b1 i32) (%b2 i32))
       (body
        (let %b1 i32 (alloc bigbuf (align 4)))
        (let %b2 i32 (alloc bigbuf (align 4)))
        (return (:i32 0)))))
    (exports (promote-struct) (promote-two) (arena-busy-fn)
             (escape-return) (escape-arg) (escape-compare)
             (escape-global) (escape-store-prop) (escape-frame-cap))))

(defun oa-check-escape-analysis ()
  (let ((mod (oa-ast *oa-escape-fixture*)))
    (oa-check-clean "escape input" mod)
    ;; At :O1, escape analysis classifies sites but promotes NOTHING.
    (multiple-value-bind (opt1 rep1) (drogen:optimize-ir-bce-escape mod :level :O1)
      (declare (ignore opt1))
      (let ((esc1 (getf rep1 :escape)))
        (expect-equal "escape O1: zero promoted" 0 (getf esc1 :promoted))
        (expect-equal "escape O1: zero promoted_bytes" 0 (getf esc1 :promoted-bytes))
        (expect-true "escape O1: detects no-escape sites"
                     (>= (getf esc1 :sites-no-escape) 5))))
    ;; At :O2, eligible sites promote to #170 stack-alloc!
    (multiple-value-bind (opt2 rep2) (drogen:optimize-ir-bce-escape mod :level :O2)
      (oa-check-clean "escape O2 output" opt2)
      (let ((ps (oa-fn-report rep2 "promote-struct"))
            (pt (oa-fn-report rep2 "promote-two"))
            (ab (oa-fn-report rep2 "arena-busy-fn"))
            (er (oa-fn-report rep2 "escape-return"))
            (ea (oa-fn-report rep2 "escape-arg"))
            (ec (oa-fn-report rep2 "escape-compare"))
            (eg (oa-fn-report rep2 "escape-global"))
            (ep (oa-fn-report rep2 "escape-store-prop"))
            (fc (oa-fn-report rep2 "escape-frame-cap"))
            (reasons (getf (getf rep2 :escape) :fallback-reasons)))
        (expect-equal "escape O2: promote-struct promoted 1" 1 (getf ps :promoted))
        (expect-equal "escape O2: promote-two promoted 2" 2 (getf pt :promoted))
        (expect-equal "escape O2: arena-busy promoted 0" 0 (getf ab :promoted))
        (expect-equal "escape O2: escape-return promoted 0" 0 (getf er :promoted))
        (expect-equal "escape O2: escape-arg promoted 0" 0 (getf ea :promoted))
        (expect-equal "escape O2: escape-compare promoted 0" 0 (getf ec :promoted))
        (expect-equal "escape O2: escape-global promoted 0" 0 (getf eg :promoted))
        (expect-equal "escape O2: escape-store-prop promoted 0" 0 (getf ep :promoted))
        (expect-equal "escape O2: escape-frame-cap promotes first only" 1 (getf fc :promoted))
        (expect-equal "escape O2: escape-frame-cap falls back second" 1 (getf fc :fallback))
        (expect-equal "escape O2: frame_cap_bytes is 1024"
                      1024 (getf (getf rep2 :escape) :frame-cap-bytes))
        (expect-true "escape O2: arena-busy reason recorded"
                     (equal 1 (cdr (assoc "arena-busy" reasons :test #'string=))))
        (expect-true "escape O2: arg-escape reason recorded"
                     (equal 2 (cdr (assoc "arg-escape" reasons :test #'string=))))
        (expect-true "escape O2: return-escape reason recorded (incl. propagation)"
                     (equal 3 (cdr (assoc "return-escape" reasons :test #'string=))))
        (expect-true "escape O2: heap-escape reason recorded"
                     (equal 1 (cdr (assoc "heap-escape" reasons :test #'string=))))
        (expect-true "escape O2: frame-cap reason recorded"
                     (equal 1 (cdr (assoc "frame-cap" reasons :test #'string=))))))
    ;; End-to-end C99 + Wasm emission and execution for promoted functions
    ;; (non-promoted fallback `(alloc ...)` sites are not lowered by v0.1 backends).
    (let ((promo-mod
           (oa-ast
            '(ir-module example/escape-promo-e2e
              (version "0.1") (imports) (globals)
              (types (ir-type point (struct (x i32) (y i32))
                              (layout (size 8) (align 4) (fields (x 0) (y 4)))))
              (fns
               (ir-fn promote-struct (params (a i32) (b i32)) (ret i32) (effects alloc)
                 (locals (%p i32) (%t0 i32) (%t1 i32) (%t2 i32))
                 (body
                  (let %p i32 (alloc point (align 4)))
                  (field-set %p point x a)
                  (field-set %p point y b)
                  (let %t0 i32 (field-get %p point x))
                  (let %t1 i32 (field-get %p point y))
                  (let %t2 i32 (i32.add %t0 %t1))
                  (return %t2)))
               (ir-fn promote-two (params (a i32) (b i32)) (ret i32) (effects alloc)
                 (locals (%p i32) (%q i32) (%t0 i32) (%t1 i32) (%t2 i32))
                 (body
                  (let %p i32 (alloc point (align 4)))
                  (let %q i32 (alloc point (align 4)))
                  (field-set %p point x a)
                  (field-set %q point y b)
                  (let %t0 i32 (field-get %p point x))
                  (let %t1 i32 (field-get %q point y))
                  (let %t2 i32 (i32.add %t0 %t1))
                  (return %t2))))
              (exports (promote-struct) (promote-two))))))
      (multiple-value-bind (popt prep) (drogen:optimize-ir-bce-escape promo-mod :level :O2)
        (oa-check-clean "escape promo-e2e O2" popt)
        (expect-equal "escape promo-e2e: 3 promoted" 3 (getf (getf prep :escape) :promoted))
        (expect-equal "escape promo-e2e: 24 promoted_bytes"
                      24 (getf (getf prep :escape) :promoted-bytes))
        (multiple-value-bind (c99 cdiags) (drogen:emit-c99-module popt)
          (expect-equal "escape O2: c99 emit clean" 0 (length cdiags))
          (expect-true "escape O2: c99 emits shadow stack enter(8)"
                       (oa-contains-p "drg_stack_enter(8);" c99))
          (expect-true "escape O2: c99 emits shadow stack enter(16)"
                       (oa-contains-p "drg_stack_enter(16);" c99))
          (expect-true "escape O2: c99 emits zero drg_arena_alloc"
                       (not (oa-contains-p "drg_arena_alloc" c99))))
        (when (cli-test-program-on-path-p "node")
          (multiple-value-bind (w2 d2) (drogen:emit-wasm-module popt)
            (expect-equal "escape: wasm O2 clean" 0 (length d2))
            (let ((js (format nil
                              "console.log(e[\"promote-struct\"](12, 30));~%~
                               console.log(e[\"promote-two\"](7, 35));~%")))
              (expect-equal "escape: O2 promoted wasm returns 42, 42"
                            (format nil "42~%42~%")
                            (oa-run-wasm-js w2 js)))))))
  ;; Verify borrow / borrow-mut parameter recognition directly in analyze-ir-escape
  (let ((borrow-mod
         (oa-ast
          '(ir-module example/escape-borrow
            (version "0.1") (imports) (globals)
            (types (ir-type point (struct (x i32) (y i32))
                            (layout (size 8) (align 4) (fields (x 0) (y 4)))))
            (fns
             (ir-fn peek (params (b (borrow point))) (ret i32) (effects pure)
               (locals) (body (return (:i32 0))))
             (ir-fn caller (params) (ret i32) (effects alloc)
               (locals (%p i32) (%t0 i32))
               (body
                (let %p i32 (alloc point (align 4)))
                (let %t0 i32 (call peek %p))
                (return %t0))))
            (exports (caller))))))
    (multiple-value-bind (results stats) (drogen:analyze-ir-escape borrow-mod :promote-p t)
      (declare (ignore results))
      (expect-equal "escape borrow: promoted 1" 1 (getf stats :promoted))
      (expect-equal "escape borrow: fallback 0" 0 (getf stats :fallback))))))

;;; -------------------------------------------------------------------------------------
;;; Escape 64-object cap test
;;; -------------------------------------------------------------------------------------

(defun oa-check-escape-64-object-cap ()
  (let* ((locals (loop for i from 0 below 66
                       collect `(,(intern (format nil "%p~D" i)) i32)))
         (allocs (loop for i from 0 below 66
                       collect `(let ,(intern (format nil "%p~D" i)) i32
                                  (alloc point (align 4)))))
         (form `(ir-module example/escape-64
                  (version "0.1")
                  (imports)
                  (globals)
                  (types
                   (ir-type point
                     (struct (x i32) (y i32))
                     (layout (size 8) (align 4) (fields (x 0) (y 4)))))
                  (fns
                   (ir-fn many (params) (ret i32) (effects alloc)
                     (locals ,@locals)
                     (body ,@allocs (return (:i32 0)))))
                  (exports (many))))
         (mod (oa-ast form)))
    (multiple-value-bind (opt rep) (drogen:optimize-ir-bce-escape mod :level :O2)
      (oa-check-clean "escape-64 output" opt)
      (let ((esc (getf rep :escape)))
        (expect-equal "escape-64: sites is 66" 66 (getf esc :sites))
        (expect-equal "escape-64: promoted capped at 64" 64 (getf esc :promoted))
        (expect-equal "escape-64: fallback is 2" 2 (getf esc :fallback))
        (expect-equal "escape-64: frame-cap reason count is 2"
                      2 (cdr (assoc "frame-cap" (getf esc :fallback-reasons)
                                    :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; --opt-report JSON schema, determinism, and :O0 identity
;;; -------------------------------------------------------------------------------------

(defun oa-check-opt-report-and-o0 ()
  (let* ((root (asdf:system-source-directory "drogen"))
         (src-path (namestring (merge-pathnames "examples/crc32.drg" root)))
         (dir (uiop:temporary-directory))
         (wasm0 (namestring (merge-pathnames "drogen-oa-o0.wasm" dir)))
         (wasm1 (namestring (merge-pathnames "drogen-oa-o1.wasm" dir)))
         (c1 (namestring (merge-pathnames "drogen-oa-o1.c" dir)))
         (rep-path (namestring (merge-pathnames "drogen-oa-report.json" dir))))
    (unwind-protect
         (progn
           ;; :O0 identity check on AST
           (let* ((mod (oa-ast *oa-bce-elide-fixture*)))
             (multiple-value-bind (out stats) (drogen:optimize-ir-pipeline mod :level :O0)
               (expect-true "opt-analysis O0: returns eq module" (eq out mod))
               (expect-equal "opt-analysis O0: zero folded" 0 (getf stats :folded))
               (expect-equal "opt-analysis O0: zero bce" 0 (getf stats :bce-elided-constant))
               (expect-equal "opt-analysis O0: zero escape" 0 (getf stats :escape-promoted))))
           ;; CLI --opt-report at -O0 writes opt_level: 0 with zero counters
           (let ((out0 (make-string-output-stream))
                 (err0 (make-string-output-stream)))
             (let ((code (drogen:cli-run (list "build" src-path "--target" "wasm"
                                               "-o" wasm0 "-O0" "--opt-report"
                                               "--no-cache")
                                         :out out0 :err err0)))
               (expect-equal "opt-report O0: exit 0" 0 code)
               (let ((json (get-output-stream-string out0)))
                 (expect-true "opt-report O0: schema_version 1"
                              (oa-contains-p "\"schema_version\": 1" json))
                 (expect-true "opt-report O0: tool name"
                              (oa-contains-p "\"tool\": \"drogen-opt-report\"" json))
                 (expect-true "opt-report O0: opt_level 0"
                              (oa-contains-p "\"opt_level\": 0" json))
                 (expect-true "opt-report O0: trailing newline"
                              (and (> (length json) 0)
                                   (char= #\Newline (char json (1- (length json)))))))))
           ;; CLI --opt-report <path> matches stdout and is target-independent (wasm == c)
           (let ((out-w (make-string-output-stream))
                 (err-w (make-string-output-stream))
                 (out-c (make-string-output-stream))
                 (err-c (make-string-output-stream))
                 (out-f (make-string-output-stream))
                 (err-f (make-string-output-stream)))
             (expect-equal "opt-report wasm O1: exit 0" 0
                           (drogen:cli-run (list "build" src-path "--target" "wasm"
                                                 "-o" wasm1 "-O1" "--opt-report"
                                                 "--no-cache")
                                           :out out-w :err err-w))
             (expect-equal "opt-report c O1: exit 0" 0
                           (drogen:cli-run (list "build" src-path "--target" "c"
                                                 "-o" c1 "-O1" "--opt-report"
                                                 "--no-cache")
                                           :out out-c :err err-c))
             (expect-equal "opt-report file O1: exit 0" 0
                           (drogen:cli-run (list "build" src-path "--target" "wasm"
                                                 "-o" wasm1 "-O1" "--opt-report" rep-path
                                                 "--no-cache")
                                           :out out-f :err err-f))
             (let ((jw (get-output-stream-string out-w))
                   (jc (get-output-stream-string out-c))
                   (jf (uiop:read-file-string rep-path :external-format :utf-8)))
               (expect-equal "opt-report: wasm and c reports are byte-identical" jw jc)
               (expect-equal "opt-report: stdout and file reports are byte-identical" jw jf)
               (expect-equal "opt-report: file mode prints nothing to stdout"
                             "" (get-output-stream-string out-f))
               ;; Fixed key ordering check
               (let ((p1 (search "\"schema_version\"" jw))
                     (p2 (search "\"tool\"" jw))
                     (p3 (search "\"opt_level\"" jw))
                     (p4 (search "\"bce\"" jw))
                     (p5 (search "\"escape\"" jw))
                     (p6 (search "\"functions\"" jw)))
                 (expect-true "opt-report: fixed key order"
                              (and p1 p2 p3 p4 p5 p6 (< p1 p2 p3 p4 p5 p6)))))))
      (dolist (p (list wasm0 wasm1 c1 rep-path))
        (when (probe-file p) (ignore-errors (delete-file p)))))))

;;; -------------------------------------------------------------------------------------
;;; Differential parity on crc32 and mini_vm (:O0 vs :O2)
;;; -------------------------------------------------------------------------------------

(defun oa-check-examples-parity ()
  (when (cli-test-program-on-path-p "node")
    (let ((root (asdf:system-source-directory "drogen")))
      ;; crc32
      (let* ((src (uiop:read-file-string (merge-pathnames "examples/crc32.drg" root)
                                         :external-format :utf-8)))
        (multiple-value-bind (ir diags) (drogen:lower-source src :file "crc32.drg")
          (expect-equal "parity crc32: lower clean" 0 (length diags))
          (multiple-value-bind (o2 stats) (drogen:optimize-ir-pipeline ir :level :O2)
            (declare (ignore stats))
            (oa-check-clean "parity crc32 O2" o2)
            (multiple-value-bind (w0 d0) (drogen:emit-wasm-module ir)
              (multiple-value-bind (w2 d2) (drogen:emit-wasm-module o2)
                (expect-equal "parity crc32: w0 clean" 0 (length d0))
                (expect-equal "parity crc32: w2 clean" 0 (length d2))
                (let ((js (format nil
                                  "const s = \"123456789\";~%~
                                   for (let i = 0; i < s.length; i++) e[\"write-byte\"](i, s.charCodeAt(i));~%~
                                   console.log((e[\"crc32-range\"](0, s.length) >>> 0).toString(16));~%~
                                   console.log((e[\"crc32-range\"](0, 0) >>> 0).toString(16));~%")))
                  (expect-equal "parity crc32: O2 matches O0"
                                (oa-run-wasm-js w0 js)
                                (oa-run-wasm-js w2 js))))))))
      ;; mini_vm
      (let* ((src (uiop:read-file-string (merge-pathnames "examples/mini_vm.drg" root)
                                         :external-format :utf-8)))
        (multiple-value-bind (ir diags) (drogen:lower-source src :file "mini_vm.drg")
          (expect-equal "parity mini_vm: lower clean" 0 (length diags))
          (multiple-value-bind (o2 stats) (drogen:optimize-ir-pipeline ir :level :O2)
            (declare (ignore stats))
            (oa-check-clean "parity mini_vm O2" o2)
            (multiple-value-bind (w0 d0) (drogen:emit-wasm-module ir)
              (multiple-value-bind (w2 d2) (drogen:emit-wasm-module o2)
                (expect-equal "parity mini_vm: w0 clean" 0 (length d0))
                (expect-equal "parity mini_vm: w2 clean" 0 (length d2))
                (let ((js (format nil
                                  "const prog = [1,2, 1,3, 2, 1,10, 1,4, 3, 4, 0];~%~
                                   prog.forEach((v, i) => e[\"vm-poke\"](i * 4, v));~%~
                                   console.log(e[\"vm-run\"](0, 256));~%")))
                  (expect-equal "parity mini_vm: O2 matches O0"
                                (oa-run-wasm-js w0 js)
                                (oa-run-wasm-js w2 js)))))))))))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-opt-analysis-tests ()
  "Run the BCE, escape analysis, promotion, and --opt-report tests (#190)."
  (let ((*check-count* 0))
    (oa-check-bce-elision)
    (oa-check-traps-preserved)
    (oa-check-escape-analysis)
    (oa-check-escape-64-object-cap)
    (oa-check-opt-report-and-o0)
    (oa-check-examples-parity)
    (when (zerop *check-count*)
      (error "opt-analysis checks produced no checks"))
    *check-count*))
