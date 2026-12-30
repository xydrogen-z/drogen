;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

(defun run ()
  (let ((v (drogen:version)))
    (unless (and (stringp v) (> (length v) 0))
      (error "drogen version check failed: ~S" v)))
  (let ((count (+ (run-reader-printer-tests)
                  (run-checker-tests)
                  (run-wasm-backend-tests)
                  (run-c99-backend-tests)
                  (run-diagnostics-format-tests)
                  (run-expander-tests)
                  (run-cli-tests)
                  (run-lower-tests))))
    (run-conformance-tests)
    (format t "drogen tests passed: ~D checks, version ~A~%" count (drogen:version))
    t))
