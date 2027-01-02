;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Canonical single pass S-expression reader.
;;;
;;; The reader never signals on malformed input. It returns the nodes it managed to read
;;; together with a list of structured diagnostics. Every diagnostic uses one of the reader
;;; codes from the stable error code registry:
;;;
;;;   DRG-E1001  invalid UTF-8
;;;   DRG-E1002  unexpected end of input inside a form or literal
;;;   DRG-E1003  mismatched delimiter
;;;   DRG-E1004  disallowed reader macro or character
;;;   DRG-E1005  invalid numeric literal
;;;   DRG-E1006  unknown string escape sequence

;;; -------------------------------------------------------------------------------------
;;; Character classification
;;; -------------------------------------------------------------------------------------

(defun whitespace-char-p (ch)
  (or (char= ch #\Space)
      (char= ch #\Tab)
      (char= ch #\Newline)
      (char= ch #\Return)
      (char= ch #\Page)))

(defun delimiter-char-p (ch)
  (or (char= ch #\()
      (char= ch #\))
      (char= ch #\[)
      (char= ch #\])))

(defun atom-terminator-p (ch)
  (or (whitespace-char-p ch)
      (delimiter-char-p ch)
      (char= ch #\")
      (char= ch #\;)
      (char= ch #\#)))

(defun ascii-lower-p (ch)
  (and (char>= ch #\a) (char<= ch #\z)))

(defun ascii-digit-p (ch)
  (and (char>= ch #\0) (char<= ch #\9)))

(defun name-start-char-p (ch)
  (or (ascii-lower-p ch) (char= ch #\_)))

(defun name-dot-p (ch)
  (char= ch #\.))

(defun name-char-p (ch)
  (or (name-start-char-p ch)
      (ascii-digit-p ch)
      (char= ch #\-)
      (name-dot-p ch)))

(defun utf8-byte-count (ch)
  (let ((code (char-code ch)))
    (cond ((< code #x80) 1)
          ((< code #x800) 2)
          ((< code #x10000) 3)
          (t 4))))

;;; -------------------------------------------------------------------------------------
;;; Reader state and low level scanning
;;; -------------------------------------------------------------------------------------

(defstruct reader-state
  (source "" :type string)
  (length 0 :type integer)
  (file "<input>" :type string)
  (index 0 :type integer)
  (byte 0 :type integer)
  (line 1 :type integer)
  (col 1 :type integer)
  (diagnostics nil))

(defun rs-peek (state)
  (if (< (reader-state-index state) (reader-state-length state))
      (char (reader-state-source state) (reader-state-index state))
      nil))

(defun rs-advance (state)
  (let ((ch (rs-peek state)))
    (when ch
      (incf (reader-state-index state))
      (incf (reader-state-byte state) (utf8-byte-count ch))
      (if (char= ch #\Newline)
          (progn
            (incf (reader-state-line state))
            (setf (reader-state-col state) 1))
          (incf (reader-state-col state))))
    ch))

(defun rs-mark (state)
  (list (reader-state-byte state)
        (reader-state-line state)
        (reader-state-col state)))

(defun rs-span (state mark)
  (make-span (reader-state-file state)
             (first mark)
             (reader-state-byte state)
             (second mark)
             (third mark)
             (reader-state-line state)
             (reader-state-col state)))

(defun rs-diagnose (state mark code message &key expected found repair-hint)
  (let ((diag (make-diagnostic
               :severity :error
               :code code
               :stage "reader"
               :span (rs-span state mark)
               :expected expected
               :found found
               :message message
               :repair-hint repair-hint)))
    (push diag (reader-state-diagnostics state))
    nil))

(defun rs-node (state mark kind value)
  (make-ast-node kind value (rs-span state mark)))

(defun scan-atom (state)
  (let ((chars '()))
    (loop while (let ((ch (rs-peek state)))
                  (and ch (not (atom-terminator-p ch))))
          do (push (rs-advance state) chars))
    (coerce (nreverse chars) 'string)))

(defun skip-trivia (state)
  (loop
    (let ((ch (rs-peek state)))
      (cond
        ((null ch) (return))
        ((whitespace-char-p ch) (rs-advance state))
        ((char= ch #\;)
         (let ((next (if (< (1+ (reader-state-index state)) (reader-state-length state))
                         (char (reader-state-source state)
                               (1+ (reader-state-index state)))
                         nil)))
           (if (and next (char= next #\;))
               (progn
                 (rs-advance state)
                 (rs-advance state)
                 (loop while (let ((c (rs-peek state)))
                               (and c (not (char= c #\Newline))))
                       do (rs-advance state)))
               (let ((mark (rs-mark state)))
                 (rs-advance state)
                 (rs-diagnose state mark "DRG-E1004"
                              "Semicolon terminators are not part of the accepted surface."
                              :expected "a ;; comment or a form"
                              :found ";"
                              :repair-hint "write comments with two semicolons (;;) to end of line")))))
        (t (return))))))

;;; -------------------------------------------------------------------------------------
;;; Symbol names
;;; -------------------------------------------------------------------------------------

(defun valid-name-p (text)
  (let ((n (length text)))
    (and (> n 0)
         (name-start-char-p (char text 0))
         (not (char= (char text (1- n)) #\-))
         (not (name-dot-p (char text (1- n))))
         (loop for i from 0 below n
               always (name-char-p (char text i)))
         (loop for i from 0 below (1- n)
               never (and (char= (char text i) #\-)
                          (char= (char text (1+ i)) #\-)))
         (loop for i from 0 below (1- n)
               never (and (name-dot-p (char text i))
                          (name-dot-p (char text (1+ i))))))))

(defun valid-bound-param-token-p (text)
  "True when TEXT is a valid lowercase name followed by a single trailing colon,
   the surface syntax of a bounded generic type parameter such as t: in [t: eq]."
  (let ((n (length text)))
    (and (> n 1)
         (char= (char text (1- n)) #\:)
         (valid-name-p (subseq text 0 (1- n))))))

(defun valid-symbol-name-p (text)
  "True when TEXT is a name, or a chain of at most three names joined by qualifier slashes.
   The two segment form is the module qualified reference of docs/SPEC.md section 4.6 and the
   type qualified reference of docs/ASSOCIATED_FUNCTIONS.md section 2.5, and the three
   segment form is the module qualified associated function of that same section."
  (let* ((n (length text))
         (slash (and (> n 0) (position #\/ text)))
         (tail (and slash (position #\/ text :start (1+ slash))))
         (tail2 (and tail (position #\/ text :start (1+ tail)))))
    (cond
      ((zerop n) nil)
      ((and tail2) nil)
      ((and slash tail)
       (and (valid-name-p (subseq text 0 slash))
            (valid-name-p (subseq text (1+ slash) tail))
            (valid-name-p (subseq text (1+ tail)))))
      (slash (and (valid-name-p (subseq text 0 slash))
                  (valid-name-p (subseq text (1+ slash)))))
      (t (valid-name-p text)))))

;;; -------------------------------------------------------------------------------------
;;; Numeric literals
;;; -------------------------------------------------------------------------------------

(defun numeric-atom-p (text)
  (let ((n (length text)))
    (and (> n 0)
         (or (ascii-digit-p (char text 0))
             (and (char= (char text 0) #\-)
                  (> n 1)
                  (ascii-digit-p (char text 1)))))))

(defun split-number-suffix (text)
  (let ((n (length text)))
    (dolist (suffix '("i32" "i64" "u32" "u64" "f32" "f64") (values text nil))
      (let ((width (length suffix)))
        (when (and (>= n width)
                   (string= text suffix :start1 (- n width)))
          (return-from split-number-suffix
            (values (subseq text 0 (- n width)) suffix)))))))

(defun valid-exponent-p (expo)
  (let ((n (length expo)))
    (and (> n 0)
         (let ((body (if (member (char expo 0) '(#\+ #\-))
                         (subseq expo 1)
                         expo)))
           (and (> (length body) 0)
                (every #'ascii-digit-p body))))))

(defun valid-float-tail-p (tail)
  (let ((epos (position-if (lambda (c) (or (char= c #\e) (char= c #\E))) tail)))
    (if epos
        (let ((mantissa (subseq tail 0 epos))
              (expo (subseq tail (1+ epos))))
          (and (> (length mantissa) 0)
               (every #'ascii-digit-p mantissa)
               (valid-exponent-p expo)))
        (and (> (length tail) 0)
             (every #'ascii-digit-p tail)))))

(defun valid-float-body-p (body)
  (let* ((n (length body))
         (negative (and (> n 0) (char= (char body 0) #\-)))
         (bare (if negative (subseq body 1) body))
         (dot (position #\. bare)))
    (and (> (length bare) 0)
         dot
         (> dot 0)
         (< dot (1- (length bare)))
         (every #'ascii-digit-p (subseq bare 0 dot))
         (valid-float-tail-p (subseq bare (1+ dot))))))

(defun int-in-range-p (value suffix)
  (cond
    ((string= suffix "i32") (and (<= -2147483648 value) (<= value 2147483647)))
    ((string= suffix "i64") (and (<= -9223372036854775808 value)
                                 (<= value 9223372036854775807)))
    ((string= suffix "u32") (and (<= 0 value) (<= value 4294967295)))
    ((string= suffix "u64") (and (<= 0 value) (<= value 18446744073709551615)))
    (t nil)))

(defun bad-int-literal (state mark text message)
  (rs-diagnose state mark "DRG-E1005"
               message
               :expected "an integer literal with an explicit width suffix"
               :found text
               :repair-hint "write a literal such as 42i32 or 42u64"))

(defun read-int-literal (state mark text body suffix)
  (let* ((negative (and (> (length body) 0) (char= (char body 0) #\-)))
         (digits (if negative (subseq body 1) body))
         (unsigned (or (string= suffix "u32") (string= suffix "u64"))))
    (cond
      ((zerop (length digits))
       (bad-int-literal state mark text "Integer literal has no digits."))
      ((not (every #'ascii-digit-p digits))
       (bad-int-literal state mark text
                        "Integer literal contains characters that are not digits."))
      ((and (> (length digits) 1) (char= (char digits 0) #\0))
       (bad-int-literal state mark text
                        "Integer literal must not have leading zeros."))
      ((and unsigned negative)
       (bad-int-literal state mark text "Unsigned literals cannot be negative."))
      (t
       (let ((magnitude (ignore-errors (parse-integer digits))))
         (if (null magnitude)
             (bad-int-literal state mark text "Integer literal is out of range.")
             (let ((value (if negative (- magnitude) magnitude)))
               (if (int-in-range-p value suffix)
                   (rs-node state mark :int (list :type suffix :value value))
                   (bad-int-literal
                    state mark text
                    (format nil "Integer literal does not fit in type ~A." suffix))))))))))

(defun bare-number-suffix (text)
  "The width suffix that turns the suffixless numeric literal TEXT into a valid literal,
   or NIL when no single suffix makes TEXT valid. A float body takes f64, and an integer
   body takes i32, or i64 when its magnitude is past the i32 range."
  (cond
    ((valid-float-body-p text) "f64")
    (t
     (let* ((n (length text))
            (negative (and (> n 0) (char= (char text 0) #\-)))
            (digits (if negative (subseq text 1) text)))
       (when (and (> (length digits) 0)
                  (every #'ascii-digit-p digits)
                  (or (= (length digits) 1)
                      (not (char= (char digits 0) #\0))))
         (let* ((magnitude (ignore-errors (parse-integer digits)))
                (value (and magnitude (if negative (- magnitude) magnitude))))
           (cond
             ((null value) nil)
             ((int-in-range-p value "i32") "i32")
             ((int-in-range-p value "i64") "i64")
             (t nil))))))))

(defun bare-number-repair-hint (state text)
  "The repair hint for a numeric literal TEXT that carries no width suffix.
   When one suffix turns TEXT into a valid literal the hint is a structured insert hint
   whose single edit places that suffix at the end of the literal, so an agent can apply
   it without parsing any prose. Otherwise the hint is the plain rewrite summary, since
   no mechanical repair is known."
  (let ((suffix (bare-number-suffix text)))
    (if (null suffix)
        "add an explicit width suffix such as i32 or i64"
        (list :kind "insert"
              :summary (format nil "Append the width suffix ~A to the literal ~A."
                               suffix text)
              :edits (list (list :span (rs-span state (rs-mark state))
                                 :replacement suffix))))))

(defun read-number (state mark text)
  (multiple-value-bind (body suffix) (split-number-suffix text)
    (cond
      ((null suffix)
       (rs-diagnose state mark "DRG-E1005"
                    "Numeric literal must carry an explicit width suffix."
                    :expected "int or float literal with a width suffix"
                    :found text
                    :repair-hint (bare-number-repair-hint state text)))
      ((or (string= suffix "f32") (string= suffix "f64"))
       (if (valid-float-body-p body)
           (rs-node state mark :float (list :type suffix :raw body))
           (rs-diagnose state mark "DRG-E1005"
                        "Float literal is malformed."
                        :expected "digits, a decimal point, digits, and an optional exponent"
                        :found text
                        :repair-hint "write a float such as 3.14f64")))
      (t (read-int-literal state mark text body suffix)))))

;;; -------------------------------------------------------------------------------------
;;; Tokens
;;; -------------------------------------------------------------------------------------

(defun read-atom (state)
  (let* ((mark (rs-mark state))
         (text (scan-atom state)))
    (cond
      ((zerop (length text))
       (rs-advance state)
       (rs-diagnose state mark "DRG-E1004"
                    "Character is not part of the accepted surface."
                    :expected "a form, symbol, or literal"
                    :found "unexpected character"
                    :repair-hint "remove the character"))
      ((numeric-atom-p text) (read-number state mark text))
      ((string= text "->") (rs-node state mark :symbol text))
      ((string= text "!") (rs-node state mark :symbol text))
      ((valid-bound-param-token-p text) (rs-node state mark :symbol text))
      ((valid-symbol-name-p text) (rs-node state mark :symbol text))
      (t
       (rs-diagnose state mark "DRG-E1004"
                    "Symbol contains characters that are not permitted."
                    :expected "a lowercase symbol name as defined by SPEC section 2.3"
                    :found text
                    :repair-hint "use lowercase ASCII letters, digits, hyphens, underscores, non-leading single interior dots, and at most two qualifier slashes")))))

(defun read-keyword (state)
  (let ((mark (rs-mark state)))
    (rs-advance state)
    (let ((text (scan-atom state)))
      (cond
        ((zerop (length text))
         (rs-diagnose state mark "DRG-E1005"
                      "Keyword name is missing."
                      :expected "a symbol name after the colon"
                      :found ":"
                      :repair-hint "write a keyword such as :field"))
        ((valid-symbol-name-p text)
         (rs-node state mark :keyword text))
        (t
         (rs-diagnose state mark "DRG-E1004"
                      "Keyword name contains characters that are not permitted."
                      :expected "a lowercase symbol name as defined by SPEC section 2.3"
                      :found (concatenate 'string ":" text)
                      :repair-hint "use lowercase ASCII letters, digits, hyphens, and underscores"))))))

(defun read-unicode-escape (state string-mark)
  (if (not (and (rs-peek state) (char= (rs-peek state) #\{)))
      (progn
        (rs-diagnose state string-mark "DRG-E1006"
                     "Unicode escape must be written as \\u{HEX}."
                     :expected "\\u{HEX}"
                     :found "\\u"
                     :repair-hint "write an escape such as \\u{0041}")
        (values 0 nil))
      (progn
        (rs-advance state)
        (let ((hex '())
              (done nil)
              (eof nil))
          (loop while (not done)
                do (let ((ch (rs-peek state)))
                     (cond
                       ((null ch) (setf done t eof t))
                       ((char= ch #\}) (rs-advance state) (setf done t))
                       (t (push (rs-advance state) hex)))))
          (if eof
              (progn
                (rs-diagnose state string-mark "DRG-E1002"
                             "Input ends inside a unicode escape."
                             :expected "}"
                             :found "end of input"
                             :repair-hint "close the escape with a closing brace")
                (values 0 nil))
              (let ((text (coerce (nreverse hex) 'string)))
                (cond
                  ((or (zerop (length text))
                       (> (length text) 6)
                       (not (every (lambda (c) (digit-char-p c 16)) text)))
                   (rs-diagnose state string-mark "DRG-E1006"
                                "Unicode escape must contain one to six hexadecimal digits."
                                :expected "\\u{HEX}"
                                :found (format nil "\\u{~A}" text)
                                :repair-hint "write an escape such as \\u{0041}")
                   (values 0 nil))
                  (t
                   (let ((codepoint (parse-integer text :radix 16)))
                     (if (or (> codepoint #x10FFFF)
                             (and (>= codepoint #xD800) (<= codepoint #xDFFF)))
                         (progn
                           (rs-diagnose
                            state string-mark "DRG-E1006"
                            "Unicode escape is outside the scalar value range."
                            :expected "a code point from U+0000 to U+10FFFF"
                            :found (format nil "\\u{~A}" text)
                            :repair-hint "use a code point outside the surrogate range")
                           (values 0 nil))
                         (values codepoint t)))))))))))

(defun read-string-literal (state)
  (let ((mark (rs-mark state))
        (chars '())
        (done nil)
        (ok t))
    (rs-advance state)
    (loop while (not done)
          do (let ((ch (rs-peek state)))
               (cond
                 ((null ch)
                  (rs-diagnose state mark "DRG-E1002"
                               "Input ends inside a string literal."
                               :expected "a closing double quote"
                               :found "end of input"
                               :repair-hint "add the missing closing double quote")
                  (setf done t ok nil))
                 ((char= ch #\")
                  (rs-advance state)
                  (setf done t))
                 ((char= ch #\\)
                  (let ((escape-mark (rs-mark state)))
                    (rs-advance state)
                    (let ((esc (rs-peek state)))
                      (cond
                        ((null esc)
                         (rs-diagnose state mark "DRG-E1002"
                                      "Input ends inside a string escape."
                                      :expected "an escape character"
                                      :found "end of input"
                                      :repair-hint "add the missing closing double quote")
                         (setf done t ok nil))
                        ((char= esc #\\) (rs-advance state) (push #\\ chars))
                        ((char= esc #\") (rs-advance state) (push #\" chars))
                        ((char= esc #\n) (rs-advance state) (push #\Newline chars))
                        ((char= esc #\t) (rs-advance state) (push #\Tab chars))
                        ((char= esc #\r) (rs-advance state) (push #\Return chars))
                        ((char= esc #\u)
                         (rs-advance state)
                         (multiple-value-bind (codepoint good)
                             (read-unicode-escape state mark)
                           (if good
                               (push (code-char codepoint) chars)
                               (setf ok nil))))
                        (t
                         (rs-advance state)
                         (rs-diagnose state escape-mark "DRG-E1006"
                                      "Unknown escape sequence in string literal."
                                      :expected "one of \\\\, \\\", \\n, \\t, \\r, or \\u{HEX}"
                                      :found (format nil "\\~C" esc)
                                      :repair-hint "use a supported escape or remove the backslash")
                         (setf ok nil))))))
                 (t (push (rs-advance state) chars)))))
    (when ok
      (rs-node state mark :string (coerce (nreverse chars) 'string)))))

(defun valid-byte-token-p (text)
  (and (> (length text) 0)
       (<= (length text) 3)
       (every #'ascii-digit-p text)
       (let ((value (ignore-errors (parse-integer text))))
         (and value (<= 0 value 255)))))

(defun read-byte-vector (state open-mark)
  (rs-advance state)
  (let ((items '())
        (done nil)
        (ok t))
    (loop while (not done)
          do (skip-trivia state)
             (let ((ch (rs-peek state)))
               (cond
                 ((null ch)
                  (rs-diagnose state open-mark "DRG-E1002"
                               "Input ends inside a byte vector."
                               :expected "]"
                               :found "end of input"
                               :repair-hint "add the missing closing bracket")
                  (setf done t ok nil))
                 ((char= ch #\])
                  (rs-advance state)
                  (setf done t))
                 (t
                  (let* ((mark (rs-mark state))
                         (text (scan-atom state)))
                    (cond
                      ((zerop (length text))
                       (rs-advance state)
                       (rs-diagnose state mark "DRG-E1005"
                                    "Byte vector element must be an integer from 0 to 255."
                                    :expected "a byte value"
                                    :found (format nil "~C" ch)
                                    :repair-hint "write decimal byte values such as #b[0 1 255]")
                       (setf ok nil))
                      ((valid-byte-token-p text)
                       (push (parse-integer text) items))
                      (t
                       (rs-diagnose state mark "DRG-E1005"
                                    "Byte vector element must be an integer from 0 to 255."
                                    :expected "a byte value"
                                    :found text
                                    :repair-hint "write decimal byte values such as #b[0 1 255]")
                       (setf ok nil))))))))
    (when ok
      (rs-node state open-mark :bytes (nreverse items)))))

(defun read-dispatch (state)
  (let ((mark (rs-mark state)))
    (rs-advance state)
    (if (null (rs-peek state))
        (rs-diagnose state mark "DRG-E1002"
                     "Input ends after a hash dispatch character."
                     :expected "#t, #f, #unit, or #b[...]"
                     :found "end of input"
                     :repair-hint "write #t, #f, #unit, or #b[...]")
        (let ((text (scan-atom state)))
          (cond
            ((string= text "t") (rs-node state mark :bool t))
            ((string= text "f") (rs-node state mark :bool nil))
            ((string= text "unit") (rs-node state mark :unit :unit))
            ((string= text "b")
             (if (and (rs-peek state) (char= (rs-peek state) #\[))
                 (read-byte-vector state mark)
                 (rs-diagnose state mark "DRG-E1004"
                              "Byte vector must be written as #b[...]."
                              :expected "#b[...]"
                              :found (format nil "#~A" text)
                              :repair-hint "write the bytes between square brackets")))
            (t
             (rs-diagnose state mark "DRG-E1004"
                          "Hash dispatch is not part of the accepted surface."
                          :expected "#t, #f, #unit, or #b[...]"
                          :found (format nil "#~A" text)
                          :repair-hint "remove the reader macro")))))))

(declaim (ftype (function (t) t) read-node))

(defun read-list-like (state kind)
  (let* ((mark (rs-mark state))
         (close (if (eq kind :list) #\) #\]))
         (items '())
         (done nil)
         (ok t))
    (rs-advance state)
    (loop while (not done)
          do (skip-trivia state)
             (let ((ch (rs-peek state)))
               (cond
                 ((null ch)
                  (rs-diagnose state mark "DRG-E1002"
                               "Input ends inside a form."
                               :expected (string close)
                               :found "end of input"
                               :repair-hint "add the missing closing delimiter")
                  (setf done t ok nil))
                 ((char= ch close)
                  (rs-advance state)
                  (setf done t))
                 ((or (char= ch #\)) (char= ch #\]))
                  (let ((closing-mark (rs-mark state)))
                    (rs-advance state)
                    (rs-diagnose state closing-mark "DRG-E1003"
                                 "Closing delimiter does not match the open delimiter."
                                 :expected (string close)
                                 :found (string ch)
                                 :repair-hint "match every closing delimiter to its open delimiter"))
                  (setf done t ok nil))
                 (t
                  (let* ((before (reader-state-index state))
                         (node (read-node state)))
                    (when (= before (reader-state-index state))
                      (rs-advance state))
                    (if node
                        (push node items)
                        (setf ok nil)))))))
    (when ok
      (rs-node state mark kind (nreverse items)))))

(defun read-node (state)
  (skip-trivia state)
  (let ((ch (rs-peek state)))
    (cond
      ((null ch) nil)
      ((char= ch #\() (read-list-like state :list))
      ((char= ch #\[) (read-list-like state :bracket-list))
      ((or (char= ch #\)) (char= ch #\]))
       (let ((mark (rs-mark state)))
         (rs-advance state)
         (rs-diagnose state mark "DRG-E1003"
                      "Closing delimiter has no matching open delimiter."
                      :expected "an open delimiter"
                      :found (string ch)
                      :repair-hint "remove the extra closing delimiter")))
      ((char= ch #\") (read-string-literal state))
      ((char= ch #\:) (read-keyword state))
      ((char= ch #\#) (read-dispatch state))
      ((or (char= ch #\') (char= ch #\`) (char= ch #\,) (char= ch #\@))
       (let ((mark (rs-mark state)))
         (rs-advance state)
         (scan-atom state)
         (rs-diagnose state mark "DRG-E1004"
                      "Reader macros are not part of the accepted surface."
                      :expected "a form, symbol, or literal"
                      :found (string ch)
                      :repair-hint "remove the reader macro")))
      (t (read-atom state)))))

;;; -------------------------------------------------------------------------------------
;;; UTF-8 decoding
;;; -------------------------------------------------------------------------------------

(defun utf8-continuation-p (byte)
  (and (<= 128 byte) (<= byte 191)))

(defun utf8-three-ok-p (lead second)
  (cond
    ((= lead 224) (and (<= 160 second) (<= second 191)))
    ((= lead 237) (and (<= 128 second) (<= second 159)))
    (t (utf8-continuation-p second))))

(defun utf8-four-ok-p (lead second)
  (cond
    ((= lead 240) (and (<= 144 second) (<= second 191)))
    ((= lead 244) (and (<= 128 second) (<= second 143)))
    (t (utf8-continuation-p second))))

(defun decode-utf8 (octets file)
  (let ((len (length octets))
        (i 0)
        (line 1)
        (col 1)
        (chars '())
        (diags '()))
    (flet ((bad (byte-value)
             (push (make-diagnostic
                    :severity :error
                    :code "DRG-E1001"
                    :stage "reader"
                    :span (make-span file i (min len (1+ i)) line col line (1+ col))
                    :expected "well-formed UTF-8"
                    :found (format nil "byte ~D" byte-value)
                    :message "Source bytes are not well-formed UTF-8."
                    :repair-hint "re-encode the source file as UTF-8")
                   diags)))
      (loop while (< i len)
            do (let ((b (aref octets i)))
                 (cond
                   ((< b 128)
                    (push (code-char b) chars)
                    (if (= b 10)
                        (progn (incf line) (setf col 1))
                        (incf col))
                    (incf i))
                   ((and (<= 194 b) (<= b 223)
                         (< (1+ i) len)
                         (utf8-continuation-p (aref octets (1+ i))))
                    (push (code-char (+ (ash (- b 192) 6)
                                        (- (aref octets (1+ i)) 128)))
                          chars)
                    (incf i 2)
                    (incf col))
                   ((and (<= 224 b) (<= b 239)
                         (< (+ i 2) len)
                         (utf8-continuation-p (aref octets (+ i 1)))
                         (utf8-continuation-p (aref octets (+ i 2)))
                         (utf8-three-ok-p b (aref octets (+ i 1))))
                    (push (code-char (+ (ash (- b 224) 12)
                                        (ash (- (aref octets (+ i 1)) 128) 6)
                                        (- (aref octets (+ i 2)) 128)))
                          chars)
                    (incf i 3)
                    (incf col))
                   ((and (<= 240 b) (<= b 244)
                         (< (+ i 3) len)
                         (utf8-continuation-p (aref octets (+ i 1)))
                         (utf8-continuation-p (aref octets (+ i 2)))
                         (utf8-continuation-p (aref octets (+ i 3)))
                         (utf8-four-ok-p b (aref octets (+ i 1))))
                    (push (code-char (+ (ash (- b 240) 18)
                                        (ash (- (aref octets (+ i 1)) 128) 12)
                                        (ash (- (aref octets (+ i 2)) 128) 6)
                                        (- (aref octets (+ i 3)) 128)))
                          chars)
                    (incf i 4)
                    (incf col))
                   (t
                    (bad b)
                    (incf i)
                    (incf col)))))
      (values (coerce (nreverse chars) 'string)
              (nreverse diags)))))

;;; -------------------------------------------------------------------------------------
;;; Public entry points
;;; -------------------------------------------------------------------------------------

(defun read-source (source &key (file "<input>"))
  (let* ((text (if (stringp source) source (princ-to-string source)))
         (state (make-reader-state :source text
                                   :length (length text)
                                   :file file))
         (nodes '())
         (done nil))
    (loop while (not done)
          do (skip-trivia state)
             (let ((ch (rs-peek state)))
               (if (null ch)
                   (setf done t)
                   (let* ((before (reader-state-index state))
                          (node (read-node state)))
                     (when (= before (reader-state-index state))
                       (rs-advance state))
                     (when node
                       (push node nodes))))))
    (values (nreverse nodes)
            (nreverse (reader-state-diagnostics state)))))

(defun read-source-bytes (octets &key (file "<input>"))
  (let* ((values-list (coerce octets 'list))
         (bytes (make-array (length values-list) :element-type '(unsigned-byte 8))))
    (loop for value in values-list
          for i from 0
          do (setf (aref bytes i) (logand value 255)))
    (multiple-value-bind (text diags) (decode-utf8 bytes file)
      (multiple-value-bind (nodes more) (read-source text :file file)
        (values nodes (append diags more))))))
