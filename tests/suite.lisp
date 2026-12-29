;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

(defun run ()
  (let ((v (drogen:version)))
    (unless (and (stringp v) (> (length v) 0))
      (error "drogen version check failed: ~S" v)))
  (format t "drogen tests passed: version ~A~%" (drogen:version))
  t)
