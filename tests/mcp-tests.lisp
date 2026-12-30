;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the Model Context Protocol tool server (#103).
;;;
;;; Every test drives drogen:mcp-handle-line or drogen:mcp-serve in process with string
;;; streams, so the whole server is exercised without spawning a subprocess and without
;;; calling uiop:quit. Request lines are assembled by hand, so the JSON parser and the
;;; compact writer are covered by the same round trip as the tool dispatch.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun mcp-test-fixture (name)
  "The pathname of the conformance fixture NAME, resolved through ASDF."
  (merge-pathnames (make-pathname :directory '(:relative "tests" "conformance" "fixtures")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun mcp-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "mcp test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun mcp-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "mcp test ~A failed: expected a true value" label))
  1)

(defun mcp-test-json-string (text)
  "The JSON string literal for TEXT, escaping backslash, quote, and newline."
  (with-output-to-string (out)
    (write-char #\" out)
    (loop for ch across text
          do (cond ((char= ch #\\) (write-string "\\\\" out))
                   ((char= ch #\") (write-string "\\\"" out))
                   ((char= ch #\Newline) (write-string "\\n" out))
                   (t (write-char ch out))))
    (write-char #\" out)))

(defun mcp-test-request (id method &optional params-text)
  "One JSON-RPC request line with ID, METHOD, and the raw PARAMS-TEXT when given."
  (concatenate 'string
               "{\"jsonrpc\":\"2.0\",\"id\":" (format nil "~D" id)
               ",\"method\":" (mcp-test-json-string method)
               (if params-text (concatenate 'string ",\"params\":" params-text) "")
               "}"))

(defun mcp-test-notification-line (method)
  "One JSON-RPC notification line, which carries no id and expects no answer."
  (concatenate 'string
               "{\"jsonrpc\":\"2.0\",\"method\":" (mcp-test-json-string method) "}"))

(defun mcp-test-call (id tool &optional arguments-text)
  "One tools/call request line for TOOL with the raw ARGUMENTS-TEXT object."
  (mcp-test-request
   id "tools/call"
   (concatenate 'string
                "{\"name\":" (mcp-test-json-string tool)
                (if arguments-text
                    (concatenate 'string ",\"arguments\":" arguments-text)
                    "")
                "}")))

(defun mcp-test-lines (text)
  "The newline separated lines of TEXT, without a trailing empty line."
  (let ((lines '())
        (start 0))
    (loop for index from 0 below (length text)
          when (char= (char text index) #\Newline)
            do (push (subseq text start index) lines)
               (setf start (1+ index)))
    (when (< start (length text))
      (push (subseq text start) lines))
    (nreverse lines)))

(defparameter *mcp-test-source*
  (concatenate 'string
               "(module mcp-probe (version \"0.1\") (exports add) (imports)"
               " (def-fn add ((x i32) (y i32)) -> i32 ! (pure) (i32.add x y)))")
  "A surface module that check, format, expand, query, and build all accept.")

(defparameter *mcp-test-bad-source*
  (concatenate 'string
               "(module mcp-bad (version \"0.1\") (exports add) (imports)"
               " (def-fn add ((x i32)) -> i32 ! (pure) (return 1)))")
  "A surface module whose bare integer literal the reader rejects with DRG-E1005.")

(defun mcp-test-source-arguments (source)
  "The raw arguments object naming SOURCE."
  (concatenate 'string "{\"source\":" (mcp-test-json-string source) "}"))

(defun mcp-test-path-arguments (path)
  "The raw arguments object naming PATH."
  (concatenate 'string "{\"path\":" (mcp-test-json-string path) "}"))

;;; -------------------------------------------------------------------------------------
;;; Protocol tests
;;; -------------------------------------------------------------------------------------

(defun mcp-test-initialize ()
  (let ((line (drogen:mcp-handle-line
               (mcp-test-request 1 "initialize" "{}"))))
    (list
     (mcp-test-expect-true "initialize responses" (stringp line))
     (mcp-test-expect-true "initialize id" (search "\"id\":1" line))
     (mcp-test-expect-true "initialize version"
                           (search "\"protocolVersion\":\"2024-11-05\"" line))
     (mcp-test-expect-true "initialize server name"
                           (search "\"serverInfo\":{\"name\":\"drogen\"" line))
     (mcp-test-expect-true "initialize server version"
                           (search (format nil "\"version\":\"~A\"" (drogen:version)) line))
     (mcp-test-expect-true "initialize capabilities"
                           (search "\"capabilities\":{\"tools\":{}}" line))
     (mcp-test-expect-true "initialize is one line"
                           (not (search (string #\Newline) line))))))

(defun mcp-test-notifications ()
  (let ((lines (list (drogen:mcp-handle-line (mcp-test-notification-line "notifications/initialized"))
                     (drogen:mcp-handle-line (mcp-test-notification-line "ping"))
                     (drogen:mcp-handle-line (mcp-test-notification-line "tools/list")))))
    (mcp-test-expect "notification answers" '(nil nil nil) lines)))

(defun mcp-test-ping ()
  (mcp-test-expect "ping answer"
                   "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}"
                   (drogen:mcp-handle-line (mcp-test-request 7 "ping"))))

(defun mcp-test-tools-list ()
  (let* ((line (drogen:mcp-handle-line (mcp-test-request 2 "tools/list")))
         (names '("drogen_build" "drogen_check" "drogen_expand" "drogen_format"
                  "drogen_pkg_verify" "drogen_query" "drogen_version"))
         (positions (mapcar (lambda (name)
                              (search (concatenate 'string "\"name\":\"" name "\"") line))
                            names)))
    (append
     (list (mcp-test-expect-true "tools/list answers" (stringp line))
           (mcp-test-expect-true "tools/list is one line"
                                 (not (search (string #\Newline) line)))
           (mcp-test-expect-true "tools/list schema"
                                 (search "\"inputSchema\":{\"type\":\"object\"" line))
           (mcp-test-expect "tools/list count" 7
                            (loop for index from 0 below (length line)
                                  count (and (<= (+ index (length "\"name\":\"drogen_"))
                                                 (length line))
                                             (string= "\"name\":\"drogen_"
                                                      line :start2 index
                                                      :end2 (+ index (length "\"name\":\"drogen_")))))))
     (mapcar (lambda (position) (mcp-test-expect-true "tools/list tool present" position))
             positions)
     (list (mcp-test-expect-true "tools/list sorted"
                                 (equal positions (sort (copy-list positions) #'<)))))))

;;; -------------------------------------------------------------------------------------
;;; Tool tests
;;; -------------------------------------------------------------------------------------

(defun mcp-test-tool-version ()
  (let ((line (drogen:mcp-handle-line (mcp-test-call 3 "drogen_version"))))
    (list
     (mcp-test-expect-true "version text" (search "drogen 0.3.0" line))
     (mcp-test-expect-true "version content"
                           (search "\"content\":[{\"type\":\"text\",\"text\":" line))
     (mcp-test-expect-true "version not an error" (search "\"isError\":false" line)))))

(defun mcp-test-tool-check ()
  (let ((ok (drogen:mcp-handle-line
             (mcp-test-call 4 "drogen_check" (mcp-test-source-arguments *mcp-test-source*)))))
    (list
     (mcp-test-expect-true "check ok flag" (search "\"isError\":false" ok))
     (mcp-test-expect-true "check ok status" (search "\\\"status\\\": \\\"ok\\\"" ok))))
  (let ((bad (drogen:mcp-handle-line
              (mcp-test-call 5 "drogen_check"
                             (mcp-test-source-arguments *mcp-test-bad-source*)))))
    (list
     (mcp-test-expect-true "check bad flag" (search "\"isError\":true" bad))
     (mcp-test-expect-true "check bad code" (search "DRG-E1005" bad))))
  (let ((fixture (drogen:mcp-handle-line
                  (mcp-test-call 6 "drogen_check"
                                 (mcp-test-path-arguments
                                  (namestring (mcp-test-fixture "neg-bare-int")))))))
    (list
     (mcp-test-expect-true "check path flag" (search "\"isError\":true" fixture))
     (mcp-test-expect-true "check path code" (search "DRG-E1005" fixture))))
  (let ((missing (drogen:mcp-handle-line
                  (mcp-test-call 7 "drogen_check" "{}"))))
    (mcp-test-expect-true "check without arguments" (search "\"isError\":true" missing))))

(defun mcp-test-tool-format ()
  (let ((line (drogen:mcp-handle-line
               (mcp-test-call 8 "drogen_format" (mcp-test-source-arguments *mcp-test-source*)))))
    (list
     (mcp-test-expect-true "format flag" (search "\"isError\":false" line))
     (mcp-test-expect-true "format canonical" (search "(module mcp-probe" line)))))

(defun mcp-test-tool-expand ()
  (let ((plain (drogen:mcp-handle-line
                (mcp-test-call 9 "drogen_expand" (mcp-test-source-arguments *mcp-test-source*))))
        (traced (drogen:mcp-handle-line
                 (mcp-test-call 10 "drogen_expand"
                                (concatenate 'string
                                             "{\"trace\":true,\"source\":"
                                             (mcp-test-json-string *mcp-test-source*)
                                             "}")))))
    (list
     (mcp-test-expect-true "expand flag" (search "\"isError\":false" plain))
     (mcp-test-expect-true "expand program" (search "(module mcp-probe" plain))
     (mcp-test-expect-true "expand without trace has no trace"
                           (not (search "schema_version" plain)))
     (mcp-test-expect-true "expand trace flag" (search "\"isError\":false" traced))
     (mcp-test-expect-true "expand trace envelope" (search "schema_version" traced))
     (mcp-test-expect-true "expand trace program" (search "(module mcp-probe" traced)))))

(defun mcp-test-tool-query ()
  (let ((line (drogen:mcp-handle-line
               (mcp-test-call 11 "drogen_query" (mcp-test-source-arguments *mcp-test-source*)))))
    (list
     (mcp-test-expect-true "query flag" (search "\"isError\":false" line))
     (mcp-test-expect-true "query record" (search "module_sha256" line)))))

(defun mcp-test-tool-build ()
  (let ((out (namestring (merge-pathnames (format nil "drogen-mcp-test-~D.wat"
                                                  (get-universal-time))
                                          (uiop:temporary-directory)))))
    (unwind-protect
         (let ((line (drogen:mcp-handle-line
                      (mcp-test-call 12 "drogen_build"
                                     (concatenate
                                      'string
                                      "{\"path\":"
                                      (mcp-test-json-string
                                       (namestring (mcp-test-fixture "pos-add")))
                                      ",\"target\":\"wat\",\"out\":"
                                      (mcp-test-json-string out)
                                      "}")))))
           (list
            (mcp-test-expect-true "build flag" (search "\"isError\":false" line))
            (mcp-test-expect-true "build wrote the artifact" (probe-file out))
            (mcp-test-expect-true "build artifact text"
                                  (search "(module" (uiop:read-file-string out)))))
      (ignore-errors (delete-file out)))))

(defun mcp-test-tool-pkg-verify ()
  (let ((directory (merge-pathnames (format nil "drogen-mcp-pkg-~D/" (get-universal-time))
                                    (uiop:temporary-directory))))
    (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                        :if-does-not-exist :ignore))
    (ensure-directories-exist directory)
    (unwind-protect
         (let ((line (drogen:mcp-handle-line
                      (mcp-test-call 13 "drogen_pkg_verify"
                                     (concatenate
                                      'string
                                      "{\"dir\":"
                                      (mcp-test-json-string (namestring directory))
                                      "}")))))
           (list
            (mcp-test-expect-true "pkg verify flag" (search "\"isError\":true" line))
            (mcp-test-expect-true "pkg verify code" (search "DRG-E5001" line))))
      (ignore-errors (uiop:delete-directory-tree directory :validate t
                                                          :if-does-not-exist :ignore)))))

;;; -------------------------------------------------------------------------------------
;;; Error tests
;;; -------------------------------------------------------------------------------------

(defun mcp-test-errors ()
  (let ((bad-json (drogen:mcp-handle-line "{\"jsonrpc\":\"2.0\",\"id\":1,"))
        (unknown-method (drogen:mcp-handle-line (mcp-test-request 20 "drogen/bogus")))
        (unknown-tool (drogen:mcp-handle-line
                       (mcp-test-call 21 "drogen_bogus" "{}")))
        (multi (drogen:mcp-handle-line "{} {}")))
    (list
     (mcp-test-expect-true "parse error code" (search "\"code\":-32700" bad-json))
     (mcp-test-expect-true "parse error id" (search "\"id\":null" bad-json))
     (mcp-test-expect-true "parse error trailing text" (search "\"code\":-32700" multi))
     (mcp-test-expect-true "unknown method code" (search "\"code\":-32601" unknown-method))
     (mcp-test-expect-true "unknown method id" (search "\"id\":20" unknown-method))
     (mcp-test-expect-true "unknown tool code" (search "\"code\":-32602" unknown-tool))
     (mcp-test-expect-true "unknown tool id" (search "\"id\":21" unknown-tool)))))

;;; -------------------------------------------------------------------------------------
;;; Server loop test
;;; -------------------------------------------------------------------------------------

(defun mcp-test-serve ()
  (let* ((input (make-string-input-stream
                 (concatenate 'string
                              (mcp-test-request 1 "initialize" "{}") (string #\Newline)
                              (string #\Newline)
                              (mcp-test-notification-line "notifications/initialized")
                              (string #\Newline)
                              (mcp-test-request 2 "ping") (string #\Newline)
                              (mcp-test-call 3 "drogen_version") (string #\Newline))))
         (output (make-string-output-stream)))
    (drogen:mcp-serve input output)
    (let ((lines (mcp-test-lines (get-output-stream-string output))))
      (list
       (mcp-test-expect "serve line count" 3 (length lines))
       (mcp-test-expect-true "serve initialize"
                             (search "\"protocolVersion\":\"2024-11-05\"" (first lines)))
       (mcp-test-expect "serve ping"
                        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}"
                        (second lines))
       (mcp-test-expect-true "serve version"
                             (search "drogen 0.3.0" (third lines)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-mcp-tests ()
  (let ((count 0))
    (dolist (result (list (mcp-test-initialize)
                          (mcp-test-notifications)
                          (mcp-test-ping)
                          (mcp-test-tools-list)
                          (mcp-test-tool-version)
                          (mcp-test-tool-check)
                          (mcp-test-tool-format)
                          (mcp-test-tool-expand)
                          (mcp-test-tool-query)
                          (mcp-test-tool-build)
                          (mcp-test-tool-pkg-verify)
                          (mcp-test-errors)
                          (mcp-test-serve)))
      (setf count (+ count (if (listp result) (reduce #'+ result) result))))
    count))
