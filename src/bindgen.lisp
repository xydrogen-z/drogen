;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; C99 header binding generator (#183, stage 1).
;;;
;;; The generator reads one C header and writes one Drogen `(module ...)` form as
;;; docs/BINDGEN.md section 2.2 specifies. It is a declaration reader and never a C
;;; preprocessor: it follows no `#include`, expands no macro, and evaluates no macro
;;; condition (docs/BINDGEN.md section 7). The only preprocessor forms it accepts are an
;;; include guard, which is ignored, and a plain `#include`, which is ignored without a
;;; diagnostic. Every other directive is reported with DRG-E7003.
;;;
;;; Stage 1 covers the cleanroom scalar subset of docs/BINDGEN.md section 2.3: scalar
;;; typedefs are resolved to the boundary types of docs/FFI.md section 2, scalar function
;;; prototypes become `def-extern`, and an enum with the sequential enumerator values of
;;; docs/BINDGEN.md section 3.4 becomes a `def-type`. Pointers, structs, unions, callbacks
;;; and variadic prototypes are reported and skipped until #169 and #182 land.
;;;
;;; The output is deterministic by construction: declarations are sorted by their
;;; generated Drogen name in ascending byte order of the ASCII name with the C symbol as
;;; the tie breaker (docs/BINDGEN.md section 2.5), the text is the canonical single line
;;; form the printer of src/printer/printer.lisp produces, and no timestamp, host name,
;;; process id, or input path ever reaches an emitted byte.
;;;
;;; Every refusal is one structured record of docs/DIAGNOSTICS.md section 2 with the stage
;;; `bindgen` and one of the codes registered in the 7 thousand range for this subsystem.

;;; -------------------------------------------------------------------------------------
;;; Diagnostic helpers
;;; -------------------------------------------------------------------------------------

(defparameter *bindgen-stage* "bindgen"
  "The diagnostic stage every record of the generator carries.")

(defparameter *bindgen-codes*
  '(("DRG-E7001" . "header-unreadable")
    ("DRG-E7002" . "malformed-c-declaration")
    ("DRG-E7003" . "unsupported-c-construct")
    ("DRG-E7004" . "unsupported-boundary-type")
    ("DRG-E7005" . "bindgen-name-collision")
    ("DRG-W7001" . "narrow-width-widened"))
  "The code to name table of docs/DIAGNOSTICS.md section 4.6.2.")

(defun bindgen-diag (code span expected found message repair-hint
                     &key (severity :error))
  "One generator diagnostic record with the given fields."
  (make-diagnostic :severity severity
                   :code code
                   :stage *bindgen-stage*
                   :span span
                   :expected expected
                   :found found
                   :message message
                   :repair-hint repair-hint))

(defun bindgen-error-record-p (diag)
  "True when the record DIAG has severity error."
  (eq (diagnostic-severity diag) :error))

;;; -------------------------------------------------------------------------------------
;;; Source unit and byte offsets
;;; -------------------------------------------------------------------------------------
;;; Every span of a record is a byte range, so the generator maps one character index of
;;; the header text to one UTF-8 byte offset before it builds a span.

(defstruct (bindgen-unit (:constructor make-bindgen-unit (text file)))
  (text "" :type string)
  (file "<input>" :type string)
  (byte-offsets #() :type vector))

(defun bindgen-utf8-width (code)
  "The number of UTF-8 bytes the scalar value CODE occupies."
  (cond ((< code #x80) 1)
        ((< code #x800) 2)
        ((< code #x10000) 3)
        (t 4)))

(defun bindgen-byte-offset-table (text)
  "A vector of the UTF-8 byte offset of every character index of TEXT, plus its length."
  (let* ((n (length text))
         (table (make-array (1+ n))))
    (setf (aref table 0) 0)
    (loop for i from 0 below n
          do (setf (aref table (1+ i))
                   (+ (aref table i) (bindgen-utf8-width (char-code (char text i))))))
    table))

(defun bindgen-source-unit (text file)
  "The source unit of TEXT reported as FILE."
  (let ((unit (make-bindgen-unit text file)))
    (setf (bindgen-unit-byte-offsets unit) (bindgen-byte-offset-table text))
    unit))

(defun bindgen-byte-offset (unit index)
  "The UTF-8 byte offset of character INDEX of the text of UNIT."
  (let ((table (bindgen-unit-byte-offsets unit))
        (n (length (bindgen-unit-text unit))))
    (aref table (min (max index 0) n))))

(defun bindgen-text-span (unit start end line col end-line end-col)
  "A span for the character range [START, END) of UNIT at the given coordinates."
  (make-span (bindgen-unit-file unit)
             (bindgen-byte-offset unit start)
             (bindgen-byte-offset unit end)
             line col end-line end-col))

;;; -------------------------------------------------------------------------------------
;;; Drogen symbol naming
;;; -------------------------------------------------------------------------------------
;;; docs/BINDGEN.md section 2.3: a name is lower-cased and every character that is not an
;;; ASCII letter, digit, or underscore becomes a hyphen, keeping the symbol rules of
;;; docs/SPEC.md section 2.3. A name that would start with a digit or a hyphen is prefixed
;;; with `ext-`, and a run of hyphens collapses so the symbol never carries two in a row.

(defparameter *bindgen-reserved-symbols*
  '("module" "version" "exports" "imports" "def-type" "def-const" "def-global" "def-fn"
    "def-test" "let" "if" "match" "loop" "recur" "do" "try" "global-set" "pre" "post"
    "invariant" "fn" "tuple" "struct" "enum" "slice" "array" "opt" "res" "unit" "bool"
    "i32" "i64" "u32" "u64" "f32" "f64" "str" "bytes" "macro" "mac")
  "The reserved symbols of docs/SPEC.md section 4.1, which a generated name never is.")

(defun bindgen-symbol-chars (c-name)
  "The lower-cased symbol characters of C-NAME at its original length."
  (loop for ch across c-name
        for lowered = (char-downcase ch)
        collect (cond ((or (char<= #\a lowered #\z)
                           (char<= #\0 lowered #\9)
                           (char= lowered #\_))
                       lowered)
                      (t #\-))))

(defun bindgen-join-symbol-chars (chars)
  "Join CHARS into a symbol body with hyphen runs collapsed and the ends trimmed."
  (let ((text (with-output-to-string (out)
                (dolist (ch chars) (write-char ch out)))))
    (let ((stripped (string-trim "-" text)))
      (with-output-to-string (out)
        (loop for i from 0 below (length stripped)
              for ch = (char stripped i)
              do (unless (and (char= ch #\-) (> i 0) (char= (char stripped (1- i)) #\-))
                   (write-char ch out)))))))

(defun bindgen-symbol-name (c-name &key (prefix "") (fallback "ext-unnamed"))
  "The legal Drogen symbol generated for the C identifier C-NAME.
PREFIX is the --prefix option, which is added in front of the generated name of a
`def-extern` declaration and never in front of a type name."
  (let ((body (bindgen-join-symbol-chars (bindgen-symbol-chars c-name))))
    (when (string= body "")
      (setf body fallback))
    (let ((name body))
      (when (or (digit-char-p (char name 0)) (char= (char name 0) #\-))
        (setf name (concatenate 'string "ext-" name)))
      (when (member name *bindgen-reserved-symbols* :test #'string=)
        (setf name (concatenate 'string "ext-" name)))
      (when (and (stringp prefix) (> (length prefix) 0))
        (setf name (bindgen-join-symbol-chars
                    (bindgen-symbol-chars (concatenate 'string prefix name)))))
      name)))

(defun bindgen-module-name (path)
  "The module name generated from the header path PATH.
The default is the file stem of the header, lower-cased, with every character that is not
an ASCII letter or digit replaced by a hyphen (docs/BINDGEN.md section 2.1)."
  (let* ((stem (pathname-name (pathname path)))
         (raw (or stem "header"))
         (chars (loop for ch across raw
                      for lowered = (char-downcase ch)
                      collect (if (or (char<= #\a lowered #\z)
                                      (char<= #\0 lowered #\9))
                                  lowered
                                  #\-)))
         (name (bindgen-join-symbol-chars chars)))
    (cond
      ((string= name "") "header")
      ((or (digit-char-p (char name 0)) (char= (char name 0) #\-))
       (concatenate 'string "hdr-" name))
      ((member name *bindgen-reserved-symbols* :test #'string=)
       (concatenate 'string "hdr-" name))
      (t name))))

;;; -------------------------------------------------------------------------------------
;;; C99 tokenizer
;;; -------------------------------------------------------------------------------------
;;; The tokenizer strips `//` and `/* */` comments, turns one preprocessor line into one
;;; directive token, and reads the identifiers, integer literals, and punctuation of the
;;; declaration subset. Anything else is a DRG-E7002 record, and an unterminated comment
;;; ends the scan so a truncated header is never read as if it were complete.

(defstruct (bindgen-token (:constructor make-bindgen-token (kind text start end line col
                           end-line end-col)))
  (kind :eof)
  (text "")
  (start 0)
  (end 0)
  (line 1)
  (col 1)
  (end-line 1)
  (end-col 1))

(defparameter *bindgen-punctuation*
  (list #\( #\) #\{ #\} #\[ #\] #\; #\, #\* #\=)
  "The single character punctuation tokens of the accepted declaration subset.")

(defun bindgen-ident-start-p (ch)
  (or (char<= #\a ch #\z) (char<= #\A ch #\Z) (char= ch #\_)))

(defun bindgen-ident-char-p (ch)
  (or (bindgen-ident-start-p ch) (char<= #\0 ch #\9)))

(defun bindgen-token-span (unit token)
  "The span of TOKEN inside UNIT."
  (bindgen-text-span unit
                     (bindgen-token-start token) (bindgen-token-end token)
                     (bindgen-token-line token) (bindgen-token-col token)
                     (bindgen-token-end-line token) (bindgen-token-end-col token)))

(defun bindgen-lex (unit)
  "Tokenize the text of UNIT. Returns (values tokens diagnostics)."
  (let ((text (bindgen-unit-text unit))
        (n (length (bindgen-unit-text unit)))
        (i 0)
        (line 1)
        (col 1)
        (at-line-start t)
        (tokens '())
        (diags '())
        (stop nil))
    (flet ((advance (count)
             (dotimes (k count)
               (let ((ch (char text i)))
                 (incf i)
                 (if (char= ch #\Newline)
                     (progn (incf line) (setf col 1) (setf at-line-start t))
                     (progn (incf col) (setf at-line-start nil))))))
           (emit (kind start end start-line start-col end-line end-col new-at-line-start)
             (push (make-bindgen-token kind (subseq text start end) start end
                                       start-line start-col end-line end-col)
                   tokens)
             (setf at-line-start new-at-line-start))
           (report (code start end start-line start-col end-line end-col
                         expected found message hint)
             (push (bindgen-diag code
                                 (bindgen-text-span unit start end start-line start-col
                                                    end-line end-col)
                                 expected found message hint)
                   diags)))
      (loop while (and (< i n) (not stop)) do
        (let ((ch (char text i)))
          (cond
            ((or (char= ch #\Space) (char= ch #\Tab) (char= ch #\Return)
                 (char= ch #\Newline))
             (advance 1))
            ((and (char= ch #\/) (< (1+ i) n) (char= (char text (1+ i)) #\/))
             (loop while (and (< i n) (not (char= (char text i) #\Newline)))
                   do (advance 1)))
            ((and (char= ch #\/) (< (1+ i) n) (char= (char text (1+ i)) #\*))
             (let ((start i) (start-line line) (start-col col))
               (advance 2)
               (let ((closed nil))
                 (loop while (and (< i n) (not closed)) do
                   (cond
                     ((and (< (1+ i) n)
                           (char= (char text i) #\*)
                           (char= (char text (1+ i)) #\/))
                      (advance 2)
                      (setf closed t))
                     (t (advance 1))))
                 (unless closed
                   (report "DRG-E7002" start i start-line start-col line col
                           "a terminated block comment" "an unterminated /* comment"
                           "the block comment is never closed"
                           "close the comment with */ before the end of the header")
                   (setf stop t)))))
            ((char= ch #\#)
             (if (not at-line-start)
                 (progn
                   (report "DRG-E7002" i (1+ i) line col line (1+ col)
                           "a declaration at the start of a line"
                           "a preprocessor directive inside a declaration"
                           "a directive must start on its own line"
                           "move the directive to the start of its own line")
                   (advance 1))
                 (let ((start i) (start-line line) (start-col col))
                   (loop while (and (< i n) (not (char= (char text i) #\Newline)))
                         do (advance 1))
                   (emit :directive start i start-line start-col line col t))))
            ((bindgen-ident-start-p ch)
             (let ((start i) (start-line line) (start-col col))
               (loop while (and (< i n) (bindgen-ident-char-p (char text i)))
                     do (advance 1))
               (emit :ident start i start-line start-col line col nil)))
            ((char<= #\0 ch #\9)
             (let ((start i) (start-line line) (start-col col)
                   (hex nil))
               (when (and (< (1+ i) n)
                          (char= ch #\0)
                          (member (char-downcase (char text (1+ i))) '(#\x)))
                 (setf hex t)
                 (advance 2))
               (loop while (and (< i n)
                                (if hex
                                    (digit-char-p (char text i) 16)
                                    (digit-char-p (char text i))))
                     do (advance 1))
               (loop while (and (< i n)
                                (member (char-downcase (char text i)) '(#\u #\l)))
                     do (advance 1))
               (emit :number start i start-line start-col line col nil)))
            ((and (char= ch #\.)
                  (< (+ i 2) n)
                  (char= (char text (1+ i)) #\.)
                  (char= (char text (+ i 2)) #\.))
             (let ((start i) (start-line line) (start-col col))
               (advance 3)
               (emit :punct start i start-line start-col line col nil)))
            ((member ch *bindgen-punctuation*)
             (let ((start i) (start-line line) (start-col col))
               (advance 1)
               (emit :punct start i start-line start-col line col nil)))
            (t
             (let ((start i) (start-line line) (start-col col))
               (report "DRG-E7002" start (1+ i) start-line start-col
                       line (1+ col)
                       "an identifier, a literal, or one of ( ) { } [ ] ; , * ="
                       (format nil "the character ~S" ch)
                       "the character is not part of the C99 subset"
                       "remove the character or move the declaration out of line")
               (advance 1)))))))
    (push (make-bindgen-token :eof "" n n line col line col) tokens)
    (values (nreverse tokens) (nreverse diags))))


;;; -------------------------------------------------------------------------------------
;;; C99 type specifiers
;;; -------------------------------------------------------------------------------------
;;; The table of docs/BINDGEN.md section 3.2, transcribed row by row. A row that the
;;; boundary cannot carry is refused with DRG-E7004 instead of being widened silently,
;;; because docs/ABI.md section 1 forbids an implicit coercion. The short and int16 rows
;;; are the one documented widening: they map to i32 and carry a DRG-W7001 note.

(defparameter *bindgen-scalar-table*
  '(("void" . "unit")
    ("bool" . "bool")
    ("_Bool" . "bool")
    ("int32_t" . "i32")
    ("int" . "i32")
    ("signed" . "i32")
    ("signed int" . "i32")
    ("uint32_t" . "u32")
    ("unsigned" . "u32")
    ("unsigned int" . "u32")
    ("int64_t" . "i64")
    ("long long" . "i64")
    ("long long int" . "i64")
    ("signed long long" . "i64")
    ("uint64_t" . "u64")
    ("unsigned long long" . "u64")
    ("unsigned long long int" . "u64")
    ("float" . "f32")
    ("double" . "f64"))
  "The accepted C99 scalar spellings and their Drogen boundary type.")

(defparameter *bindgen-widening-table*
  '(("int16_t" . "i32")
    ("short" . "i32")
    ("short int" . "i32")
    ("signed short" . "i32")
    ("signed short int" . "i32"))
  "The 16 bit signed spellings, which docs/BINDGEN.md section 3.2 widens to i32 with a note.")

(defparameter *bindgen-refusal-notes*
  '(("int8_t" . "the boundary carries no 8 bit width yet (#169)")
    ("uint8_t" . "the boundary carries no 8 bit width yet (#169)")
    ("signed char" . "the boundary carries no 8 bit width yet (#169)")
    ("unsigned char" . "the boundary carries no 8 bit width yet (#169)")
    ("char" . "the width of char is not fixed by the language")
    ("uint16_t" . "the boundary carries no 16 bit unsigned width")
    ("unsigned short" . "the boundary carries no 16 bit unsigned width")
    ("unsigned short int" . "the boundary carries no 16 bit unsigned width")
    ("long" . "the width of long is not fixed by the language")
    ("unsigned long" . "the width of long is not fixed by the language")
    ("size_t" . "the width of size_t is not fixed by the language")
    ("ssize_t" . "the width of ssize_t is not fixed by the language")
    ("ptrdiff_t" . "the width of ptrdiff_t is not fixed by the language")
    ("intptr_t" . "the width of intptr_t is not fixed by the language")
    ("uintptr_t" . "the width of uintptr_t is not fixed by the language")
    ("wchar_t" . "the width of wchar_t is not fixed by the language")
    ("double complex" . "docs/FFI.md section 2 admits no complex carrier")
    ("float complex" . "docs/FFI.md section 2 admits no complex carrier")
    ("long double" . "docs/FFI.md section 2 admits no extended real carrier"))
  "The refusal reason of each spelling the boundary cannot carry.")

(defparameter *bindgen-type-keywords*
  '("void" "char" "short" "int" "long" "float" "double" "signed" "unsigned" "_Bool"
    "complex" "struct" "union" "enum")
  "The C99 type keywords the type reader consumes.")

(defparameter *bindgen-type-continuations*
  '("char" "short" "int" "long" "float" "double" "signed" "unsigned" "_Bool" "complex"
    "struct" "union" "enum")
  "The keywords that continue one type specifier list after its first word.")

(defparameter *bindgen-standard-names*
  '("bool" "int8_t" "uint8_t" "int16_t" "uint16_t" "int32_t" "uint32_t" "int64_t"
    "uint64_t" "size_t" "ssize_t" "ptrdiff_t" "intptr_t" "uintptr_t" "wchar_t")
  "The standard type names the generator recognizes so it can name them in a record.")

(defparameter *bindgen-qualifier-words*
  '("const" "volatile" "restrict" "__restrict" "__restrict__")
  "The qualifiers the type reader accepts and drops.")

(defparameter *bindgen-private-storage-words*
  '("static" "inline" "register" "auto" "_Thread_local" "__inline" "__inline__")
  "The storage words a header cannot use, because the symbol is not exported.")

(defun bindgen-token-no (decl index)
  "The token at INDEX of the declaration vector DECL, or an end of file token."
  (if (and (>= index 0) (< index (length decl)))
      (aref decl index)
      (make-bindgen-token :eof "" 0 0 1 1 1 1)))

(defun bindgen-token-text-at (decl index)
  "The text of the token at INDEX of DECL, or an empty string."
  (bindgen-token-text (bindgen-token-no decl index)))

(defun bindgen-punct-at-p (decl index text)
  "True when the token at INDEX of DECL is the punctuation TEXT."
  (let ((token (bindgen-token-no decl index)))
    (and (eq (bindgen-token-kind token) :punct)
         (string= (bindgen-token-text token) text))))

(defun bindgen-ident-at-p (decl index)
  "True when the token at INDEX of DECL is an identifier."
  (eq (bindgen-token-kind (bindgen-token-no decl index)) :ident))

(defun bindgen-number-at-p (decl index)
  "True when the token at INDEX of DECL is an integer literal."
  (eq (bindgen-token-kind (bindgen-token-no decl index)) :number))

(defun bindgen-join-words (words)
  "The words of one type specifier list, separated by single spaces."
  (with-output-to-string (out)
    (loop for word in words
          for firstp = t then nil
          do (unless firstp (write-char #\Space out))
             (write-string word out))))

(defun bindgen-parse-type (decl index typedefs)
  "Read one type specifier and its pointer stars from DECL at INDEX.
Returns (values type end-index). TYPE is a plist holding the kind, the spelled text, and
the star count, or nil when the tokens do not spell a type the reader accepts."
  (let ((i index)
        (words '())
        (kind :scalar)
        (stars 0))
    (loop while (and (bindgen-ident-at-p decl i)
                     (member (bindgen-token-text-at decl i)
                             *bindgen-qualifier-words* :test #'string=))
          do (incf i))
    (cond
      ((and (bindgen-ident-at-p decl i)
            (member (bindgen-token-text-at decl i) '("struct" "union" "enum")
                    :test #'string=))
       (let* ((keyword (bindgen-token-text-at decl i))
              (names (list keyword)))
         (setf kind (cond ((string= keyword "struct") :struct)
                          ((string= keyword "union") :union)
                          (t :enum)))
         (incf i)
         (when (bindgen-ident-at-p decl i)
           (setf names (append names (list (bindgen-token-text-at decl i))))
           (incf i))
         (loop while (bindgen-punct-at-p decl i "*")
               do (incf stars) (incf i))
         (values (list :kind kind :text (bindgen-join-words names) :stars stars) i)))
      ((and (bindgen-ident-at-p decl i)
            (or (member (bindgen-token-text-at decl i) *bindgen-type-keywords*
                        :test #'string=)
                (member (bindgen-token-text-at decl i) *bindgen-standard-names*
                        :test #'string=)
                (assoc (bindgen-token-text-at decl i) typedefs :test #'string=)))
       (push (bindgen-token-text-at decl i) words)
       (incf i)
       (loop while (and (bindgen-ident-at-p decl i)
                        (member (bindgen-token-text-at decl i)
                                *bindgen-type-continuations* :test #'string=))
             do (push (bindgen-token-text-at decl i) words)
                (incf i))
       (loop while (bindgen-punct-at-p decl i "*")
             do (incf stars) (incf i))
       (values (list :kind :scalar
                     :text (bindgen-join-words (nreverse words))
                     :stars stars)
               i))
      (t (values nil i)))))

(defun bindgen-resolve-type (span type typedefs)
  "Resolve TYPE into a Drogen boundary type.
Returns (values drogen-type diagnostics), where DROGEN-TYPE is nil when the boundary
cannot carry the C type and DIAGNOSTICS then holds the refusing record."
  (let ((text (getf type :text))
        (stars (getf type :stars))
        (kind (getf type :kind)))
    (cond
      ((>= stars 1)
       (values nil
               (list (bindgen-diag
                      "DRG-E7004"
                      span
                      "a boundary scalar type of docs/FFI.md section 2"
                      (format nil "~A~A" text (make-string stars :initial-element #\*))
                      "a pointer has no boundary type until #169 lands"
                      (format nil "declare ~A with a boundary scalar, or wait for the typed pointer support of issue #169 (docs/BINDGEN.md section 3.5)"
                              text)))))
      ((eq kind :struct)
       (values nil
               (list (bindgen-diag
                      "DRG-E7004"
                      span
                      "a boundary scalar type of docs/FFI.md section 2"
                      text
                      "a struct by value has no boundary type until #182 lands"
                      (format nil "declare ~A with a boundary scalar, or wait for the aggregate support of issue #182 (docs/BINDGEN.md section 3.3)"
                              text)))))
      ((eq kind :union)
       (values nil
               (list (bindgen-diag
                      "DRG-E7004"
                      span
                      "a boundary scalar type of docs/FFI.md section 2"
                      text
                      "a union has no Drogen layout (docs/BINDGEN.md section 3.3)"
                      (format nil "replace the union ~A with a struct, which has one layout"
                              text)))))
      ((eq kind :enum)
       (values nil
               (list (bindgen-diag
                      "DRG-E7004"
                      span
                      "a boundary scalar type of docs/FFI.md section 2"
                      text
                      "an enum is not a boundary type of docs/FFI.md section 2"
                      (format nil "pass the i32 tag of ~A instead of the enum itself" text)))))
      (t
       (let ((scalar (cdr (assoc text *bindgen-scalar-table* :test #'string=)))
             (widened (cdr (assoc text *bindgen-widening-table* :test #'string=)))
             (alias (cdr (assoc text typedefs :test #'string=)))
             (note (cdr (assoc text *bindgen-refusal-notes* :test #'string=))))
         (cond
           (alias (values alias nil))
           (scalar (values scalar nil))
           (widened
            (values widened
                    (list (bindgen-diag
                           "DRG-W7001"
                           span
                           "a Drogen boundary type of the same width"
                           text
                           (format nil "~A has no boundary width and is widened to ~A"
                                   text widened)
                           (format nil "pass an ~A value from the caller when the width matters"
                                   widened)
                           :severity :warning))))
           (t
            (values nil
                    (list (bindgen-diag
                           "DRG-E7004"
                           span
                           "a boundary scalar type of docs/FFI.md section 2"
                           text
                           (or note "the C type is not a boundary type of docs/FFI.md section 2")
                           (format nil "declare ~A with one of the boundary scalars of docs/FFI.md section 2"
                                   text)))))))))))

;;; -------------------------------------------------------------------------------------
;;; Declaration analysis
;;; -------------------------------------------------------------------------------------
;;; One declaration is the token range up to its terminating semicolon. The analyzer
;;; turns it into one emitted declaration, or into one record and nothing else, so a
;;; header always yields either a declaration that parses or a record that names it.

(defun bindgen-decl-span (unit decl)
  "The span of one declaration token vector DECL."
  (if (and (> (length decl) 0))
      (let ((first (aref decl 0))
            (last (aref decl (1- (length decl)))))
        (bindgen-text-span unit
                           (bindgen-token-start first) (bindgen-token-end last)
                           (bindgen-token-line first) (bindgen-token-col first)
                           (bindgen-token-end-line last) (bindgen-token-end-col last)))
      (bindgen-text-span unit 0 0 1 1 1 1)))

(defun bindgen-brace-index (decl)
  "The index of the first `{` of DECL, or nil when the declaration has no body."
  (loop for i from 0 below (length decl)
        when (bindgen-punct-at-p decl i "{")
          do (return i)))

(defun bindgen-parse-integer-text (text)
  "The integer value of one C integer literal TEXT, or nil when it is not one."
  (let* ((digits (string-right-trim '(#\u #\U #\l #\L) text))
         (hex (and (> (length digits) 1)
                   (char= (char digits 0) #\0)
                   (member (char-downcase (char digits 1)) '(#\x))))
         (body (if hex (subseq digits 2) digits))
         (radix (if hex 16 10)))
    (if (or (string= body "")
            (not (every (lambda (ch) (digit-char-p ch radix)) body)))
        nil
        (handler-case (parse-integer body :radix radix)
          (error () nil)))))

;;; -------------------------------------------------------------------------------------
;;; Declarations: typedef, prototype, enum, aggregate
;;; -------------------------------------------------------------------------------------

(defun bindgen-analyze-typedef (unit decl typedefs)
  "Analyze one `typedef` declaration.
Returns (values new-typedefs diagnostics). A scalar typedef adds one alias that later
declarations resolve to its boundary type, per docs/BINDGEN.md section 2.3."
  (let ((span (bindgen-decl-span unit decl)))
    (cond
      ((and (bindgen-ident-at-p decl 1)
            (member (bindgen-token-text-at decl 1) '("struct" "union" "enum")
                    :test #'string=))
       (values typedefs
               (list (bindgen-diag
                      "DRG-E7003"
                      span
                      "a scalar typedef of docs/BINDGEN.md section 2.3"
                      (concatenate 'string "typedef " (bindgen-token-text-at decl 1))
                      "an aggregate typedef lands with the aggregate support of #182"
                      (format nil "declare ~A as a boundary scalar, or wait for issue #182"
                              (bindgen-token-text-at decl 1))))))
      (t
       (multiple-value-bind (type next) (bindgen-parse-type decl 1 typedefs)
         (cond
           ((or (null type) (not (bindgen-ident-at-p decl next)))
            (values typedefs
                    (list (bindgen-diag
                           "DRG-E7002"
                           span
                           "a scalar typedef of the form typedef T name;"
                           "a malformed typedef"
                           "the typedef declaration is malformed"
                           "spell the typedef as typedef <type> <name>;"))))
           ((or (bindgen-punct-at-p decl (1+ next) "(")
                (bindgen-punct-at-p decl (1+ next) "["))
            (values typedefs
                    (list (bindgen-diag
                           "DRG-E7003"
                           span
                           "a scalar typedef of docs/BINDGEN.md section 2.3"
                           (format nil "typedef ~A (*~A)(...)"
                                   (getf type :text) (bindgen-token-text-at decl next))
                           "a function pointer typedef lands with the callback support of #182"
                           (format nil "declare ~A as a boundary scalar, or wait for issue #182"
                                   (bindgen-token-text-at decl next))))))
           (t
            (let ((name (bindgen-token-text-at decl next)))
              (multiple-value-bind (drogen-type diagnostics)
                  (bindgen-resolve-type span type typedefs)
                (cond
                  (drogen-type (values (acons name drogen-type typedefs) diagnostics))
                  (t (values typedefs diagnostics))))))))))))

(defun bindgen-analyze-prototype (unit decl typedefs)
  "Analyze one function prototype.
Returns (values declaration diagnostics), where DECLARATION is nil on any refusal."
  (let ((span (bindgen-decl-span unit decl)))
    (multiple-value-bind (type next) (bindgen-parse-type decl 0 typedefs)
      (cond
        ((or (null type) (not (bindgen-ident-at-p decl next)))
         (values nil
                 (list (bindgen-diag
                        "DRG-E7002"
                        span
                        "a scalar function prototype"
                        "a declaration that is not a prototype"
                        "the declaration is neither a typedef, an enum, nor a prototype"
                        "spell the declaration as <type> <name>(<parameters>);"))))
        ((not (bindgen-punct-at-p decl (1+ next) "("))
         (values nil
                 (list (bindgen-diag
                        "DRG-E7003"
                        span
                        "a scalar function prototype"
                        (format nil "the object declaration ~A"
                                (bindgen-token-text-at decl next))
                        "a global object has no boundary type of docs/BINDGEN.md section 2.3"
                        (format nil "declare ~A as a function prototype, or reach it through a function"
                                (bindgen-token-text-at decl next))))))
        (t
         (let ((name (bindgen-token-text-at decl next)))
           (multiple-value-bind (params close diagnostics)
               (bindgen-parse-params unit decl (+ next 2) typedefs)
             (cond
               ((some #'bindgen-error-record-p diagnostics) (values nil diagnostics))
               ((or (null close) (not (bindgen-punct-at-p decl close ")")))
                (values nil
                        (list (bindgen-diag
                               "DRG-E7002" span "a closing parenthesis after the parameter list"
                               "a parameter list with no end"
                               "the parameter list is never closed"
                               (format nil "close the parameter list of ~A" name)))))
               ((< (1+ close) (length decl))
                (values nil
                        (list (bindgen-diag
                               "DRG-E7003"
                               span
                               "a prototype ending in a semicolon"
                               (format nil "a body after the prototype of ~A" name)
                               "a body with statements is reported and never emitted"
                               (format nil "keep only the prototype of ~A in the header"
                                       name)))))
               (t
                (multiple-value-bind (ret-type ret-diagnostics)
                    (bindgen-resolve-type span type typedefs)
                  (cond
                    ((null ret-type) (values nil ret-diagnostics))
                    (t (values (list :kind :extern
                                     :c-name name
                                     :drogen-name (bindgen-symbol-name name)
                                     :ret ret-type
                                     :params params
                                     :span span)
                               ret-diagnostics)))))))))))))

(defun bindgen-param-name (raw index seen)
  "The Drogen name of one parameter named RAW at position INDEX of its parameter list."
  (let* ((base (if (and (stringp raw) (> (length raw) 0))
                   (bindgen-symbol-name raw :fallback (format nil "p~D" index))
                   (format nil "p~D" index)))
         (name base)
         (suffix 1))
    (loop while (member name seen :test #'string=)
          do (setf name (format nil "~A~D" base suffix))
             (incf suffix))
    name))

(defun bindgen-parse-params (unit decl start typedefs)
  "Read the parameter list of DECL starting at START, the token after the open paren.
Returns (values params close-index diagnostics), where CLOSE-INDEX is the index of the
matching close paren and PARAMS is a list of (name drogen-type) pairs."
  (let ((i start)
        (params '())
        (seen '())
        (diagnostics '())
        (done nil))
    (when (bindgen-punct-at-p decl start ")")
      (return-from bindgen-parse-params (values nil start nil)))
    (when (and (string= (bindgen-token-text-at decl start) "void")
               (bindgen-punct-at-p decl (1+ start) ")"))
      (return-from bindgen-parse-params (values nil (1+ start) nil)))
    (loop while (not done) do
      (cond
        ((bindgen-punct-at-p decl i "...")
         (push (bindgen-diag
                "DRG-E7003"
                (bindgen-text-span unit
                                   (bindgen-token-start (bindgen-token-no decl i))
                                   (bindgen-token-end (bindgen-token-no decl i))
                                   (bindgen-token-line (bindgen-token-no decl i))
                                   (bindgen-token-col (bindgen-token-no decl i))
                                   (bindgen-token-end-line (bindgen-token-no decl i))
                                   (bindgen-token-end-col (bindgen-token-no decl i)))
                "a fixed parameter list"
                "..."
                "a variadic prototype is reported and never emitted"
                "replace the variadic parameter with a fixed parameter list")
               diagnostics)
         (setf done t))
        (t
         (multiple-value-bind (type next) (bindgen-parse-type decl i typedefs)
           (cond
             ((null type)
              (push (bindgen-diag
                     "DRG-E7002"
                     (bindgen-decl-span unit decl)
                     "a parameter of the form <type> <name>"
                     "a malformed parameter"
                     "one parameter of the list is malformed"
                     "spell every parameter as <type> <name>")
                    diagnostics)
              (setf done t))
             ((and (bindgen-punct-at-p decl next "(")
                   (or (bindgen-punct-at-p decl (1+ next) "*")
                       (bindgen-punct-at-p decl (1+ next) "(")))
              (push (bindgen-diag
                     "DRG-E7003"
                     (bindgen-decl-span unit decl)
                     "a boundary scalar parameter"
                     "a function pointer parameter"
                     "a function pointer parameter lands with the callback support of #182"
                     "replace the function pointer parameter with a boundary scalar")
                    diagnostics)
              (setf done t))
             (t
              (let ((param-name (if (bindgen-ident-at-p decl next)
                                    (bindgen-token-text-at decl next)
                                    nil))
                    (after (if (bindgen-ident-at-p decl next) (1+ next) next)))
                (multiple-value-bind (drogen-type type-diagnostics)
                    (bindgen-resolve-type (bindgen-decl-span unit decl) type typedefs)
                  (cond
                    ((null drogen-type)
                     (dolist (diag type-diagnostics) (push diag diagnostics))
                     (setf done t))
                    ((string= drogen-type "unit")
                     (push (bindgen-diag
                            "DRG-E7004"
                            (bindgen-decl-span unit decl)
                            "a boundary value parameter"
                            "void"
                            "void is a return type and never a parameter type"
                            "remove the void parameter")
                           diagnostics)
                     (setf done t))
                    (t
                     (push (list (bindgen-param-name param-name (length params) seen)
                                 drogen-type)
                           params)
                     (push (bindgen-param-name param-name (length params) seen) seen)
                     (dolist (diag type-diagnostics) (push diag diagnostics))
                     (setf i after)
                     (cond
                       ((bindgen-punct-at-p decl i ",") (incf i))
                       ((bindgen-punct-at-p decl i ")") (setf done t))
                       (t
                        (push (bindgen-diag
                               "DRG-E7002"
                               (bindgen-decl-span unit decl)
                               "a comma or a closing parenthesis after a parameter"
                               "an unreadable parameter list"
                               "the parameter list is malformed"
                               "separate the parameters with commas")
                              diagnostics)
                        (setf done t)))))))))))))
    (values (nreverse params) i (nreverse diagnostics))))

(defun bindgen-analyze-enum (unit decl)
  "Analyze one enum definition per docs/BINDGEN.md section 3.4.
Returns (values declaration diagnostics), where DECLARATION is nil on any refusal."
  (let ((span (bindgen-decl-span unit decl)))
    (cond
      ((not (bindgen-ident-at-p decl 1))
       (values nil
               (list (bindgen-diag
                      "DRG-E7003" span "a named enum" (bindgen-token-text-at decl 1)
                      "an anonymous enum declares no Drogen type"
                      "name the enum so the generated def-type has a name"))))
      (t
       (let ((c-name (bindgen-token-text-at decl 1))
             (i 2)
             (index 0)
             (variants '())
             (diagnostics '())
             (done nil))
         (if (not (bindgen-punct-at-p decl i "{"))
             (values nil nil)
             (progn
               (incf i)
               (loop while (not done) do
                 (cond
                   ((bindgen-punct-at-p decl i "}") (setf done t))
                   ((not (bindgen-ident-at-p decl i))
                    (push (bindgen-diag
                           "DRG-E7002" span "an enumerator name"
                           (bindgen-token-text-at decl i)
                           "the enumerator list is malformed"
                           (format nil "spell every enumerator of ~A as name or name = 0;"
                                   c-name))
                          diagnostics)
                    (setf done t))
                   (t
                    (let ((ename (bindgen-token-text-at decl i))
                          (value index))
                      (incf i)
                      (when (bindgen-punct-at-p decl i "=")
                        (incf i)
                        (cond
                          ((bindgen-number-at-p decl i)
                           (let ((parsed (bindgen-parse-integer-text
                                          (bindgen-token-text-at decl i))))
                             (incf i)
                             (cond
                               ((null parsed)
                                (push (bindgen-diag
                                       "DRG-E7003" span "an integer enumerator value"
                                       (bindgen-token-text-at decl (1- i))
                                       "the enumerator value cannot be read as an integer"
                                       (format nil "write the value of ~A as an integer literal"
                                               ename))
                                      diagnostics)
                                (setf done t))
                               (t (setf value parsed)))))
                          (t
                           (push (bindgen-diag
                                  "DRG-E7003" span "an integer enumerator value"
                                  (bindgen-token-text-at decl i)
                                  "an enumerator value is never read out of a macro expression"
                                  (format nil "replace the value of ~A with an integer literal"
                                          ename))
                                 diagnostics)
                           (setf done t))))
                      (unless done
                        (cond
                          ((/= value index)
                           (push (bindgen-diag
                                  "DRG-E7004" span
                                  (format nil "the enumerator value ~D" index)
                                  (format nil "the enumerator value ~D" value)
                                  "an enum tag is its zero based declaration index"
                                  (format nil "number the enumerators of ~A 0, 1, 2, ... in declaration order"
                                          c-name))
                                 diagnostics)
                           (setf done t))
                          ((> value 2147483647)
                           (push (bindgen-diag
                                  "DRG-E7004" span "an i32 enum tag"
                                  (format nil "the enumerator value ~D" value)
                                  "an enum wider than the i32 tag rule of docs/ABI.md section 4.3"
                                  (format nil "keep the enumerators of ~A within i32" c-name))
                                 diagnostics)
                           (setf done t))
                          (t
                           (push (bindgen-symbol-name ename) variants)
                           (incf index)
                           (cond
                             ((bindgen-punct-at-p decl i ",") (incf i))
                             ((bindgen-punct-at-p decl i "}") (setf done t))
                             (t
                              (push (bindgen-diag
                                     "DRG-E7002" span
                                     "a comma or a closing brace after an enumerator"
                                     (bindgen-token-text-at decl i)
                                     "the enumerator list is malformed"
                                     "separate the enumerators with commas")
                                    diagnostics)
                              (setf done t))))))))))
               (cond
                 (diagnostics (values nil (nreverse diagnostics)))
                 ((null variants)
                  (values nil
                          (list (bindgen-diag
                                 "DRG-E7003" span "at least one enumerator"
                                 "an empty enumerator list"
                                 "an enum with no enumerator has no Drogen type"
                                 "declare at least one enumerator in the enum"))))
                 (t
                  (values (list :kind :enum
                                :c-name c-name
                                :drogen-name (bindgen-symbol-name c-name)
                                :variants (nreverse variants)
                                :span span)
                          (nreverse diagnostics)))))))))))

(defun bindgen-analyze-declaration (unit decl typedefs)
  "Analyze one declaration token vector DECL.
Returns (values declaration new-typedefs diagnostics). DECLARATION is nil when the
declaration emits nothing, and DIAGNOSTICS is empty when it was accepted silently."
  (let ((span (bindgen-decl-span unit decl))
        (first (bindgen-token-text-at decl 0)))
    (cond
      ((= (length decl) 0) (values nil typedefs nil))
      ((string= first "typedef")
       (multiple-value-bind (new-typedefs diagnostics)
           (bindgen-analyze-typedef unit decl typedefs)
         (values nil new-typedefs diagnostics)))
      ((member first *bindgen-private-storage-words* :test #'string=)
       (values nil typedefs
               (list (bindgen-diag
                      "DRG-E7003" span "a symbol the library exports"
                      first
                      (format nil "~A marks a symbol the library does not export" first)
                      (format nil "remove ~A, or call the exported function instead" first)))))
      ((member first '("struct" "union" "enum") :test #'string=)
       (cond
         ((null (bindgen-brace-index decl)) (values nil typedefs nil))
         ((string= first "enum")
          (multiple-value-bind (declaration diagnostics)
              (bindgen-analyze-enum unit decl)
            (values declaration typedefs diagnostics)))
         ((string= first "union")
          (values nil typedefs
                  (list (bindgen-diag
                         "DRG-E7004" span "a boundary scalar type of docs/FFI.md section 2"
                         "a union definition"
                         "a union has no Drogen layout (docs/BINDGEN.md section 3.3)"
                         "replace the union with a struct, which has one layout"))))
         (t
          (values nil typedefs
                  (list (bindgen-diag
                         "DRG-E7004" span "a boundary scalar type of docs/FFI.md section 2"
                         (format nil "struct ~A" (bindgen-token-text-at decl 1))
                         "a struct definition has no boundary type until #182 lands"
                         (format nil "declare the functions of ~A with boundary scalars, or wait for issue #182"
                                 (bindgen-token-text-at decl 1))))))))
      ((bindgen-brace-index decl)
       (values nil typedefs
               (list (bindgen-diag
                      "DRG-E7003" span "a prototype ending in a semicolon"
                      "a declaration with a body"
                      "a body with statements is reported and never emitted"
                      "keep only the prototype in the header"))))
      (t
       (multiple-value-bind (declaration diagnostics)
           (bindgen-analyze-prototype unit decl typedefs)
         (values declaration typedefs diagnostics))))))

;;; -------------------------------------------------------------------------------------
;;; Emission
;;; -------------------------------------------------------------------------------------
;;; The generated text is the canonical spelling of docs/SPEC.md section 2.7, so
;;; `drogen format` is a no-op on it and `drogen check` accepts it unmodified.

(defun bindgen-declaration-text (declaration)
  "The canonical text of one emitted declaration."
  (with-output-to-string (out)
    (ecase (getf declaration :kind)
      (:extern
       (write-string "(def-extern " out)
       (write-string (getf declaration :drogen-name) out)
       (write-char #\Space out)
       (write-char #\( out)
       (loop for (name type) in (getf declaration :params)
             for firstp = t then nil
             do (unless firstp (write-char #\Space out))
                (write-char #\( out)
                (write-string name out)
                (write-char #\Space out)
                (write-string type out)
                (write-char #\) out))
       (write-string ") -> " out)
       (write-string (getf declaration :ret) out)
       (write-string " ! (ffi) " out)
       (write-string (print-string-literal (getf declaration :c-name)) out)
       (write-char #\) out))
      (:enum
       (write-string "(def-type " out)
       (write-string (getf declaration :drogen-name) out)
       (write-string " (enum" out)
       (dolist (variant (getf declaration :variants))
         (write-char #\Space out)
         (write-char #\( out)
         (write-string variant out)
         (write-string " i32)" out))
       (write-string "))" out)))))

(defun bindgen-module-text (module exports declarations)
  "The canonical single line `(module ...)` form of the generated bindings."
  (with-output-to-string (out)
    (write-string "(module " out)
    (write-string module out)
    (write-string " (version " out)
    (write-string (print-string-literal "0.1") out)
    (write-string ") (exports" out)
    (dolist (name exports)
      (write-char #\Space out)
      (write-string name out))
    (write-string ") (imports)" out)
    (dolist (declaration declarations)
      (write-char #\Space out)
      (write-string (bindgen-declaration-text declaration) out))
    (write-char #\) out)
    (write-char #\Newline out)))

(defun bindgen-declaration-order (a b)
  "The deterministic declaration order of docs/BINDGEN.md section 2.5."
  (let ((name-a (getf a :drogen-name))
        (name-b (getf b :drogen-name)))
    (cond
      ((not (string= name-a name-b)) (string< name-a name-b))
      (t (string< (getf a :c-name) (getf b :c-name))))))

;;; -------------------------------------------------------------------------------------
;;; Preprocessor directives
;;; -------------------------------------------------------------------------------------

(defun bindgen-directive-words (token)
  "The words of one preprocessor directive TOKEN, without its leading hash."
  (let* ((text (bindgen-token-text token))
         (body (if (and (> (length text) 0) (char= (char text 0) #\#))
                   (subseq text 1)
                   text))
         (words '())
         (start nil))
    (loop for i from 0 to (length body)
          do (cond
               ((or (= i (length body)) (member (char body i) '(#\Space #\Tab)))
                (when start
                  (push (subseq body start i) words)
                  (setf start nil)))
               ((null start) (setf start i))))
    (nreverse words)))

(defun bindgen-handle-directive (unit token guard)
  "Handle one directive TOKEN and return (values new-guard diagnostics).
An include guard is accepted and ignored, a `#include` is ignored without a record, and
every other directive is reported as DRG-E7003 (docs/BINDGEN.md section 2.4 and 7)."
  (let* ((words (bindgen-directive-words token))
         (head (first words))
         (span (bindgen-token-span unit token)))
    (cond
      ((null head) (values guard nil))
      ((string= head "include") (values guard nil))
      ((string= head "ifndef")
       (values (or (second words) guard) nil))
      ((string= head "define")
       (cond
         ((and guard (second words) (string= guard (second words)) (null (third words)))
          (values nil nil))
         (t
          (values nil
                  (list (bindgen-diag
                         "DRG-E7003" span "an include guard"
                         (bindgen-token-text token)
                         "a macro definition is never expanded (docs/BINDGEN.md section 7)"
                         (if (second words)
                             (format nil "remove the macro ~A, or move it out of the header"
                                     (second words))
                             "remove the macro definition")))))))
      ((string= head "endif") (values guard nil))
      (t
       (values nil
               (list (bindgen-diag
                      "DRG-E7003" span "an include guard or a plain #include"
                      (bindgen-token-text token)
                      "the generator is not a preprocessor (docs/BINDGEN.md section 7)"
                      "remove the directive, or preprocess the header before the generator runs")))))))

;;; -------------------------------------------------------------------------------------
;;; The generator pipeline
;;; -------------------------------------------------------------------------------------

(defun bindgen-collect-declaration (tokens start)
  "Collect the tokens of one declaration from the token vector TOKENS at START.
Returns (values declaration-tokens next-index terminated), where TERMINATED is true when
the declaration ended on its semicolon, or on the closing brace of a function body."
  (let ((i start)
        (depth 0)
        (collected '())
        (terminated nil)
        (n (length tokens))
        (first-text (when (< start (length tokens))
                      (bindgen-token-text (aref tokens start)))))
    (loop while (< i n) do
      (let ((token (aref tokens i)))
        (cond
          ((eq (bindgen-token-kind token) :eof) (return))
          ((eq (bindgen-token-kind token) :directive) (return))
          ((and (eq (bindgen-token-kind token) :punct)
                (string= (bindgen-token-text token) ";")
                (= depth 0))
           (setf terminated t)
           (incf i)
           (return))
          (t
           (let ((text (bindgen-token-text token)))
             (cond
               ((and (eq (bindgen-token-kind token) :punct) (string= text "{"))
                (incf depth))
               ((and (eq (bindgen-token-kind token) :punct) (string= text "}"))
                (decf depth)))
             (push token collected)
             (incf i)
             (when (and (eq (bindgen-token-kind token) :punct)
                        (string= text "}")
                        (= depth 0)
                        (not (member first-text '("struct" "union" "enum")
                                     :test #'string=)))
               (setf terminated t)
               (return)))))))
    (values (coerce (nreverse collected) 'vector) i terminated)))

(defun bindgen-parse (unit tokens)
  "Parse UNIT from the token vector TOKENS.
Returns (values declarations diagnostics malformed), where MALFORMED is true when the
header held a record of DRG-E7002 and no output may be written for it."
  (let ((vector (coerce tokens 'vector))
        (i 0)
        (typedefs '())
        (declarations '())
        (diagnostics '())
        (malformed nil)
        (guard nil)
        (done nil))
    (loop while (and (not done) (< i (length vector))) do
      (let ((token (aref vector i)))
        (cond
          ((eq (bindgen-token-kind token) :eof) (setf done t))
          ((eq (bindgen-token-kind token) :directive)
           (multiple-value-bind (new-guard directive-diagnostics)
               (bindgen-handle-directive unit token guard)
             (setf guard new-guard)
             (dolist (diag directive-diagnostics) (push diag diagnostics)))
           (incf i))
          ((and (eq (bindgen-token-kind token) :punct)
                (string= (bindgen-token-text token) ";"))
           (incf i))
          (t
           (multiple-value-bind (decl next terminated)
               (bindgen-collect-declaration vector i)
             (cond
               ((not terminated)
                (push (bindgen-diag
                       "DRG-E7002"
                       (if (> (length decl) 0)
                           (bindgen-decl-span unit decl)
                           (bindgen-token-span unit token))
                       "a declaration ending in a semicolon"
                       (if (> (length decl) 0)
                           "an unterminated declaration"
                           "a directive inside a declaration")
                       "the declaration is never terminated"
                       "end every declaration with a semicolon")
                      diagnostics)
                (setf malformed t)
                (setf done t))
               (t
                (multiple-value-bind (declaration new-typedefs decl-diagnostics)
                    (bindgen-analyze-declaration unit decl typedefs)
                  (setf typedefs new-typedefs)
                  (when declaration (push declaration declarations))
                  (dolist (diag decl-diagnostics)
                    (when (string= (diagnostic-code diag) "DRG-E7002")
                      (setf malformed t))
                    (push diag diagnostics)))
                (setf i next))))))))
    (values (nreverse declarations) (nreverse diagnostics) malformed)))

(defun bindgen-filter-declarations (declarations allow deny)
  "The declarations of DECLARATIONS that the --allow and --deny options keep.
A declaration is named by its C name, the name a reader of the header sees."
  (let ((kept '()))
    (dolist (declaration declarations)
      (let ((name (getf declaration :c-name)))
        (unless (and deny (member name deny :test #'string=))
          (when (or (null allow) (member name allow :test #'string=))
            (push declaration kept)))))
    (nreverse kept)))

(defun bindgen-name-declarations (declarations prefix)
  "Give every declaration its generated Drogen name and drop the colliding ones.
Returns (values kept diagnostics): a name that two declarations would share is reported as
DRG-E7005 and both declarations are left out, so the module never holds two declarations
of one name (docs/BINDGEN.md section 2.4)."
  (let ((counts (make-hash-table :test #'equal))
        (named '())
        (kept '())
        (diagnostics '()))
    (dolist (declaration declarations)
      (let* ((c-name (getf declaration :c-name))
             (generated (if (eq (getf declaration :kind) :extern)
                            (bindgen-symbol-name c-name :prefix prefix)
                            (bindgen-symbol-name c-name))))
        (setf (getf declaration :drogen-name) generated)
        (incf (gethash generated counts 0))
        (push declaration named)))
    (dolist (declaration (nreverse named))
      (if (> (gethash (getf declaration :drogen-name) counts 0) 1)
          (push (bindgen-diag
                 "DRG-E7005"
                 (getf declaration :span)
                 (format nil "a unique Drogen name for ~A" (getf declaration :c-name))
                 (getf declaration :drogen-name)
                 "two declarations would generate the same Drogen name"
                 (format nil "rename ~A, or select one declaration with --allow"
                         (getf declaration :c-name)))
                diagnostics)
          (push declaration kept)))
    (values (nreverse kept) (nreverse diagnostics))))

(defun bindgen-source (text &key (file "<input>") module prefix export-symbols allow deny)
  "Generate the Drogen bindings of one C99 header TEXT.
Returns (values output diagnostics): OUTPUT is the canonical `(module ...)` text, or nil
when the header is malformed and no output may be written, and DIAGNOSTICS is the sorted
list of records. FILE is the header name used in diagnostics only and never reaches the
output, MODULE is the module name, PREFIX is the --prefix option, EXPORT-SYMBOLS adds the
generated `def-extern` names to the exports list, and ALLOW and DENY filter declarations
by their C name."
  (let* ((unit (bindgen-source-unit (or text "") (or file "<input>")))
         (module-name (or module (bindgen-module-name (or file "<input>")))))
    (multiple-value-bind (tokens lex-diagnostics) (bindgen-lex unit)
      (multiple-value-bind (declarations parse-diagnostics parse-malformed)
          (bindgen-parse unit tokens)
        (let ((malformed (or parse-malformed
                             (some (lambda (diag)
                                     (string= (diagnostic-code diag) "DRG-E7002"))
                                   lex-diagnostics))))
          (let* ((filtered (bindgen-filter-declarations declarations allow deny))
                 (diagnostics (append lex-diagnostics parse-diagnostics)))
          (multiple-value-bind (named name-diagnostics)
              (bindgen-name-declarations filtered prefix)
            (let* ((sorted (sort (copy-list named) #'bindgen-declaration-order))
                   (exports (if export-symbols
                                (sort (loop for declaration in sorted
                                            when (eq (getf declaration :kind) :extern)
                                              collect (getf declaration :drogen-name))
                                      #'string<)
                                '()))
                   (all-diagnostics (append diagnostics name-diagnostics)))
              (values (if malformed
                          nil
                          (bindgen-module-text module-name exports sorted))
                      (sort-diagnostics all-diagnostics))))))))))

(defun bindgen-file (path &key module prefix export-symbols allow deny)
  "Generate the Drogen bindings of the C header at PATH.
Returns (values output diagnostics): a header that cannot be read is the single record
DRG-E7001 and no output, per docs/BINDGEN.md section 2.4."
  (let ((text (and (stringp path) (probe-file path) (cli-read-file path))))
    (cond
      ((null text)
       (values nil
               (list (make-diagnostic
                      :code "DRG-E7001"
                      :stage *bindgen-stage*
                      :span (make-span (or path "<input>") 0 0 1 1 1 1)
                      :expected "one readable C header"
                      :found (or path "<missing>")
                      :message "the header path is missing or unreadable"
                      :repair-hint "pass the path of one readable C header"))))
      (t
       (bindgen-source text
                       :file (or path "<input>")
                       :module (or module (bindgen-module-name path))
                       :prefix prefix
                       :export-symbols export-symbols
                       :allow allow
                       :deny deny)))))

(defun bindgen-diagnostic-text-line (diag)
  "The one line text report of the record DIAG."
  (let ((span (diagnostic-span diag)))
    (format nil "~A:~D:~D: ~A ~A~%"
            (if span (or (source-span-file span) "<input>") "<input>")
            (if span (or (source-span-line-start span) 1) 1)
            (if span (or (source-span-col-start span) 1) 1)
            (diagnostic-code diag)
            (diagnostic-message diag))))

(defun bindgen-error-p (diagnostics)
  "True when DIAGNOSTICS holds at least one record of severity error."
  (not (null (some (lambda (diag) (eq (diagnostic-severity diag) :error)) diagnostics))))

;;; -------------------------------------------------------------------------------------
;;; The bindgen subcommand (#183)
;;; -------------------------------------------------------------------------------------
;;; docs/BINDGEN.md section 2.1 fixes the options and the exit codes: 0 on success, 1 when
;;; the input produced at least one error diagnostic, and 2 on a usage error.

(defparameter *bindgen-value-options*
  '("-o" "--module" "--prefix" "--allow" "--deny" "--diag-format" "--stdin-name")
  "The bindgen options that consume the following token as their value.")

(defun bindgen-option-values (args name)
  "Every value given for the repeated option NAME in ARGS, in argument order."
  (let ((values '())
        (rest args))
    (loop while rest do
      (cond
        ((and (stringp (first rest)) (string= (first rest) name))
         (when (cdr rest)
           (push (second rest) values))
         (setf rest (cdr rest)))
        ((and (stringp (first rest))
              (member (first rest) *bindgen-value-options* :test #'string=))
         (setf rest (cdr rest)))
        (t nil))
      (setf rest (cdr rest)))
    (nreverse values)))

(defun bindgen-positionals (args)
  "The positional tokens of the bindgen ARGS, without the bindgen options and values."
  (let ((result '())
        (skip nil))
    (dolist (arg args)
      (cond
        (skip (setf skip nil))
        ((not (stringp arg)) nil)
        ((member arg *bindgen-value-options* :test #'string=) (setf skip t))
        ((and (> (length arg) 0) (char= (char arg 0) #\-)
              (not (string= arg "-"))) nil)
        (t (push arg result))))
    (nreverse result)))

(defun cli-bindgen (args out err)
  "Generate Drogen bindings for the C header named in ARGS.
Exit code 0 on success, 1 when the input produced at least one error diagnostic, and 2 on
invalid usage (docs/BINDGEN.md section 2.1)."
  (let* ((stdin-name (second (member "--stdin-name" args :test #'string=)))
         (header (first (bindgen-positionals args)))
         (output (cli-option-value args "-o"))
         (to-stdout (cli-flag-p args "--stdout"))
         (module (cli-option-value args "--module"))
         (prefix (or (cli-option-value args "--prefix") ""))
         (export-symbols (cli-flag-p args "--export-symbols"))
         (allow (bindgen-option-values args "--allow"))
         (deny (bindgen-option-values args "--deny"))
         (diag-format (or (cli-option-value args "--diag-format") "text")))
    (cond
      ((null header) (cli-usage-error err "bindgen: missing input header"))
      ((and (null output) (not to-stdout))
       (cli-usage-error err "bindgen: one of -o <out.drg> and --stdout is required"))
      ((and output to-stdout)
       (cli-usage-error err "bindgen: give exactly one of -o <out.drg> and --stdout"))
      ((not (member diag-format '("text" "json" "sexp") :test #'string=))
       (cli-usage-error err "bindgen: --diag-format must be text, json, or sexp"))
      ((and (null stdin-name) (not (string= header "-")) (not (probe-file header)))
       (cli-no-file err "bindgen" header))
      (t
       (let* ((from-stdin (string= header "-"))
              (text (if from-stdin (bindgen-read-stdin) (cli-read-file header)))
              (source-name (or stdin-name (if from-stdin "<stdin>" header))))
         (if (null text)
             (cli-no-file err "bindgen" header)
             (multiple-value-bind (generated diagnostics)
                 (bindgen-source text
                                 :file source-name
                                 :module module
                                 :prefix prefix
                                 :export-symbols export-symbols
                                 :allow allow
                                 :deny deny)
               (let ((ok (not (bindgen-error-p diagnostics))))
                 (when generated
                   (if to-stdout
                       (write-string generated out)
                       (cli-write-text-file generated output)))
                 (cond
                   ((string= diag-format "text")
                    (dolist (diag diagnostics)
                      (write-string (bindgen-diagnostic-text-line diag) err)))
                   (diagnostics
                    (cli-emit-diagnostics diagnostics err diag-format)))
                 (if ok 0 1)))))))))

(defun bindgen-read-stdin ()
  "Read the header text from standard input, or nil when nothing can be read."
  (handler-case
      (with-output-to-string (out)
        (loop for line = (read-line *standard-input* nil nil)
              while line
              do (write-string line out)
                 (write-char #\Newline out)))
    (error () nil)))

;;; -------------------------------------------------------------------------------------
;;; The c-lib exporter (docs/BINDGEN.md section 4, issue #183)
;;; -------------------------------------------------------------------------------------
;;; `drogen build <file> --target c-lib -o <out-stem>` writes two files: the public header
;;; `<out-stem>.h` of docs/BINDGEN.md section 4.2 and the companion C99 library unit
;;; `<out-stem>.c` of section 4.5. Both texts are a pure function of the checked module and
;;; of the public name, so two runs emit byte identical files, and neither carries a host
;;; path, a timestamp, or a preprocessor condition beyond the include guard, the C++
;;; wrapper, and the visibility macro.

(defun c-lib-module-members (ir)
  "The module members of the Core IR module node IR."
  (if (ir-node-list-p ir) (cddr (ir-children ir)) '()))

(defun c-lib-module-name (ir)
  "The module name of the Core IR module node IR, or drogen when it names none."
  (or (and (ir-node-list-p ir) (ir-symbol-name (second (ir-children ir)))) "drogen"))

(defun c-lib-export-names (members)
  "The names of the functions the module MEMBERS export, in declaration order.
The checker has already rejected an export entry that names no declared function, so
this list names functions the module declares."
  (let ((result '())
        (exports-node (ir-member members "exports")))
    (when exports-node
      (dolist (entry (rest (ir-children exports-node)))
        (let ((name (ir-symbol-name (first (ir-children entry)))))
          (when name (push name result)))))
    (nreverse result)))

(defun c-lib-effects (fn)
  "The effect tags of the c99-function FN, in declaration order."
  (let* ((node (c99-function-node fn))
         (effects-node (and node (ir-member (cddr (ir-children node)) "effects"))))
    (when effects-node
      (loop for entry in (rest (ir-children effects-node))
            for name = (ir-symbol-name entry)
            when name collect name))))

(defun c-lib-effects-comment (fn)
  "The effect comment of FN, or nil when its effect set is only pure.
A recorded effect set is never hidden by the header, per docs/BINDGEN.md section 4.1."
  (let ((effects (c-lib-effects fn)))
    (cond
      ((null effects) nil)
      ((equal effects '("pure")) nil)
      (t (format nil "/* effects: ~{~A~^ ~} */" effects)))))

(defun c-lib-prototype-text (fn)
  "The prototype of the exported function FN without its trailing semicolon.
Returns nil when a parameter or the return type has no C carrier, which cannot happen
for a function the C99 emitter rendered."
  (let ((ret (c99-type-name (c99-function-return-type fn))))
    (when ret
      (format nil "~A ~A(~A)"
              ret
              (c99-function-id (c99-function-name fn))
              (c99-parameter-list fn)))))

(defun c-lib-prototype-order (a b)
  "The deterministic prototype order of docs/BINDGEN.md section 4.4: ascending byte
order of the emitted C identifier, never the order the module declares."
  (string< (c99-function-id (c99-function-name a))
           (c99-function-id (c99-function-name b))))

(defun c-lib-guard-character (character)
  "The include guard character of one character of the public name."
  (let ((up (char-upcase character)))
    (cond
      ((char<= #\A up #\Z) up)
      ((char<= #\0 up #\9) up)
      (t #\_))))

(defun c-lib-guard-name (public-name)
  "The include guard DRG_LIB_<PUBLIC_NAME>_H of docs/BINDGEN.md section 4.2."
  (with-output-to-string (out)
    (write-string "DRG_LIB_" out)
    (loop for character across (string public-name)
          do (write-char (c-lib-guard-character character) out))
    (write-string "_H" out)))

(defparameter *c-lib-export-macro-lines*
  (list "#if defined(_WIN32) || defined(__CYGWIN__)"
        "#ifdef DRG_BUILDING_LIBRARY"
        "#define DRG_EXPORT __declspec(dllexport)"
        "#else"
        "#define DRG_EXPORT __declspec(dllimport)"
        "#endif"
        "#elif defined(__GNUC__) || defined(__clang__)"
        "#define DRG_EXPORT __attribute__((visibility(\"default\")))"
        "#else"
        "#define DRG_EXPORT"
        "#endif")
  "The visibility macro of docs/BINDGEN.md section 4.3, as fixed header lines.")

(defun c-lib-exported-records (ir)
  "The exported c99-function records of the module IR, sorted as section 4.4 fixes."
  (let* ((members (c-lib-module-members ir))
         (functions (c99-collect-functions members))
         (records '()))
    (dolist (name (c-lib-export-names members))
      (let ((fn (find name functions :key #'c99-function-name :test #'string=)))
        (when (and fn (c-lib-prototype-text fn))
          (push fn records))))
    (sort records #'c-lib-prototype-order)))

(defun c-lib-prototype-lines (records)
  "The prototype lines of the exported RECORDS, one effect comment above each."
  (let ((lines '()))
    (dolist (fn records)
      (let ((comment (c-lib-effects-comment fn))
            (prototype (c-lib-prototype-text fn)))
        (push "" lines)
        (when comment (push comment lines))
        (push (format nil "DRG_EXPORT ~A;" prototype) lines)))
    (nreverse lines)))

(defun c-lib-header-text (ir public-name)
  "The public C header of the Core IR module IR under the name PUBLIC-NAME.
The header is the one docs/BINDGEN.md section 4.2 fixes: one include guard, the two
standard includes, the visibility macro, the C++ wrapper, and one prototype per export
in the order of section 4.4."
  (let* ((guard (c-lib-guard-name public-name))
         (lines (list "/* generated by drogen --target c-lib. Do not edit. */"
                      (format nil "#ifndef ~A" guard)
                      (format nil "#define ~A" guard)
                      ""
                      "#include <stdint.h>"
                      "#include <stddef.h>"
                      "")))
    (setf lines (append lines *c-lib-export-macro-lines*))
    (setf lines (append lines (list ""
                                    "#ifdef __cplusplus"
                                    "extern \"C\" {"
                                    "#endif")))
    (setf lines (append lines (c-lib-prototype-lines (c-lib-exported-records ir))))
    (setf lines (append lines (list ""
                                    "#ifdef __cplusplus"
                                    "}"
                                    "#endif"
                                    ""
                                    (format nil "#endif /* ~A */" guard))))
    (format nil "~{~A~%~}" lines)))

(defun c-lib-header-file-name (output)
  "The file name of the header written beside the output stem OUTPUT.
Only the last path component is used, so the include line of the companion unit never
carries a host path (docs/BINDGEN.md section 5 rule 2)."
  (let* ((stem (string output))
         (cut (max (or (position #\/ stem :from-end t) -1)
                   (or (position #\\ stem :from-end t) -1))))
    (concatenate 'string (subseq stem (1+ cut)) ".h")))

(defun c-lib-unit-text (unit-text header-file)
  "The companion C99 library unit of docs/BINDGEN.md section 4.5.
It is the emitted C99 UNIT-TEXT behind the include of the public header HEADER-FILE, so
the unit sees the DRG_EXPORT macro of section 4.3 and every definition matches the
prototype above it. The unit defines no entry point of its own."
  (concatenate 'string
               "/* Companion library unit generated by drogen --target c-lib. Do not edit. */"
               (string #\Newline)
               "#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)"
               (string #\Newline)
               "#define _POSIX_C_SOURCE 200809L"
               (string #\Newline)
               "#endif"
               (string #\Newline)
               "#include \""
               header-file
               "\""
               (string #\Newline)
               (string #\Newline)
               unit-text))

(defun emit-c-lib-module (ir &key public-name output
                             (max-mem-pages *c99-default-max-mem-pages*) max-fuel)
  "Emit the public header and the companion C99 library unit of one checked module.
Returns (values header-text unit-text diagnostics). HEADER-TEXT is the header of
docs/BINDGEN.md section 4.2, UNIT-TEXT the strict C99 unit of section 4.5 that defines
every drg_fn_* symbol the header declares, and DIAGNOSTICS the records of the C99
emitter, which are nil when both texts were emitted. PUBLIC-NAME is the public library
name of section 4.1 and defaults to the module name, and OUTPUT is the output stem whose
last path component names the header the companion unit includes. Both texts are
byte identical across two runs over the same input."
  (let* ((name (or public-name (c-lib-module-name ir)))
         (exported (c-lib-export-names (c-lib-module-members ir))))
    (multiple-value-bind (unit-text unit-diagnostics)
        (emit-c99-module ir :max-mem-pages max-mem-pages :max-fuel max-fuel
                            :exported exported)
      (if unit-diagnostics
          (values nil nil unit-diagnostics)
          (values (c-lib-header-text ir name)
                  (c-lib-unit-text unit-text (c-lib-header-file-name output))
                  nil)))))
