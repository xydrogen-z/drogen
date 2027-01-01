;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the allocator interface of issue #171, stage 1.
;;;
;;; docs/ALLOCATORS.md specifies one allocator descriptor and four entry points, alloc,
;;; realloc, free, and alloc-usable, over a pool, a slab, and a general purpose allocator,
;;; plus the runtime half in include/drogen_rt.h. The checks below pin the two artifacts of
;;; this stage: that stdlib/alloc.drg reads, lowers, checks, and emits on both backends with
;;; no diagnostic and byte identically across two runs, and that the runtime header carries
;;; the four documented helper names and the descriptor record.
;;;
;;; The end to end behaviour of the allocators is pinned separately by
;;; tests/conformance/run_stdlib_alloc_wasm.mjs and tests/conformance/run_stdlib_alloc_c99.c,
;;; which run the same traces of pool, slab, and general purpose allocations against the
;;; emitted WebAssembly module and the emitted C99 unit.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun alloc-test-path (relative)
  "The path of RELATIVE under the drogen system root, resolved through ASDF."
  (merge-pathnames relative (asdf:system-source-directory "drogen")))

(defun alloc-test-read (relative)
  "The UTF-8 text of the file RELATIVE under the drogen system root."
  (uiop:read-file-string (alloc-test-path relative) :external-format :utf-8))

(defun alloc-test-alloc-source ()
  "The source text of stdlib/alloc.drg."
  (alloc-test-read "stdlib/alloc.drg"))

(defun alloc-test-runtime-header ()
  "The source text of include/drogen_rt.h."
  (alloc-test-read "include/drogen_rt.h"))

(defun alloc-test-contains (needle text)
  "True when NEEDLE occurs in TEXT."
  (not (null (search needle text))))

;;; -------------------------------------------------------------------------------------
;;; The standard library module
;;; -------------------------------------------------------------------------------------

(defun test-stdlib-alloc-reads ()
  "stdlib/alloc.drg reads as one module and prints back with the documented exports."
  (multiple-value-bind (nodes diagnostics)
      (drogen:read-source (alloc-test-alloc-source) :file "alloc.drg")
    (expect-equal "stdlib/alloc.drg: no reader diagnostics" 0 (length diagnostics))
    (expect-equal "stdlib/alloc.drg: one top level module" 1 (length nodes))
    (let ((text (drogen:print-program nodes)))
      (dolist (name '("alloc" "realloc" "free" "alloc-usable"
                      "arena-allocator" "pool-new" "slab-new" "general-new"))
        (expect-true (format nil "stdlib/alloc.drg: exports ~A" name)
                     (alloc-test-contains name text))))))

(defun test-stdlib-alloc-checks ()
  "stdlib/alloc.drg lowers and checks with no diagnostic."
  (multiple-value-bind (ir lower-diagnostics)
      (drogen:lower-source (alloc-test-alloc-source) :file "alloc.drg")
    (expect-equal "stdlib/alloc.drg: no lowering diagnostics" 0 (length lower-diagnostics))
    (expect-true "stdlib/alloc.drg: lowers to Core IR" (not (null ir)))
    (multiple-value-bind (ok diagnostics) (drogen:check-ir-module ir)
      (expect-equal "stdlib/alloc.drg: no checker diagnostics" 0 (length diagnostics))
      (expect-true "stdlib/alloc.drg: checks clean" (not (null ok))))))


(defun alloc-test-lowered ()
  "The Core IR module node of stdlib/alloc.drg, and its lowering diagnostics."
  (multiple-value-bind (ir diagnostics)
      (drogen:lower-source (alloc-test-alloc-source) :file "alloc.drg")
    (expect-equal "stdlib/alloc.drg: no lowering diagnostics before emission" 0
                  (length diagnostics))
    (values ir diagnostics)))

(defun test-stdlib-alloc-emits-wasm ()
  "stdlib/alloc.drg emits a WebAssembly module with no diagnostic, byte identically twice."
  (multiple-value-bind (ir ignored) (alloc-test-lowered)
    (declare (ignore ignored))
    (multiple-value-bind (bytes diagnostics) (drogen:emit-wasm-module ir)
      (expect-equal "stdlib/alloc.drg: no wasm backend diagnostics" 0 (length diagnostics))
      (expect-true "stdlib/alloc.drg: emits a simple byte vector"
                   (and (typep bytes '(simple-array (unsigned-byte 8) (*)))
                        (> (length bytes) 8)))
      (expect-true "stdlib/alloc.drg: starts with the wasm magic and version 1"
                   (wasm-magic-p bytes))
      (multiple-value-bind (again again-diagnostics) (drogen:emit-wasm-module ir)
        (expect-equal "stdlib/alloc.drg: second wasm run diagnostics" 0
                      (length again-diagnostics))
        (expect-true "stdlib/alloc.drg: wasm bytes identical across two runs"
                     (equalp bytes again))))))

(defun test-stdlib-alloc-emits-c99 ()
  "stdlib/alloc.drg emits a C99 unit with no diagnostic, byte identically twice."
  (multiple-value-bind (ir ignored) (alloc-test-lowered)
    (declare (ignore ignored))
    (multiple-value-bind (text diagnostics) (drogen:emit-c99-module ir)
      (expect-equal "stdlib/alloc.drg: no c99 backend diagnostics" 0 (length diagnostics))
      (expect-true "stdlib/alloc.drg: emits a non empty C99 unit"
                   (and (stringp text) (> (length text) 0)))
      (multiple-value-bind (again again-diagnostics) (drogen:emit-c99-module ir)
        (expect-equal "stdlib/alloc.drg: second c99 run diagnostics" 0
                      (length again-diagnostics))
        (expect-true "stdlib/alloc.drg: c99 text identical across two runs"
                     (string= text again))))))

;;; -------------------------------------------------------------------------------------
;;; The runtime header
;;; -------------------------------------------------------------------------------------

(defun test-alloc-runtime-header ()
  "include/drogen_rt.h declares the allocator interface and keeps the bump arena."
  (let ((header (alloc-test-runtime-header)))
    (dolist (name '("drg_alloc_alloc" "drg_alloc_realloc" "drg_alloc_free"
                    "drg_alloc_usable" "drg_allocator"
                    "drg_pool_new" "drg_slab_new" "drg_general_new"
                    "drg_arena_allocator"))
      (expect-true (format nil "runtime header declares ~A" name)
                   (alloc-test-contains name header)))
    (dolist (message '("alloc: out of memory" "pool: out of memory" "slab: out of memory"
                       "alloc: double free" "alloc: invalid free" "pool: invalid free"
                       "alloc: bad alignment" "alloc: unknown strategy"
                       "arena: cannot free" "alloc: bad region" "alloc: invalid usable"))
      (expect-true (format nil "runtime header carries the trap message ~S" message)
                   (alloc-test-contains message header)))
    ;; The bump arena of issue #66 keeps its three primitives and its own trap messages, so
    ;; a program that uses no allocator other than the arena is unchanged.
    (dolist (name '("drg_arena_alloc_bytes" "drg_arena_mark" "drg_arena_reset"
                    "drg_arena_alloc" "alloc-bytes: out of memory"
                    "arena-reset: mark out of range" "arena: out of memory"))
      (expect-true (format nil "runtime header keeps the bump arena word ~A" name)
                   (alloc-test-contains name header)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-stdlib-alloc-tests ()
  "Run every allocator interface check and return true."
  (test-stdlib-alloc-reads)
  (test-stdlib-alloc-checks)
  (test-stdlib-alloc-emits-wasm)
  (test-stdlib-alloc-emits-c99)
  (test-alloc-runtime-header)
  t)
