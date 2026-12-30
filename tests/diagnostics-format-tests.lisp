;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the canonical diagnostic serializers (#23).
;;;
;;; The serializers of src/diagnostics-format.lisp must emit the JSON envelope and the
;;; S-expression mirror defined by docs/DIAGNOSTICS.md, deterministically, and with no
;;; dependence on the order of the input list. Every check increments *check-count* on
;;; success and signals on failure, through the expect helpers of
;;; tests/reader-printer-tests.lisp, which loads earlier in the serial drogen/tests
;;; system.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun df-span (file byte-start byte-end)
  "A two column span on line 2, used by the serializer tests."
  (drogen::make-span file byte-start byte-end 2 6 2 byte-end))

(defun df-diag (code &key (severity :error) (stage "reader") span expected found
                     (message "") repair-hint)
  "One diagnostic built for the serializer tests."
  (drogen::make-diagnostic :severity severity
                           :code code
                           :stage stage
                           :span span
                           :expected expected
                           :found found
                           :message message
                           :repair-hint repair-hint))

(defun df-contains-p (text needle)
  "True when NEEDLE occurs inside TEXT."
  (not (null (search needle text))))

(defun df-count-occurrences (text needle)
  "How many times NEEDLE occurs inside TEXT."
  (let ((count 0)
        (start 0))
    (loop
      (let ((position (search needle text :start2 start)))
        (when (null position)
          (return count))
        (incf count)
        (setf start (+ position (length needle)))))))

(defun df-paren-balance (text)
  "Unmatched opening parens in TEXT, which must carry no parens inside its strings."
  (let ((depth 0))
    (loop for ch across text
          do (cond ((char= ch #\() (incf depth))
                   ((char= ch #\)) (decf depth))))
    depth))

(defun df-sample-repair-hint (span)
  "A mechanical insert hint pointing at the end of SPAN."
  (list :kind :insert
        :summary "Append an explicit width suffix such as i32 or u64."
        :edits (list (list :span span :replacement "i32"))))

;;; -------------------------------------------------------------------------------------
;;; Empty diagnostic list
;;; -------------------------------------------------------------------------------------

(defun df-check-empty ()
  (let ((json (drogen:format-diagnostics-json '()))
        (sexp (drogen:format-diagnostics-sexp '())))
    (expect-true "empty json: schema_version is 0.1"
                 (df-contains-p json "\"schema_version\": \"0.1\""))
    (expect-true "empty json: status is ok"
                 (df-contains-p json "\"status\": \"ok\""))
    (expect-true "empty json: diagnostics is an empty array"
                 (df-contains-p json "\"diagnostics\": []"))
    (expect-true "empty sexp: schema-version is 0.1"
                 (df-contains-p sexp "(schema-version \"0.1\")"))
    (expect-true "empty sexp: status is ok"
                 (df-contains-p sexp "(status ok)"))
    (expect-equal "empty sexp: parens balance" 0 (df-paren-balance sexp)))
  t)

;;; -------------------------------------------------------------------------------------
;;; One error record, in both encodings
;;; -------------------------------------------------------------------------------------

(defun df-check-error-record ()
  (let* ((span (df-span "src/main.drg" 27 31))
         (diag (df-diag "DRG-E1005"
                        :span span
                        :expected '("integer" "width-suffix")
                        :found "integer-literal-without-suffix"
                        :message "Integer literal requires an explicit width suffix."
                        :repair-hint (df-sample-repair-hint span)))
         (json (drogen:format-diagnostics-json (list diag)))
         (sexp (drogen:format-diagnostics-sexp (list diag))))
    (dolist (needle (list "\"schema_version\": \"0.1\""
                          "\"status\": \"error\""
                          "\"severity\": \"error\""
                          "\"code\": \"DRG-E1005\""
                          "\"stage\": \"reader\""
                          "\"span\": {"
                          "\"byte_start\": 27"
                          "\"byte_end\": 31"
                          "\"line_start\": 2"
                          "\"col_start\": 6"
                          "\"line_end\": 2"
                          "\"col_end\": 31"
                          "\"expected\": ["
                          "\"found\": \"integer-literal-without-suffix\""
                          "\"message\": \"Integer literal requires an explicit width suffix.\""
                          "\"context\": {}"
                          "\"repair_hint\": {"
                          "\"kind\": \"insert\""
                          "\"replacement\": \"i32\""))
      (expect-true (format nil "json record carries ~A" needle)
                   (df-contains-p json needle)))
    (dolist (needle (list "(schema-version \"0.1\")"
                          "(status error)"
                          "(severity error)"
                          "(code \"DRG-E1005\")"
                          "(stage reader)"
                          "(span (file \"src/main.drg\")"
                          "(byte-start 27)"
                          "(byte-end 31)"
                          "(expected (\"integer\" \"width-suffix\"))"
                          "(found \"integer-literal-without-suffix\")"
                          "(context ())"
                          "(repair-hint"
                          "(kind insert)"
                          "(replacement \"i32\")"))
      (expect-true (format nil "sexp record carries ~A" needle)
                   (df-contains-p sexp needle)))
    (expect-equal "sexp record: parens balance" 0 (df-paren-balance sexp)))
  t)

;;; -------------------------------------------------------------------------------------
;;; String escaping
;;; -------------------------------------------------------------------------------------

(defun df-check-escaping ()
  (let* ((message (concatenate 'string
                               "quote:\" backslash:\\ newline:" (string #\Newline)
                               " tab:" (string #\Tab)
                               " bell:" (string (code-char 7))))
         (diag (df-diag "DRG-E1006" :span (df-span "src/main.drg" 0 1) :message message))
         (json (drogen:format-diagnostics-json (list diag)))
         (sexp (drogen:format-diagnostics-sexp (list diag))))
    (expect-true "json escaping: double quote becomes \\\""
                 (df-contains-p json "quote:\\\""))
    (expect-true "json escaping: backslash becomes \\\\"
                 (df-contains-p json "backslash:\\\\"))
    (expect-true "json escaping: newline becomes \\n"
                 (df-contains-p json "newline:\\n"))
    (expect-true "json escaping: tab becomes \\t"
                 (df-contains-p json "tab:\\t"))
    (expect-true "json escaping: control character becomes \\u0007"
                 (df-contains-p json "bell:\\u0007"))
    (expect-true "json escaping: no raw tab survives"
                 (not (df-contains-p json (string #\Tab))))
    (expect-true "json escaping: no raw control character survives"
                 (not (df-contains-p json (string (code-char 7)))))
    (expect-true "json escaping: no raw newline survives inside the message"
                 (not (df-contains-p json (concatenate 'string "newline:" (string #\Newline)))))
    (expect-true "sexp escaping: control character becomes \\u0007"
                 (df-contains-p sexp "bell:\\u0007"))
    (expect-true "sexp escaping: double quote becomes \\\""
                 (df-contains-p sexp "quote:\\\""))
    (expect-equal "sexp escaping: parens balance" 0 (df-paren-balance sexp)))
  t)

;;; -------------------------------------------------------------------------------------
;;; Deterministic ordering
;;; -------------------------------------------------------------------------------------

(defun df-check-ordering ()
  (let* ((first-diag (df-diag "DRG-E1001" :span (df-span "src/b.drg" 0 4)))
         (second-diag (df-diag "DRG-E1002" :span (df-span "src/a.drg" 5 9)))
         (third-diag (df-diag "DRG-E1003" :span (df-span "src/a.drg" 2 4)))
         (diags (list first-diag second-diag third-diag))
         (sorted (drogen:sort-diagnostics diags)))
    (expect-equal "sort key is file, byte start, byte end, then code"
                  '("DRG-E1003" "DRG-E1002" "DRG-E1001")
                  (mapcar #'drogen:diagnostic-code sorted))
    (expect-equal "sort is stable for equal keys"
                  '("first" "second")
                  (mapcar #'drogen:diagnostic-message
                          (drogen:sort-diagnostics
                           (list (df-diag "DRG-E2001"
                                          :span (df-span "src/a.drg" 3 4)
                                          :message "first")
                                 (df-diag "DRG-E2001"
                                          :span (df-span "src/a.drg" 3 4)
                                          :message "second")))))
    (expect-equal "json output ignores the input order"
                  (drogen:format-diagnostics-json diags)
                  (drogen:format-diagnostics-json (reverse diags)))
    (expect-equal "sexp output ignores the input order"
                  (drogen:format-diagnostics-sexp diags)
                  (drogen:format-diagnostics-sexp (reverse diags)))
    (expect-equal "json output is identical across repeated calls"
                  (drogen:format-diagnostics-json diags)
                  (drogen:format-diagnostics-json diags))
    (expect-equal "sexp output is identical across repeated calls"
                  (drogen:format-diagnostics-sexp diags)
                  (drogen:format-diagnostics-sexp diags))
    (let ((json (drogen:format-diagnostics-json diags)))
      (expect-true "json lists the src/a.drg records before the src/b.drg record"
                   (< (or (search "src/a.drg" json) 100000)
                      (or (search "src/b.drg" json) -1)))
      (expect-true "json lists DRG-E1003 before DRG-E1002"
                   (< (or (search "DRG-E1003" json) 100000)
                      (or (search "DRG-E1002" json) -1)))
      (expect-true "json lists DRG-E1002 before DRG-E1001"
                   (< (or (search "DRG-E1002" json) 100000)
                      (or (search "DRG-E1001" json) -1)))))
  t)

;;; -------------------------------------------------------------------------------------
;;; S-expression shape
;;; -------------------------------------------------------------------------------------

(defun df-check-sexp-shape ()
  (let* ((span (df-span "src/main.drg" 27 31))
         (diags (list (df-diag "DRG-E1005"
                               :span span
                               :expected '("integer" "width-suffix")
                               :found "integer-literal-without-suffix"
                               :message "Integer literal requires an explicit width suffix."
                               :repair-hint (df-sample-repair-hint span))
                      (df-diag "DRG-E3003"
                               :stage "checker"
                               :span span
                               :expected "i32"
                               :found "f64"
                               :message "Argument has type f64 where i32 is required.")))
         (sexp (drogen:format-diagnostics-sexp diags)))
    (expect-equal "sexp: parens balance" 0 (df-paren-balance sexp))
    (expect-equal "sexp: one severity member per record"
                  2
                  (df-count-occurrences sexp "(severity "))
    (expect-equal "sexp: a nil repair hint is written as nil"
                  1
                  (df-count-occurrences sexp "(repair-hint nil)"))
    (expect-equal "sexp: repeated calls are identical"
                  sexp
                  (drogen:format-diagnostics-sexp diags))
    (expect-true "sexp: the checker record keeps its stage symbol"
                 (df-contains-p sexp "(stage checker)"))
    (expect-true "sexp: a string detail stays a string"
                 (df-contains-p sexp "(expected \"i32\")")))
  t)

;;; -------------------------------------------------------------------------------------
;;; Default code
;;;
;;; A diagnostic built without an explicit code carries the unspecified fallback code
;;; DRG-E0000 of docs/DIAGNOSTICS.md section 4.0, in the record and in both encodings.
;;; -------------------------------------------------------------------------------------

(defun df-check-default-code ()
  (let* ((diag (drogen::make-diagnostic))
         (json (drogen:format-diagnostics-json (list diag)))
         (sexp (drogen:format-diagnostics-sexp (list diag))))
    (expect-equal "default diagnostic: code is DRG-E0000"
                  "DRG-E0000"
                  (drogen:diagnostic-code diag))
    (expect-true "default diagnostic: json carries the DRG-E0000 code"
                 (df-contains-p json "\"code\": \"DRG-E0000\""))
    (expect-true "default diagnostic: sexp carries the DRG-E0000 code"
                 (df-contains-p sexp "(code \"DRG-E0000\")"))
    (expect-equal "default diagnostic: sexp parens balance" 0 (df-paren-balance sexp)))
  t)

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-diagnostics-format-tests ()
  "Run every diagnostic serializer check and return the number of checks that passed."
  (let ((*check-count* 0))
    (df-check-empty)
    (df-check-error-record)
    (df-check-escaping)
    (df-check-ordering)
    (df-check-sexp-shape)
    (df-check-default-code)
    (when (zerop *check-count*)
      (error "diagnostic serializer checks produced no checks"))
    *check-count*))
