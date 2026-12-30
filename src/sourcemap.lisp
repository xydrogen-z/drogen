;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic source maps and structured runtime trap backtraces (issue #104).
;;;
;;; This module is pure ANSI Common Lisp with zero external dependencies. It maps every
;;; emitted function back to its originating surface span:
;;;
;;;   build-sourcemap        the source map record of one emitted artifact
;;;   emit-sourcemap-json    the canonical v0.1 JSON document of that record
;;;   resolve-trap-location  map a Wasm body offset or C99 line to a source location
;;;
;;; Nothing here changes the bytes of an emitted artifact. The Wasm Code section is
;;; parsed deterministically out of the emitted binary, the C99 and WAT function lines
;;; are located deterministically in the emitted text, and the source digest reuses
;;; query-sha256-hex over the UTF-8 source text. The JSON member order is fixed and the
;;; mappings are sorted, so identical inputs produce byte identical source maps.

;;; -------------------------------------------------------------------------------------
;;; Records
;;; -------------------------------------------------------------------------------------

(defstruct sourcemap
  "One deterministic source map: the schema version, the source file and digest, the
   target, the output file, and the sorted mapping records."
  (schema-version "0.1" :type string)
  (source-file "" :type string)
  (source-sha256 "" :type string)
  (target "" :type string)
  (output-file "" :type string)
  (mappings '()))

(defstruct sourcemap-mapping
  "One function mapping: the declared function name, the originating surface span, the
   Wasm body byte offset or the C99/WAT line number, and the Wasm body length when the
   target is wasm."
  (fn "" :type string)
  (source-line 1 :type integer)
  (source-col 1 :type integer)
  (source-end-line 1 :type integer)
  (source-end-col 1 :type integer)
  (target-offset nil)
  (target-line nil)
  (target-size nil))

;;; -------------------------------------------------------------------------------------
;;; Source function spans
;;; -------------------------------------------------------------------------------------

(defun sourcemap-ir-functions (ir)
  "The (values name line col end-line end-col) tuples of the IR module node, in
   declaration order."
  (let ((members (if (ir-node-list-p ir) (cddr (ir-children ir)) '()))
        (result '()))
    (let ((fns (ir-member members "fns")))
      (when fns
        (dolist (fn-node (rest (ir-children fns)))
          (let* ((kids (ir-children fn-node))
                 (name (ir-symbol-name (second kids)))
                 (span (ir-span fn-node)))
            (when (and name span)
              (push (list name
                          (source-span-line-start span)
                          (source-span-col-start span)
                          (source-span-line-end span)
                          (source-span-col-end span))
                    result))))))
    (nreverse result)))

;;; -------------------------------------------------------------------------------------
;;; Wasm Code section parsing
;;; -------------------------------------------------------------------------------------

(defun sourcemap-u32-leb (bytes position)
  "Read an unsigned LEB128 word from BYTES at POSITION.
   Returns (values value next-position)."
  (let ((result 0)
        (shift 0)
        (pos position))
    (loop
      (let ((byte (aref bytes pos)))
        (incf pos)
        (setf result (logior result (ash (logand byte #x7f) shift)))
        (when (< byte #x80)
          (return (values result pos)))
        (incf shift 7)))))

(defun sourcemap-wasm-code-entries (bytes)
  "The (offset . size) pairs of the function bodies of the Wasm Code section of BYTES.
   OFFSET is the file byte offset of the first body byte after the size prefix, SIZE is
   the body length, and the entries are in Code section order."
  (when (and bytes (>= (length bytes) 8))
    (let ((pos 8)
          (count (length bytes))
          (entries '()))
      (loop while (< pos count)
            do (let* ((id (aref bytes pos))
                      (cursor (1+ pos)))
                 (multiple-value-bind (size after-size)
                     (sourcemap-u32-leb bytes cursor)
                   (let ((payload-start after-size)
                         (section-end (+ after-size size)))
                     (when (and (= id 10) (<= section-end count))
                       (multiple-value-bind (fn-count entry-cursor)
                           (sourcemap-u32-leb bytes payload-start)
                         (dotimes (i fn-count)
                           (multiple-value-bind (body-size body-start)
                               (sourcemap-u32-leb bytes entry-cursor)
                             (push (cons body-start body-size) entries)
                             (setf entry-cursor (+ body-start body-size))))))
                     (setf pos section-end)))))
      (nreverse entries))))

;;; -------------------------------------------------------------------------------------
;;; Emitted text line lookup
;;; -------------------------------------------------------------------------------------

(defun sourcemap-split-lines (text)
  "The lines of TEXT, without their newline terminators."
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

(defun sourcemap-line-of-c-fn (lines id)
  "The 1-based line of the C99 definition of the function ID in LINES, or NIL."
  (let ((needle (concatenate 'string " " id "(")))
    (loop for line in lines
          for index from 1
          when (and (search needle line)
                    (let ((trimmed (string-right-trim '(#\Space #\Tab #\Return) line)))
                      (and (> (length trimmed) 0)
                           (char= (char trimmed (1- (length trimmed))) #\{))))
            return index)))

(defun sourcemap-line-of-wat-fn (lines id)
  "The 1-based line of the WAT definition of the function ID in LINES, or NIL."
  (let ((needle (concatenate 'string "(func $" id)))
    (loop for line in lines
          for index from 1
          when (search needle line)
            return index)))

;;; -------------------------------------------------------------------------------------
;;; Mapping construction
;;; -------------------------------------------------------------------------------------

(defun sourcemap-mapping-key (mapping)
  "The deterministic sort key of one mapping: target position, then function name."
  (list (or (sourcemap-mapping-target-offset mapping) -1)
        (or (sourcemap-mapping-target-line mapping) -1)
        (sourcemap-mapping-fn mapping)))

(defun sourcemap-mapping-key< (a b)
  "True when the sort key of mapping A precedes the sort key of mapping B."
  (let ((ka (sourcemap-mapping-key a))
        (kb (sourcemap-mapping-key b)))
    (cond ((/= (first ka) (first kb)) (< (first ka) (first kb)))
          ((/= (second ka) (second kb)) (< (second ka) (second kb)))
          (t (string< (third ka) (third kb))))))

(defun sourcemap-sort-mappings (mappings)
  "MAPPINGS sorted deterministically by target position and function name."
  (sort (copy-list mappings) #'sourcemap-mapping-key<))

(defun sourcemap-wasm-mappings (functions entries)
  "The mappings pairing FUNCTIONS with Wasm code ENTRIES in declaration order."
  (let ((mappings '()))
    (loop for fn in functions
          for entry in entries
          do (destructuring-bind (name line col end-line end-col) fn
               (push (make-sourcemap-mapping :fn name
                                             :source-line line
                                             :source-col col
                                             :source-end-line end-line
                                             :source-end-col end-col
                                             :target-offset (car entry)
                                             :target-line nil
                                             :target-size (cdr entry))
                     mappings)))
    (nreverse mappings)))

(defun sourcemap-c-mappings (functions lines)
  "The mappings locating every FUNCTION in the C99 LINES."
  (let ((mappings '()))
    (dolist (fn functions)
      (destructuring-bind (name line col end-line end-col) fn
        (let ((target-line (sourcemap-line-of-c-fn lines (c99-function-id name))))
          (when target-line
            (push (make-sourcemap-mapping :fn name
                                          :source-line line
                                          :source-col col
                                          :source-end-line end-line
                                          :source-end-col end-col
                                          :target-offset nil
                                          :target-line target-line)
                  mappings)))))
    (nreverse mappings)))

(defun sourcemap-wat-mappings (functions lines)
  "The mappings locating every FUNCTION in the WAT LINES."
  (let ((mappings '()))
    (dolist (fn functions)
      (destructuring-bind (name line col end-line end-col) fn
        (let ((target-line (sourcemap-line-of-wat-fn lines (wasm-wat-id name))))
          (when target-line
            (push (make-sourcemap-mapping :fn name
                                          :source-line line
                                          :source-col col
                                          :source-end-line end-line
                                          :source-end-col end-col
                                          :target-offset nil
                                          :target-line target-line)
                  mappings)))))
    (nreverse mappings)))

;;; -------------------------------------------------------------------------------------
;;; Public builder and JSON serializer
;;; -------------------------------------------------------------------------------------

(defun sourcemap-lower-source (nodes)
  "The IR module node of the surface or Core IR NODES, or NIL when lowering rejects it."
  (let ((node (first nodes)))
    (cond
      ((null node) nil)
      ((equal (ir-head node) "module")
       (multiple-value-bind (ir diagnostics) (lower-module nodes)
         (if (or diagnostics (null ir)) nil ir)))
      (t node))))

(defun build-sourcemap (source &key (file "<input>") (target "wasm")
                                     (output-file "") wasm-bytes text)
  "Build the deterministic source map record of the artifact emitted from SOURCE.
   FILE is the source file path, TARGET is wasm, c, or wat, OUTPUT-FILE is the output
   path, WASM-BYTES is the emitted Wasm binary, and TEXT is the emitted C99 or WAT text.
   Returns the sourcemap record, or NIL when the source is rejected."
  (multiple-value-bind (nodes diagnostics) (read-source source :file file)
    (when (null diagnostics)
      (let ((ir (sourcemap-lower-source nodes)))
        (when ir
          (let* ((functions (sourcemap-ir-functions ir))
                 (mappings (cond
                             ((string= target "wasm")
                              (sourcemap-wasm-mappings
                               functions
                               (sourcemap-wasm-code-entries wasm-bytes)))
                             ((string= target "c")
                              (sourcemap-c-mappings
                               functions
                               (sourcemap-split-lines (or text ""))))
                             ((string= target "wat")
                              (sourcemap-wat-mappings
                               functions
                               (sourcemap-split-lines (or text ""))))
                             (t '()))))
            (make-sourcemap :schema-version "0.1"
                            :source-file file
                            :source-sha256 (query-sha256-hex source)
                            :target target
                            :output-file output-file
                            :mappings (sourcemap-sort-mappings mappings))))))))

(defun sourcemap-mapping-node (mapping)
  "The canonical JSON node of one mapping record."
  (json-object (cons "fn" (sourcemap-mapping-fn mapping))
               (cons "source_line" (sourcemap-mapping-source-line mapping))
               (cons "source_col" (sourcemap-mapping-source-col mapping))
               (cons "source_end_line" (sourcemap-mapping-source-end-line mapping))
               (cons "source_end_col" (sourcemap-mapping-source-end-col mapping))
               (cons "target_offset" (or (sourcemap-mapping-target-offset mapping) :null))
               (cons "target_line" (or (sourcemap-mapping-target-line mapping) :null))))

(defun sourcemap-node (sourcemap)
  "The canonical JSON value node of SOURCEMAP, with members in schema order."
  (json-object (cons "schema_version" (sourcemap-schema-version sourcemap))
               (cons "source_file" (sourcemap-source-file sourcemap))
               (cons "source_sha256" (sourcemap-source-sha256 sourcemap))
               (cons "target" (sourcemap-target sourcemap))
               (cons "output_file" (sourcemap-output-file sourcemap))
               (cons "mappings"
                     (cons :array (mapcar #'sourcemap-mapping-node
                                          (sourcemap-mappings sourcemap))))))

(defun emit-sourcemap-json (sourcemap)
  "The canonical v0.1 JSON document of SOURCEMAP as a string.
   Two space indentation, newline line endings, sorted mappings, and one trailing
   newline, so identical inputs produce byte identical output."
  (with-output-to-string (out)
    (write-json-value (sourcemap-node sourcemap) 0 out)
    (terpri out)))

;;; -------------------------------------------------------------------------------------
;;; Trap location resolution
;;; -------------------------------------------------------------------------------------

(defun sourcemap-mapping-at-offset (sourcemap offset)
  "The mapping whose Wasm body range contains OFFSET, or NIL."
  (find-if (lambda (mapping)
             (let ((start (sourcemap-mapping-target-offset mapping))
                   (size (or (sourcemap-mapping-target-size mapping) 0)))
               (and start (<= start offset) (< offset (+ start size)))))
           (sourcemap-mappings sourcemap)))

(defun sourcemap-mapping-at-line (sourcemap line)
  "The mapping whose C99 or WAT line is the last one at or before LINE, or NIL."
  (let ((best nil))
    (dolist (mapping (sourcemap-mappings sourcemap))
      (let ((target-line (sourcemap-mapping-target-line mapping)))
        (when (and target-line (<= target-line line))
          (when (or (null best)
                    (> target-line (sourcemap-mapping-target-line best)))
            (setf best mapping)))))
    best))

(defun resolve-trap-location (sourcemap target-pos)
  "Resolve a runtime trap position back to its originating source location.
   TARGET-POS is a Wasm body byte offset when the source map target is wasm, and a C99 or
   WAT line number otherwise. Returns a plist (:FILE :FN :LINE :COL), or NIL when no
   mapping covers the position."
  (let ((mapping (if (string= (sourcemap-target sourcemap) "wasm")
                     (sourcemap-mapping-at-offset sourcemap target-pos)
                     (sourcemap-mapping-at-line sourcemap target-pos))))
    (when mapping
      (list :file (sourcemap-source-file sourcemap)
            :fn (sourcemap-mapping-fn mapping)
            :line (sourcemap-mapping-source-line mapping)
            :col (sourcemap-mapping-source-col mapping)))))
