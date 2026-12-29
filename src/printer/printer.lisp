;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Canonical deterministic printer.
;;;
;;; The printer turns canonical AST nodes back into source text. For any node the output is
;;; byte identical on every host: integers are printed in decimal, floats echo the exact
;;; decimal text that was read, and collections are separated by single spaces.

(defun print-string-literal (value)
  (let ((text (if (stringp value) value "")))
    (with-output-to-string (stream)
      (write-char #\" stream)
      (loop for i from 0 below (length text)
            for ch = (char text i)
            do (cond
                 ((char= ch #\\) (write-string "\\\\" stream))
                 ((char= ch #\") (write-string "\\\"" stream))
                 ((char= ch #\Newline) (write-string "\\n" stream))
                 ((char= ch #\Tab) (write-string "\\t" stream))
                 ((char= ch #\Return) (write-string "\\r" stream))
                 (t (write-char ch stream))))
      (write-char #\" stream))))

(defun join-printed (parts)
  (with-output-to-string (stream)
    (let ((first t))
      (dolist (part parts)
        (if first
            (setf first nil)
            (write-char #\Space stream))
        (write-string part stream)))))

(defun print-int-node (value)
  (let ((suffix (getf value :type))
        (number (getf value :value)))
    (concatenate 'string
                 (if (integerp number) (format nil "~D" number) "0")
                 (if (stringp suffix) suffix "i32"))))

(defun print-float-node (value)
  (let ((raw (getf value :raw))
        (suffix (getf value :type)))
    (concatenate 'string
                 (if (stringp raw) raw "0.0")
                 (if (stringp suffix) suffix "f64"))))

(defun print-bytes-node (value)
  (concatenate 'string
               "#b["
               (join-printed (mapcar (lambda (byte)
                                       (if (integerp byte) (format nil "~D" byte) "0"))
                                     value))
               "]"))

(defun print-node (node)
  (let ((kind (ast-node-kind node))
        (value (ast-node-value node)))
    (cond
      ((eq kind :symbol) (if (stringp value) value ""))
      ((eq kind :keyword) (concatenate 'string ":" (if (stringp value) value "")))
      ((eq kind :bool) (if value "#t" "#f"))
      ((eq kind :unit) "#unit")
      ((eq kind :int) (print-int-node value))
      ((eq kind :float) (print-float-node value))
      ((eq kind :string) (print-string-literal value))
      ((eq kind :bytes) (print-bytes-node value))
      ((eq kind :list)
       (concatenate 'string
                    "("
                    (join-printed (mapcar #'print-node value))
                    ")"))
      ((eq kind :bracket-list)
       (concatenate 'string
                    "["
                    (join-printed (mapcar #'print-node value))
                    "]"))
      (t (error "cannot print unknown ast node kind: ~S" kind)))))

(defun print-program (nodes)
  (with-output-to-string (stream)
    (dolist (node nodes)
      (write-string (print-node node) stream)
      (write-char #\Newline stream))))
