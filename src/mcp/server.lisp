;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Minimal Model Context Protocol tool server for Drogen (#103).
;;;
;;; The server speaks newline delimited JSON-RPC 2.0 over a pair of character streams,
;;; so it works both over stdio and in process: mcp-handle-line answers one request line
;;; and mcp-serve loops over an input stream writing every response line to an output
;;; stream. Nothing here depends on hash iteration order, time, locale, or the host file
;;; system, and everything is pure ANSI Common Lisp with no external dependency.
;;;
;;; The JSON value tree is the one of src/diagnostics-format.lisp, so there is exactly one
;;; place that escapes JSON strings:
;;;
;;;   (:object (key . value) ...)   an object, members in the given order
;;;   (:array value ...)            an array
;;;   a string, an integer          a string, a number
;;;   :true, :false, :null          the three literals
;;;
;;; The compact writer below is the single line form the protocol requires, while the
;;; diagnostics serializers keep their two space indentation.

;;; -------------------------------------------------------------------------------------
;;; Value tree access
;;; -------------------------------------------------------------------------------------

(defun mcp-object-p (node)
  "True when NODE is a JSON object node."
  (and (consp node) (eq (car node) :object)))

(defun mcp-object-get (node key)
  "The value of member KEY in the object NODE, or NIL when it is absent."
  (when (mcp-object-p node)
    (let ((pair (assoc key (cdr node) :test #'string=)))
      (when pair (cdr pair)))))

(defun mcp-object-has-p (node key)
  "True when the object NODE has a member called KEY, even with a null value."
  (and (mcp-object-p node)
       (not (null (assoc key (cdr node) :test #'string=)))))

(defun mcp-json-text (node)
  "NODE written as one compact JSON line, without a trailing newline."
  (with-output-to-string (out)
    (mcp-write-json node out)))

;;; -------------------------------------------------------------------------------------
;;; Compact JSON writer
;;; -------------------------------------------------------------------------------------

(defun mcp-write-json (node stream)
  "Write NODE as compact JSON on one line to STREAM."
  (cond
    ((eq node :null) (write-string "null" stream))
    ((eq node :true) (write-string "true" stream))
    ((eq node :false) (write-string "false" stream))
    ((stringp node) (write-string (json-quoted node) stream))
    ((integerp node) (format stream "~D" node))
    ((and (consp node) (eq (car node) :bare))
     (write-string (json-quoted (cdr node)) stream))
    ((and (consp node) (eq (car node) :bool))
     (write-string (if (cdr node) "true" "false") stream))
    ((and (consp node) (eq (car node) :array))
     (write-char #\[ stream)
     (loop for item in (cdr node)
           for firstp = t then nil
           do (unless firstp (write-char #\, stream))
              (mcp-write-json item stream))
     (write-char #\] stream))
    ((and (consp node) (eq (car node) :object))
     (write-char #\{ stream)
     (loop for pair in (cdr node)
           for firstp = t then nil
           do (unless firstp (write-char #\, stream))
              (write-string (json-quoted (car pair)) stream)
              (write-char #\: stream)
              (mcp-write-json (cdr pair) stream))
     (write-char #\} stream))
    (t (write-string (json-quoted (format nil "~A" node)) stream))))

;;; -------------------------------------------------------------------------------------
;;; Cleanroom JSON parser
;;;
;;; A recursive descent parser over one string with a bounded nesting depth of 32. Every
;;; rejection signals an mcp-parse-error, which mcp-handle-line reports as the JSON-RPC
;;; parse error -32700. Object members keep their input order.
;;; -------------------------------------------------------------------------------------

(define-condition mcp-parse-error (error)
  ((message :initarg :message :reader mcp-parse-error-message))
  (:report (lambda (condition stream)
             (write-string (mcp-parse-error-message condition) stream))))

(defparameter *mcp-json-depth-limit* 32
  "The maximum nesting depth the JSON parser accepts.")

(defparameter *mcp-whitespace-characters*
  (list #\Space #\Tab #\Newline #\Return)
  "The characters the JSON grammar allows between tokens.")

(defstruct (mcp-json-reader (:constructor make-mcp-json-reader (text)))
  "The cursor of one JSON parse over TEXT."
  (text "" :type string)
  (position 0 :type fixnum)
  (depth 0 :type fixnum))

(defun mcp-reader-fail (message)
  "Signal a JSON parse error carrying MESSAGE."
  (error 'mcp-parse-error :message message))

(defun mcp-reader-peek (reader)
  "The character at the cursor of READER, or NIL at the end of the text."
  (let ((position (mcp-json-reader-position reader))
        (text (mcp-json-reader-text reader)))
    (when (< position (length text))
      (char text position))))

(defun mcp-reader-advance (reader)
  "Move the cursor of READER one character forward."
  (incf (mcp-json-reader-position reader)))

(defun mcp-reader-skip-whitespace (reader)
  "Move the cursor of READER past every JSON whitespace character."
  (loop while (member (mcp-reader-peek reader) *mcp-whitespace-characters*)
        do (mcp-reader-advance reader)))

(defun mcp-reader-expect (reader character)
  "Consume CHARACTER at the cursor of READER, or signal a parse error."
  (if (eql (mcp-reader-peek reader) character)
      (mcp-reader-advance reader)
      (mcp-reader-fail (format nil "expected ~S" (string character)))))

(defun mcp-parse-literal (reader word value)
  "Consume the literal WORD in READER and return its node VALUE."
  (let ((text (mcp-json-reader-text reader))
        (start (mcp-json-reader-position reader)))
    (unless (and (<= (+ start (length word)) (length text))
                 (string= word text :start2 start :end2 (+ start (length word))))
      (mcp-reader-fail (format nil "expected the literal ~A" word)))
    (incf (mcp-json-reader-position reader) (length word))
    value))

(defun mcp-parse-number (reader)
  "Consume one JSON number in READER and return it as an integer or a double float."
  (let ((text (mcp-json-reader-text reader))
        (start (mcp-json-reader-position reader)))
    (labels ((digits ()
               (let ((count 0))
                 (loop while (and (mcp-reader-peek reader)
                                  (digit-char-p (mcp-reader-peek reader)))
                       do (mcp-reader-advance reader)
                          (incf count))
                 count))
             (negative-p () (when (eql (mcp-reader-peek reader) #\-)
                              (mcp-reader-advance reader)
                              t)))
      (negative-p)
      (unless (> (digits) 0)
        (mcp-reader-fail "a number needs at least one digit"))
      (let ((fractional nil))
        (when (eql (mcp-reader-peek reader) #\.)
          (mcp-reader-advance reader)
          (setf fractional t)
          (unless (> (digits) 0)
            (mcp-reader-fail "a fraction needs at least one digit")))
        (when (member (mcp-reader-peek reader) '(#\e #\E))
          (mcp-reader-advance reader)
          (setf fractional t)
          (when (member (mcp-reader-peek reader) '(#\+ #\-))
            (mcp-reader-advance reader))
          (unless (> (digits) 0)
            (mcp-reader-fail "an exponent needs at least one digit")))
        (let ((token (subseq text start (mcp-json-reader-position reader))))
          (if (not fractional)
              (handler-case (parse-integer token)
                (error () (mcp-reader-fail "malformed number")))
              (let ((*read-eval* nil)
                    (*read-default-float-format* 'double-float))
                (handler-case (read-from-string token)
                  (error () (mcp-reader-fail "malformed number"))))))))))

(defun mcp-parse-hex4 (reader)
  "Consume the four hexadecimal digits of a \\uXXXX escape in READER and return them."
  (let ((value 0))
    (loop repeat 4
          do (let ((digit (and (mcp-reader-peek reader)
                              (digit-char-p (mcp-reader-peek reader) 16))))
               (unless digit
                 (mcp-reader-fail "a \\u escape needs four hexadecimal digits"))
               (mcp-reader-advance reader)
               (setf value (+ (* value 16) digit))))
    value))

(defun mcp-parse-escape (reader)
  "Consume one escape sequence in READER and return the character it denotes."
  (mcp-reader-advance reader)
  (let ((ch (mcp-reader-peek reader)))
    (mcp-reader-advance reader)
    (cond
      ((eql ch #\") #\")
      ((eql ch #\\) #\\)
      ((eql ch #\/) #\/)
      ((eql ch #\b) #\Backspace)
      ((eql ch #\f) #\Page)
      ((eql ch #\n) #\Newline)
      ((eql ch #\r) #\Return)
      ((eql ch #\t) #\Tab)
      ((eql ch #\u)
       (let ((code (mcp-parse-hex4 reader)))
         (cond
           ((<= #xD800 code #xDBFF)
            (unless (eql (mcp-reader-peek reader) #\\)
              (mcp-reader-fail "a high surrogate must be followed by a low surrogate"))
            (mcp-reader-advance reader)
            (unless (eql (mcp-reader-peek reader) #\u)
              (mcp-reader-fail "a high surrogate must be followed by a low surrogate"))
            (mcp-reader-advance reader)
            (let ((low (mcp-parse-hex4 reader)))
              (unless (<= #xDC00 low #xDFFF)
                (mcp-reader-fail "a high surrogate must be followed by a low surrogate"))
              (code-char (+ #x10000
                            (ash (- code #xD800) 10)
                            (- low #xDC00)))))
           ((<= #xDC00 code #xDFFF)
            (mcp-reader-fail "a low surrogate must be preceded by a high surrogate"))
           (t (code-char code)))))
      ((null ch) (mcp-reader-fail "unterminated escape sequence"))
      (t (mcp-reader-fail (format nil "unknown escape sequence \\~A" ch))))))

(defun mcp-parse-string (reader)
  "Consume one JSON string in READER and return its text."
  (mcp-reader-expect reader #\")
  (with-output-to-string (out)
    (loop
      (let ((ch (mcp-reader-peek reader)))
        (cond
          ((null ch) (mcp-reader-fail "unterminated string"))
          ((eql ch #\") (mcp-reader-advance reader) (return))
          ((eql ch #\\)
           (write-char (mcp-parse-escape reader) out))
          ((< (char-code ch) #x20)
           (mcp-reader-fail "a raw control character is not allowed in a string"))
          (t (write-char ch out) (mcp-reader-advance reader)))))))

(defun mcp-parse-object (reader)
  "Consume one JSON object in READER and return it as an object node."
  (when (>= (mcp-json-reader-depth reader) *mcp-json-depth-limit*)
    (mcp-reader-fail "nesting too deep"))
  (incf (mcp-json-reader-depth reader))
  (mcp-reader-expect reader #\{)
  (mcp-reader-skip-whitespace reader)
  (let ((pairs '()))
    (if (eql (mcp-reader-peek reader) #\})
        (mcp-reader-advance reader)
        (loop
          (mcp-reader-skip-whitespace reader)
          (unless (eql (mcp-reader-peek reader) #\")
            (mcp-reader-fail "an object member needs a string name"))
          (let ((key (mcp-parse-string reader)))
            (mcp-reader-skip-whitespace reader)
            (mcp-reader-expect reader #\:)
            (push (cons key (mcp-parse-value reader)) pairs))
          (mcp-reader-skip-whitespace reader)
          (let ((next (mcp-reader-peek reader)))
            (cond
              ((eql next #\,) (mcp-reader-advance reader))
              ((eql next #\}) (mcp-reader-advance reader) (return))
              (t (mcp-reader-fail "expected a comma or a closing brace"))))))
    (decf (mcp-json-reader-depth reader))
    (cons :object (nreverse pairs))))

(defun mcp-parse-array (reader)
  "Consume one JSON array in READER and return it as an array node."
  (when (>= (mcp-json-reader-depth reader) *mcp-json-depth-limit*)
    (mcp-reader-fail "nesting too deep"))
  (incf (mcp-json-reader-depth reader))
  (mcp-reader-expect reader #\[)
  (mcp-reader-skip-whitespace reader)
  (let ((items '()))
    (if (eql (mcp-reader-peek reader) #\])
        (mcp-reader-advance reader)
        (loop
          (push (mcp-parse-value reader) items)
          (mcp-reader-skip-whitespace reader)
          (let ((next (mcp-reader-peek reader)))
            (cond
              ((eql next #\,) (mcp-reader-advance reader))
              ((eql next #\]) (mcp-reader-advance reader) (return))
              (t (mcp-reader-fail "expected a comma or a closing bracket"))))))
    (decf (mcp-json-reader-depth reader))
    (cons :array (nreverse items))))

(defun mcp-parse-value (reader)
  "Consume one JSON value in READER and return its node."
  (mcp-reader-skip-whitespace reader)
  (let ((ch (mcp-reader-peek reader)))
    (cond
      ((null ch) (mcp-reader-fail "unexpected end of input"))
      ((eql ch #\{) (mcp-parse-object reader))
      ((eql ch #\[) (mcp-parse-array reader))
      ((eql ch #\") (mcp-parse-string reader))
      ((or (eql ch #\-) (digit-char-p ch)) (mcp-parse-number reader))
      ((eql ch #\t) (mcp-parse-literal reader "true" :true))
      ((eql ch #\f) (mcp-parse-literal reader "false" :false))
      ((eql ch #\n) (mcp-parse-literal reader "null" :null))
      (t (mcp-reader-fail (format nil "unexpected character ~S" ch))))))

(defun mcp-parse-json (text)
  "Parse TEXT as exactly one JSON value and return its node.
Signals an mcp-parse-error when TEXT is malformed or holds trailing text."
  (let ((reader (make-mcp-json-reader text)))
    (let ((value (mcp-parse-value reader)))
      (mcp-reader-skip-whitespace reader)
      (when (mcp-reader-peek reader)
        (mcp-reader-fail "unexpected text after the value"))
      value)))

;;; -------------------------------------------------------------------------------------
;;; Tool schemas
;;;
;;; Every tool takes one JSON object of named arguments. The list is sorted by name, so
;;; two tools/list answers are byte identical.
;;; -------------------------------------------------------------------------------------

(defun mcp-schema-string (description)
  "The JSON Schema node of one string property."
  (json-object (cons "type" "string") (cons "description" description)))

(defun mcp-schema-boolean (description)
  "The JSON Schema node of one boolean property."
  (json-object (cons "type" "boolean") (cons "description" description)))

(defun mcp-schema-enum (values description)
  "The JSON Schema node of one string property restricted to the closed set VALUES."
  (json-object (cons "type" "string")
               (cons "enum" (cons :array values))
               (cons "description" description)))

(defun mcp-schema-object (properties required)
  "The JSON Schema node of the argument object of one tool."
  (json-object (cons "type" "object")
               (cons "properties" (cons :object properties))
               (cons "required" (cons :array required))))

(defun mcp-tool-definition (name description schema)
  "The MCP tool record for the tool NAME with DESCRIPTION and input SCHEMA."
  (json-object (cons "name" name)
               (cons "description" description)
               (cons "inputSchema" schema)))

(defun mcp-tool-definitions ()
  "The seven MCP tools in deterministic ascending name order."
  (let ((source-tools
          (list (cons "path" (mcp-schema-string "Path of a Drogen source file."))
                (cons "source" (mcp-schema-string "Drogen source text, used when path is absent.")))))
    (stable-sort
     (list
      (mcp-tool-definition
       "drogen_build"
       "Compile one Drogen unit to wasm, wat, or c and write the artifact to out."
       (mcp-schema-object
        (list (cons "path" (mcp-schema-string "Path of a Drogen source file."))
              (cons "target" (mcp-schema-enum '("wasm" "wat" "c") "Backend to emit."))
              (cons "out" (mcp-schema-string "Path of the emitted artifact.")))
        '("path" "target" "out")))
      (mcp-tool-definition
       "drogen_check"
       "Validate one Drogen unit and return its JSON diagnostic envelope."
       (mcp-schema-object source-tools '()))
      (mcp-tool-definition
       "drogen_expand"
       "Expand the macros of one Drogen unit and return the canonical program."
       (mcp-schema-object
        (append source-tools
                (list (cons "trace" (mcp-schema-boolean
                                     "Also return the JSON expansion trace."))))
        '()))
      (mcp-tool-definition
       "drogen_format"
       "Return the canonical surface form of one Drogen unit."
       (mcp-schema-object source-tools '()))
      (mcp-tool-definition
       "drogen_pkg_verify"
       "Verify a package root against its manifest and lockfile."
       (mcp-schema-object
        (list (cons "dir" (mcp-schema-string "Package root directory, default \".\".")))
        '()))
      (mcp-tool-definition
       "drogen_query"
       "Return the content addressed metadata record of one Drogen unit."
       (mcp-schema-object source-tools '()))
      (mcp-tool-definition
       "drogen_version"
       "Return the Drogen compiler version."
       (mcp-schema-object '() '())))
     #'string<
     :key (lambda (node) (or (mcp-object-get node "name") "")))))

;;; -------------------------------------------------------------------------------------
;;; Tool arguments
;;; -------------------------------------------------------------------------------------

(defparameter *mcp-source-label*
  "<mcp>"
  "The file label the source based tools report inside their diagnostic spans.")

(defun mcp-argument-string (arguments key)
  "The string value of member KEY of the arguments object ARGUMENTS, or NIL."
  (let ((value (mcp-object-get arguments key)))
    (when (stringp value) value)))

(defun mcp-argument-error (message)
  "The (values text is-error) pair of a rejected tool invocation."
  (values message t))

(defun mcp-source-argument (arguments)
  "The kind and value of the source named by ARGUMENTS: :path, :source, or :missing."
  (let ((path (mcp-argument-string arguments "path"))
        (source (mcp-object-get arguments "source")))
    (cond
      ((and path (> (length path) 0)) (values :path path))
      ((stringp source) (values :source source))
      (t (values :missing nil)))))

;;; -------------------------------------------------------------------------------------
;;; Captured command line runs
;;; -------------------------------------------------------------------------------------

(defun mcp-join-text (out err)
  "The tool text of the captured streams OUT and ERR."
  (cond
    ((string= err "") out)
    ((string= out "") err)
    (t (concatenate 'string out err))))

(defun mcp-capture (function)
  "Call FUNCTION with two fresh string output streams and return (values text is-error)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (funcall function out err)))
      (values (mcp-join-text (get-output-stream-string out)
                             (get-output-stream-string err))
              (not (eql code 0))))))

(defun mcp-capture-cli (args)
  "Run the command line driver on ARGS with captured streams."
  (mcp-capture (lambda (out err) (cli-run args :out out :err err))))

;;; -------------------------------------------------------------------------------------
;;; Source text variants of the stream commands
;;;
;;; The path form of every tool runs the driver on the file, while the source form
;;; reuses the same stage functions with the fixed label *mcp-source-label* so that the
;;; answer never carries a machine dependent temporary path.
;;; -------------------------------------------------------------------------------------

(defun mcp-check-source (source out err)
  "Validate SOURCE, write its diagnostic envelope to OUT, and return the exit code."
  (declare (ignore err))
  (multiple-value-bind (surface-p ir lower-diagnostics)
      (cli-lower-surface source *mcp-source-label*)
    (cond
      ((not surface-p)
       (multiple-value-bind (ok diagnostics)
           (check-ir-source source :file *mcp-source-label*)
         (cli-emit-diagnostics diagnostics out "json")
         (if ok 0 1)))
      (lower-diagnostics
       (cli-emit-diagnostics lower-diagnostics out "json")
       1)
      (t
       (multiple-value-bind (ok diagnostics) (check-ir-module ir)
         (cli-emit-diagnostics diagnostics out "json")
         (if ok 0 1))))))

(defun mcp-format-source (source out err)
  "Write the canonical surface form of SOURCE to OUT and return the exit code."
  (multiple-value-bind (nodes diagnostics)
      (read-source source :file *mcp-source-label*)
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err "json") 1)
        (progn (write-string (print-program nodes) out) 0))))

(defun mcp-expand-source (source trace-p out err)
  "Expand the macros of SOURCE into OUT, with the JSON trace first when TRACE-P."
  (multiple-value-bind (nodes trace diagnostics)
      (expand-source source :file *mcp-source-label*)
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err "json") 1)
        (progn (when trace-p
                 (cli-write-trace trace nodes '() "json" out))
               (write-string (print-program nodes) out)
               0))))

(defun mcp-query-source (source out err)
  "Write the JSON metadata record of SOURCE to OUT and return the exit code."
  (multiple-value-bind (text diagnostics)
      (query-source source :file *mcp-source-label* :format "json")
    (if diagnostics
        (progn (cli-emit-diagnostics diagnostics err "json") 1)
        (progn (write-string text out) 0))))

;;; -------------------------------------------------------------------------------------
;;; Tools
;;; -------------------------------------------------------------------------------------

(defun mcp-tool-check (arguments)
  "Run the drogen_check tool."
  (multiple-value-bind (kind value) (mcp-source-argument arguments)
    (case kind
      (:path (mcp-capture-cli (list "check" value)))
      (:source (mcp-capture (lambda (out err) (mcp-check-source value out err))))
      (t (mcp-argument-error "drogen_check needs a path or a source argument")))))

(defun mcp-tool-format (arguments)
  "Run the drogen_format tool."
  (multiple-value-bind (kind value) (mcp-source-argument arguments)
    (case kind
      (:path (mcp-capture-cli (list "format" value)))
      (:source (mcp-capture (lambda (out err) (mcp-format-source value out err))))
      (t (mcp-argument-error "drogen_format needs a path or a source argument")))))

(defun mcp-tool-expand (arguments)
  "Run the drogen_expand tool."
  (let ((trace-p (eq (mcp-object-get arguments "trace") :true)))
    (multiple-value-bind (kind value) (mcp-source-argument arguments)
      (case kind
        (:path
         (mcp-capture-cli (append (list "expand" value)
                                  (if trace-p '("--trace" "--trace-format" "json") '()))))
        (:source
         (mcp-capture (lambda (out err) (mcp-expand-source value trace-p out err))))
        (t (mcp-argument-error "drogen_expand needs a path or a source argument"))))))

(defun mcp-tool-query (arguments)
  "Run the drogen_query tool."
  (multiple-value-bind (kind value) (mcp-source-argument arguments)
    (case kind
      (:path (mcp-capture-cli (list "query" value "--format" "json")))
      (:source (mcp-capture (lambda (out err) (mcp-query-source value out err))))
      (t (mcp-argument-error "drogen_query needs a path or a source argument")))))

(defun mcp-tool-build (arguments)
  "Run the drogen_build tool."
  (let ((path (mcp-argument-string arguments "path"))
        (target (mcp-argument-string arguments "target"))
        (out (mcp-argument-string arguments "out")))
    (cond
      ((or (null path) (string= path ""))
       (mcp-argument-error "drogen_build needs a path argument"))
      ((not (member target '("wasm" "wat" "c") :test #'string=))
       (mcp-argument-error "drogen_build target must be wasm, wat, or c"))
      ((or (null out) (string= out ""))
       (mcp-argument-error "drogen_build needs an out argument"))
      (t (mcp-capture-cli (list "build" path "--target" target "-o" out))))))

(defun mcp-tool-pkg-verify (arguments)
  "Run the drogen_pkg_verify tool."
  (let ((directory (mcp-argument-string arguments "dir")))
    (mcp-capture-cli (list "pkg" "verify"
                           (if (and directory (> (length directory) 0))
                               directory
                               ".")))))

(defun mcp-tool-call (name arguments)
  "Run the MCP tool NAME on the arguments object ARGUMENTS.
Returns (values text is-error), and :unknown as a third value when NAME is no tool."
  (cond
    ((string= name "drogen_version") (mcp-capture-cli '("version")))
    ((string= name "drogen_check") (mcp-tool-check arguments))
    ((string= name "drogen_format") (mcp-tool-format arguments))
    ((string= name "drogen_expand") (mcp-tool-expand arguments))
    ((string= name "drogen_query") (mcp-tool-query arguments))
    ((string= name "drogen_build") (mcp-tool-build arguments))
    ((string= name "drogen_pkg_verify") (mcp-tool-pkg-verify arguments))
    (t (values nil nil :unknown))))

;;; -------------------------------------------------------------------------------------
;;; JSON-RPC 2.0 request handling
;;; -------------------------------------------------------------------------------------

(defun mcp-response (id result)
  "The JSON-RPC 2.0 result response for the request ID carrying RESULT."
  (json-object (cons "jsonrpc" "2.0") (cons "id" id) (cons "result" result)))

(defun mcp-error-response (id code message)
  "The JSON-RPC 2.0 error response for the request ID carrying CODE and MESSAGE."
  (json-object (cons "jsonrpc" "2.0")
               (cons "id" id)
               (cons "error" (json-object (cons "code" code) (cons "message" message)))))

(defun mcp-initialize-result ()
  "The initialize result naming the protocol version this server speaks."
  (json-object (cons "protocolVersion" "2024-11-05")
               (cons "serverInfo"
                     (json-object (cons "name" "drogen")
                                  (cons "version" (version))))
               (cons "capabilities" (json-object (cons "tools" (json-object))))))

(defun mcp-tool-result (text is-error)
  "The tools/call result node carrying the tool TEXT and the IS-ERROR flag."
  (json-object
   (cons "content" (cons :array (list (json-object (cons "type" "text")
                                                    (cons "text" text)))))
   (cons "isError" (if is-error :true :false))))

(defun mcp-tools-call-response (id params)
  "The JSON-RPC response of one tools/call request with ID and PARAMS."
  (let ((name (mcp-object-get params "name"))
        (arguments (mcp-object-get params "arguments")))
    (cond
      ((not (stringp name))
       (mcp-error-response id -32602 "Invalid params: tools/call needs a tool name"))
      ((and (mcp-object-has-p params "arguments")
            (not (null arguments))
            (not (mcp-object-p arguments)))
       (mcp-error-response id -32602 "Invalid params: arguments must be an object"))
      (t
       (multiple-value-bind (text is-error unknown)
           (mcp-tool-call name arguments)
         (if (eq unknown :unknown)
             (mcp-error-response id -32602
                                 (concatenate 'string "Invalid params: unknown tool " name))
             (mcp-response id (mcp-tool-result text is-error))))))))

(defun mcp-handle-request (request)
  "Handle one parsed JSON-RPC REQUEST node and return its response node.
Returns NIL when REQUEST is a notification, which must never be answered."
  (let ((method (mcp-object-get request "method"))
        (id (mcp-object-get request "id"))
        (has-id (mcp-object-has-p request "id")))
    (cond
      ((not (stringp method))
       (mcp-error-response (if has-id id :null) -32600 "Invalid Request: missing method"))
      ((not has-id) nil)
      ((string= method "initialize") (mcp-response id (mcp-initialize-result)))
      ((string= method "ping") (mcp-response id (json-object)))
      ((string= method "tools/list")
       (mcp-response id (json-object (cons "tools" (cons :array (mcp-tool-definitions))))))
      ((string= method "tools/call")
       (mcp-tools-call-response id (mcp-object-get request "params")))
      (t (mcp-error-response id -32601
                             (concatenate 'string "Method not found: " method))))))

(defun mcp-handle-line (line)
  "Handle one newline delimited JSON-RPC message LINE and return the response text.
Returns NIL when the message is a notification, so nothing must be written for it."
  (let ((request (handler-case (mcp-parse-json line)
                   (mcp-parse-error (condition)
                     (return-from mcp-handle-line
                       (mcp-json-text
                        (mcp-error-response
                         :null -32700
                         (concatenate 'string "Parse error: "
                                      (mcp-parse-error-message condition)))))))))
    (let ((response (mcp-handle-request request)))
      (when response (mcp-json-text response)))))

;;; -------------------------------------------------------------------------------------
;;; Server loop
;;; -------------------------------------------------------------------------------------

(defun mcp-blank-line-p (line)
  "True when LINE holds nothing but whitespace."
  (every (lambda (character)
           (member character *mcp-whitespace-characters*))
         line))

(defun mcp-serve (&optional (input *standard-input*) (output *standard-output*))
  "Serve newline delimited JSON-RPC 2.0 requests from INPUT and write responses to OUTPUT.
Every response is one line followed by a newline and is flushed immediately, so a client
can pipeline requests. Blank lines are ignored and the loop ends at end of file."
  (loop for line = (read-line input nil nil)
        while line
        do (let ((response (if (mcp-blank-line-p line)
                               nil
                               (mcp-handle-line line))))
             (when response
               (write-string response output)
               (terpri output)
               (finish-output output)))
        finally (finish-output output))
  nil)
