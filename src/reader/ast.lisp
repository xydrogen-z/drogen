;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Canonical AST nodes produced by the reader and consumed by the printer.
;;;
;;; Every node has a kind keyword, a payload value, and a source span. The payload shapes
;;; per kind are:
;;;
;;;   :list          proper list of ast-node
;;;   :bracket-list  proper list of ast-node
;;;   :symbol        string, exact case preserved
;;;   :keyword       string without the leading ':'
;;;   :bool          t or nil
;;;   :unit          :unit
;;;   :int           plist (:type "i32" :value <integer>)
;;;   :float         plist (:type "f64" :raw "<canonical decimal text>")
;;;   :string        string
;;;   :bytes         proper list of integers in 0..255

(defstruct (ast-node (:constructor %make-ast-node))
  (kind :symbol)
  (value nil)
  (span nil))

(defun make-ast-node (kind value span)
  (%make-ast-node :kind kind :value value :span span))
