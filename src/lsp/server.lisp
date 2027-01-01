;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Minimal Language Server Protocol server for Drogen (#195).
;;;
;;; This is the protocol shell of docs/LSP.md: Content-Length framed JSON-RPC 2.0 over a
;;; pair of character streams, the initialize, initialized, shutdown, and exit lifecycle,
;;; one in-memory overlay per open document, publishDiagnostics, formatting, code actions
;;; built from the structured repair hints of the compiler, and the read only hover,
;;; definition, and document symbol requests of stage 2.
;;;
;;; The JSON value tree, parser, and compact writer are the ones of src/mcp/server.lisp,
;;; and the diagnostics, repair hints, linter, and canonical printer are the ones of the
;;; compiler modules, so nothing here reimplements a compiler stage or a JSON encoder.
;;; The server never depends on hash iteration order, time, locale, or the host file
;;; system, and it writes no file.

;;; -------------------------------------------------------------------------------------
;;; Content-Length framing
;;; -------------------------------------------------------------------------------------

(defun lsp-write-frame (output node)
  "Write NODE as one Content-Length framed JSON-RPC message to OUTPUT."
  (let ((body (mcp-json-text node)))
    (format output "Content-Length: ~D~C~C~C~C"
            (fix-utf8-length body) #\Return #\Newline #\Return #\Newline)
    (write-string body output)
    (finish-output output)))

(defun lsp-header-line (input)
  "Read one header line from INPUT without its terminator, or :eof at the end of input."
  (let ((line (read-line input nil :eof)))
    (if (eq line :eof)
        :eof
        (string-right-trim (list #\Return) line))))

(defun lsp-header-value (line)
  "The value of the header member that LINE spells, with surrounding blanks removed."
  (let ((colon (position #\: line)))
    (and colon (string-trim '(#\Space #\Tab) (subseq line (1+ colon))))))

(defun lsp-header-name (line)
  "The lower case header name that LINE spells, or NIL when LINE holds no colon."
  (let ((colon (position #\: line)))
    (and colon (string-downcase (string-trim '(#\Space #\Tab) (subseq line 0 colon))))))

(defun lsp-read-body (input byte-count)
  "Read exactly BYTE-COUNT UTF-8 bytes from INPUT.
Returns (values text complete-p), where complete-p is true when the whole body was read."
  (let ((chunks '())
        (total 0))
    (loop
      (when (= total byte-count)
        (return-from lsp-read-body
          (values (coerce (nreverse chunks) 'string) t)))
      (let ((ch (read-char input nil nil)))
        (when (null ch)
          (return-from lsp-read-body
            (values (coerce (nreverse chunks) 'string) nil)))
        (let ((size (utf8-byte-count ch)))
          (when (> (+ total size) byte-count)
            (return-from lsp-read-body (values "" nil)))
          (incf total size)
          (push ch chunks))))))

(defun lsp-read-frame (input)
  "Read one Content-Length framed message from INPUT.
Returns (values body :ok nil) for a message, (values nil :eof nil) at the end of input,
and (values nil :error message) for a fatal framing error."
  (let ((length nil)
        (saw-header nil))
    (loop
      (let ((line (lsp-header-line input)))
        (cond
          ((eq line :eof)
           (if saw-header
               (return-from lsp-read-frame
                 (values nil :error "end of input inside a header block"))
               (return-from lsp-read-frame (values nil :eof nil))))
          ((string= line "")
           (return))
          (t
           (setf saw-header t)
           (let ((name (lsp-header-name line)))
             (when (and (stringp name) (string= name "content-length"))
               (unless (null length)
                 (return-from lsp-read-frame
                   (values nil :error "duplicate Content-Length header")))
               (let ((value (handler-case
                                (parse-integer (or (lsp-header-value line) ""))
                              (error () nil))))
                 (unless (and value (>= value 0))
                   (return-from lsp-read-frame
                     (values nil :error "invalid Content-Length header")))
                 (setf length value))))))))
    (when (null length)
      (return-from lsp-read-frame
        (values nil :error "missing Content-Length header")))
    (multiple-value-bind (body complete-p) (lsp-read-body input length)
      (if complete-p
          (values body :ok nil)
          (values nil :error "the body is shorter than Content-Length")))))

;;; -------------------------------------------------------------------------------------
;;; Server state and document overlays
;;; -------------------------------------------------------------------------------------

(defstruct (lsp-document (:constructor make-lsp-document (&key uri text version starts)))
  "One open document overlay: its URI, its authoritative text, its version, and its lines."
  (uri "" :type string)
  (text "" :type string)
  (version 1 :type integer)
  (starts #() :type vector))

(defstruct (lsp-state (:constructor make-lsp-state (&key (encoding :utf-16))))
  "The session state of one LSP server: overlays, roots, and lifecycle flags."
  (documents (make-hash-table :test #'equal))
  (closed-uris (make-hash-table :test #'equal))
  (roots '())
  (encoding :utf-16)
  (initialized-p nil)
  (ready-p nil)
  (shutdown-p nil)
  (exit-requested nil)
  (exit-code 0))

(defun lsp-line-starts (text)
  "A vector of the character offsets at which each line of TEXT begins.
The first line starts at offset zero and every newline starts one more line."
  (let ((starts (list 0)))
    (loop for index from 0 below (length text)
          when (char= (char text index) #\Newline)
            do (push (1+ index) starts))
    (coerce (nreverse starts) 'vector)))

(defun lsp-line-count (document)
  "The number of lines of DOCUMENT, which is at least one."
  (length (lsp-document-starts document)))

(defun lsp-line-bounds (document index)
  "The character offsets (values start end) of the 0-based line INDEX of DOCUMENT.
The line terminator is not part of the line, so a trailing carriage return is excluded."
  (let* ((starts (lsp-document-starts document))
         (text (lsp-document-text document))
         (start (aref starts index))
         (next (if (< (1+ index) (length starts))
                   (aref starts (1+ index))
                   (length text)))
         (end (if (< start next) (1- next) next)))
    (when (and (< start end) (char= (char text (1- end)) #\Return))
      (decf end))
    (values start end)))

(defun lsp-char-units (character encoding)
  "How many units of ENCODING one CHARACTER counts as.
A UTF-8 unit is one byte and a UTF-16 unit is one code unit, two for a code point outside
the basic multilingual plane."
  (if (eq encoding :utf-16)
      (if (> (char-code character) #xFFFF) 2 1)
      (utf8-byte-count character)))

(defun lsp-column-units (document index column encoding)
  "The unit offset of the 1-based scalar COLUMN of the 0-based line INDEX of DOCUMENT.
A column past the end of its line clamps to the length of the line."
  (multiple-value-bind (start end) (lsp-line-bounds document index)
    (let ((text (lsp-document-text document))
          (remaining (max 0 (1- column)))
          (units 0))
      (loop for offset from start below end
            while (> remaining 0)
            do (incf units (lsp-char-units (char text offset) encoding))
               (decf remaining))
      units)))

(defun lsp-span-line-index (document line)
  "The 0-based line index of the 1-based compiler LINE inside DOCUMENT, clamped."
  (min (max 0 (1- line)) (1- (lsp-line-count document))))

(defun lsp-span-position (document line column encoding)
  "The (line . character) LSP position of the 1-based compiler LINE and COLUMN."
  (let ((index (lsp-span-line-index document line)))
    (cons index (lsp-column-units document index column encoding))))

(defun lsp-position-node (position)
  "The JSON position node of the (line . character) POSITION."
  (json-object (cons "line" (car position)) (cons "character" (cdr position))))

(defun lsp-range-node (start end)
  "The JSON range node of the START and END positions."
  (json-object (cons "start" (lsp-position-node start))
               (cons "end" (lsp-position-node end))))

(defun lsp-span-start-position (document span encoding)
  "The LSP position of the start of the compiler SPAN."
  (lsp-span-position document
                     (or (source-span-line-start span) 1)
                     (or (source-span-col-start span) 1)
                     encoding))

(defun lsp-span-end-position (document span encoding)
  "The LSP position of the end of the compiler SPAN."
  (lsp-span-position document
                     (or (source-span-line-end span) 1)
                     (or (source-span-col-end span) 1)
                     encoding))

(defun lsp-span-range (document span encoding)
  "The JSON range node of the compiler SPAN, or the range of the first character."
  (if (null span)
      (lsp-range-node (cons 0 0) (cons 0 0))
      (lsp-range-node (lsp-span-start-position document span encoding)
                      (lsp-span-end-position document span encoding))))

(defun lsp-document-end-position (document encoding)
  "The LSP position just past the last character of DOCUMENT."
  (let* ((index (1- (lsp-line-count document)))
         (text (lsp-document-text document)))
    (multiple-value-bind (start end) (lsp-line-bounds document index)
      (cons index (loop for offset from start below end
                        sum (lsp-char-units (char text offset) encoding))))))

(defun lsp-position-after-p (a b)
  "True when the (line . character) position A lies after the position B."
  (or (> (car a) (car b))
      (and (= (car a) (car b)) (> (cdr a) (cdr b)))))

(defun lsp-ranges-touch-p (start-a end-a start-b end-b)
  "True when the ranges A and B share at least one position or touch at an endpoint.
A range intersects B when A starts no later than B ends and B starts no later than A ends."
  (and (not (lsp-position-after-p start-a end-b))
       (not (lsp-position-after-p start-b end-a))))

;;; -------------------------------------------------------------------------------------
;;; Document paths and analysis
;;; -------------------------------------------------------------------------------------

(defun lsp-uri-path (uri)
  "The path part of the document URI URI, or URI itself when it carries no file scheme."
  (if (and (>= (length uri) 7) (string= uri "file://" :end1 7 :end2 7))
      (subseq uri 7)
      uri))

(defun lsp-relative-path (root path)
  "PATH relative to ROOT when ROOT is a prefix of it, otherwise PATH unchanged."
  (let ((prefix (if (and (> (length root) 0)
                         (char= (char root (1- (length root))) #\/))
                    root
                    (concatenate 'string root "/"))))
    (if (and (>= (length path) (length prefix))
             (string= path prefix :end1 (length prefix) :end2 (length prefix)))
        (subseq path (length prefix))
        path)))

(defun lsp-document-file (state uri)
  "The file label the server reports for the open document URI.
When a root URI is configured the label is the document path relative to that root, so
no absolute path ever reaches a diagnostic or a response."
  (let* ((path (lsp-uri-path uri))
         (root (first (lsp-state-roots state))))
    (if root
        (lsp-relative-path (lsp-uri-path root) path)
        path)))

(defun lsp-dedupe-diagnostics (diagnostics)
  "DIAGNOSTICS without repeated records, keeping the first occurrence of each one.
Two records are the same when they carry the same code, byte range, and message."
  (let ((seen '())
        (result '()))
    (dolist (diag diagnostics (nreverse result))
      (let* ((span (diagnostic-span diag))
             (key (list (or (diagnostic-code diag) "")
                        (and span (source-span-byte-start span))
                        (and span (source-span-byte-end span))
                        (or (diagnostic-message diag) ""))))
        (unless (member key seen :test #'equal)
          (push key seen)
          (push diag result))))))

(defun lsp-analyze (text file)
  "The combined, sorted, annotated diagnostics of the source TEXT labelled FILE.
The compiler stages run exactly as they do for drogen check through the fix engine, so
every repairable record carries its concrete edits, and the linter of src/lint.lisp adds
its surface warnings. Duplicate records are removed and the list is sorted by the
canonical key, so two runs over the same text produce the same list."
  (let ((compiler (fix-diagnostics text :file file))
        (lint (lint-source text :file file)))
    (sort-diagnostics
     (lsp-dedupe-diagnostics (append compiler lint)))))

(defun lsp-diagnostic-severity (severity)
  "The numeric LSP severity of a diagnostic SEVERITY keyword or name."
  (let ((name (diagnostic-name-string severity "error")))
    (cond ((string= name "error") 1)
          ((string= name "warning") 2)
          ((string= name "info") 3)
          (t 1))))

(defun lsp-diagnostic-node (document diag encoding)
  "The LSP Diagnostic node of one compiler record DIAG in DOCUMENT.
The data member carries the complete canonical record of src/diagnostics-format.lisp, so
stage, expected, found, and repair_hint stay machine readable."
  (json-object (cons "severity" (lsp-diagnostic-severity (diagnostic-severity diag)))
               (cons "code" (or (diagnostic-code diag) ""))
               (cons "source" "drogen")
               (cons "message" (or (diagnostic-message diag) ""))
               (cons "range" (lsp-span-range document (diagnostic-span diag) encoding))
               (cons "data" (diagnostic-node diag))))

(defun lsp-diagnostic-nodes (document diagnostics encoding)
  "The JSON array node of the LSP Diagnostic records of DIAGNOSTICS."
  (cons :array (mapcar (lambda (diag)
                         (lsp-diagnostic-node document diag encoding))
                       diagnostics)))

(defun lsp-show-message (output kind message)
  "Send one window/showMessage notification of KIND carrying MESSAGE to OUTPUT."
  (lsp-write-frame
   output
   (json-object (cons "jsonrpc" "2.0")
                (cons "method" "window/showMessage")
                (cons "params" (json-object (cons "type" kind)
                                             (cons "message" message))))))

(defun lsp-publish-diagnostics (state uri output err)
  "Publish the complete diagnostic set of URI to OUTPUT as a notification.
The overlay is the only input: a URI that is not open receives an empty array, which is
what a close publishes. An unexpected failure is logged and reported with an error
message, and the document receives an empty array instead of a partial result."
  (let* ((document (gethash uri (lsp-state-documents state)))
         (encoding (lsp-state-encoding state))
         (diagnostics
           (handler-case
               (if document
                   (lsp-analyze (lsp-document-text document)
                                (lsp-document-file state uri))
                   '())
             (error (condition)
               (format err "drogen lsp: analysis failed: ~A~%" condition)
               (lsp-show-message output 1 "The document could not be analyzed.")
               '()))))
    (lsp-write-frame
     output
     (json-object (cons "jsonrpc" "2.0")
                  (cons "method" "textDocument/publishDiagnostics")
                  (cons "params"
                        (json-object
                         (cons "uri" uri)
                         (cons "diagnostics"
                               (lsp-diagnostic-nodes document diagnostics encoding))))))))

;;; -------------------------------------------------------------------------------------
;;; JSON-RPC 2.0 responses and request errors
;;; -------------------------------------------------------------------------------------

(defun lsp-response (id result)
  "The JSON-RPC 2.0 result response for the request ID carrying RESULT."
  (json-object (cons "jsonrpc" "2.0") (cons "id" id) (cons "result" result)))

(defun lsp-error-node (id code message data)
  "The JSON-RPC 2.0 error response for ID carrying CODE, MESSAGE, and optional DATA."
  (json-object (cons "jsonrpc" "2.0")
               (cons "id" id)
               (cons "error" (if data
                                 (json-object (cons "code" code)
                                              (cons "message" message)
                                              (cons "data" data))
                                 (json-object (cons "code" code)
                                              (cons "message" message))))))

(define-condition lsp-request-error (error)
  ((code :initarg :code :reader lsp-request-error-code)
   (message :initarg :message :reader lsp-request-error-message)
   (data :initarg :data :initform nil :reader lsp-request-error-data))
  (:report (lambda (condition stream)
             (format stream "LSP request error ~D: ~A"
                     (lsp-request-error-code condition)
                     (lsp-request-error-message condition)))))

(defun lsp-fail (code message &optional data)
  "Abort the request being handled with the JSON-RPC error CODE and MESSAGE."
  (error 'lsp-request-error :code code :message message :data data))

(defun lsp-request-uri (params)
  "The textDocument.uri of the request PARAMS, or NIL when it is absent."
  (let ((node (mcp-object-get params "textDocument")))
    (let ((uri (mcp-object-get node "uri")))
      (when (stringp uri) uri))))

(defun lsp-document-or-fail (state params)
  "The open overlay and URI named by the request PARAMS.
Signals an InvalidParams request error when the document is not open, carrying the
stable reason documentClosed or documentNotOpen in data."
  (unless (mcp-object-p params)
    (lsp-fail -32602 "Invalid params: params must be an object"))
  (let ((uri (lsp-request-uri params)))
    (unless uri
      (lsp-fail -32602 "Invalid params: textDocument.uri is required"))
    (let ((document (gethash uri (lsp-state-documents state))))
      (when (null document)
        (if (gethash uri (lsp-state-closed-uris state))
            (lsp-fail -32602 "Invalid params: the document is closed"
                      (json-object (cons "reason" "documentClosed")))
            (lsp-fail -32602 "Invalid params: the document is not open"
                      (json-object (cons "reason" "documentNotOpen")))))
      (values document uri))))

(defun lsp-negotiated-encoding (params)
  "The position encoding the client of PARAMS negotiated: :utf-8 or :utf-16."
  (let* ((capabilities (mcp-object-get params "capabilities"))
         (general (mcp-object-get capabilities "general"))
         (encodings (mcp-object-get general "positionEncodings")))
    (if (and (consp encodings)
             (eq (car encodings) :array)
             (some (lambda (item)
                     (and (stringp item) (string= item "utf-8")))
                   (cdr encodings)))
        :utf-8
        :utf-16)))

(defun lsp-initialize-root-uris (params)
  "The root URIs the initialize PARAMS name through rootUri and workspaceFolders."
  (let ((root (mcp-object-get params "rootUri"))
        (folders (mcp-object-get params "workspaceFolders"))
        (uris '()))
    (when (stringp root)
      (setf uris (list root)))
    (when (and (consp folders) (eq (car folders) :array))
      (dolist (folder (cdr folders))
        (let ((uri (mcp-object-get folder "uri")))
          (when (stringp uri)
            (setf uris (append uris (list uri)))))))
    uris))

;;; -------------------------------------------------------------------------------------
;;; Lifecycle handlers
;;; -------------------------------------------------------------------------------------

(defun lsp-initialize-result ()
  "The initialize result node: the capabilities this server implements and its name."
  (json-object
   (cons "capabilities"
         (json-object (cons "positionEncoding" "utf-8")
                      (cons "textDocumentSync"
                            (json-object (cons "openClose" :true)
                                         (cons "change" 1)))
                      (cons "hoverProvider" :true)
                      (cons "definitionProvider" :true)
                      (cons "documentSymbolProvider" :true)
                      (cons "formattingProvider" :true)
                      (cons "codeActionProvider" :true)))
   (cons "serverInfo" (json-object (cons "name" "drogen-lsp")
                                    (cons "version" (version))))))

(defun lsp-handle-initialize (state id params output)
  "Answer one initialize request with ID and PARAMS on OUTPUT."
  (when (lsp-state-initialized-p state)
    (lsp-write-frame output
                     (lsp-error-node id -32600
                                     "Invalid Request: the server is already initialized"
                                     nil))
    (return-from lsp-handle-initialize nil))
  (unless (mcp-object-p params)
    (lsp-write-frame output
                     (lsp-error-node id -32602
                                     "Invalid params: initialize needs an object"
                                     nil))
    (return-from lsp-handle-initialize nil))
  (let ((roots (lsp-initialize-root-uris params)))
    (when (null roots)
      (lsp-write-frame output
                       (lsp-error-node id -32602
                                       "Invalid params: rootUri or workspaceFolders is required"
                                       nil))
      (return-from lsp-handle-initialize nil))
    (setf (lsp-state-roots state) roots
          (lsp-state-encoding state) (lsp-negotiated-encoding params)
          (lsp-state-initialized-p state) t)
    (lsp-write-frame output (lsp-response id (lsp-initialize-result)))
    nil))

;;; -------------------------------------------------------------------------------------
;;; Document synchronization notifications
;;; -------------------------------------------------------------------------------------

(defun lsp-did-open (state params output err)
  "Handle textDocument/didOpen: insert the overlay and publish its diagnostics."
  (let* ((node (mcp-object-get params "textDocument"))
         (uri (mcp-object-get node "uri"))
         (text (mcp-object-get node "text"))
         (version (mcp-object-get node "version")))
    (cond
      ((not (and (stringp uri) (stringp text)))
       (format err "drogen lsp: didOpen needs a uri and a text~%"))
      (t
       (remhash uri (lsp-state-closed-uris state))
       (setf (gethash uri (lsp-state-documents state))
             (make-lsp-document :uri uri
                                :text text
                                :version (if (integerp version) version 1)
                                :starts (lsp-line-starts text)))
       (lsp-publish-diagnostics state uri output err)))))

(defun lsp-did-change (state params output err)
  "Handle textDocument/didChange: replace the whole overlay and publish its diagnostics.
A change that does not carry exactly one full document, or whose version does not
increase, is a protocol violation: it is logged and the previous overlay is kept."
  (let* ((node (mcp-object-get params "textDocument"))
         (uri (mcp-object-get node "uri"))
         (version (mcp-object-get node "version"))
         (changes (mcp-object-get params "contentChanges"))
         (document (and (stringp uri) (gethash uri (lsp-state-documents state)))))
    (cond
      ((null document)
       (format err "drogen lsp: didChange for a document that is not open~%"))
      ((not (and (consp changes) (eq (car changes) :array)))
       (format err "drogen lsp: didChange needs a contentChanges array~%"))
      ((/= 1 (length (cdr changes)))
       (format err "drogen lsp: didChange must carry exactly one content change~%"))
      ((not (and (integerp version) (> version (lsp-document-version document))))
       (format err "drogen lsp: didChange version does not increase~%"))
      (t
       (let ((text (mcp-object-get (second changes) "text")))
         (if (not (stringp text))
             (format err "drogen lsp: a content change needs a text member~%")
             (progn
               (setf (lsp-document-text document) text
                     (lsp-document-version document) version
                     (lsp-document-starts document) (lsp-line-starts text))
               (lsp-publish-diagnostics state uri output err))))))))

(defun lsp-did-close (state params output err)
  "Handle textDocument/didClose: drop the overlay and publish an empty array."
  (let* ((node (mcp-object-get params "textDocument"))
         (uri (mcp-object-get node "uri")))
    (if (not (and (stringp uri) (gethash uri (lsp-state-documents state))))
        (format err "drogen lsp: didClose for a document that is not open~%")
        (progn
          (remhash uri (lsp-state-documents state))
          (setf (gethash uri (lsp-state-closed-uris state)) t)
          (lsp-publish-diagnostics state uri output err)))))

;;; -------------------------------------------------------------------------------------
;;; Document formatting
;;; -------------------------------------------------------------------------------------

(defun lsp-formatting-result (state params)
  "The textDocument/formatting result of PARAMS: one whole document edit or null.
The canonical printer defines the formatted text, so a unit that does not read cleanly,
or that is already canonical, has no edit."
  (multiple-value-bind (document uri) (lsp-document-or-fail state params)
    (let* ((text (lsp-document-text document))
           (encoding (lsp-state-encoding state)))
      (multiple-value-bind (nodes diagnostics)
          (read-source text :file (lsp-document-file state uri))
        (if diagnostics
            :null
            (let ((canonical (print-program nodes)))
              (if (string= canonical text)
                  :null
                  (cons :array
                        (list (json-object
                               (cons "range"
                                     (lsp-range-node (cons 0 0)
                                                     (lsp-document-end-position
                                                      document encoding)))
                               (cons "newText" canonical)))))))))))

;;; -------------------------------------------------------------------------------------
;;; Document symbols, hover, and definitions
;;; -------------------------------------------------------------------------------------

(defun lsp-declaration-kind (head)
  "The LSP SymbolKind number of a declaration keyword HEAD, or NIL when HEAD declares nothing."
  (cond
    ((cl:string= head "def-fn") 12)
    ((cl:string= head "def-test") 12)
    ((cl:string= head "def-const") 14)
    ((cl:string= head "def-global") 13)
    ((cl:string= head "def-type") 5)
    ((cl:string= head "def-struct") 23)
    ((cl:string= head "def-enum") 10)
    ((cl:string= head "def-array") 18)
    (t nil)))

(defun lsp-declaration-head-p (head)
  "True when HEAD is the keyword of a top level declaration."
  (and head (not (null (lsp-declaration-kind head)))))

(defun lsp-declaration-nodes (nodes)
  "The declaration nodes of the program NODES, in source order.
A module form contributes the declarations of its body and every declaration form
contributes itself, so a document and its single module yield the same list."
  (let ((result '()))
    (dolist (node nodes)
      (let ((head (query-node-head node)))
        (cond
          ((null head) nil)
          ((cl:string= head "module")
           (dolist (child (node-children node))
             (when (lsp-declaration-head-p (query-node-head child))
               (push child result))))
          ((lsp-declaration-head-p head)
           (push node result)))))
    (nreverse result)))

(defun lsp-declaration-name (node)
  "The declared name of the declaration NODE, or NIL when it carries none."
  (node-symbol-name (second (node-children node))))

(defun lsp-declaration-signature (node)
  "A one line signature of the declaration NODE."
  (let ((head (query-node-head node)))
    (cond
      ((cl:string= head "def-fn")
       (let* ((children (node-children node))
              (name (or (lsp-declaration-name node) ""))
              (params-node (third children))
              (params (if (node-list-p params-node)
                          (mapcar (lambda (param)
                                    (concatenate 'string "(" param ")"))
                                  (query-param-strings (node-children params-node)))
                          '()))
              (ret "")
              (effects '())
              (remaining (cdddr children)))
         (loop while remaining
               do (let ((item (first remaining)))
                    (cond
                      ((cl:equal (node-symbol-name item) "->")
                       (setf ret (query-node-string (second remaining))
                             remaining (cddr remaining)))
                      ((cl:equal (node-symbol-name item) "!")
                       (setf effects (query-effect-strings
                                      (node-children (second remaining)))
                             remaining (cddr remaining)))
                      (t (setf remaining nil)))))
         (with-output-to-string (out)
           (format out "(def-fn ~A (~{~A~^ ~})" name params)
           (unless (cl:string= ret "")
             (format out " -> ~A" ret))
           (when effects
             (format out " ! (~{~A~^ ~})" effects))
           (write-char #\) out))))
      (t (query-node-string node)))))

(defun lsp-declaration-range (document node encoding)
  "The JSON range node of the span of the declaration NODE."
  (lsp-span-range document (ast-node-span node) encoding))

(defun lsp-declaration-symbol-node (document node encoding)
  "The LSP DocumentSymbol node of the declaration NODE."
  (let* ((head (query-node-head node))
         (range (lsp-declaration-range document node encoding)))
    (json-object (cons "name" (or (lsp-declaration-name node) ""))
                 (cons "kind" (lsp-declaration-kind head))
                 (cons "detail" (or head ""))
                 (cons "range" range)
                 (cons "selectionRange" range)
                 (cons "children" (cons :array '())))))

(defun lsp-document-symbol-result (state params)
  "The textDocument/documentSymbol result of PARAMS: one DocumentSymbol per declaration.
The order is the source order of the document, so the array is stable across requests."
  (multiple-value-bind (document uri) (lsp-document-or-fail state params)
    (declare (ignore uri))
    (let ((encoding (lsp-state-encoding state))
          (nodes (read-source (lsp-document-text document)
                              :file (lsp-document-file state (lsp-document-uri document)))))
      (cons :array
            (mapcar (lambda (node)
                      (lsp-declaration-symbol-node document node encoding))
                    (lsp-declaration-nodes nodes))))))

(defun lsp-symbol-character-p (character)
  "True when CHARACTER may appear inside one Drogen symbol name."
  (or (alphanumericp character)
      (cl:find character "-_!?:./*+<>=$%&")))

(defun lsp-character-offset (document index column encoding)
  "The character offset of the 0-based line INDEX and character COLUMN of DOCUMENT.
A column past the end of its line clamps to the length of the line."
  (multiple-value-bind (start end) (lsp-line-bounds document index)
    (let ((text (lsp-document-text document))
          (units 0)
          (offset start))
      (loop while (and (< offset end) (< units column))
            do (incf units (lsp-char-units (char text offset) encoding))
               (incf offset))
      offset)))

(defun lsp-symbol-at-offset (text offset)
  "The symbol name spelled in TEXT around the character OFFSET, or NIL when there is none."
  (let* ((length (length text))
         (start (min (max 0 offset) length))
         (end start))
    (loop while (and (> start 0) (lsp-symbol-character-p (char text (1- start))))
          do (decf start))
    (loop while (and (< end length) (lsp-symbol-character-p (char text end)))
          do (incf end))
    (when (< start end)
      (subseq text start end))))

(defun lsp-declaration-at (state document params)
  "The declaration the request PARAMS point at in DOCUMENT, or NIL.
The name under the requested position is looked up among the declarations of the
document, so both a declaration and any reference to it resolve to the same node."
  (let* ((position (lsp-parse-position (mcp-object-get params "position")))
         (encoding (lsp-state-encoding state))
         (text (lsp-document-text document))
         (offset (lsp-character-offset document (car position) (cdr position) encoding))
         (name (lsp-symbol-at-offset text offset)))
    (when name
      (let ((nodes (read-source text
                                :file (lsp-document-file state (lsp-document-uri document)))))
        (find name (lsp-declaration-nodes nodes)
              :key #'lsp-declaration-name :test #'cl:equal)))))

(defun lsp-hover-result (state params)
  "The textDocument/hover result of PARAMS: the signature of the declaration at the
requested position as a markdown code block, or null when there is none."
  (multiple-value-bind (document uri) (lsp-document-or-fail state params)
    (declare (ignore uri))
    (let ((declaration (lsp-declaration-at state document params)))
      (if (null declaration)
          :null
          (json-object
           (cons "contents"
                 (json-object
                  (cons "kind" "markdown")
                  (cons "value"
                        (concatenate 'string
                                     "```drogen" (string #\Newline)
                                     (lsp-declaration-signature declaration)
                                     (string #\Newline) "```")))))))))

(defun lsp-definition-result (state params)
  "The textDocument/definition result of PARAMS: one Location of the declaration the
requested position names, or null when there is none."
  (multiple-value-bind (document uri) (lsp-document-or-fail state params)
    (let ((declaration (lsp-declaration-at state document params)))
      (if (null declaration)
          :null
          (json-object
           (cons "uri" uri)
           (cons "range" (lsp-declaration-range
                           document declaration (lsp-state-encoding state))))))))

;;; -------------------------------------------------------------------------------------
;;; Code actions
;;; -------------------------------------------------------------------------------------

(defun lsp-parse-position (node)
  "The (line . character) position of the LSP position NODE."
  (unless (mcp-object-p node)
    (lsp-fail -32602 "Invalid params: a position object is required"))
  (let ((line (mcp-object-get node "line"))
        (character (mcp-object-get node "character")))
    (unless (and (integerp line) (integerp character))
      (lsp-fail -32602 "Invalid params: a position needs a line and a character"))
    (when (< line 0)
      (lsp-fail -32602 "Invalid params: a line must not be negative"))
    (when (< character 0)
      (lsp-fail -32602 "Invalid params: a character must not be negative"))
    (cons line character)))

(defun lsp-request-range (params)
  "The (values start end) positions of the range member of the request PARAMS."
  (let ((range (mcp-object-get params "range")))
    (unless (mcp-object-p range)
      (lsp-fail -32602 "Invalid params: a range object is required"))
    (let ((start (lsp-parse-position (mcp-object-get range "start")))
          (end (lsp-parse-position (mcp-object-get range "end"))))
      (when (lsp-position-after-p start end)
        (lsp-fail -32602 "Invalid params: the range start is after its end"))
      (values start end))))

(defun lsp-diagnostic-edits (diag)
  "The concrete repair edits the structured repair hint of DIAG carries."
  (let ((hint (diagnostic-repair-hint diag)))
    (when (listp hint)
      (remove-if-not #'fix-edit-p (getf hint :edits)))))

(defun lsp-repair-entry (document diag encoding text)
  "The action entry of one repairable DIAG, or NIL when it offers no applicable repair.
An edit set that overlaps itself or does not resolve in TEXT is rejected by the fix
engine, so an action is never returned with a partial edit."
  (let ((edits (lsp-diagnostic-edits diag))
        (span (diagnostic-span diag)))
    (when (and edits span (apply-text-edits text edits))
      (list :diagnostic diag
            :edits edits
            :start (lsp-span-start-position document span encoding)
            :end (lsp-span-end-position document span encoding)
            :code (or (diagnostic-code diag) "")
            :byte-start (source-span-byte-start span)
            :byte-end (source-span-byte-end span)))))

(defun lsp-repair-entry-less-p (a b)
  "True when the action entry A precedes the entry B in the deterministic order."
  (let ((code-a (getf a :code))
        (code-b (getf b :code)))
    (if (string= code-a code-b)
        (if (= (getf a :byte-start) (getf b :byte-start))
            (< (getf a :byte-end) (getf b :byte-end))
            (< (getf a :byte-start) (getf b :byte-start)))
        (string< code-a code-b))))

(defun lsp-action-title (diag)
  "The deterministic English title of the code action for DIAG."
  (multiple-value-bind (kind summary edits)
      (repair-hint-parts (diagnostic-repair-hint diag))
    (declare (ignore summary edits))
    (format nil "Apply ~A repair (~A)" (or (diagnostic-code diag) "") (or kind "none"))))

(defun lsp-text-edit-node (document edit encoding)
  "The LSP TextEdit node of one repair EDIT."
  (json-object (cons "range"
                     (lsp-span-range document (getf edit :span) encoding))
               (cons "newText" (or (getf edit :replacement) ""))))

(defun lsp-code-action-node (document uri diag edits preferred encoding)
  "The LSP CodeAction node of one repair set."
  (json-object
   (cons "title" (lsp-action-title diag))
   (cons "kind" "quickfix")
   (cons "diagnostics" (cons :array (list (lsp-diagnostic-node document diag encoding))))
   (cons "edit"
         (json-object
          (cons "changes"
                (json-object
                 (cons uri
                       (cons :array
                             (mapcar (lambda (edit)
                                       (lsp-text-edit-node document edit encoding))
                                     edits)))))))
   (cons "isPreferred" (if preferred :true :false))))

(defun lsp-code-action-result (state params)
  "The textDocument/codeAction result of PARAMS.
Every current diagnostic with a mechanical repair whose range intersects the requested
range becomes one quickfix action, in the deterministic order of code and byte offsets."
  (multiple-value-bind (document uri) (lsp-document-or-fail state params)
    (multiple-value-bind (request-start request-end) (lsp-request-range params)
      (let* ((encoding (lsp-state-encoding state))
             (text (lsp-document-text document))
             (diagnostics (lsp-analyze text (lsp-document-file state uri)))
             (entries '()))
        (dolist (diag diagnostics)
          (let ((entry (lsp-repair-entry document diag encoding text)))
            (when (and entry
                       (lsp-ranges-touch-p (getf entry :start) (getf entry :end)
                                           request-start request-end))
              (setf entries (cons entry entries)))))
        (let ((ordered (stable-sort (nreverse entries) #'lsp-repair-entry-less-p)))
          (cons :array
                (loop for entry in ordered
                      for index from 0
                      collect (lsp-code-action-node document uri
                                                    (getf entry :diagnostic)
                                                    (getf entry :edits)
                                                    (= index 0)
                                                    encoding))))))))

;;; -------------------------------------------------------------------------------------
;;; Request and notification dispatch
;;; -------------------------------------------------------------------------------------

(defun lsp-request-result (state method params)
  "The result node of one request METHOD, or a lsp-request-error condition."
  (cond
    ((string= method "shutdown")
     (setf (lsp-state-shutdown-p state) t)
     :null)
    ((string= method "textDocument/formatting")
     (lsp-formatting-result state params))
    ((string= method "textDocument/codeAction")
     (lsp-code-action-result state params))
    ((string= method "textDocument/documentSymbol")
     (lsp-document-symbol-result state params))
    ((string= method "textDocument/hover")
     (lsp-hover-result state params))
    ((string= method "textDocument/definition")
     (lsp-definition-result state params))
    (t (lsp-fail -32601 (concatenate 'string "Method not found: " method)))))

(defun lsp-answer-request (state id method params output err)
  "Answer one request with ID, METHOD, and PARAMS on OUTPUT."
  (cond
    ((lsp-state-shutdown-p state)
     (lsp-write-frame output
                      (lsp-error-node id -32600
                                      "Invalid Request: the server is shut down"
                                      nil)))
    ((string= method "initialize")
     (lsp-handle-initialize state id params output))
    ((not (lsp-state-ready-p state))
     (lsp-write-frame output
                      (lsp-error-node id -32002 "Server not initialized" nil)))
    (t
     (handler-case
         (lsp-write-frame output (lsp-response id (lsp-request-result state method params)))
       (lsp-request-error (condition)
         (lsp-write-frame output
                          (lsp-error-node id
                                          (lsp-request-error-code condition)
                                          (lsp-request-error-message condition)
                                          (lsp-request-error-data condition))))
       (error (condition)
         (format err "drogen lsp: internal error: ~A~%" condition)
         (lsp-write-frame output
                          (lsp-error-node id -32000 "Server error"
                                          (json-object (cons "reason" "internalError")))))))))

(defun lsp-handle-notification (state method params output err)
  "Handle one notification with METHOD and PARAMS.
A notification never produces a response, and every notification after shutdown is ignored
except exit."
  (cond
    ((string= method "exit")
     (setf (lsp-state-exit-requested state) t
           (lsp-state-exit-code state) (if (lsp-state-shutdown-p state) 0 1)))
    ((string= method "initialized")
     (when (lsp-state-initialized-p state)
       (setf (lsp-state-ready-p state) t)))
    ((not (lsp-state-ready-p state)) nil)
    ((string= method "textDocument/didOpen")
     (lsp-did-open state params output err))
    ((string= method "textDocument/didChange")
     (lsp-did-change state params output err))
    ((string= method "textDocument/didClose")
     (lsp-did-close state params output err))
    ((string= method "$/cancelRequest") nil)
    (t (format err "drogen lsp: ignoring unknown notification ~A~%" method))))

(defun lsp-dispatch (state message output err)
  "Dispatch one parsed JSON-RPC MESSAGE, which is a request or a notification."
  (if (not (mcp-object-p message))
      (lsp-write-frame output
                       (lsp-error-node :null -32600
                                       "Invalid Request: a message must be an object"
                                       nil))
      (let ((method (mcp-object-get message "method"))
            (id (mcp-object-get message "id"))
            (has-id (mcp-object-has-p message "id"))
            (version (mcp-object-get message "jsonrpc")))
        (cond
          ((not (and (stringp version) (string= version "2.0")))
           (when has-id
             (lsp-write-frame output
                              (lsp-error-node id -32600
                                              "Invalid Request: jsonrpc must be 2.0"
                                              nil))))
          ((not (stringp method))
           (when has-id
             (lsp-write-frame output
                              (lsp-error-node id -32600
                                              "Invalid Request: a method name is required"
                                              nil))))
          (has-id
           (lsp-answer-request state id method (mcp-object-get message "params") output err))
          (t
           (lsp-handle-notification state method
                                    (mcp-object-get message "params") output err))))))

(defun lsp-handle-message (state text output err)
  "Parse one JSON message TEXT and dispatch it, reporting a parse error to OUTPUT."
  (let ((message (handler-case (mcp-parse-json text)
                   (mcp-parse-error (condition)
                     (lsp-write-frame
                      output
                      (lsp-error-node :null -32700
                                      (concatenate 'string "Parse error: "
                                                   (mcp-parse-error-message condition))
                                      nil))
                     (return-from lsp-handle-message nil)))))
    (lsp-dispatch state message output err)))

;;; -------------------------------------------------------------------------------------
;;; Server loop
;;; -------------------------------------------------------------------------------------

(defun lsp-serve (&optional (input *standard-input*)
                            (output *standard-output*)
                            (err *error-output*))
  "Serve Content-Length framed JSON-RPC 2.0 messages from INPUT, writing to OUTPUT.
Returns the process exit status: 0 when the server shut down before the stream ended, 1
when the stream ended first or a fatal framing error occurred, and the status the exit
notification asks for. Every human readable line goes to ERR, never to OUTPUT."
  (let ((state (make-lsp-state))
        (status nil))
    (loop while (and (null status) (not (lsp-state-exit-requested state)))
          do (multiple-value-bind (text kind detail) (lsp-read-frame input)
               (cond
                 ((eq kind :eof)
                  (setf status (if (lsp-state-shutdown-p state) 0 1)))
                 ((eq kind :error)
                  (format err "drogen lsp: ~A~%" detail)
                  (setf status 1))
                 (t (lsp-handle-message state text output err)))))
    (finish-output output)
    (if (lsp-state-exit-requested state)
        (lsp-state-exit-code state)
        status)))

