;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the canonical reader (#5) and the deterministic printer (#5).
;;; Every check increments *check-count* on success and signals on failure.

(defvar *check-count* 0)

(defun test-fail (label expected actual)
  (error "reader/printer check failed: ~A~%  expected: ~S~%  actual:   ~S"
         label expected actual))

(defun expect-true (label value)
  (if value
      (incf *check-count*)
      (test-fail label t value)))

(defun expect-equal (label expected actual)
  (if (equal expected actual)
      (incf *check-count*)
      (test-fail label expected actual)))

(defun diag-codes (diags)
  (mapcar #'drogen:diagnostic-code diags))

(defun has-code-p (diags code)
  (not (null (member code (diag-codes diags) :test #'string=))))

(defun read-one (source)
  (first (drogen:read-source source)))

(defun print-of (source)
  (drogen:print-program (drogen:read-source source)))

;;; -------------------------------------------------------------------------------------
;;; Valid forms
;;; -------------------------------------------------------------------------------------

(defun test-symbols-and-keywords ()
  (multiple-value-bind (nodes diags) (drogen:read-source "foo :bar")
    (expect-equal "symbol and keyword diagnostics" 0 (length diags))
    (expect-equal "symbol and keyword node count" 2 (length nodes))
    (expect-equal "symbol kind" :symbol (drogen:ast-node-kind (first nodes)))
    (expect-equal "symbol value" "foo" (drogen:ast-node-value (first nodes)))
    (expect-equal "keyword kind" :keyword (drogen:ast-node-kind (second nodes)))
    (expect-equal "keyword value" "bar" (drogen:ast-node-value (second nodes))))
  (expect-equal "print symbol and keyword"
                (format nil "foo~%:bar~%")
                (print-of "foo :bar"))
  (expect-equal "qualified symbol"
                "mod/fn"
                (drogen:ast-node-value (read-one "mod/fn")))
  (expect-equal "reserved punctuation symbols"
                (format nil "->~%!~%")
                (print-of "-> !")))

(defun test-literal-forms ()
  (multiple-value-bind (nodes diags) (drogen:read-source "#t #f #unit")
    (expect-equal "bool and unit diagnostics" 0 (length diags))
    (expect-equal "bool and unit node count" 3 (length nodes))
    (expect-equal "bool true kind" :bool (drogen:ast-node-kind (first nodes)))
    (expect-equal "bool true value" t (drogen:ast-node-value (first nodes)))
    (expect-equal "bool false kind" :bool (drogen:ast-node-kind (second nodes)))
    (expect-equal "bool false value" nil (drogen:ast-node-value (second nodes)))
    (expect-equal "unit kind" :unit (drogen:ast-node-kind (third nodes)))
    (expect-equal "unit value" :unit (drogen:ast-node-value (third nodes))))
  (expect-equal "print bool and unit"
                (format nil "#t~%#f~%#unit~%")
                (print-of "#t #f #unit")))

(defun test-number-forms ()
  (multiple-value-bind (nodes diags) (drogen:read-source "42i32 -7i64 0u32 9u64 3.14f64")
    (expect-equal "number diagnostics" 0 (length diags))
    (expect-equal "number node count" 5 (length nodes))
    (expect-equal "i32 kind" :int (drogen:ast-node-kind (first nodes)))
    (expect-equal "i32 value" '(:type "i32" :value 42)
                  (drogen:ast-node-value (first nodes)))
    (expect-equal "i64 value" '(:type "i64" :value -7)
                  (drogen:ast-node-value (second nodes)))
    (expect-equal "u32 value" '(:type "u32" :value 0)
                  (drogen:ast-node-value (third nodes)))
    (expect-equal "u64 value" '(:type "u64" :value 9)
                  (drogen:ast-node-value (fourth nodes)))
    (expect-equal "f64 kind" :float (drogen:ast-node-kind (fifth nodes)))
    (expect-equal "f64 value" '(:type "f64" :raw "3.14")
                  (drogen:ast-node-value (fifth nodes))))
  (expect-equal "print numbers"
                (format nil "42i32~%-7i64~%0u32~%9u64~%3.14f64~%")
                (print-of "42i32 -7i64 0u32 9u64 3.14f64")))

(defun test-string-forms ()
  (let* ((source "\"a\\nb\\\"c\\\\d\\u{0041}\"")
         (expected (concatenate 'string
                                "a"
                                (string #\Newline)
                                "b"
                                (string #\")
                                "c"
                                (string #\\)
                                "d"
                                "A")))
    (multiple-value-bind (nodes diags) (drogen:read-source source)
      (expect-equal "string diagnostics" 0 (length diags))
      (expect-equal "string node count" 1 (length nodes))
      (expect-equal "string kind" :string (drogen:ast-node-kind (first nodes)))
      (expect-equal "string value" expected (drogen:ast-node-value (first nodes))))
    (expect-equal "print string canonically"
                  (format nil "\"a\\nb\\\"c\\\\dA\"~%")
                  (print-of source))))

(defun test-byte-forms ()
  (let ((node (read-one "#b[0 1 255]")))
    (expect-equal "bytes kind" :bytes (drogen:ast-node-kind node))
    (expect-equal "bytes value" '(0 1 255) (drogen:ast-node-value node)))
  (expect-equal "print bytes" (format nil "#b[0 1 255]~%") (print-of "#b[0 1 255]")))

(defun test-nesting-and-comments ()
  (let ((source "(outer [inner 1u32] (deep #t))"))
    (let ((node (read-one source)))
      (expect-equal "nested kind" :list (drogen:ast-node-kind node))
      (expect-equal "nested child count" 3 (length (drogen:ast-node-value node)))
      (expect-equal "nested bracket kind" :bracket-list
                    (drogen:ast-node-kind (second (drogen:ast-node-value node)))))
    (expect-equal "print nested form" (format nil "~A~%" source) (print-of source)))
  (let ((commented (format nil ";; leading comment~% (a) ;; trailing comment~%")))
    (multiple-value-bind (nodes diags) (drogen:read-source commented)
      (expect-equal "comment diagnostics" 0 (length diags))
      (expect-equal "comment node count" 1 (length nodes))
      (expect-equal "comment print" (format nil "(a)~%") (drogen:print-program nodes))))
  (expect-equal "comment only source prints nothing"
                ""
                (print-of (format nil ";; nothing but a comment~%"))))

;;; -------------------------------------------------------------------------------------
;;; Dotted symbols (SPEC section 2.3)
;;; -------------------------------------------------------------------------------------

(defun test-dotted-symbols ()
  (let ((names (list "i32.add" "i32.mul" "u32.lt" "f64.sub" "a.b.c")))
    (dolist (name names)
      (multiple-value-bind (nodes diags) (drogen:read-source name)
        (expect-equal (format nil "dotted symbol ~A has no diagnostics" name)
                      0 (length diags))
        (expect-equal (format nil "dotted symbol ~A node count" name)
                      1 (length nodes))
        (expect-equal (format nil "dotted symbol ~A kind" name)
                      :symbol (drogen:ast-node-kind (first nodes)))
        (expect-equal (format nil "dotted symbol ~A value" name)
                      name (drogen:ast-node-value (first nodes)))
        (expect-equal (format nil "dotted symbol ~A print-node" name)
                      name (drogen:print-node (first nodes)))
        (expect-equal (format nil "dotted symbol ~A print-program" name)
                      (format nil "~A~%" name)
                      (drogen:print-program nodes))
        (let* ((first (drogen:print-program (drogen:read-source name)))
               (second (drogen:print-program (drogen:read-source first))))
          (expect-equal (format nil "dotted symbol ~A round trip" name) first second)))))
  (expect-equal "dotted symbols inside a form print canonically"
                (format nil "(i32.add a.b.c f64.sub)~%")
                (print-of "(i32.add a.b.c f64.sub)"))
  (expect-equal "qualified dotted symbol"
                "mod/i32.add"
                (drogen:ast-node-value (read-one "mod/i32.add"))))

(defun test-invalid-dotted-symbols ()
  (dolist (source (list ".foo" "foo." "a..b"))
    (multiple-value-bind (nodes diags) (drogen:read-source source)
      (expect-equal (format nil "invalid dotted symbol ~A reads no node" source)
                    0 (length nodes))
      (expect-true (format nil "invalid dotted symbol ~A reports DRG-E1004" source)
                   (has-code-p diags "DRG-E1004"))
      (expect-true (format nil "invalid dotted symbol ~A reports an error" source)
                   (every (lambda (diag)
                            (eq :error (drogen:diagnostic-severity diag)))
                          diags)))))

;;; -------------------------------------------------------------------------------------
;;; Spans
;;; -------------------------------------------------------------------------------------

(defun test-spans ()
  (let ((source (format nil "(a~% b)")))
    (multiple-value-bind (nodes diags) (drogen:read-source source)
      (expect-equal "span diagnostics" 0 (length diags))
      (let* ((outer (first nodes))
             (span (drogen:ast-node-span outer))
             (child (second (drogen:ast-node-value outer)))
             (child-span (drogen:ast-node-span child)))
        (expect-equal "list byte-start" 0 (drogen:source-span-byte-start span))
        (expect-equal "list byte-end" 6 (drogen:source-span-byte-end span))
        (expect-equal "list line-start" 1 (drogen:source-span-line-start span))
        (expect-equal "list col-start" 1 (drogen:source-span-col-start span))
        (expect-equal "list line-end" 2 (drogen:source-span-line-end span))
        (expect-equal "list col-end" 4 (drogen:source-span-col-end span))
        (expect-equal "child byte-start" 4 (drogen:source-span-byte-start child-span))
        (expect-equal "child byte-end" 5 (drogen:source-span-byte-end child-span))
        (expect-equal "child line-start" 2 (drogen:source-span-line-start child-span))
        (expect-equal "child col-start" 2 (drogen:source-span-col-start child-span))
        (expect-equal "child line-end" 2 (drogen:source-span-line-end child-span))
        (expect-equal "span file default" "<input>" (drogen:source-span-file span)))))
  (let* ((node (car (drogen:read-source "(a)" :file "unit.drg")))
         (span (drogen:ast-node-span node)))
    (expect-equal "span file option" "unit.drg" (drogen:source-span-file span))))

;;; -------------------------------------------------------------------------------------
;;; Round trip determinism
;;; -------------------------------------------------------------------------------------

(defun test-round-trip ()
  (let ((sources (list "(module m (fn f [x i32] i32))"
                       "[a b [c d]]"
                       "#b[0 1 255]"
                       "42i32 -7i64 3.14f64 -0.5f32"
                       "#t #f #unit"
                       ":kw sym/qualified -> !"
                       "\"line\\nnext\\ttab\\\"quote\\\\slash\"")))
    (dolist (source sources)
      (let* ((first (drogen:print-program (drogen:read-source source)))
             (second (drogen:print-program (drogen:read-source first))))
        (expect-equal (format nil "round trip ~S" source) first second)))))

;;; -------------------------------------------------------------------------------------
;;; Structured diagnostics
;;; -------------------------------------------------------------------------------------

(defun test-error-diagnostics ()
  (let ((octets (make-array 3
                            :element-type '(unsigned-byte 8)
                            :initial-contents '(40 255 41))))
    (multiple-value-bind (nodes diags) (drogen:read-source-bytes octets :file "bad.drg")
      (declare (ignore nodes))
      (expect-true "invalid UTF-8 reports DRG-E1001"
                   (has-code-p diags "DRG-E1001"))))
  (expect-true "unterminated list reports DRG-E1002"
               (has-code-p (nth-value 1 (drogen:read-source "(foo")) "DRG-E1002"))
  (expect-true "unterminated string reports DRG-E1002"
               (has-code-p (nth-value 1 (drogen:read-source "\"abc")) "DRG-E1002"))
  (expect-true "mismatched delimiter reports DRG-E1003"
               (has-code-p (nth-value 1 (drogen:read-source "(]")) "DRG-E1003"))
  (expect-true "disallowed reader macro reports DRG-E1004"
               (has-code-p (nth-value 1 (drogen:read-source "'foo")) "DRG-E1004"))
  (expect-true "bare number reports DRG-E1005"
               (has-code-p (nth-value 1 (drogen:read-source "42")) "DRG-E1005"))
  (expect-true "unknown escape reports DRG-E1006"
               (has-code-p (nth-value 1 (drogen:read-source "\"\\q\"")) "DRG-E1006"))
  (let* ((diags (nth-value 1 (drogen:read-source "42" :file "n.drg")))
         (hint (drogen:diagnostic-repair-hint (first diags)))
         (edit (first (getf hint :edits))))
    (expect-equal "diagnostic stage" "reader" (drogen:diagnostic-stage (first diags)))
    (expect-equal "diagnostic severity" :error (drogen:diagnostic-severity (first diags)))
    (expect-equal "diagnostic file" "n.drg"
                  (drogen:source-span-file (drogen:diagnostic-span (first diags))))
    (expect-true "diagnostic carries a structured repair hint" (listp hint))
    (expect-equal "repair hint kind" "insert" (getf hint :kind))
    (expect-equal "repair edit appends i32" "i32" (getf edit :replacement))
    (expect-equal "repair edit is an insertion at the end of the literal"
                  2 (drogen:source-span-byte-start (getf edit :span)))
    (expect-equal "repair edit ends where it starts"
                  2 (drogen:source-span-byte-end (getf edit :span)))))

(defun test-bare-float-repair-hint ()
  (let* ((diags (nth-value 1 (drogen:read-source "3.5" :file "n.drg")))
         (edit (first (getf (drogen:diagnostic-repair-hint (first diags)) :edits))))
    (expect-equal "a bare float appends f64" "f64" (getf edit :replacement)))
  (let* ((diags (nth-value 1 (drogen:read-source "99999999999" :file "n.drg")))
         (edit (first (getf (drogen:diagnostic-repair-hint (first diags)) :edits))))
    (expect-equal "a bare literal past the i32 range appends i64"
                  "i64" (getf edit :replacement))))

(defun run-reader-printer-tests ()
  (let ((*check-count* 0))
    (test-symbols-and-keywords)
    (test-literal-forms)
    (test-number-forms)
    (test-string-forms)
    (test-byte-forms)
    (test-nesting-and-comments)
    (test-dotted-symbols)
    (test-invalid-dotted-symbols)
    (test-spans)
    (test-round-trip)
    (test-error-diagnostics)
    (test-bare-float-repair-hint)
    *check-count*))
