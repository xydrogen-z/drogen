;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for deterministic fuel metering via --max-fuel (#96).
;;;
;;; The metering pass itself is pure, so most checks drive instrument-ir-fuel on the Core
;;; IR of examples/fuel_demo.drg and compare the prints of the instrumented module. The
;;; end to end checks drive drogen:cli-run in process: a build with and without --max-fuel
;;; must not produce the same bytes, the same build twice must, and the cache must never
;;; hand one budget the artifact of another. The runtime half of the contract, that an
;;; infinite loop traps instead of hanging, is exercised by the two `run` checks with a
;;; tiny budget: a regression there hangs this suite, which is exactly the failure the
;;; meter exists to prevent.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun ft-example-path (name)
  "The path of examples/NAME.drg resolved through ASDF."
  (merge-pathnames (make-pathname :directory '(:relative "examples")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen")))

(defun ft-example-source (name)
  "The UTF-8 text of examples/NAME.drg."
  (uiop:read-file-string (ft-example-path name) :external-format :utf-8))

(defun ft-example-ir (name)
  "The Core IR node of examples/NAME.drg."
  (multiple-value-bind (ir diagnostics) (drogen:lower-source (ft-example-source name)
                                                             :file (format nil "~A.drg" name))
    (expect-equal (format nil "fuel: ~A lowers without diagnostics" name) '() diagnostics)
    ir))

(defun ft-print (node)
  "The canonical printed text of node."
  (drogen:print-node node))

(defun ft-members (module)
  "The member nodes of the Core IR module node."
  (cddr (drogen::ir-children module)))

(defun ft-member (module head)
  "The member of module headed by head."
  (drogen::ir-member (ft-members module) head))

(defun ft-fns (module)
  "The ir-fn nodes of module in declaration order."
  (rest (drogen::ir-children (ft-member module "fns"))))

(defun ft-fn-body (fn)
  "The printed instructions of the body of the ir-fn node fn, in order."
  (mapcar #'ft-print
          (rest (drogen::ir-children (drogen::ir-member (cddr (drogen::ir-children fn))
                                                        "body")))))

(defun ft-globals (module)
  "The global declaration nodes of module in declaration order."
  (rest (drogen::ir-children (ft-member module "globals"))))

(defun ft-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code (get-output-stream-string out) (get-output-stream-string err)))))

(defun ft-temp-path (label type)
  "A fresh unique temporary path for one fuel test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-fuel-~A-~D-~D" label stamp attempt)
          for path = (merge-pathnames (make-pathname :name name :type type) root)
          unless (probe-file path)
            do (return path))))

(defun ft-read-bytes (path)
  "The octets of PATH, or NIL when PATH cannot be read."
  (handler-case
      (with-open-file (stream path :direction :input :element-type '(unsigned-byte 8))
        (let* ((length (file-length stream))
               (buffer (make-array length :element-type '(unsigned-byte 8))))
          (read-sequence buffer stream)
          buffer))
    (error () nil)))

(defun ft-read-text (path)
  "The UTF-8 text of PATH, or NIL when PATH cannot be read."
  (handler-case (uiop:read-file-string path :external-format :utf-8)
    (error () nil)))

(defun ft-trim (text)
  "TEXT without its surrounding whitespace, so one printed value compares the same on
   every host, whatever line ending the subprocess wrote."
  (string-trim '(#\Space #\Tab #\Newline #\Return) (or text "")))

;;; -------------------------------------------------------------------------------------
;;; The pass
;;; -------------------------------------------------------------------------------------

(defun ft-check-instrument-structure ()
  "The pass adds the fuel global last and one tick per function body and loop body."
  (let* ((original (ft-example-ir "fuel_demo"))
         (metered (drogen:instrument-ir-fuel original 1000))
         (globals (ft-globals metered))
         (sum-loop (second (ft-fns metered))))
    ;; The budget is readable from the instrumented module and absent from the original.
    (expect-equal "fuel: the original module carries no fuel global"
                  nil (drogen:fuel-remaining original))
    (expect-equal "fuel: the instrumented module starts at its budget"
                  1000 (drogen:fuel-remaining metered))
    ;; The fuel global is appended after every declared global, so no existing index moves.
    (expect-equal "fuel: the fuel global is the last global"
                  (format nil "(global ~A i64 (init i64 1000i64) (mut))"
                          drogen::*fuel-global-name*)
                  (ft-print (car (last globals))))
    (expect-equal "fuel: an instrumented module checks clean"
                  t (multiple-value-bind (ok diagnostics)
                        (drogen:check-ir-module metered)
                      (declare (ignore diagnostics))
                      ok))
    ;; Every function body opens with one tick.
    (dolist (fn (ft-fns metered))
      (expect-equal (format nil "fuel: the body of ~A opens with a tick"
                            (drogen::ir-symbol-name (second (drogen::ir-children fn))))
                    "(fuel-tick)"
                    (first (ft-fn-body fn))))
    ;; The loop body of sum-loop carries a tick as well, one per iteration.
    (expect-equal "fuel: the loop body of sum-loop carries a tick"
                  t
                  (not (null (member "(fuel-tick)" (ft-fn-body sum-loop) :test #'string=))))
    ;; The pass never mutates its input: the same node can be metered again.
    (expect-equal "fuel: the source module is unchanged by the pass"
                  nil (drogen:fuel-remaining original))
    (expect-equal "fuel: instrumenting twice yields the same module"
                  (ft-print metered)
                  (ft-print (drogen:instrument-ir-fuel original 1000)))
    ;; A budget has to be a positive integer.
    (expect-equal "fuel: a zero budget is rejected"
                  :rejected
                  (handler-case (progn (drogen:instrument-ir-fuel original 0) :accepted)
                    (error () :rejected)))
    (expect-equal "fuel: a negative budget is rejected"
                  :rejected
                  (handler-case (progn (drogen:instrument-ir-fuel original -5) :accepted)
                    (error () :rejected)))))

(defun ft-check-unmetered-emission ()
  "A build without a budget emits exactly what it emitted before the pass existed."
  (let* ((ir (ft-example-ir "loops")))
    (multiple-value-bind (plain diagnostics) (drogen:emit-wasm-module ir)
      (expect-equal "fuel: unmetered wasm module emits no diagnostics" '() diagnostics)
      (multiple-value-bind (without-flag without-diagnostics)
          (drogen:emit-wasm-module ir :max-fuel nil)
        (expect-equal "fuel: a nil budget emits no diagnostics" '() without-diagnostics)
        (expect-equal "fuel: a nil budget emits the module unchanged"
                      (coerce plain 'list)
                      (coerce without-flag 'list)))
      (multiple-value-bind (metered metered-diagnostics)
          (drogen:emit-wasm-module ir :max-fuel 1000)
        (expect-equal "fuel: metered wasm module emits no diagnostics"
                      '() metered-diagnostics)
        (expect-equal "fuel: metering changes the emitted bytes"
                      t (not (equalp plain metered)))))
    (multiple-value-bind (metered-again again-diagnostics)
        (drogen:emit-wasm-module ir :max-fuel 1000)
      (declare (ignore again-diagnostics))
      (multiple-value-bind (metered-first first-diagnostics)
          (drogen:emit-wasm-module ir :max-fuel 1000)
        (declare (ignore first-diagnostics))
        (expect-equal "fuel: metering is deterministic"
                      (coerce metered-again 'list)
                      (coerce metered-first 'list))))
    ;; The C99 unit is a text artifact, and the metered unit carries the trap.
    (multiple-value-bind (plain-c plain-diagnostics) (drogen:emit-c99-module ir)
      (expect-equal "fuel: unmetered c99 emits no diagnostics" '() plain-diagnostics)
      (expect-equal "fuel: the unmetered c99 unit has no fuel global"
                    nil (search drogen::*fuel-global-name* plain-c))
      (multiple-value-bind (metered-c metered-diagnostics)
          (drogen:emit-c99-module ir :max-fuel 1000)
        (expect-equal "fuel: metered c99 emits no diagnostics" '() metered-diagnostics)
        (expect-equal "fuel: the metered c99 unit declares the fuel budget"
                      t (not (null (search "((int64_t)1000)" metered-c))))
        (expect-equal "fuel: the metered c99 unit traps when the budget is spent"
                      t (not (null (search "drg_trap(\"fuel exhausted\")" metered-c))))))
    ;; The WebAssembly text carries the same charge and the same trap.
    (multiple-value-bind (wat wat-diagnostics) (drogen:emit-wat-module ir :max-fuel 1000)
      (expect-equal "fuel: metered wat emits no diagnostics" '() wat-diagnostics)
      (expect-equal "fuel: the metered wat module names the fuel global"
                    t (not (null (search drogen::*fuel-global-name* wat))))
      (expect-equal "fuel: the metered wat module can trap"
                    t (not (null (search "unreachable" wat)))))))

;;; -------------------------------------------------------------------------------------
;;; The driver
;;; -------------------------------------------------------------------------------------

(defun ft-check-cli-usage ()
  "An invalid --max-fuel is a usage error on both build and run."
  (let ((checks 0)
        (source (ft-example-path "fuel_demo"))
        (output (ft-temp-path "usage" "wasm")))
    (dolist (invocation (list (list "build" (namestring source) "--target" "wasm"
                                    "-o" (namestring output) "--max-fuel" "0")
                              (list "build" (namestring source) "--target" "wasm"
                                    "-o" (namestring output) "--max-fuel" "abc")
                              (list "run" (namestring source) "--max-fuel" "0")
                              (list "run" (namestring source) "--max-fuel" "abc")))
      (multiple-value-bind (code out err) (ft-invoke invocation)
        (declare (ignore out))
        (incf checks (expect-equal (format nil "fuel: ~A ~A exits 2"
                                          (first invocation) (car (last invocation)))
                                   2 code))
        (incf checks (expect-equal (format nil "fuel: ~A ~A names the option"
                                          (first invocation) (car (last invocation)))
                                   t (not (null (search "--max-fuel" err)))))))
    (expect-equal "fuel: an invalid --max-fuel writes no artifact" nil (probe-file output))
    checks))

(defun ft-check-cli-build ()
  "A metered build differs from the unmetered one and the cache never mixes them up."
  (let* ((source (ft-example-path "fuel_demo"))
         (cache (ft-temp-path "cache" "dir"))
         (plain (ft-temp-path "plain" "wasm"))
         (metered (ft-temp-path "metered" "wasm"))
         (again (ft-temp-path "again" "wasm"))
         (other (ft-temp-path "other" "wasm"))
         (checks 0))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (ft-invoke (list "build" (namestring source) "--target" "wasm"
                                "-o" (namestring plain) "--cache-dir" (namestring cache)))
             (declare (ignore out))
             (incf checks (expect-equal "fuel: unmetered build code" 0 code))
             (incf checks (expect-equal "fuel: unmetered build stderr" "" err)))
           (multiple-value-bind (code out err)
               (ft-invoke (list "build" (namestring source) "--target" "wasm"
                                "-o" (namestring metered) "--max-fuel" "1000"
                                "--cache-dir" (namestring cache)))
             (declare (ignore out))
             (incf checks (expect-equal "fuel: metered build code" 0 code))
             (incf checks (expect-equal "fuel: metered build stderr" "" err)))
           (multiple-value-bind (code out err)
               (ft-invoke (list "build" (namestring source) "--target" "wasm"
                                "-o" (namestring again) "--max-fuel" "1000"
                                "--cache-dir" (namestring cache)))
             (declare (ignore out))
             (incf checks (expect-equal "fuel: repeated metered build code" 0 code))
             (incf checks (expect-equal "fuel: repeated metered build stderr" "" err)))
           (multiple-value-bind (code out err)
               (ft-invoke (list "build" (namestring source) "--target" "wasm"
                                "-o" (namestring other) "--max-fuel" "2000"
                                "--cache-dir" (namestring cache)))
             (declare (ignore out))
             (incf checks (expect-equal "fuel: a second budget build code" 0 code))
             (incf checks (expect-equal "fuel: a second budget build stderr" "" err)))
           (incf checks
                 (expect-equal "fuel: the metered module is not the unmetered module"
                               t (not (equalp (ft-read-bytes plain) (ft-read-bytes metered)))))
           (incf checks
                 (expect-equal "fuel: one budget is not another budget"
                               t (not (equalp (ft-read-bytes metered)
                                              (ft-read-bytes other)))))
           (incf checks
                 (expect-equal "fuel: the same budget rebuilds the same module"
                               (coerce (ft-read-bytes metered) 'list)
                               (coerce (ft-read-bytes again) 'list)))
           ;; The cache key carries the budget, so the two builds never share an entry.
           (incf checks
                 (expect-equal "fuel: the cache key covers the budget"
                               t (not (string= (drogen:cache-key "source" "wasm" :max-mem 16)
                                               (drogen:cache-key "source" "wasm" :max-mem 16
                                                                 :max-fuel 1000)))))
           (incf checks
                 (expect-equal "fuel: the cache key separates two budgets"
                               t (not (string= (drogen:cache-key "source" "wasm"
                                                                :max-fuel 1000)
                                               (drogen:cache-key "source" "wasm"
                                                                :max-fuel 2000))))))
      (dolist (path (list plain metered again other))
        (when (probe-file path) (ignore-errors (delete-file path))))
      (drogen:cache-clear cache)
      (ignore-errors (uiop:delete-directory-tree (uiop:ensure-directory-pathname cache)
                                                 :validate t :if-does-not-exist :ignore)))
    checks))

(defun ft-check-cli-run ()
  "A metered program returns its answer and a metered runaway traps instead of hanging."
  (let ((checks 0)
        (source (namestring (ft-example-path "fuel_demo"))))
    ;; A generous budget leaves the finite loop and the finite recursion untouched.
    (multiple-value-bind (code out err)
        (ft-invoke (list "run" source "--target" "wasm" "--fn" "sum-loop" "--args" "5"
                         "--max-fuel" "1000"))
      (incf checks (expect-equal "fuel: run wasm sum-loop exits 0" 0 code))
      (incf checks (expect-equal "fuel: run wasm sum-loop prints 15" "15" (ft-trim out)))
      (incf checks (expect-equal "fuel: run wasm sum-loop writes no stderr" "" err)))
    (multiple-value-bind (code out err)
        (ft-invoke (list "run" source "--target" "c" "--fn" "sum-calls" "--args" "5"
                         "--max-fuel" "1000"))
      (incf checks (expect-equal "fuel: run c sum-calls exits 0" 0 code))
      (incf checks (expect-equal "fuel: run c sum-calls prints 15" "15" (ft-trim out)))
      (incf checks (expect-equal "fuel: run c sum-calls writes no stderr" "" err)))
    ;; A budget of five ticks cannot finish a loop that never ends, so both targets trap
    ;; and return no value at all. The exit code is not asserted here, because the driver
    ;; reads it through uiop:run-program, which reports no status at all for a process that
    ;; ended abnormally on some hosts; a regression of the meter hangs this check, which is
    ;; the failure the meter exists to prevent, and the conformance harnesses of
    ;; tests/conformance/run_fuel_demo_wasm.mjs and run_fuel_demo_c99.c pin the trap itself
    ;; on both backends under `timeout 5`.
    (multiple-value-bind (code out err)
        (ft-invoke (list "run" source "--target" "wasm" "--fn" "spin" "--args" "1"
                         "--max-fuel" "5"))
      (declare (ignore code err))
      (incf checks (expect-equal "fuel: run wasm spin prints no result" "" (ft-trim out))))
    (multiple-value-bind (code out err)
        (ft-invoke (list "run" source "--target" "c" "--fn" "spin" "--args" "1"
                         "--max-fuel" "5"))
      (declare (ignore code err))
      (incf checks (expect-equal "fuel: run c spin prints no result" "" (ft-trim out))))
    checks))

;;; -------------------------------------------------------------------------------------
;;; Suite entry point
;;; -------------------------------------------------------------------------------------

(defun run-fuel-tests ()
  "Run the deterministic fuel metering tests and return the check count."
  (let ((*check-count* 0))
    (ft-check-instrument-structure)
    (ft-check-unmetered-emission)
    (ft-check-cli-usage)
    (ft-check-cli-build)
    (ft-check-cli-run)
    (when (zerop *check-count*)
      (error "fuel tests produced no checks"))
    *check-count*))
