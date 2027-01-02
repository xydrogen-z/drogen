;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the stage-1 self-hosted strict C99 emitter of issue #193.
;;;
;;; selfhost/c99.drg is the third stage-1 backend module: it consumes the 40 byte node
;;; table of selfhost/reader.drg and mirrors the scalar function subset of
;;; selfhost/wasm.drg, emitting deterministic strict C99 that names the explicit runtime
;;; helpers of include/drogen_rt.h.
;;;
;;; The stage-0 compiler is the reference for everything these tests check:
;;;
;;;   1. the module parses, lowers, and type-checks, so `drogen check` is silent on it;
;;;   2. both stage-0 backends emit it, and each emission is byte identical across two
;;;      independent runs;
;;;   3. the emitted WebAssembly module exports the four entry points of the module, and
;;;      the emitted C99 unit declares the four matching C symbols;
;;;   4. the module follows the repository hygiene rules of a `.drg` source: an SPDX
;;;      header on line 1, LF line endings, no en or em dash, and no host home path.
;;;
;;; The behavioural conformance harness lives next to the other stage-1 harnesses in
;;; tests/conformance/run_selfhost_c99_c99.c. It drives the emitted reader, checker,
;;; WebAssembly emitter, and strict C99 emitter over the shared fixtures and asserts that
;;; the two stage-1 emitters accept the same modules and that every emitted unit compiles
;;; under `-std=c99 -Wall -Wextra -Werror`.

(defparameter *selfhost-c99-entry-points*
  '("sh-c99-bind" "sh-c99-emit" "sh-c99-peek" "sh-c99-poke")
  "The exported entry points of selfhost/c99.drg, in the order the exports clause lists
   them.")

(defparameter *selfhost-c99-c-symbols*
  '("drg_fn_sh_x002dc99_x002dbind" "drg_fn_sh_x002dc99_x002demit"
    "drg_fn_sh_x002dc99_x002dpeek" "drg_fn_sh_x002dc99_x002dpoke")
  "The stage-0 C99 identifier of each entry point of selfhost/c99.drg.")

(defun selfhost-source-file (name)
  "The absolute path of one selfhost/*.drg source, resolved through ASDF so the test is
   working directory independent."
  (merge-pathnames (make-pathname :directory '(:relative "selfhost") :name name :type "drg")
                   (asdf:system-source-directory "drogen")))

(defun selfhost-source-text (name)
  "The UTF-8 text of one selfhost/*.drg source."
  (uiop:read-file-string (selfhost-source-file name) :external-format :utf-8))

(defun text-contains-p (haystack needle)
  "True when the string NEEDLE occurs in the string HAYSTACK."
  (not (null (search needle haystack))))

(defun byte-vector-contains-p (bytes needle)
  "True when the ASCII bytes of NEEDLE occur in the simple byte vector BYTES."
  (let ((n (length needle))
        (limit (- (length bytes) (length needle))))
    (loop for i from 0 to limit
          thereis (loop for j from 0 below n
                        always (= (aref bytes (+ i j)) (char-code (char needle j)))))))

(defun run-selfhost-c99-tests ()
  "Every check of tests/selfhost-c99-tests.lisp."
  (let ((*check-count* 0))
    (selfhost-c99-checks)
    *check-count*))

(defun selfhost-c99-checks ()
  "The individual checks of the stage-1 strict C99 emitter module."
  (let* ((name "selfhost/c99.drg")
         (source (selfhost-source-text "c99"))
         (label (format nil "selfhost ~A" name)))
    ;; 1. The module parses and lowers, and the Core IR checker accepts it.
    (multiple-value-bind (ir lower-diagnostics) (drogen:lower-source source :file name)
      (expect-equal (format nil "~A: no lower diagnostics~@[ (~{~A~^, ~})~]" label
                            (diag-codes lower-diagnostics))
                    0 (length lower-diagnostics))
      (expect-true (format nil "~A: lowers to one Core IR module" label)
                   (not (null ir)))
      (multiple-value-bind (ok check-diagnostics) (drogen:check-ir-module ir)
        (expect-equal (format nil "~A: no checker diagnostics~@[ (~{~A~^, ~})~]" label
                              (diag-codes check-diagnostics))
                      0 (length check-diagnostics))
        (expect-true (format nil "~A: the Core IR module passes the checker" label) ok))
      ;; 2. The strict C99 backend accepts it and is deterministic.
      (multiple-value-bind (text c99-diagnostics) (drogen:emit-c99-module ir)
        (expect-equal (format nil "~A: no C99 diagnostics~@[ (~{~A~^, ~})~]" label
                              (diag-codes c99-diagnostics))
                      0 (length c99-diagnostics))
        (expect-true (format nil "~A: emits a C99 translation unit" label)
                     (and (stringp text) (> (length text) 0)))
        (dolist (symbol *selfhost-c99-c-symbols*)
          (expect-true (format nil "~A: the unit declares ~A" label symbol)
                       (text-contains-p text (concatenate 'string symbol "("))))
        (multiple-value-bind (again again-diagnostics) (drogen:emit-c99-module ir)
          (expect-equal (format nil "~A: second C99 run diagnostics" label) 0
                        (length again-diagnostics))
          (expect-true (format nil "~A: the C99 unit is identical across two runs" label)
                       (and (stringp again) (string= text again)))))
      ;; 3. The WebAssembly backend accepts it as well, and the module exports the four
      ;;    entry points of the strict C99 emitter.
      (multiple-value-bind (bytes wasm-diagnostics) (drogen:emit-wasm-module ir)
        (expect-equal (format nil "~A: no WebAssembly diagnostics~@[ (~{~A~^, ~})~]" label
                              (diag-codes wasm-diagnostics))
                      0 (length wasm-diagnostics))
        (expect-true (format nil "~A: starts with the wasm magic and version 1" label)
                     (wasm-magic-p bytes))
        (dolist (entry *selfhost-c99-entry-points*)
          (expect-true (format nil "~A: exports ~A" label entry)
                       (byte-vector-contains-p bytes entry)))
        (multiple-value-bind (again again-diagnostics) (drogen:emit-wasm-module ir)
          (expect-equal (format nil "~A: second WebAssembly run diagnostics" label) 0
                        (length again-diagnostics))
          (expect-true (format nil "~A: the wasm module is identical across two runs" label)
                       (equalp bytes again)))))
    ;; 3. Repository hygiene of the source itself.
    (expect-true (format nil "~A: line 1 carries the SPDX header" label)
                 (let ((newline (position #\Newline source)))
                   (string= ";; SPDX-License-Identifier: AGPL-3.0-or-later"
                            (if newline (subseq source 0 newline) source))))
    (expect-true (format nil "~A: LF line endings only" label)
                 (not (position #\Return source)))
    (expect-true (format nil "~A: no en or em dash" label)
                 (and (null (position (code-char #x2013) source))
                      (null (position (code-char #x2014) source))))
    (expect-true (format nil "~A: no host home path" label)
                 (and (not (text-contains-p source "C:\\Users\\"))
                      (not (text-contains-p source "/Users/"))
                      (not (text-contains-p source "/home/"))))
    ;; 4. The module is a pure v0.1 surface module: one empty import list, and the two
    ;;    memory blocks it documents sit above the arena and below the other stage-1
    ;;    modules so the four units can share one 64 KiB page.
    (expect-true (format nil "~A: declares no import" label)
                 (text-contains-p source "(imports)"))
    (expect-true (format nil "~A: context block at 0xD000" label)
                 (text-contains-p source "53248i32"))
    (expect-true (format nil "~A: function table at 0xC000" label)
                 (text-contains-p source "49152i32")))
  t)
