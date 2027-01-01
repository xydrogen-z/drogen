;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Canonical serialization of structured diagnostics (#23).
;;;
;;; docs/DIAGNOSTICS.md defines two canonical encodings of the same logical record: the
;;; JSON envelope of section 2 and its bijective S-expression mirror of section 3. Both
;;; encoders sort their input by (file, byte-start, byte-end, code) before writing, so
;;; two runs over identical input produce byte-identical output. Nothing here depends on
;;; hash iteration order, locale, time, or the host file system, and everything is pure
;;; ANSI Common Lisp.

;;; -------------------------------------------------------------------------------------
;;; Strings and names
;;; -------------------------------------------------------------------------------------

(defparameter *hex-digit-characters* "0123456789abcdef")

(defun json-hex-byte (value)
  "The two lower case hexadecimal digits of VALUE, which must be below #x100."
  (let ((digits *hex-digit-characters*))
    (concatenate 'string
                 (string (char digits (ash value -4)))
                 (string (char digits (logand value #x0f))))))

(defun json-escape-string (s)
  "The escaped body of the JSON string for S, without the surrounding double quotes.
Backslash, double quote, newline, carriage return, and tab use their short escapes.
Every other control character below #x20 becomes \\u00XX. Non-ASCII characters are
returned literally, so the caller writes them out as UTF-8."
  (with-output-to-string (out)
    (loop for ch across (string s)
          for code = (char-code ch)
          do (cond ((char= ch #\\) (write-string "\\\\" out))
                   ((char= ch #\") (write-string "\\\"" out))
                   ((char= ch #\Newline) (write-string "\\n" out))
                   ((char= ch #\Return) (write-string "\\r" out))
                   ((char= ch #\Tab) (write-string "\\t" out))
                   ((< code #x20)
                    (write-string "\\u00" out)
                    (write-string (json-hex-byte code) out))
                   (t (write-char ch out))))))

(defun json-quoted (s)
  "The JSON string literal for S, including the surrounding double quotes."
  (concatenate 'string "\"" (json-escape-string s) "\""))

(defun diagnostic-name-string (value default)
  "A name string for VALUE, which may be a keyword, a symbol, or a string.
DEFAULT is returned when VALUE is nil."
  (cond ((null value) default)
        ((stringp value) value)
        ((symbolp value) (string-downcase (symbol-name value)))
        (t (string-downcase (format nil "~A" value)))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic ordering
;;; -------------------------------------------------------------------------------------

(defun diagnostic-sort-key (diag)
  "The (file, byte-start, byte-end, code) sort key of one diagnostic."
  (let ((span (diagnostic-span diag)))
    (list (if span (or (source-span-file span) "") "")
          (if span (or (source-span-byte-start span) 0) 0)
          (if span (or (source-span-byte-end span) 0) 0)
          (or (diagnostic-code diag) ""))))

(defun diagnostic-key-less-p (a b)
  "True when the sort key of diagnostic A precedes the sort key of diagnostic B."
  (let ((ka (diagnostic-sort-key a))
        (kb (diagnostic-sort-key b)))
    (or (string< (first ka) (first kb))
        (and (string= (first ka) (first kb))
             (or (< (second ka) (second kb))
                 (and (= (second ka) (second kb))
                      (or (< (third ka) (third kb))
                          (and (= (third ka) (third kb))
                               (string< (fourth ka) (fourth kb))))))))))

(defun sort-diagnostics (diagnostics)
  "A fresh list of DIAGNOSTICS sorted by (file, byte-start, byte-end, code).
Comparison is byte-wise ascending on file and code and numeric ascending on the byte
offsets. The sort is stable, so diagnostics with equal keys keep their input order."
  (stable-sort (copy-list diagnostics) #'diagnostic-key-less-p))

(defun diagnostics-status (diagnostics status)
  "The envelope status: the caller STATUS when one is given, else ok or error.
The default is error when DIAGNOSTICS holds a record of severity error."
  (cond (status (diagnostic-name-string status "error"))
        ((some (lambda (diag)
                 (string= "error"
                          (diagnostic-name-string (diagnostic-severity diag) "error")))
               diagnostics)
         "error")
        (t "ok")))

;;; -------------------------------------------------------------------------------------
;;; Shared value tree
;;;
;;; One intermediate tree serves both encoders so that the JSON document and the
;;; S-expression document can never drift apart. Nodes are:
;;;
;;;   (:object (key . value) ...)   a JSON object, members in canonical order
;;;   (:array value ...)            a JSON array
;;;   (:bare . name)                a string in JSON, a bare symbol in S-expressions
;;;   (:bool . t) or (:bool)        the JSON boolean true or false
;;;   a string                      a JSON string
;;;   an integer                    a JSON number
;;;   :null                         JSON null, the symbol nil in S-expressions
;;; -------------------------------------------------------------------------------------

(defun json-object (&rest pairs)
  "An object node built from alternating member keys and values."
  (cons :object pairs))

(defun json-bare (name)
  "A node that is a string in JSON and a bare symbol in S-expressions."
  (cons :bare name))

(defun json-boolean (value)
  "A node that is the JSON boolean of VALUE: true when VALUE is true, false otherwise."
  (cons :bool (and value t)))

(defun span-node (span)
  "The object node for one source span, or :null when SPAN is nil."
  (if (null span)
      :null
      (json-object (cons "file" (or (source-span-file span) ""))
                   (cons "byte_start" (or (source-span-byte-start span) 0))
                   (cons "byte_end" (or (source-span-byte-end span) 0))
                   (cons "line_start" (or (source-span-line-start span) 1))
                   (cons "col_start" (or (source-span-col-start span) 1))
                   (cons "line_end" (or (source-span-line-end span) 1))
                   (cons "col_end" (or (source-span-col-end span) 1)))))

(defun detail-node (value)
  "The node for an expected or found detail: a string, an array of strings, or :null.
The diagnostic record holds both an absent detail and an empty detail list as nil, so an
empty list is encoded as null and an empty S-expression detail list as nil."
  (cond ((null value) :null)
        ((stringp value) value)
        ((listp value)
         (cons :array (mapcar (lambda (item)
                                (if (stringp item) item (format nil "~A" item)))
                              value)))
        (t (format nil "~A" value))))

(defun repair-hint-parts (hint)
  "Kind, summary, and mechanical edit list for a repair hint.
A hint that is a plain string, as produced by the current checker and backend, carries
no kind and no edits. It becomes a rewrite hint: a suggested change whose summary is
the text and which has no mechanical edits."
  (cond ((stringp hint) (values "rewrite" hint nil))
        ((listp hint) (values (diagnostic-name-string (getf hint :kind) "none")
                              (or (getf hint :summary) "")
                              (getf hint :edits)))
        (t (values "none" "" nil))))

(defun edit-node (edit)
  "The object node for one repair edit, which is a plist with :span and :replacement."
  (json-object (cons "span" (span-node (getf edit :span)))
               (cons "replacement" (or (getf edit :replacement) ""))))

(defun repair-hint-node (hint)
  "The object node for a repair hint, or :null when HINT is nil."
  (if (null hint)
      :null
      (multiple-value-bind (kind summary edits) (repair-hint-parts hint)
        (json-object (cons "kind" (json-bare (or kind "none")))
                     (cons "summary" summary)
                     (cons "edits" (cons :array (mapcar #'edit-node edits)))))))

(defun diagnostic-node (diag)
  "The object node for one diagnostic, with members in the canonical order."
  (json-object
   (cons "severity" (json-bare (diagnostic-name-string (diagnostic-severity diag) "error")))
   (cons "code" (or (diagnostic-code diag) ""))
   (cons "stage" (json-bare (diagnostic-name-string (diagnostic-stage diag) "reader")))
   (cons "span" (span-node (diagnostic-span diag)))
   (cons "expected" (detail-node (diagnostic-expected diag)))
   (cons "found" (detail-node (diagnostic-found diag)))
   (cons "message" (or (diagnostic-message diag) ""))
   (cons "context" (json-object))
   (cons "repair_hint" (repair-hint-node (diagnostic-repair-hint diag)))))

(defun diagnostics-node (diagnostics status)
  "The envelope node for DIAGNOSTICS, which is sorted before it is wrapped."
  (let ((sorted (sort-diagnostics diagnostics)))
    (json-object (cons "schema_version" "0.1")
                 (cons "status" (json-bare (diagnostics-status sorted status)))
                 (cons "diagnostics" (cons :array (mapcar #'diagnostic-node sorted))))))

;;; -------------------------------------------------------------------------------------
;;; JSON encoding, docs/DIAGNOSTICS.md section 2
;;; -------------------------------------------------------------------------------------

(defun write-spaces (stream count)
  (loop repeat count do (write-char #\Space stream)))

(defun write-json-value (value indent stream)
  "Write VALUE as canonical JSON at INDENT nesting levels, two spaces per level."
  (cond ((eq value :null) (write-string "null" stream))
        ((stringp value) (write-string (json-quoted value) stream))
        ((integerp value) (format stream "~D" value))
        ((and (consp value) (eq (car value) :bare))
         (write-string (json-quoted (cdr value)) stream))
        ((and (consp value) (eq (car value) :bool))
         (write-string (if (cdr value) "true" "false") stream))
        ((and (consp value) (eq (car value) :array))
         (let ((items (cdr value)))
           (if (null items)
               (write-string "[]" stream)
               (progn
                 (write-char #\[ stream)
                 (loop for item in items
                       for firstp = t then nil
                       do (unless firstp (write-char #\, stream))
                          (terpri stream)
                          (write-spaces stream (* 2 (1+ indent)))
                          (write-json-value item (1+ indent) stream))
                 (terpri stream)
                 (write-spaces stream (* 2 indent))
                 (write-char #\] stream)))))
        ((and (consp value) (eq (car value) :object))
         (let ((pairs (cdr value)))
           (if (null pairs)
               (write-string "{}" stream)
               (progn
                 (write-char #\{ stream)
                 (loop for pair in pairs
                       for firstp = t then nil
                       do (unless firstp (write-char #\, stream))
                          (terpri stream)
                          (write-spaces stream (* 2 (1+ indent)))
                          (write-string (json-quoted (car pair)) stream)
                          (write-string ": " stream)
                          (write-json-value (cdr pair) (1+ indent) stream))
                 (terpri stream)
                 (write-spaces stream (* 2 indent))
                 (write-char #\} stream)))))
        (t (write-string (json-quoted (format nil "~A" value)) stream))))

(defun format-diagnostics-json (diagnostics &key (status nil))
  "Serialize DIAGNOSTICS as the canonical v0.1 JSON envelope of docs/DIAGNOSTICS.md.
The result is a string with two space indentation, \\n line endings, and one trailing
newline. STATUS overrides the computed envelope status, which is error when any record
has severity error and ok otherwise. The input order never affects the output."
  (with-output-to-string (out)
    (write-json-value (diagnostics-node diagnostics status) 0 out)
    (terpri out)))

;;; -------------------------------------------------------------------------------------
;;; S-expression encoding, docs/DIAGNOSTICS.md section 3
;;;
;;; The S-expression is the nameless mirror of the JSON document: member order is
;;; identical, strings use the same escapes, null is the symbol nil, and the closed set
;;; enumerations severity, stage, status, and repair-hint kind are bare symbols.
;;; -------------------------------------------------------------------------------------

(defun write-sexp-string (s stream)
  (write-string (json-quoted (or s "")) stream))

(defun write-sexp-detail (value stream)
  "Write an expected or found detail: nil, a string, or a list of strings."
  (cond ((null value) (write-string "nil" stream))
        ((stringp value) (write-sexp-string value stream))
        ((listp value)
         (write-char #\( stream)
         (loop for item in value
               for firstp = t then nil
               do (unless firstp (write-char #\Space stream))
                  (write-sexp-string (if (stringp item) item (format nil "~A" item))
                                     stream))
         (write-char #\) stream))
        (t (write-sexp-string (format nil "~A" value) stream))))

(defun write-sexp-span (span column stream)
  "Write a span form whose opening paren sits at COLUMN.
Members after the first align under the first member, exactly as in the worked
examples of docs/DIAGNOSTICS.md. A missing span is written as (span nil)."
  (if (null span)
      (write-string "(span nil)" stream)
      (progn
        (write-string "(span " stream)
        (write-string "(file " stream)
        (write-sexp-string (or (source-span-file span) "") stream)
        (write-char #\) stream)
        (dolist (pair (list (cons "byte-start" (or (source-span-byte-start span) 0))
                            (cons "byte-end" (or (source-span-byte-end span) 0))
                            (cons "line-start" (or (source-span-line-start span) 1))
                            (cons "col-start" (or (source-span-col-start span) 1))
                            (cons "line-end" (or (source-span-line-end span) 1))
                            (cons "col-end" (or (source-span-col-end span) 1))))
          (terpri stream)
          (write-spaces stream (+ column 6))
          (format stream "(~A ~D)" (car pair) (cdr pair)))
        (write-char #\) stream))))

(defun write-sexp-repair-hint (hint column stream)
  "Write a repair-hint form whose opening paren sits at COLUMN.
Its members sit one per line at COLUMN + 2, and each edit element at COLUMN + 4.
A missing hint is written as (repair-hint nil)."
  (if (null hint)
      (write-string "(repair-hint nil)" stream)
      (multiple-value-bind (kind summary edits) (repair-hint-parts hint)
        (write-string "(repair-hint" stream)
        (terpri stream)
        (write-spaces stream (+ column 2))
        (format stream "(kind ~A)" (or kind "none"))
        (terpri stream)
        (write-spaces stream (+ column 2))
        (write-string "(summary " stream)
        (write-sexp-string summary stream)
        (write-char #\) stream)
        (terpri stream)
        (write-spaces stream (+ column 2))
        (write-string "(edits" stream)
        (dolist (edit edits)
          (terpri stream)
          (write-spaces stream (+ column 4))
          (write-char #\( stream)
          (write-sexp-span (getf edit :span) (+ column 5) stream)
          (terpri stream)
          (write-spaces stream (+ column 5))
          (write-string "(replacement " stream)
          (write-sexp-string (or (getf edit :replacement) "") stream)
          (write-char #\) stream)
          (write-char #\) stream))
        (write-char #\) stream)
        (write-char #\) stream))))

(defun write-sexp-diagnostic (diag column stream)
  "Write one diagnostic form whose opening paren sits at COLUMN.
Members sit one per line at COLUMN + 2, in the canonical JSON member order."
  (write-string "(diagnostic" stream)
  (flet ((member-start ()
           (terpri stream)
           (write-spaces stream (+ column 2))))
    (member-start)
    (format stream "(severity ~A)"
            (diagnostic-name-string (diagnostic-severity diag) "error"))
    (member-start)
    (write-string "(code " stream)
    (write-sexp-string (or (diagnostic-code diag) "") stream)
    (write-char #\) stream)
    (member-start)
    (format stream "(stage ~A)"
            (diagnostic-name-string (diagnostic-stage diag) "reader"))
    (member-start)
    (write-sexp-span (diagnostic-span diag) (+ column 2) stream)
    (member-start)
    (write-string "(expected " stream)
    (write-sexp-detail (diagnostic-expected diag) stream)
    (write-char #\) stream)
    (member-start)
    (write-string "(found " stream)
    (write-sexp-detail (diagnostic-found diag) stream)
    (write-char #\) stream)
    (member-start)
    (write-string "(message " stream)
    (write-sexp-string (or (diagnostic-message diag) "") stream)
    (write-char #\) stream)
    (member-start)
    (write-string "(context ())" stream)
    (member-start)
    (write-sexp-repair-hint (diagnostic-repair-hint diag) (+ column 2) stream))
  (write-char #\) stream))

(defun format-diagnostics-sexp (diagnostics &key (status nil))
  "Serialize DIAGNOSTICS as the canonical v0.1 S-expression of docs/DIAGNOSTICS.md.
The result is a string with two space indentation and one trailing newline, readable by
the Drogen reader without any reader extension. STATUS and the input order behave
exactly as in format-diagnostics-json."
  (let ((sorted (sort-diagnostics diagnostics)))
    (with-output-to-string (out)
      (write-string "(diagnostics" out)
      (terpri out)
      (write-spaces out 2)
      (write-string "(schema-version \"0.1\")" out)
      (terpri out)
      (write-spaces out 2)
      (format out "(status ~A)" (diagnostics-status sorted status))
      (dolist (diag sorted)
        (terpri out)
        (write-spaces out 2)
        (write-sexp-diagnostic diag 2 out))
      (write-char #\) out)
      (terpri out))))
