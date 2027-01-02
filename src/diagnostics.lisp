;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Source locations.
;;;
;;; A span records the half open byte range [byte-start, byte-end) together with the one
;;; based line and column coordinates of its first and last characters. Byte offsets are
;;; counts of UTF-8 bytes so that spans are stable across hosts.

(defstruct (source-span (:constructor %make-source-span))
  (file "<input>")
  (byte-start 0)
  (byte-end 0)
  (line-start 1)
  (col-start 1)
  (line-end 1)
  (col-end 1))

(defun make-span (file byte-start byte-end line-start col-start line-end col-end)
  (%make-source-span :file file
                     :byte-start byte-start
                     :byte-end byte-end
                     :line-start line-start
                     :col-start col-start
                     :line-end line-end
                     :col-end col-end))

;;; Structured diagnostics.
;;;
;;; Every diagnostic carries a stable machine readable code, the stage that produced it,
;;; the span it refers to, and optional expected/found/repair fields.

(defstruct (diagnostic (:constructor %make-diagnostic))
  (severity :error)
  (code "DRG-E0000")
  (stage "reader")
  (span nil)
  (expected nil)
  (found nil)
  (message "")
  (repair-hint nil))

(defun make-diagnostic (&key (severity :error)
                             (code "DRG-E0000")
                             (stage "reader")
                             span
                             expected
                             found
                             (message "")
                             repair-hint)
  (%make-diagnostic :severity severity
                    :code code
                    :stage stage
                    :span span
                    :expected expected
                    :found found
                    :message message
                    :repair-hint repair-hint))

(define-condition drogen-error (error)
  ((diag :initarg :diag
         :initform nil
         :reader drogen-error-diag))
  (:report (lambda (condition stream)
             (let ((diag (drogen-error-diag condition)))
               (if diag
                   (format stream "~A (~A): ~A"
                           (diagnostic-code diag)
                           (diagnostic-stage diag)
                           (diagnostic-message diag))
                   (write-string "drogen error" stream))))))

;;; Registered thread-safety diagnostic codes (issue #188, docs/THREADS.md section 4.7).

(defparameter *threads-diagnostic-codes*
  '(("DRG-E3020" . "non-send-capture")
    ("DRG-E3021" . "non-send-address")
    ("DRG-E3022" . "unguarded-shared-global")
    ("DRG-E3023" . "non-shareable-guard")
    ("DRG-E3024" . "bad-thread-entry"))
  "The five static thread-safety diagnostic codes registered for issue #188.")

;;; Registered actor and deterministic-scheduler diagnostic codes (issue #187, docs/ACTORS.md section 5.3).

(defparameter *actors-diagnostic-codes*
  '(("DRG-E3031" . "non-sendable-payload")
    ("DRG-E3032" . "endpoint-misuse")
    ("DRG-E3033" . "endpoint-escape")
    ("DRG-E3034" . "self-reference")
    ("DRG-E3035" . "bad-actor-entry")
    ("DRG-E3036" . "nondeterministic-source"))
  "The six static actor-safety diagnostic codes registered for issue #187.")

(defun signal-diagnostic (&rest args)
  (error 'drogen-error :diag (apply #'make-diagnostic args)))
