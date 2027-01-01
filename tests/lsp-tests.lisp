;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the Language Server Protocol server (#195).
;;;
;;; Every test runs one transcript of JSON-RPC messages through drogen:lsp-serve in
;;; process over string streams. The messages are framed by hand with a Content-Length
;;; header block, the responses and notifications are split back into frames, and every
;;; frame is inspected as text, the same way the MCP tests inspect their lines. Nothing
;;; spawns a subprocess and nothing touches the host file system.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun lsp-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "lsp test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun lsp-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "lsp test ~A failed: expected a true value" label))
  1)

(defun lsp-test-utf8-length (text)
  "The number of UTF-8 bytes the string TEXT encodes to."
  (loop for character across text
        sum (let ((code (char-code character)))
              (cond ((< code #x80) 1)
                    ((< code #x800) 2)
                    ((< code #x10000) 3)
                    (t 4)))))

(defun lsp-test-json-string (text)
  "The JSON string literal for TEXT, escaping backslash, quote, and the control characters."
  (with-output-to-string (out)
    (write-char #\" out)
    (loop for character across text
          do (cond ((char= character #\\) (write-string "\\\\" out))
                   ((char= character #\") (write-string "\\\"" out))
                   ((char= character #\Newline) (write-string "\\n" out))
                   ((char= character #\Return) (write-string "\\r" out))
                   ((char= character #\Tab) (write-string "\\t" out))
                   (t (write-char character out))))
    (write-char #\" out)))

(defun lsp-test-frame (body)
  "One Content-Length framed message carrying the JSON text BODY."
  (concatenate 'string
               "Content-Length: " (format nil "~D" (lsp-test-utf8-length body))
               (string #\Return) (string #\Newline)
               (string #\Return) (string #\Newline)
               body))

(defun lsp-test-request (id method &optional params-text)
  "One JSON-RPC request text with ID, METHOD, and the raw PARAMS-TEXT when given."
  (concatenate 'string
               "{\"jsonrpc\":\"2.0\",\"id\":" (format nil "~D" id)
               ",\"method\":" (lsp-test-json-string method)
               (if params-text (concatenate 'string ",\"params\":" params-text) "")
               "}"))

(defun lsp-test-notification (method &optional params-text)
  "One JSON-RPC notification text with METHOD and the raw PARAMS-TEXT when given."
  (concatenate 'string
               "{\"jsonrpc\":\"2.0\",\"method\":" (lsp-test-json-string method)
               (if params-text (concatenate 'string ",\"params\":" params-text) "")
               "}"))

(defun lsp-test-header-length (input)
  "The Content-Length of the next header block of INPUT, or NIL at the end of input."
  (let ((length nil)
        (done nil))
    (loop while (not done)
          do (let ((line (read-line input nil :eof)))
               (cond
                 ((eq line :eof) (return-from lsp-test-header-length nil))
                 ((string= (string-right-trim (list #\Return) line) "")
                  (setf done t))
                 (t (let* ((trimmed (string-right-trim (list #\Return) line))
                           (colon (position #\: trimmed)))
                      (when (and colon
                                 (string-equal (subseq trimmed 0 colon) "content-length"))
                        (setf length
                              (parse-integer (string-trim '(#\Space #\Tab)
                                                          (subseq trimmed (1+ colon)))))))))))
    length))

(defun lsp-test-read-body (input byte-count)
  "Read exactly BYTE-COUNT UTF-8 bytes from INPUT and return them as a string."
  (let ((chunks '())
        (total 0))
    (loop while (< total byte-count)
          do (let ((character (read-char input nil nil)))
               (if (null character)
                   (return)
                   (progn
                     (incf total (lsp-test-utf8-length (string character)))
                     (push character chunks)))))
    (coerce (nreverse chunks) 'string)))

(defun lsp-test-read-frames (text)
  "The list of framed message bodies the server wrote in TEXT."
  (let ((input (make-string-input-stream text))
        (frames '()))
    (loop
      (let ((length (lsp-test-header-length input)))
        (when (null length)
          (return (nreverse frames)))
        (push (lsp-test-read-body input length) frames)))))

(defun lsp-test-run-messages (messages)
  "Run one transcript of raw message texts through the server.
Returns (values exit-code frames err-text)."
  (let ((input (make-string-input-stream
                (apply #'concatenate 'string (mapcar #'lsp-test-frame messages))))
        (output (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:lsp-serve input output err)))
      (values code
              (lsp-test-read-frames (get-output-stream-string output))
              (get-output-stream-string err)))))

(defun lsp-test-run-raw (raw)
  "Run the raw framed input RAW through the server.
Returns (values exit-code frames err-text)."
  (let ((input (make-string-input-stream raw))
        (output (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:lsp-serve input output err)))
      (values code
              (lsp-test-read-frames (get-output-stream-string output))
              (get-output-stream-string err)))))

(defun lsp-test-find-frame (needle frames)
  "The first frame of FRAMES that contains NEEDLE, or NIL."
  (find-if (lambda (frame) (search needle frame)) frames))

(defun lsp-test-count-frame (needle frames)
  "How many frames of FRAMES contain NEEDLE."
  (count-if (lambda (frame) (search needle frame)) frames))

;;; -------------------------------------------------------------------------------------
;;; Transcript fragments
;;; -------------------------------------------------------------------------------------

(defparameter *lsp-test-root* "file:///workspace"
  "The root URI the transcripts initialize the server with.")

(defparameter *lsp-test-params*
  (concatenate 'string
               "{\"processId\":null,\"rootUri\":"
               (lsp-test-json-string *lsp-test-root*)
               ",\"capabilities\":{\"general\":{\"positionEncodings\":[\"utf-8\"]}}}")
  "The initialize parameters of the transcripts.")

(defun lsp-test-uri (name)
  "The document URI of the file NAME under the workspace root."
  (concatenate 'string *lsp-test-root* "/" name))

(defun lsp-test-open (uri text &optional (version 1))
  "One textDocument/didOpen notification carrying TEXT."
  (lsp-test-notification
   "textDocument/didOpen"
   (concatenate 'string
                "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri)
                ",\"languageId\":\"drogen\",\"version\":" (format nil "~D" version)
                ",\"text\":" (lsp-test-json-string text) "}}")))

(defun lsp-test-change (uri text version)
  "One textDocument/didChange notification that replaces the whole document with TEXT."
  (lsp-test-notification
   "textDocument/didChange"
   (concatenate 'string
                "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri)
                ",\"version\":" (format nil "~D" version)
                "},\"contentChanges\":[{\"text\":" (lsp-test-json-string text) "}]}")))

(defun lsp-test-close (uri)
  "One textDocument/didClose notification for URI."
  (lsp-test-notification
   "textDocument/didClose"
   (concatenate 'string "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri) "}}")))

(defun lsp-test-document-params (uri &key range)
  "The params object of a document request for URI with the raw RANGE text when given."
  (concatenate 'string
               "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri)
               (if range (concatenate 'string "},\"range\":" range) "}") "}"))

(defun lsp-test-initialized ()
  "The initialize request and initialized notification every transcript starts with."
  (list (lsp-test-request 1 "initialize" *lsp-test-params*)
        (lsp-test-notification "initialized" "{}")))

(defparameter *lsp-test-clean-source*
  (concatenate 'string
               "(module lsp-probe (version \"0.1\") (exports add) (imports)"
               " (def-fn add ((x i32) (y i32)) -> i32 ! (pure) (i32.add x y)))")
  "A surface module that reads and checks cleanly.")

(defparameter *lsp-test-bad-source*
  (concatenate 'string
               "(module lsp-bad (version \"0.1\") (exports add) (imports)"
               " (def-fn add ((x i32)) -> i32 ! (pure) (return 1)))")
  "A surface module whose bare integer literal the reader rejects with DRG-E1005.")

(defparameter *lsp-test-unused-source*
  (concatenate 'string
               "(module lsp-unused (version \"0.1\") (exports sum) (imports)"
               " (def-fn sum ((a i32) (b i32)) -> i32 ! (pure)"
               " (let [(extra i32 a)] b)))")
  "A surface module with an unused let binding, which the linter reports as DRG-W5001.")

(defparameter *lsp-test-unformatted-source*
  (concatenate 'string
               "(module lsp-format  (version  \"0.1\")   (exports add) (imports)"
               " (def-fn add ((x i32) (y i32)) -> i32 ! (pure) (i32.add x y)))")
  "A valid surface module whose whitespace is not the canonical form.")

(defun lsp-test-position-params (uri line character)
  "The params object of one position request for URI at LINE and CHARACTER."
  (concatenate 'string
               "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri)
               "},\"position\":{\"line\":" (format nil "~D" line)
               ",\"character\":" (format nil "~D" character) "}}"))

(defun lsp-test-code-action-params (uri range)
  "The params object of one textDocument/codeAction request for URI and RANGE."
  (concatenate 'string
               "{\"textDocument\":{\"uri\":" (lsp-test-json-string uri)
               "},\"range\":" range
               ",\"context\":{\"diagnostics\":[]}}"))

;;; -------------------------------------------------------------------------------------
;;; Lifecycle tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-lifecycle ()
  (multiple-value-bind (code frames)
      (lsp-test-run-messages
       (append (lsp-test-initialized)
               (list (lsp-test-request 2 "shutdown")
                     (lsp-test-notification "exit"))))
    (let ((initialize (first frames))
          (shutdown (second frames)))
      (list
       (lsp-test-expect "lifecycle exit code" 0 code)
       (lsp-test-expect "lifecycle frame count" 2 (length frames))
       (lsp-test-expect-true "lifecycle encoding"
                             (search "\"positionEncoding\":\"utf-8\"" initialize))
       (lsp-test-expect-true "lifecycle document sync"
                             (search "\"textDocumentSync\":{\"openClose\":true,\"change\":1}"
                                     initialize))
       (lsp-test-expect-true "lifecycle formatting"
                             (search "\"formattingProvider\":true" initialize))
       (lsp-test-expect-true "lifecycle code action"
                             (search "\"codeActionProvider\":true" initialize))
       (lsp-test-expect-true "lifecycle hover"
                             (search "\"hoverProvider\":true" initialize))
       (lsp-test-expect-true "lifecycle definition"
                             (search "\"definitionProvider\":true" initialize))
       (lsp-test-expect-true "lifecycle document symbol"
                             (search "\"documentSymbolProvider\":true" initialize))
       (lsp-test-expect-true "lifecycle server name"
                             (search "\"serverInfo\":{\"name\":\"drogen-lsp\"" initialize))
       (lsp-test-expect-true "lifecycle server version"
                             (search (format nil "\"version\":\"~A\"" (drogen:version))
                                     initialize))
       (lsp-test-expect "lifecycle shutdown result"
                        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":null}"
                        shutdown)))))

(defun lsp-test-exit-without-shutdown ()
  (multiple-value-bind (code frames)
      (lsp-test-run-messages
       (append (lsp-test-initialized) (list (lsp-test-notification "exit"))))
    (list (lsp-test-expect "exit without shutdown code" 1 code)
          (lsp-test-expect "exit without shutdown frames" 1 (length frames)))))

(defun lsp-test-eof-after-shutdown ()
  (multiple-value-bind (code frames)
      (lsp-test-run-messages
       (append (lsp-test-initialized) (list (lsp-test-request 2 "shutdown"))))
    (list (lsp-test-expect "eof after shutdown code" 0 code)
          (lsp-test-expect "eof after shutdown frames" 2 (length frames)))))

(defun lsp-test-before-initialize ()
  (multiple-value-bind (code frames)
      (lsp-test-run-messages (list (lsp-test-request 9 "shutdown")))
    (declare (ignore code))
    (list
     (lsp-test-expect "before initialize frame count" 1 (length frames))
     (lsp-test-expect-true "before initialize code"
                           (search "\"code\":-32002" (first frames)))
     (lsp-test-expect-true "before initialize id"
                           (search "\"id\":9" (first frames))))))

(defun lsp-test-after-shutdown ()
  (multiple-value-bind (code frames)
      (lsp-test-run-messages
       (append (lsp-test-initialized)
               (list (lsp-test-request 2 "shutdown")
                     (lsp-test-request 3 "textDocument/formatting"
                                       "{\"textDocument\":{\"uri\":\"x\"}}")
                     (lsp-test-notification "exit"))))
    (list (lsp-test-expect "after shutdown exit code" 0 code)
          (lsp-test-expect-true "after shutdown request is invalid"
                                (search "\"code\":-32600"
                                        (lsp-test-find-frame "\"id\":3," frames))))))

;;; -------------------------------------------------------------------------------------
;;; Diagnostics tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-diagnostics ()
  (let ((clean (lsp-test-uri "clean.drg"))
        (bad (lsp-test-uri "bad.drg"))
        (unused (lsp-test-uri "unused.drg")))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open clean *lsp-test-clean-source*)
                       (lsp-test-open bad *lsp-test-bad-source*)
                       (lsp-test-open unused *lsp-test-unused-source*)
                       (lsp-test-change bad *lsp-test-clean-source* 2)
                       (lsp-test-close bad))))
      (declare (ignore code))
      (let ((published (remove-if-not (lambda (frame)
                                        (search "publishDiagnostics" frame))
                                      frames)))
        (list
         (lsp-test-expect "diagnostics publish count" 5 (length published))
         (lsp-test-expect-true "diagnostics clean document is empty"
                               (search (concatenate 'string
                                                    "\"uri\":\"" clean
                                                    "\",\"diagnostics\":[]")
                                       (first published)))
         (lsp-test-expect-true "diagnostics reader error code"
                               (search "\"code\":\"DRG-E1005\"" (second published)))
         (lsp-test-expect-true "diagnostics error severity"
                               (search "\"severity\":1" (second published)))
         (lsp-test-expect-true "diagnostics source"
                               (search "\"source\":\"drogen\"" (second published)))
         (lsp-test-expect-true "diagnostics range"
                               (search "\"range\":{\"start\":" (second published)))
         (lsp-test-expect-true "diagnostics data record"
                               (search "\"data\":{\"severity\":" (second published)))
         (lsp-test-expect-true "diagnostics relative file"
                               (search "\"file\":\"bad.drg\"" (second published)))
         (lsp-test-expect-true "diagnostics lint warning code"
                               (search "\"code\":\"DRG-W5001\"" (third published)))
         (lsp-test-expect-true "diagnostics lint warning severity"
                               (search "\"severity\":2" (third published)))
         (lsp-test-expect-true "diagnostics change replaces the set"
                               (search "\"diagnostics\":[]" (fourth published)))
         (lsp-test-expect-true "diagnostics close publishes empty"
                               (search "\"diagnostics\":[]" (fifth published))))))))

(defun lsp-test-sync-guards ()
  (let ((uri (lsp-test-uri "sync.drg")))
    (multiple-value-bind (code frames err)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open uri *lsp-test-clean-source*)
                       (lsp-test-change uri *lsp-test-bad-source* 1)
                       (lsp-test-notification
                        "textDocument/didChange"
                        (concatenate 'string
                                     "{\"textDocument\":{\"uri\":"
                                     (lsp-test-json-string uri)
                                     ",\"version\":2}"
                                     ",\"contentChanges\":[{\"text\":\"a\"},"
                                     "{\"text\":\"b\"}]}")))))
      (declare (ignore code))
      (list
       (lsp-test-expect "sync ignores a stale version" 1
                        (lsp-test-count-frame "publishDiagnostics" frames))
       (lsp-test-expect-true "sync logs the stale version"
                             (search "version does not increase" err))
       (lsp-test-expect-true "sync logs the content change count"
                             (search "exactly one content change" err))))))

;;; -------------------------------------------------------------------------------------
;;; Formatting tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-formatting ()
  (let* ((uri (lsp-test-uri "format.drg"))
         (broken (lsp-test-uri "broken.drg"))
         (canonical (multiple-value-bind (nodes diagnostics)
                        (drogen:read-source *lsp-test-unformatted-source*
                                            :file "format.drg")
                      (declare (ignore diagnostics))
                      (drogen:print-program nodes))))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open uri *lsp-test-unformatted-source*)
                       (lsp-test-request 2 "textDocument/formatting"
                                         (lsp-test-document-params uri))
                       (lsp-test-change uri canonical 2)
                       (lsp-test-request 3 "textDocument/formatting"
                                         (lsp-test-document-params uri))
                       (lsp-test-open broken *lsp-test-bad-source*)
                       (lsp-test-request 4 "textDocument/formatting"
                                         (lsp-test-document-params broken)))))
      (declare (ignore code))
      (let ((formatted (lsp-test-find-frame "\"id\":2," frames))
            (canonical-response (lsp-test-find-frame "\"id\":3," frames))
            (broken-response (lsp-test-find-frame "\"id\":4," frames)))
        (list
         (lsp-test-expect-true "formatting produces an edit"
                               (search "\"newText\":" formatted))
         (lsp-test-expect-true "formatting replaces the whole document"
                               (search "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":"
                                       formatted))
         (lsp-test-expect-true "formatting writes the canonical text"
                               (search "(module lsp-format (version" formatted))
         (lsp-test-expect "formatting is idempotent"
                          "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}"
                          canonical-response)
         (lsp-test-expect "formatting rejects a broken document"
                          "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}"
                          broken-response))))))

;;; -------------------------------------------------------------------------------------
;;; Code action tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-code-actions ()
  (let* ((uri (lsp-test-uri "action.drg"))
         (wide (concatenate 'string
                            "{\"start\":{\"line\":0,\"character\":0},"
                            "\"end\":{\"line\":99,\"character\":0}}"))
         (narrow (concatenate 'string
                              "{\"start\":{\"line\":0,\"character\":0},"
                              "\"end\":{\"line\":0,\"character\":1}}")))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open uri *lsp-test-bad-source*)
                       (lsp-test-request 2 "textDocument/codeAction"
                                         (lsp-test-code-action-params uri wide))
                       (lsp-test-request 3 "textDocument/codeAction"
                                         (lsp-test-code-action-params uri narrow)))))
      (declare (ignore code))
      (let ((wide-response (lsp-test-find-frame "\"id\":2," frames))
            (narrow-response (lsp-test-find-frame "\"id\":3," frames)))
        (list
         (lsp-test-expect-true "code action kind"
                               (search "\"kind\":\"quickfix\"" wide-response))
         (lsp-test-expect-true "code action title"
                               (search "\"title\":\"Apply DRG-E1005 repair (insert)\""
                                       wide-response))
         (lsp-test-expect-true "code action preferred"
                               (search "\"isPreferred\":true" wide-response))
         (lsp-test-expect-true "code action edit"
                               (search "\"newText\":\"i32\"" wide-response))
         (lsp-test-expect-true "code action changes map"
                               (search (concatenate 'string
                                                    "\"changes\":{\"" uri
                                                    "\":[{\"range\":")
                                       wide-response))
         (lsp-test-expect "code action narrow range is empty"
                          "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":[]}"
                          narrow-response))))))

;;; -------------------------------------------------------------------------------------
;;; Document symbol tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-document-symbols ()
  (let ((uri (lsp-test-uri "symbols.drg"))
        (absent (lsp-test-uri "absent.drg")))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open uri *lsp-test-clean-source*)
                       (lsp-test-request 2 "textDocument/documentSymbol"
                                         (lsp-test-document-params uri))
                       (lsp-test-request 3 "textDocument/documentSymbol"
                                         (lsp-test-document-params absent)))))
      (declare (ignore code))
      (let ((response (lsp-test-find-frame "\"id\":2," frames)))
        (list
         (lsp-test-expect-true "document symbol name"
                               (search "\"name\":\"add\"" response))
         (lsp-test-expect-true "document symbol kind"
                               (search "\"kind\":12" response))
         (lsp-test-expect-true "document symbol detail"
                               (search "\"detail\":\"def-fn\"" response))
         (lsp-test-expect-true "document symbol range"
                               (search "\"range\":{\"start\":{\"line\":0," response))
         (lsp-test-expect-true "document symbol selection range"
                               (search "\"selectionRange\":{" response))
         (lsp-test-expect-true "document symbol children"
                               (search "\"children\":[]" response))
         (lsp-test-expect-true "document symbol unknown document"
                               (search "documentNotOpen"
                                       (lsp-test-find-frame "\"id\":3," frames))))))))

;;; -------------------------------------------------------------------------------------
;;; Hover and definition tests
;;; -------------------------------------------------------------------------------------

(defparameter *lsp-test-declaration-column* 66
  "The 0-based column of the add name of the def-fn of *lsp-test-clean-source*.")

(defparameter *lsp-test-reference-column* 43
  "The 0-based column of the add name of the exports member of the clean source.")

(defun lsp-test-hover-and-definition ()
  (let ((uri (lsp-test-uri "symbols.drg")))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list (lsp-test-open uri *lsp-test-clean-source*)
                       (lsp-test-request 2 "textDocument/hover"
                                         (lsp-test-position-params
                                          uri 0 *lsp-test-declaration-column*))
                       (lsp-test-request 3 "textDocument/hover"
                                         (lsp-test-position-params
                                          uri 0 *lsp-test-reference-column*))
                       (lsp-test-request 4 "textDocument/hover"
                                         (lsp-test-position-params uri 0 5))
                       (lsp-test-request 5 "textDocument/definition"
                                         (lsp-test-position-params
                                          uri 0 *lsp-test-reference-column*))
                       (lsp-test-request 6 "textDocument/definition"
                                         (lsp-test-position-params uri 0 5)))))
      (declare (ignore code))
      (let ((hover (lsp-test-find-frame "\"id\":2," frames))
            (hover-reference (lsp-test-find-frame "\"id\":3," frames))
            (definition (lsp-test-find-frame "\"id\":5," frames)))
        (list
         (lsp-test-expect-true "hover kind"
                               (search "\"kind\":\"markdown\"" hover))
         (lsp-test-expect-true "hover signature"
                               (search "(def-fn add ((x i32) (y i32)) -> i32 ! (pure))" hover))
         (lsp-test-expect-true "hover resolves a reference too"
                               (search "(def-fn add ((x i32) (y i32)) -> i32 ! (pure))"
                                       hover-reference))
         (lsp-test-expect "hover without a declaration is null"
                          "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":null}"
                          (lsp-test-find-frame "\"id\":4," frames))
         (lsp-test-expect-true "definition uri"
                               (search (concatenate 'string
                                                    "\"uri\":\"" uri "\"")
                                       definition))
         (lsp-test-expect-true "definition range"
                               (search "\"range\":{\"start\":{\"line\":0," definition))
         (lsp-test-expect "definition without a declaration is null"
                          "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":null}"
                          (lsp-test-find-frame "\"id\":6," frames)))))))

;;; -------------------------------------------------------------------------------------
;;; Error tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-errors ()
  (let ((uri (lsp-test-uri "errors.drg")))
    (multiple-value-bind (code frames)
        (lsp-test-run-messages
         (append (lsp-test-initialized)
                 (list "{\"jsonrpc\":\"2.0\",\"id\":5,"
                       (lsp-test-request 6 "drogen/bogus")
                       (lsp-test-request 7 "textDocument/formatting"
                                         (lsp-test-document-params uri))
                       (lsp-test-open uri *lsp-test-clean-source*)
                       (lsp-test-close uri)
                       (lsp-test-request 8 "textDocument/formatting"
                                         (lsp-test-document-params uri)))))
      (declare (ignore code))
      (list
       (lsp-test-expect-true "error parse code"
                             (search "\"code\":-32700"
                                     (lsp-test-find-frame "\"id\":null" frames)))
       (lsp-test-expect-true "error unknown method"
                             (search "\"code\":-32601"
                                     (lsp-test-find-frame "\"id\":6," frames)))
       (lsp-test-expect-true "error document not open"
                             (search "documentNotOpen"
                                     (lsp-test-find-frame "\"id\":7," frames)))
       (lsp-test-expect-true "error closed document"
                             (search "documentClosed"
                                     (lsp-test-find-frame "\"id\":8," frames)))))))

;;; -------------------------------------------------------------------------------------
;;; Framing tests
;;; -------------------------------------------------------------------------------------

(defun lsp-test-framing-errors ()
  (let ((results '()))
    (multiple-value-bind (code frames err)
        (lsp-test-run-raw (concatenate 'string
                                       "X-Other: 1" (string #\Return) (string #\Newline)
                                       (string #\Return) (string #\Newline)))
      (declare (ignore frames))
      (setf results
            (append results
                    (list (lsp-test-expect "framing missing length code" 1 code)
                          (lsp-test-expect-true "framing missing length log"
                                                (search "Content-Length" err))))))
    (multiple-value-bind (code frames err)
        (lsp-test-run-raw (concatenate 'string
                                       "Content-Length: nope" (string #\Return)
                                       (string #\Newline)
                                       (string #\Return) (string #\Newline)))
      (declare (ignore frames))
      (setf results
            (append results
                    (list (lsp-test-expect "framing invalid length code" 1 code)
                          (lsp-test-expect-true "framing invalid length log"
                                                (search "Content-Length" err))))))
    (multiple-value-bind (code frames err)
        (lsp-test-run-raw (concatenate 'string
                                       "Content-Length: 50" (string #\Return)
                                       (string #\Newline)
                                       (string #\Return) (string #\Newline)
                                       "{}"))
      (declare (ignore frames err))
      (setf results
            (append results
                    (list (lsp-test-expect "framing short body code" 1 code)))))
    results))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-lsp-tests ()
  (let ((count 0))
    (dolist (result (list (lsp-test-lifecycle)
                          (lsp-test-exit-without-shutdown)
                          (lsp-test-eof-after-shutdown)
                          (lsp-test-before-initialize)
                          (lsp-test-after-shutdown)
                          (lsp-test-diagnostics)
                          (lsp-test-sync-guards)
                          (lsp-test-formatting)
                          (lsp-test-code-actions)
                          (lsp-test-document-symbols)
                          (lsp-test-hover-and-definition)
                          (lsp-test-errors)
                          (lsp-test-framing-errors)))
      (setf count (+ count (if (listp result) (reduce #'+ result) result))))
    count))
