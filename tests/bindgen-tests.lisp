;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the C99 header binding generator (#183, stage 1).
;;;
;;; The pure tests drive drogen:bindgen-source on header strings and read the generated
;;; module and the structured records back. The driver tests write one temporary header,
;;; drive drogen:cli-run in process, and read the bytes it writes, so the whole command
;;; line surface of docs/BINDGEN.md section 2.1 is exercised without a subprocess. Every
;;; temporary file is removed again, whether the test passed or not.
;;;
;;; The last group feeds the generated module back into `drogen check` and into the
;;; canonical printer, which is the acceptance rule of docs/BINDGEN.md section 2.2.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "bindgen test ~A failed: expected ~S but got ~S" label expected actual))
  (incf *check-count*)
  1)

(defun bindgen-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "bindgen test ~A failed: expected a true value" label))
  (incf *check-count*)
  1)

(defun bindgen-test-codes (diagnostics)
  "The diagnostic codes of DIAGNOSTICS, in the order they were reported."
  (mapcar #'drogen:diagnostic-code diagnostics))

(defun bindgen-test-count-code (diagnostics code)
  "How many records of DIAGNOSTICS carry CODE."
  (count code diagnostics :key #'drogen:diagnostic-code :test #'string=))

(defun bindgen-test-header (&rest lines)
  "The C header text of LINES, one declaration per line."
  (with-output-to-string (out)
    (dolist (line lines)
      (write-string line out)
      (write-char #\Newline out))))

(defun bindgen-test-generate (text &rest options)
  "Generate the bindings of the header TEXT with the extra OPTIONS."
  (apply #'drogen:bindgen-source text :file "t.h" options))

(defun bindgen-test-temp-file (label)
  "A fresh unique temporary path for one bindgen test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-bindgen-test-~A-~D-~D" label stamp attempt)
          for path = (merge-pathnames name root)
          unless (probe-file path)
            do (return path))))

(defun bindgen-test-write (text path)
  "Write TEXT to PATH as UTF-8 and return PATH."
  (ensure-directories-exist path)
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun bindgen-test-read (path)
  "The UTF-8 text of PATH."
  (with-open-file (stream path :external-format :utf-8)
    (let ((text (make-string (file-length stream))))
      (string-right-trim (list #\Newline) (subseq text 0 (read-sequence text stream))))))

(defun bindgen-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun bindgen-test-trim (text)
  "TEXT without its trailing newline."
  (string-right-trim (list #\Newline #\Return) (or text "")))

(defun bindgen-test-base-name (path)
  "The last path component of PATH, without its directory."
  (let* ((text (namestring path))
         (cut (max (or (position #\/ text :from-end t) -1)
                   (or (position #\\ text :from-end t) -1))))
    (subseq text (1+ cut))))

(defparameter *bindgen-test-scalar-header*
  (bindgen-test-header "typedef int32_t drg_word;" "int8_t tiny(int8_t a);" "uint8_t utiny(uint8_t a);" "int16_t half(int16_t a);" "int32_t mix(int32_t a, int32_t b);" "uint32_t umix(uint32_t a);" "int64_t wide(int64_t a);" "uint64_t uwide(uint64_t a);" "float single(float v);" "double scale(double v);" "bool flag(bool up);" "void reset(void);")
  "One header row per line of the docs/BINDGEN.md section 3.2 table.")

;;; -------------------------------------------------------------------------------------
;;; Type mapping
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-scalar-table ()
  ;; Every row of docs/BINDGEN.md section 3.2 that the boundary of docs/FFI.md section 2
  ;; carries, and the refusal of the two 8 bit rows plus the 16 bit note.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate *bindgen-test-scalar-header*)
    (bindgen-test-expect-true "the header generates a module" (stringp output))
    (bindgen-test-expect "the module is one canonical line"
                         1
                         (count #\Newline output))
    (dolist (entry (list (cons "mix" "((a i32) (b i32)) -> i32")
                         (cons "umix" "((a u32)) -> u32")
                         (cons "wide" "((a i64)) -> i64")
                         (cons "uwide" "((a u64)) -> u64")
                         (cons "single" "((v f32)) -> f32")
                         (cons "scale" "((v f64)) -> f64")
                         (cons "flag" "((up bool)) -> bool")
                         (cons "reset" "() -> unit")))
      (bindgen-test-expect-true
       (format nil "the extern ~A carries its boundary types" (car entry))
       (not (null (search (format nil "(def-extern ~A ~A ! (ffi) \"~A\")"
                                  (car entry) (cdr entry) (car entry))
                          output)))))
    ;; the C symbol of every declaration is the C name verbatim
    (bindgen-test-expect-true "the C symbol is the C name"
                              (not (null (search "(def-extern mix ((a i32) (b i32)) -> i32 ! (ffi) \"mix\")"
                                                 output))))
    ;; the 8 bit rows are refused, never widened
    (bindgen-test-expect "the two 8 bit rows are refused"
                         2
                         (bindgen-test-count-code diagnostics "DRG-E7004"))
    ;; the 16 bit row is widened with one note
    (bindgen-test-expect "the 16 bit row carries one note"
                         1
                         (bindgen-test-count-code diagnostics "DRG-W7001"))
    (bindgen-test-expect "the widened extern is still emitted"
                         t
                         (not (null (search "(def-extern half ((a i32)) -> i32 ! (ffi) \"half\")"
                                            output))))
    (bindgen-test-expect "the note is a warning, not an error"
                         1
                         (count :warning diagnostics
                                :key #'drogen:diagnostic-severity))))

(defun bindgen-test-typedefs ()
  ;; A scalar typedef resolves to the ABI type of docs/FFI.md section 2 and emits nothing
  ;; of its own; a typedef of a non boundary type is refused.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "typedef int32_t drg_word;" "typedef uint64_t drg_big;" "drg_word mix(drg_word a, drg_big b);" "typedef int8_t tiny_t;" "typedef struct point point_t;"))
    (bindgen-test-expect "the typedef resolves in one extern"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern mix ((a i32) (b u64)) -> i32 ! (ffi) \"mix\"))"
                         (bindgen-test-trim output))
    (bindgen-test-expect "the refused typedefs are reported"
                         2
                         (length diagnostics))
    (bindgen-test-expect "a typedef of a non boundary type is DRG-E7004"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7004"))
    (bindgen-test-expect "a struct typedef is DRG-E7003"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7003"))))

(defun bindgen-test-declaration-order ()
  ;; docs/BINDGEN.md section 2.5: declarations sort by their generated Drogen name, so
  ;; two headers with the same declarations in a different order generate one byte image.
  (let* ((first-header (bindgen-test-header "int32_t zeta(int32_t a);" "int32_t alpha(int32_t a);" "int32_t mid(int32_t a);"))
         (second-header (bindgen-test-header "int32_t mid(int32_t a);" "int32_t zeta(int32_t a);" "int32_t alpha(int32_t a);")))
    (multiple-value-bind (first second)
        (values (bindgen-test-generate first-header)
                (bindgen-test-generate second-header))
      (bindgen-test-expect "a reordered header generates the same bytes" first second)
      (bindgen-test-expect "the declarations are sorted by generated name"
                           "(module t (version \"0.1\") (exports) (imports) (def-extern alpha ((a i32)) -> i32 ! (ffi) \"alpha\") (def-extern mid ((a i32)) -> i32 ! (ffi) \"mid\") (def-extern zeta ((a i32)) -> i32 ! (ffi) \"zeta\"))"
                           (bindgen-test-trim first)))))

;;; -------------------------------------------------------------------------------------
;;; Enums
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-enum ()
  ;; docs/BINDGEN.md section 3.4: a sequential enum becomes one def-type, a value that is
  ;; not the declaration index is DRG-E7004, and a macro value is DRG-E7003.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "enum shape { SHAPE_A = 0, SHAPE_B = 1 };")) 
    (bindgen-test-expect "a sequential enum becomes a def-type"
                         "(module t (version \"0.1\") (exports) (imports) (def-type shape (enum (shape_a i32) (shape_b i32))))"
                         (bindgen-test-trim output))
    (bindgen-test-expect "a sequential enum is clean"
                         nil
                         diagnostics))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "enum wide { W_A = 16, W_B = 32 };"))
    (bindgen-test-expect "a non sequential enum is refused"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7004"))
    (bindgen-test-expect "the refused enum is left out"
                         "(module t (version \"0.1\") (exports) (imports))"
                         (bindgen-test-trim output)))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "#define WIDE 4" "enum macro { M_A = WIDE };"))
    ;; the macro definition itself and the enum that needs its value are both reported
    (bindgen-test-expect "a macro enumerator value is unsupported"
                         2
                         (bindgen-test-count-code diagnostics "DRG-E7003"))
    (bindgen-test-expect "the macro enum is left out"
                         "(module t (version \"0.1\") (exports) (imports))"
                         (bindgen-test-trim output)))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "enum { U_A = 0 };"))
    (declare (ignore output))
    (bindgen-test-expect "an anonymous enum is unsupported"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7003")))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "enum implicit { I_A, I_B, I_C };"))
    (declare (ignore diagnostics))
    (bindgen-test-expect "implicit enumerator values count from zero"
                         "(module t (version \"0.1\") (exports) (imports) (def-type implicit (enum (i_a i32) (i_b i32) (i_c i32))))"
                         (bindgen-test-trim output))))

;;; -------------------------------------------------------------------------------------
;;; Refusals
;;; -------------------------------------------------------------------------------------

(defparameter *bindgen-test-unsupported-header*
  (bindgen-test-header "struct point { int32_t x; int32_t y; };" "union value { int32_t a; float b; };" "void mix(int32_t *out);" "static int32_t hidden(int32_t a);" "int32_t variadic(int32_t n, ...);" "double complex weird(double complex z);" "void * untyped(void * p);" "int32_t body(int32_t a) { return a; }" "size_t count(void);" "#define MAGIC 4" "int32_t good(int32_t a);")
  "One header holding every construct of docs/BINDGEN.md section 2.4 that is refused.")

(defun bindgen-test-unsupported ()
  ;; docs/BINDGEN.md section 2.4: every refused construct is reported, the declaration is
  ;; skipped, and the generator continues with the rest of the header so a user sees every
  ;; problem in one run.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate *bindgen-test-unsupported-header*)
    (bindgen-test-expect "the accepted declaration is still emitted"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern good ((a i32)) -> i32 ! (ffi) \"good\"))"
                         (bindgen-test-trim output))
    (bindgen-test-expect "every refused construct is reported once"
                         10
                         (length diagnostics))
    (bindgen-test-expect "the unsupported constructs are DRG-E7003"
                         4
                         (bindgen-test-count-code diagnostics "DRG-E7003"))
    (bindgen-test-expect "the boundary refusals are DRG-E7004"
                         6
                         (bindgen-test-count-code diagnostics "DRG-E7004"))
    (bindgen-test-expect "every record carries the generator stage"
                         10
                         (count "bindgen" diagnostics
                                :key #'drogen:diagnostic-stage :test #'string=))
    (bindgen-test-expect "every record carries a span with a file"
                         10
                         (count "t.h" diagnostics
                                :key (lambda (diag)
                                       (drogen:source-span-file
                                        (drogen:diagnostic-span diag)))
                                :test #'string=))
    (dolist (diag diagnostics)
      (bindgen-test-expect-true
       (format nil "the record ~A names a repair" (drogen:diagnostic-code diag))
       (and (stringp (drogen:diagnostic-repair-hint diag))
            (> (length (drogen:diagnostic-repair-hint diag)) 0))))))

(defun bindgen-test-malformed ()
  ;; An unterminated comment is DRG-E7002 and produces no output at all, so a truncated
  ;; header is never read as if it were complete.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "int32_t good(int32_t a);" "/* never closed"))
    (bindgen-test-expect "an unterminated comment is DRG-E7002"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7002"))
    (bindgen-test-expect "a malformed header writes no output"
                         nil
                         output))
  ;; A declaration with no terminating semicolon is DRG-E7002 as well.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "int32_t good(int32_t a)"))
    (bindgen-test-expect "a declaration with no semicolon is DRG-E7002"
                         1
                         (bindgen-test-count-code diagnostics "DRG-E7002"))
    (bindgen-test-expect "the unterminated declaration writes no output"
                         nil
                         output))
  ;; The include guard is accepted and ignored, and the guard never reaches the output.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "#ifndef T_H" "#define T_H" "#include <stdint.h>" "int32_t mix(int32_t a);" "#endif"))
    (bindgen-test-expect "an include guard is accepted"
                         nil
                         diagnostics)
    (bindgen-test-expect "the guard never reaches the output"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern mix ((a i32)) -> i32 ! (ffi) \"mix\"))"
                         (bindgen-test-trim output))
    (bindgen-test-expect "no preprocessor line reaches the output"
                         nil
                         (search "#" output))))

;;; -------------------------------------------------------------------------------------
;;; Names
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-names ()
  ;; docs/BINDGEN.md section 2.3: a generated name is lower-cased with every other
  ;; character replaced by a hyphen, a name that would start with a digit or a hyphen is
  ;; prefixed with ext-, and the C symbol is never changed.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "int32_t Mix_It(int32_t a);"))
    (declare (ignore diagnostics))
    (bindgen-test-expect "the name is lower-cased and the C symbol stays verbatim"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern mix_it ((a i32)) -> i32 ! (ffi) \"Mix_It\"))"
                         (bindgen-test-trim output)))
  (bindgen-test-expect-true "a reserved word is prefixed"
                            (not (null (search "(def-extern ext-match"
                                               (bindgen-test-generate (bindgen-test-header "int32_t match(int32_t a);"))))))
  ;; A C name that escapes to the same Drogen name as another is DRG-E7005 and both are
  ;; left out, so the module never holds two declarations of one name.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "int32_t mix_it(int32_t a);" "int32_t Mix_It(int32_t a);"))
    (bindgen-test-expect "a name collision is DRG-E7005"
                         2
                         (bindgen-test-count-code diagnostics "DRG-E7005"))
    (bindgen-test-expect "the colliding declarations are left out"
                         "(module t (version \"0.1\") (exports) (imports))"
                         (bindgen-test-trim output))))

;;; -------------------------------------------------------------------------------------
;;; Options
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-options ()
  ;; --module, --prefix, --export-symbols, --allow, and --deny of section 2.1.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate (bindgen-test-header "int32_t mix(int32_t a);")
                             :module "c-math"
                             :prefix "ext-"
                             :export-symbols t)
    (bindgen-test-expect "the module name, the prefix, and the exports list are applied"
                         "(module c-math (version \"0.1\") (exports ext-mix) (imports) (def-extern ext-mix ((a i32)) -> i32 ! (ffi) \"mix\"))"
                         (bindgen-test-trim output))
    (bindgen-test-expect "the prefixed module is clean" nil diagnostics)
    (bindgen-test-expect "the C symbol is never changed by the prefix"
                         t
                         (not (null (search "\"mix\")" output)))))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "int32_t mix(int32_t a);" "int32_t keep(int32_t a);")
       :allow (list "mix"))
    (declare (ignore diagnostics))
    (bindgen-test-expect "--allow keeps only the named declaration"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern mix ((a i32)) -> i32 ! (ffi) \"mix\"))"
                         (bindgen-test-trim output)))
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "int32_t mix(int32_t a);" "int32_t keep(int32_t a);")
       :deny (list "mix"))
    (declare (ignore diagnostics))
    (bindgen-test-expect "--deny skips the named declaration"
                         "(module t (version \"0.1\") (exports) (imports) (def-extern keep ((a i32)) -> i32 ! (ffi) \"keep\"))"
                         (bindgen-test-trim output)))
  (bindgen-test-expect "the default module name is the sanitized file stem"
                       "c-math"
                       (drogen:bindgen-module-name "some/dir/c_math.h"))
  (bindgen-test-expect "a file stem that starts with a digit is prefixed"
                       "hdr-3d-math"
                       (drogen:bindgen-module-name "3d_math.h")))

;;; -------------------------------------------------------------------------------------
;;; Determinism
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-deterministic ()
  ;; docs/BINDGEN.md section 5: two runs over the same input with the same options
  ;; produce byte-identical output, and no host path reaches an emitted byte.
  (let ((path (bindgen-test-temp-file "deterministic.h")))
    (unwind-protect
         (progn
           (bindgen-test-write *bindgen-test-scalar-header* path)
           (multiple-value-bind (first second)
               (values (drogen:bindgen-file (namestring path))
                       (drogen:bindgen-file (namestring path)))
             (bindgen-test-expect "two runs generate the same bytes" first second)
             (bindgen-test-expect-true "no path reaches the output"
                                       (null (search (namestring path) first)))
             (bindgen-test-expect-true "no temporary directory reaches the output"
                                       (null (search (namestring (uiop:temporary-directory))
                                                     first)))))
      (ignore-errors (delete-file path)))))

;;; -------------------------------------------------------------------------------------
;;; The driver
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-cli-writes-a-file ()
  (let ((header (bindgen-test-temp-file "c_math.h"))
        (out (bindgen-test-temp-file "c_math.drg")))
    (unwind-protect
         (progn
           (bindgen-test-write
            (bindgen-test-header "typedef int32_t drg_word;" "int32_t mix(drg_word a, drg_word b);" "enum shape { SHAPE_A = 0, SHAPE_B = 1 };")
            header)
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "-o" (namestring out)
                                          "--module" "c-math"))
             (bindgen-test-expect "bindgen -o exits 0" 0 code)
             (bindgen-test-expect "bindgen -o writes nothing to standard output" "" out-text)
             (bindgen-test-expect "bindgen -o writes no diagnostic" "" err-text)
             (bindgen-test-expect "bindgen -o writes the module"
                                  "(module c-math (version \"0.1\") (exports) (imports) (def-extern mix ((a i32) (b i32)) -> i32 ! (ffi) \"mix\") (def-type shape (enum (shape_a i32) (shape_b i32))))"
                                  (bindgen-test-read out)))
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout"
                                          "--module" "c-math" "--prefix" "ext-"
                                          "--export-symbols"))
             (bindgen-test-expect "bindgen --stdout exits 0" 0 code)
             (bindgen-test-expect "bindgen --stdout writes no diagnostic" "" err-text)
             (bindgen-test-expect "bindgen --stdout writes one module form"
                                  "(module c-math (version \"0.1\") (exports ext-mix) (imports) (def-extern ext-mix ((a i32) (b i32)) -> i32 ! (ffi) \"mix\") (def-type shape (enum (shape_a i32) (shape_b i32))))"
                                  (bindgen-test-trim out-text))))
      (ignore-errors (delete-file header))
      (ignore-errors (delete-file out)))))

(defun bindgen-test-cli-diagnostics ()
  (let ((header (bindgen-test-temp-file "unsupported.h"))
        (out (bindgen-test-temp-file "unsupported.drg")))
    (unwind-protect
         (progn
           (bindgen-test-write *bindgen-test-unsupported-header* header)
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "-o" (namestring out)))
             (declare (ignore out-text))
             (bindgen-test-expect "a header with a refusal exits 1" 1 code)
             (bindgen-test-expect "the text diagnostics name the code"
                                  t
                                  (not (null (search "DRG-E7004" err-text))))
             (bindgen-test-expect "the file is still written for the kept declarations"
                                  t
                                  (not (null (probe-file out))))
             (bindgen-test-expect-true "the generated module holds only the kept declaration"
                                       (not (null (search "(def-extern good"
                                                          (bindgen-test-read out)))))
             (bindgen-test-expect-true "the generated module holds no refused declaration"
                                       (null (search "variadic" (bindgen-test-read out)))))
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout"
                                          "--diag-format" "json"))
             (bindgen-test-expect "a json diagnostic envelope exits 1" 1 code)
             (bindgen-test-expect-true "the json envelope carries the schema version"
                                       (not (null (search "\"schema_version\": \"0.1\""
                                                          err-text))))
             (bindgen-test-expect-true "the json envelope is the error status"
                                       (not (null (search "\"status\": \"error\"" err-text))))
             (bindgen-test-expect-true "the module is still on standard output"
                                       (not (null (search "(module " out-text)))))
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout"
                                          "--diag-format" "sexp"))
             (declare (ignore out-text))
             (bindgen-test-expect "a sexp diagnostic envelope exits 1" 1 code)
             (bindgen-test-expect-true "the sexp envelope names the stage"
                                       (not (null (search "(stage bindgen)" err-text)))))
           ;; the input path is reported in diagnostics and never reaches the output
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout"))
             (declare (ignore code))
             (bindgen-test-expect-true "the diagnostics name the header"
                                       (not (null (search (namestring header) err-text))))
             (bindgen-test-expect-true "the output never names the header path"
                                       (null (search (namestring header) out-text))))
           ;; two runs of the same command produce the same bytes
           (multiple-value-bind (first second)
               (values (multiple-value-list
                        (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout")))
                       (multiple-value-list
                        (bindgen-test-invoke (list "bindgen" (namestring header) "--stdout"))))
             (bindgen-test-expect "two driver runs agree on the exit code"
                                  (first first) (first second))
             (bindgen-test-expect "two driver runs are byte identical"
                                  (second first) (second second))
             (bindgen-test-expect "two driver runs report the same records"
                                  (third first) (third second))))
      (ignore-errors (delete-file header))
      (ignore-errors (delete-file out)))))

(defun bindgen-test-cli-usage ()
  ;; docs/BINDGEN.md section 2.1: exit 2 on a usage error or an unreadable header.
  (let ((header (bindgen-test-temp-file "usage.h"))
        (missing (bindgen-test-temp-file "missing.h")))
    (unwind-protect
         (progn
           (bindgen-test-write (bindgen-test-header "int32_t mix(int32_t a);") header)
           (bindgen-test-expect "bindgen without a header exits 2"
                                2 (bindgen-test-invoke (list "bindgen")))
           (bindgen-test-expect "bindgen without -o or --stdout exits 2"
                                2 (bindgen-test-invoke (list "bindgen" (namestring header))))
           (bindgen-test-expect "bindgen with both -o and --stdout exits 2"
                                2 (bindgen-test-invoke (list "bindgen" (namestring header)
                                                             "-o" (namestring header)
                                                             "--stdout")))
           (bindgen-test-expect "bindgen with a bad --diag-format exits 2"
                                2 (bindgen-test-invoke (list "bindgen" (namestring header)
                                                             "--stdout"
                                                             "--diag-format" "yaml")))
           (bindgen-test-expect "bindgen of a missing header exits 2"
                                2 (bindgen-test-invoke (list "bindgen" (namestring missing)
                                                             "--stdout")))
           ;; a header path that exists but cannot be read is DRG-E7001 from the library
           (multiple-value-bind (output diagnostics)
               (drogen:bindgen-file (namestring missing))
             (bindgen-test-expect "an unreadable header produces no output" nil output)
             (bindgen-test-expect "an unreadable header is DRG-E7001"
                                  1 (bindgen-test-count-code diagnostics "DRG-E7001"))))
      (ignore-errors (delete-file header)))))

;;; -------------------------------------------------------------------------------------
;;; The generated module is a module the compiler accepts
;;; -------------------------------------------------------------------------------------

(defun bindgen-test-output-is-accepted ()
  ;; docs/BINDGEN.md section 2.2: the generated file is one (module ...) form that
  ;; `drogen check` accepts unmodified, and `drogen format` is a no-op on it.
  ;; The fixture holds prototypes only, because the surface `def-type` a generated enum
  ;; needs is still outside the v0.1 lowering subset (it lands with the aggregates of
  ;; #182); the enum path is covered by bindgen-test-enum instead.
  (let ((header (bindgen-test-temp-file "accept.h"))
        (out (bindgen-test-temp-file "accept.drg")))
    (unwind-protect
         (progn
           (bindgen-test-write
            (bindgen-test-header "#ifndef ACCEPT_H" "#define ACCEPT_H" "typedef int32_t drg_word;" "int32_t mix(drg_word a, drg_word b);" "double scale(double v);" "void reset(void);" "#endif")
            header)
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "bindgen" (namestring header) "-o" (namestring out)
                                          "--module" "c-math" "--export-symbols"))
             (declare (ignore out-text))
             (bindgen-test-expect "the header of the acceptance fixture generates" 0 code)
             (bindgen-test-expect "the acceptance fixture is clean" "" err-text))
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "check" (namestring out)))
             (declare (ignore out-text))
             (bindgen-test-expect "drogen check accepts the generated module" 0 code)
             (bindgen-test-expect "drogen check reports nothing" "" err-text))
           (let ((text (bindgen-test-read out)))
             (multiple-value-bind (nodes diagnostics)
                 (drogen:read-source (concatenate 'string text (string #\Newline))
                                     :file "accept.drg")
               (bindgen-test-expect "the generated module reads clean" nil diagnostics)
               (bindgen-test-expect "the generated module is one form" 1 (length nodes))
               (bindgen-test-expect "drogen format is a no-op on the generated module"
                                    (concatenate 'string text (string #\Newline))
                                    (drogen:print-program nodes)))))
      (ignore-errors (delete-file header))
      (ignore-errors (delete-file out)))))

(defun bindgen-test-lowering-accepts-output ()
  ;; The generated externs lower and check as a module of the compiler, not just as text.
  ;; The fixture is prototypes only: the `def-type` a generated enum needs is not a
  ;; surface member the v0.1 lowering accepts yet (it lists def-enum instead), so an enum
  ;; declaration is covered by bindgen-test-enum and never by this lowering check.
  (multiple-value-bind (output diagnostics)
      (bindgen-test-generate
       (bindgen-test-header "int32_t mix(int32_t a, int32_t b);" "double scale(double v);")
       :module "c-math"
       :export-symbols t)
    (bindgen-test-expect "the acceptance module is clean" nil diagnostics)
    (multiple-value-bind (ir ir-diagnostics) (drogen:lower-source output)
      (bindgen-test-expect "the generated module lowers" nil ir-diagnostics)
      (multiple-value-bind (checked check-diagnostics)
          (drogen:check-ir-module ir)
        (declare (ignore checked))
        (bindgen-test-expect "the lowered module checks" nil check-diagnostics)))))

;;; -------------------------------------------------------------------------------------
;;; The c-lib exporter (docs/BINDGEN.md section 4)
;;; -------------------------------------------------------------------------------------

(defparameter *bindgen-test-c-lib-source*
  (concatenate 'string
               "(module mix-demo (version \"0.1\") (exports mix bump) (imports)"
               " (def-fn mix ((a i32) (b i32)) -> i32 ! (pure) (i32.add a b))"
               " (def-fn bump ((x i32)) -> i32 ! (pure) (i32.add x 1i32)))")
  "One surface module with two exported functions for the c-lib tests.")

(defun bindgen-test-c-lib-emit ()
  "The (values header unit diagnostics) of the c-lib build of the test module."
  (multiple-value-bind (ir lower-diagnostics)
      (drogen:lower-source *bindgen-test-c-lib-source*)
    (bindgen-test-expect "the c-lib fixture lowers" nil lower-diagnostics)
    (drogen:emit-c-lib-module ir :public-name "mix-demo" :output "build/mix-demo")))

(defun bindgen-test-c-lib-header ()
  ;; docs/BINDGEN.md section 4.2 and section 4.4: one include guard, the two standard
  ;; includes, the visibility macro, a C++ wrapper around every declaration, and one
  ;; prototype per export spelled with the drg_fn_ symbol of the emitted C99 unit.
  (multiple-value-bind (header unit diagnostics) (bindgen-test-c-lib-emit)
    (declare (ignore unit))
    (bindgen-test-expect "a c-lib build of the fixture is clean" nil diagnostics)
    (bindgen-test-expect-true "the header opens with the generated note"
                              (not (null (search "/* generated by drogen --target c-lib. Do not edit. */"
                                                 header))))
    (bindgen-test-expect-true "the include guard is the public name in upper case"
                              (not (null (search "#ifndef DRG_LIB_MIX_DEMO_H" header))))
    (bindgen-test-expect "the guard helper spells the guard of the public name"
                         "DRG_LIB_MIX_DEMO_H"
                         (drogen:c-lib-guard-name "mix-demo"))
    (bindgen-test-expect-true "the header defines the include guard"
                              (not (null (search "#define DRG_LIB_MIX_DEMO_H" header))))
    (bindgen-test-expect-true "the header closes the include guard"
                              (not (null (search "#endif /* DRG_LIB_MIX_DEMO_H */" header))))
    (bindgen-test-expect-true "the header has no pragma once"
                              (null (search "#pragma once" header)))
    (bindgen-test-expect-true "the header includes the two standard headers"
                              (and (not (null (search "#include <stdint.h>" header)))
                                   (not (null (search "#include <stddef.h>" header)))))
    (bindgen-test-expect-true "the header defines the visibility macro"
                              (not (null (search "#define DRG_EXPORT" header))))
    (bindgen-test-expect-true "the header opens the C++ wrapper"
                              (not (null (search (concatenate 'string "#ifdef __cplusplus"
                                                              (string #\Newline)
                                                              "extern \"C\" {")
                                                 header))))
    (bindgen-test-expect-true "the header declares the exported symbol"
                              (not (null (search "DRG_EXPORT int32_t drg_fn_mix(int32_t drg_v_a, int32_t drg_v_b);"
                                                 header))))
    (bindgen-test-expect-true "the header declares a one parameter export"
                              (not (null (search "DRG_EXPORT int32_t drg_fn_bump(int32_t drg_v_x);"
                                                 header))))
    (bindgen-test-expect-true "the prototypes sort by their C identifier"
                              (< (or (search "drg_fn_bump" header) 0)
                                 (or (search "drg_fn_mix" header) 0)))
    (bindgen-test-expect-true "a pure export carries no effect comment"
                              (null (search "/* effects:" header)))
    (bindgen-test-expect-true "the header holds no tab and no carriage return"
                              (and (null (search (string #\Tab) header))
                                   (null (search (string #\Return) header))))
    (bindgen-test-expect-true "the header ends with one line feed"
                              (let ((size (length header)))
                                (and (> size 1)
                                     (char= (char header (1- size)) #\Newline)
                                     (not (char= (char header (- size 2)) #\Newline)))))))

(defun bindgen-test-c-lib-unit ()
  ;; docs/BINDGEN.md section 4.5: the companion unit includes the public header, defines
  ;; every drg_fn_ symbol the header declares, and defines no entry point of its own.
  (multiple-value-bind (header unit diagnostics) (bindgen-test-c-lib-emit)
    (declare (ignore header))
    (bindgen-test-expect "a c-lib unit build is clean" nil diagnostics)
    (bindgen-test-expect-true "the unit includes the public header"
                              (not (null (search (concatenate 'string "#include \""
                                                              "mix-demo.h\"")
                                                 unit))))
    (bindgen-test-expect-true "the unit defines the exported symbol at external linkage"
                              (not (null (search (concatenate 'string
                                                              "DRG_EXPORT int32_t drg_fn_mix"
                                                              "(int32_t drg_v_a, int32_t drg_v_b) {")
                                                 unit))))
    (bindgen-test-expect-true "the exported function is never static"
                              (null (search "static int32_t drg_fn_mix" unit)))
    (bindgen-test-expect-true "the unit defines no entry point"
                              (null (search "main(" unit)))))

(defun bindgen-test-c-lib-deterministic ()
  ;; docs/BINDGEN.md section 5: two runs over the same input produce byte identical
  ;; output, and no host path reaches an emitted byte.
  (multiple-value-bind (first-header first-unit first-diagnostics)
      (bindgen-test-c-lib-emit)
    (declare (ignore first-diagnostics))
    (multiple-value-bind (second-header second-unit second-diagnostics)
        (bindgen-test-c-lib-emit)
      (declare (ignore second-diagnostics))
      (bindgen-test-expect "two c-lib headers are byte identical" first-header second-header)
      (bindgen-test-expect "two c-lib units are byte identical" first-unit second-unit)
      (bindgen-test-expect-true "no host path reaches the header"
                                (null (search (namestring (uiop:temporary-directory))
                                              first-header)))
      (bindgen-test-expect-true "no host path reaches the unit"
                                (null (search (namestring (uiop:temporary-directory))
                                              first-unit))))))

(defun bindgen-test-c-lib-cli ()
  ;; The driver writes the public header and the companion unit of docs/BINDGEN.md
  ;; section 4.1 for one output stem, and two runs write the same bytes.
  (let ((source-file (bindgen-test-temp-file "mix-demo.drg"))
        (stem (bindgen-test-temp-file "mix-demo-out")))
    (unwind-protect
         (let ((header-path (concatenate 'string (namestring stem) ".h"))
               (unit-path (concatenate 'string (namestring stem) ".c")))
           (bindgen-test-write *bindgen-test-c-lib-source* source-file)
           (multiple-value-bind (code out-text err-text)
               (bindgen-test-invoke (list "build" (namestring source-file)
                                          "--target" "c-lib" "-o" (namestring stem)))
             (declare (ignore out-text))
             (bindgen-test-expect "the c-lib build exits 0" 0 code)
             (bindgen-test-expect "the c-lib build reports nothing" "" err-text))
           (bindgen-test-expect-true "the c-lib build writes the public header"
                                     (not (null (probe-file header-path))))
           (bindgen-test-expect-true "the c-lib build writes the companion unit"
                                     (not (null (probe-file unit-path))))
           (let ((header (bindgen-test-read header-path))
                 (unit (bindgen-test-read unit-path)))
             (bindgen-test-expect-true "the written header carries the include guard"
                                       (not (null (search "DRG_LIB_MIX_DEMO_H" header))))
             (bindgen-test-expect-true "the written header declares the export"
                                       (not (null (search "drg_fn_mix" header))))
             (bindgen-test-expect-true "the written unit includes the header by name"
                                       (not (null (search (concatenate 'string
                                                                       "#include \""
                                                                       (bindgen-test-base-name stem)
                                                                       ".h\"")
                                                          unit))))
             (multiple-value-bind (code out-text err-text)
                 (bindgen-test-invoke (list "build" (namestring source-file)
                                            "--target" "c-lib" "-o" (namestring stem)))
               (declare (ignore out-text err-text))
               (bindgen-test-expect "the second c-lib build exits 0" 0 code))
             (bindgen-test-expect "two c-lib builds write the same header bytes"
                                  header
                                  (bindgen-test-read header-path))
             (bindgen-test-expect "two c-lib builds write the same unit bytes"
                                  unit
                                  (bindgen-test-read unit-path))
             ;; the --public-name option changes the include guard
             (multiple-value-bind (code out-text err-text)
                 (bindgen-test-invoke (list "build" (namestring source-file)
                                            "--target" "c-lib"
                                            "--public-name" "my-lib"
                                            "-o" (namestring stem)))
               (declare (ignore out-text))
               (bindgen-test-expect "a named c-lib build exits 0" 0 code)
               (bindgen-test-expect "a named c-lib build reports nothing" "" err-text))
             (bindgen-test-expect-true "the public name selects the guard"
                                       (not (null (search "DRG_LIB_MY_LIB_H"
                                                          (bindgen-test-read header-path)))))
             ;; a c-lib build has no source map to write
             (bindgen-test-expect "c-lib with --emit-sourcemap exits 2"
                                  2
                                  (bindgen-test-invoke
                                   (list "build" (namestring source-file)
                                         "--target" "c-lib" "-o" (namestring stem)
                                         "--emit-sourcemap" (namestring stem))))))
      (ignore-errors (delete-file source-file))
      (ignore-errors (delete-file (concatenate 'string (namestring stem) ".h")))
      (ignore-errors (delete-file (concatenate 'string (namestring stem) ".c"))))))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun run-bindgen-tests ()
  (let ((*check-count* 0))
    (bindgen-test-scalar-table)
    (bindgen-test-typedefs)
    (bindgen-test-declaration-order)
    (bindgen-test-enum)
    (bindgen-test-unsupported)
    (bindgen-test-malformed)
    (bindgen-test-names)
    (bindgen-test-options)
    (bindgen-test-deterministic)
    (bindgen-test-cli-writes-a-file)
    (bindgen-test-cli-diagnostics)
    (bindgen-test-cli-usage)
    (bindgen-test-output-is-accepted)
    (bindgen-test-lowering-accepts-output)
    (bindgen-test-c-lib-header)
    (bindgen-test-c-lib-unit)
    (bindgen-test-c-lib-deterministic)
    (bindgen-test-c-lib-cli)
    *check-count*))
