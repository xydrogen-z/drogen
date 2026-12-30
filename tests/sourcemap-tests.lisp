;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for deterministic source maps and structured runtime trap backtraces (#104).
;;;
;;; Every check builds an artifact through drogen:cli-run with --emit-sourcemap, reads the
;;; emitted .map.json, and asserts the schema, the source digest, the sorted mappings, and
;;; the exact target positions. A module with an intentional out-of-bounds memory load
;;; checks that resolve-trap-location maps the trapping Wasm offset back to the exact
;;; originating source function, line, and column.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun sm-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun sm-test-read-text (path)
  "The UTF-8 text of PATH, or NIL when it cannot be read."
  (when (probe-file path)
    (uiop:read-file-string path)))

(defun sm-test-read-bytes (path)
  "The octets of PATH, or NIL when it cannot be read."
  (when (probe-file path)
    (with-open-file (stream path :direction :input :element-type '(unsigned-byte 8))
      (let* ((length (file-length stream))
             (buffer (make-array length :element-type '(unsigned-byte 8))))
        (read-sequence buffer stream)
        buffer))))

(defun sm-test-temp-directory (label)
  "Create and return a fresh unique temporary directory for one source map test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-sourcemap-test-~A-~D-~D" label stamp attempt)
          for directory = (merge-pathnames (make-pathname :directory (list :relative name)) root)
          unless (probe-file directory)
            do (ensure-directories-exist directory)
               (return directory))))

(defun sm-test-delete-directory (directory)
  "Delete DIRECTORY and every file under it, ignoring every error."
  (ignore-errors
    (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))

(defun sm-test-example (name)
  "The pathname of the surface example NAME."
  (merge-pathnames (make-pathname :directory '(:relative "examples")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun sm-test-lines (text)
  "The lines of TEXT, without newline terminators."
  (let ((lines '())
        (start 0)
        (length (length text)))
    (loop for i from 0 below length
          when (char= (char text i) #\Newline)
            do (push (subseq text start i) lines)
               (setf start (1+ i)))
    (when (< start length)
      (push (subseq text start length) lines))
    (nreverse lines)))

(defun sm-test-int-after (text marker start)
  "The first integer that follows MARKER in TEXT at or after START, or NIL."
  (let ((pos (search marker text :start2 start)))
    (when pos
      (let ((cursor (+ pos (length marker))))
        (loop while (and (< cursor (length text))
                         (not (digit-char-p (char text cursor))))
              do (incf cursor))
        (let ((end cursor))
          (loop while (and (< end (length text))
                           (digit-char-p (char text end)))
                do (incf end))
          (when (> end cursor)
            (parse-integer (subseq text cursor end))))))))

(defun sm-test-mapping-offset (json fn-name)
  "The target_offset of the mapping named FN-NAME in the JSON text, or NIL."
  (let ((pos (search (concatenate 'string "\"fn\": \"" fn-name "\"") json)))
    (when pos
      (sm-test-int-after json "\"target_offset\": " pos))))

(defun sm-test-mapping-line (json fn-name)
  "The target_line of the mapping named FN-NAME in the JSON text, or NIL."
  (let ((pos (search (concatenate 'string "\"fn\": \"" fn-name "\"") json)))
    (when pos
      (sm-test-int-after json "\"target_line\": " pos))))

(defun sm-test-find-opcode (bytes start limit byte)
  "The first offset in BYTES at or after START and below LIMIT holding BYTE, or NIL."
  (loop for i from start below limit
        when (= (aref bytes i) byte)
          return i))

(defparameter *sm-test-trap-source*
  (concatenate 'string
               "(module trap-demo" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports boom)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn boom ((addr i32)) -> i32 ! (alloc)" (string #\Newline)
               "    (mem-load-i32 addr)))" (string #\Newline))
  "A surface module whose mem-load-i32 traps when it reads past the linear memory.")

;;; -------------------------------------------------------------------------------------
;;; Wasm source map
;;; -------------------------------------------------------------------------------------

(defun sm-check-wasm-map ()
  (let* ((directory (sm-test-temp-directory "wasm"))
         (source (sm-test-example "math_utils"))
         (wasm (merge-pathnames "math.wasm" directory))
         (map (merge-pathnames "math.map.json" directory)))
    (unwind-protect
         (let ((source-text (sm-test-read-text (namestring source))))
           (multiple-value-bind (code out err)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring wasm)
                                     "--emit-sourcemap" (namestring map)))
             (declare (ignore out))
             (expect-equal "sourcemap wasm: build code" 0 code)
             (expect-equal "sourcemap wasm: build stderr" "" err)
             (let ((json (sm-test-read-text (namestring map)))
                   (bytes (sm-test-read-bytes (namestring wasm))))
               (expect-true "sourcemap wasm: map written" (not (null json)))
               (expect-true "sourcemap wasm: schema version"
                            (search "\"schema_version\": \"0.1\"" json))
               (expect-true "sourcemap wasm: target"
                            (search "\"target\": \"wasm\"" json))
               (expect-true "sourcemap wasm: output file"
                            (search (format nil "\"output_file\": \"~A\""
                                            (namestring wasm))
                                    json))
               (let* ((marker "\"source_sha256\": \"")
                      (digest-start (+ (search marker json) (length marker))))
                 (expect-equal "sourcemap wasm: source sha256"
                               (drogen:query-sha256-hex source-text)
                               (subseq json digest-start (+ digest-start 64))))
               (let ((square (sm-test-mapping-offset json "square"))
                     (clamp (sm-test-mapping-offset json "clamp-positive"))
                     (sum (sm-test-mapping-offset json "sum-of-squares")))
                 (expect-true "sourcemap wasm: square offset"
                              (integerp square))
                 (expect-true "sourcemap wasm: clamp offset"
                              (integerp clamp))
                 (expect-true "sourcemap wasm: sum offset"
                              (integerp sum))
                 (expect-true "sourcemap wasm: offsets inside the artifact"
                              (and (< square (length bytes))
                                   (< clamp (length bytes))
                                   (< sum (length bytes))))
                 (expect-true "sourcemap wasm: mappings sorted"
                              (< square clamp sum))
                 (expect-true "sourcemap wasm: square source line"
                              (search "\"fn\": \"square\"" json))
                 (expect-true "sourcemap wasm: square source line 24"
                              (search "\"source_line\": 24" json))
                 (expect-true "sourcemap wasm: square source col 3"
                              (search "\"source_col\": 3" json))))))
      (sm-test-delete-directory directory))))

;;; -------------------------------------------------------------------------------------
;;; C99 and WAT line maps
;;; -------------------------------------------------------------------------------------

(defun sm-check-c-map ()
  (let* ((directory (sm-test-temp-directory "c"))
         (source (sm-test-example "math_utils"))
         (artifact (merge-pathnames "math.c" directory))
         (map (merge-pathnames "math.c.map.json" directory)))
    (unwind-protect
         (multiple-value-bind (code out err)
             (sm-test-invoke (list "build" (namestring source)
                                   "--target" "c"
                                   "-o" (namestring artifact)
                                   "--emit-sourcemap" (namestring map)))
           (declare (ignore out))
           (expect-equal "sourcemap c: build code" 0 code)
           (expect-equal "sourcemap c: build stderr" "" err)
           (let ((json (sm-test-read-text (namestring map)))
                 (text (sm-test-read-text (namestring artifact))))
             (expect-true "sourcemap c: map written" (not (null json)))
             (expect-true "sourcemap c: target"
                          (search "\"target\": \"c\"" json))
             (let* ((line (sm-test-mapping-line json "square"))
                    (lines (sm-test-lines text)))
               (expect-true "sourcemap c: square line"
                            (integerp line))
               (expect-true "sourcemap c: square line points to drg_fn_square"
                            (and line
                                 (<= 1 line (length lines))
                                 (search "drg_fn_square(" (nth (1- line) lines))))
               (expect-true "sourcemap c: square line is a definition"
                            (and line
                                 (search "{" (nth (1- line) lines)))))))
      (sm-test-delete-directory directory))))

(defun sm-check-wat-map ()
  (let* ((directory (sm-test-temp-directory "wat"))
         (source (sm-test-example "math_utils"))
         (artifact (merge-pathnames "math.wat" directory))
         (map (merge-pathnames "math.wat.map.json" directory)))
    (unwind-protect
         (multiple-value-bind (code out err)
             (sm-test-invoke (list "build" (namestring source)
                                   "--target" "wat"
                                   "-o" (namestring artifact)
                                   "--emit-sourcemap" (namestring map)))
           (declare (ignore out))
           (expect-equal "sourcemap wat: build code" 0 code)
           (expect-equal "sourcemap wat: build stderr" "" err)
           (let ((json (sm-test-read-text (namestring map)))
                 (text (sm-test-read-text (namestring artifact))))
             (expect-true "sourcemap wat: map written" (not (null json)))
             (expect-true "sourcemap wat: target"
                          (search "\"target\": \"wat\"" json))
             (let* ((line (sm-test-mapping-line json "square"))
                    (lines (sm-test-lines text)))
               (expect-true "sourcemap wat: square line"
                            (integerp line))
               (expect-true "sourcemap wat: square line points to (func $square"
                            (and line
                                 (<= 1 line (length lines))
                                 (search "(func $square" (nth (1- line) lines)))))))
      (sm-test-delete-directory directory))))

;;; -------------------------------------------------------------------------------------
;;; Trap localization
;;; -------------------------------------------------------------------------------------

(defun sm-check-trap-location ()
  (let* ((directory (sm-test-temp-directory "trap"))
         (source (merge-pathnames "trap.drg" directory))
         (wasm (merge-pathnames "trap.wasm" directory))
         (map (merge-pathnames "trap.map.json" directory)))
    (unwind-protect
         (progn
           (with-open-file (stream source
                                   :direction :output
                                   :external-format :utf-8
                                   :if-exists :supersede
                                   :if-does-not-exist :create)
             (write-string *sm-test-trap-source* stream))
           (multiple-value-bind (code out err)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring wasm)
                                     "--emit-sourcemap" (namestring map)))
             (declare (ignore out))
             (expect-equal "sourcemap trap: build code" 0 code)
             (expect-equal "sourcemap trap: build stderr" "" err)
             (let* ((json (sm-test-read-text (namestring map)))
                    (bytes (sm-test-read-bytes (namestring wasm)))
                    (offset (sm-test-mapping-offset json "boom")))
               (expect-true "sourcemap trap: boom offset" (integerp offset))
               ;; The emitted mem-load-i32 lowers to the i32.load opcode 0x28 inside the
               ;; body of boom. Locate it and resolve it as if a runtime trap reported it.
               (let ((trap-offset (sm-test-find-opcode bytes offset (length bytes) #x28)))
                 (expect-true "sourcemap trap: load opcode found" (integerp trap-offset))
                 (let* ((record (drogen:build-sourcemap
                                 *sm-test-trap-source*
                                 :file (namestring source)
                                 :target "wasm"
                                 :output-file (namestring wasm)
                                 :wasm-bytes bytes))
                        (location (drogen:resolve-trap-location record trap-offset)))
                   (expect-equal "sourcemap trap: resolves to the file"
                                 (namestring source)
                                 (getf location :file))
                   (expect-equal "sourcemap trap: resolves to boom"
                                 "boom"
                                 (getf location :fn))
                   (expect-equal "sourcemap trap: resolves to line 5"
                                 5
                                 (getf location :line))
                   (expect-equal "sourcemap trap: resolves to column 3"
                                 3
                                 (getf location :col))))))
      (sm-test-delete-directory directory)))))

;;; -------------------------------------------------------------------------------------
;;; Determinism and default byte identity
;;; -------------------------------------------------------------------------------------

(defun sm-check-determinism ()
  (let* ((directory (sm-test-temp-directory "determinism"))
         (source (sm-test-example "math_utils"))
         (wasm (merge-pathnames "math.wasm" directory))
         (map-a (merge-pathnames "a.map.json" directory))
         (map-b (merge-pathnames "b.map.json" directory)))
    (unwind-protect
         (progn
           (multiple-value-bind (code-a out-a err-a)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring wasm)
                                     "--emit-sourcemap" (namestring map-a)))
             (declare (ignore out-a))
             (expect-equal "sourcemap determinism: first build code" 0 code-a)
             (expect-equal "sourcemap determinism: first build stderr" "" err-a))
           (multiple-value-bind (code-b out-b err-b)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring wasm)
                                     "--emit-sourcemap" (namestring map-b)))
             (declare (ignore out-b))
             (expect-equal "sourcemap determinism: second build code" 0 code-b)
             (expect-equal "sourcemap determinism: second build stderr" "" err-b))
           (expect-true "sourcemap determinism: byte identical maps"
                        (equalp (sm-test-read-bytes (namestring map-a))
                                (sm-test-read-bytes (namestring map-b)))))
      (sm-test-delete-directory directory))))

(defun sm-check-default-unchanged ()
  (let* ((directory (sm-test-temp-directory "default"))
         (source (sm-test-example "math_utils"))
         (plain (merge-pathnames "plain.wasm" directory))
         (mapped (merge-pathnames "mapped.wasm" directory)))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring plain)))
             (declare (ignore out))
             (expect-equal "sourcemap default: plain build code" 0 code)
             (expect-equal "sourcemap default: plain build stderr" "" err))
           (multiple-value-bind (code out err)
               (sm-test-invoke (list "build" (namestring source)
                                     "--target" "wasm"
                                     "-o" (namestring mapped)
                                     "--emit-sourcemap"
                                     (namestring (merge-pathnames "m.map.json" directory))))
             (declare (ignore out))
             (expect-equal "sourcemap default: mapped build code" 0 code)
             (expect-equal "sourcemap default: mapped build stderr" "" err))
           (expect-true "sourcemap default: artifacts byte identical"
                        (equalp (sm-test-read-bytes (namestring plain))
                                (sm-test-read-bytes (namestring mapped)))))
      (sm-test-delete-directory directory))))

(defun sm-check-usage-error ()
  (multiple-value-bind (code out err)
      (sm-test-invoke (list "build" (namestring (sm-test-example "math_utils"))
                            "--target" "wasm"
                            "-o" "unused.wasm"
                            "--emit-sourcemap"))
    (declare (ignore out))
    (expect-equal "sourcemap usage: missing argument code" 2 code)
    (expect-true "sourcemap usage: missing argument message"
                 (search "--emit-sourcemap" err))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-sourcemap-tests ()
  "Run every source map check and return the number of checks that passed."
  (let ((*check-count* 0))
    (sm-check-wasm-map)
    (sm-check-c-map)
    (sm-check-wat-map)
    (sm-check-trap-location)
    (sm-check-determinism)
    (sm-check-default-unchanged)
    (sm-check-usage-error)
    (when (zerop *check-count*)
      (error "sourcemap checks produced no checks"))
    *check-count*))
