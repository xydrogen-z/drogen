;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic debug information emission and structural verification (issue #192).
;;;
;;; This module is pure ANSI Common Lisp with zero external dependencies and cleanroom
;;; implementations of the public DWARF v5 and COFF CodeView binary formats. It reuses
;;; src/sourcemap.lisp as the single source of truth for function spans and line-table
;;; order: nothing here recomputes a span from surface text, reads a wall clock, or
;;; generates a random identifier.
;;;
;;; Major entry points:
;;;   debug-normalize-path        normalize a path to a repo-relative POSIX path
;;;   debug-normalize-comp-dir    normalize the compilation directory (default "")
;;;   debug-path-policy-violations report drive letters, backslashes, or host paths
;;;   debug-build-line-table      shared sorted line table from a sourcemap record
;;;   debug-collect-type-entries  struct type/field/offset records for --debug-level 2
;;;   debug-collect-local-entries param/local/let span records for --debug-level 2
;;;   emit-dwarf-sections         standalone DWARF v5 (.debug_info/abbrev/line/str)
;;;   read-dwarf-sections         structural reader for DWARF v5 round-trip checks
;;;   emit-codeview-sections      standalone COFF CodeView (.debug$S, .debug$T, PDB id)
;;;   read-codeview-sections      structural reader for CodeView round-trip checks
;;;   build-debug-bundle          combine sourcemap, line table, DWARF, CodeView, metadata
;;;   emit-debug-info-json        canonical JSON side-file representation (--emit-debug)

;;; -------------------------------------------------------------------------------------
;;; Records
;;; -------------------------------------------------------------------------------------

(defstruct debug-line-row
  "One shared line-table row consumed by both DWARF v5 and COFF CodeView emitters."
  (address 0 :type integer)
  (file "" :type string)
  (line 1 :type integer)
  (col 1 :type integer)
  (end-line 1 :type integer)
  (end-col 1 :type integer)
  (fn "" :type string)
  (end-sequence-p nil))

(defstruct debug-type-entry
  "One struct type record emitted at --debug-level 2."
  (name "" :type string)
  (kind :struct)
  (size 0 :type integer)
  (align 1 :type integer)
  (fields '())
  (line 1 :type integer)
  (col 1 :type integer))

(defstruct debug-local-entry
  "One parameter, declared local, or let binding emitted at --debug-level 2."
  (fn "" :type string)
  (name "" :type string)
  (type-text "i32" :type string)
  (kind :local)
  (line 1 :type integer)
  (col 1 :type integer))

(defstruct dwarf-sections
  "Standalone DWARF v5 section octet vectors."
  (debug-info (make-array 0 :element-type '(unsigned-byte 8)))
  (debug-abbrev (make-array 0 :element-type '(unsigned-byte 8)))
  (debug-line (make-array 0 :element-type '(unsigned-byte 8)))
  (debug-str (make-array 0 :element-type '(unsigned-byte 8)))
  (address-size 8 :type integer)
  (source-file "" :type string)
  (comp-dir "" :type string))

(defstruct codeview-sections
  "Standalone COFF CodeView section octet vectors and deterministic PDB identity."
  (debug-s (make-array 0 :element-type '(unsigned-byte 8)))
  (debug-t (make-array 0 :element-type '(unsigned-byte 8)))
  (pdb-guid "" :type string)
  (pdb-age 1 :type integer)
  (source-file "" :type string)
  (comp-dir "" :type string))

(defstruct debug-bundle
  "Complete deterministic debug side-file bundle for one compiled artifact."
  (schema-version "0.1" :type string)
  (debug-level 0 :type integer)
  (target "" :type string)
  (source-file "" :type string)
  (comp-dir "" :type string)
  (source-sha256 "" :type string)
  (pdb-guid "" :type string)
  (pdb-age 1 :type integer)
  (line-table '())
  (dwarf nil)
  (codeview nil)
  (types '())
  (locals '()))

;;; -------------------------------------------------------------------------------------
;;; Path policy and normalization (docs/DEBUG_INFO.md section 3)
;;; -------------------------------------------------------------------------------------

(defparameter *debug-personal-path-markers*
  (list (concatenate 'string "C:" "/" "Users" "/")
        (concatenate 'string "C:" "\\" "Users" "\\")
        (concatenate 'string "/" "Users" "/")
        (concatenate 'string "/" "home" "/")
        (concatenate 'string "/" "tmp" "/")
        (concatenate 'string "/" "var" "/" "folders" "/")
        (concatenate 'string "AppData" "/" "Local" "/" "Temp" "/"))
  "Host path markers prohibited in debug sections, side files, and #line directives.")

(defun debug-replace-char (text old new)
  "A copy of TEXT with every occurrence of OLD replaced by NEW."
  (let ((out (copy-seq text)))
    (loop for i from 0 below (length out)
          when (char= (char out i) old)
            do (setf (char out i) new))
    out))

(defun debug-collapse-slashes (text)
  "Collapse repeated forward slashes in TEXT."
  (with-output-to-string (out)
    (let ((prev-slash nil))
      (loop for ch across text
            do (cond
                 ((char= ch #\/)
                  (unless prev-slash
                    (write-char #\/ out))
                  (setf prev-slash t))
                 (t
                  (write-char ch out)
                  (setf prev-slash nil)))))))

(defun debug-strip-leading-dot-slash (text)
  "Strip leading ./ segments from TEXT."
  (let ((result text))
    (loop while (and (>= (length result) 2)
                     (string= (subseq result 0 2) "./"))
          do (setf result (subseq result 2)))
    result))

(defun debug-starts-with-p (text prefix)
  "True when TEXT starts with PREFIX."
  (let ((plen (length prefix)))
    (and (>= (length text) plen)
         (string= text prefix :end1 plen))))

(defun debug-drive-prefix-p (text)
  "True when TEXT begins with a Windows drive letter prefix such as C:."
  (and (>= (length text) 2)
       (alpha-char-p (char text 0))
       (char= (char text 1) #\:)))

(defun debug-base-dir-candidates (base-dir)
  "Normalized candidate root prefixes to strip when making a path repo-relative."
  (let ((candidates '()))
    (flet ((add-dir (dir)
             (when dir
               (let ((norm (debug-collapse-slashes
                            (debug-replace-char (namestring dir) #\\ #\/))))
                 (when (and (> (length norm) 0)
                            (not (char= (char norm (1- (length norm))) #\/)))
                   (setf norm (concatenate 'string norm "/")))
                 (when (> (length norm) 0)
                   (pushnew norm candidates :test #'string=))))))
      (add-dir base-dir)
      (add-dir (ignore-errors (uiop:getcwd)))
      (add-dir (ignore-errors (asdf:system-source-directory "drogen"))))
    (sort candidates #'> :key #'length)))

(defun debug-basename (path)
  "The final path segment after the last forward slash in PATH."
  (let ((pos (position #\/ path :from-end t)))
    (if pos
        (subseq path (1+ pos))
        path)))

(defun debug-absolute-or-host-path-p (path)
  "True when PATH is absolute or contains a prohibited host path marker."
  (or (debug-drive-prefix-p path)
      (and (> (length path) 0) (char= (char path 0) #\/))
      (some (lambda (marker)
              (search marker path :test #'char-equal))
            *debug-personal-path-markers*)))

(defun debug-sanitize-line-path (path)
  "Strip quote or control characters that could break a C99 #line string literal."
  (with-output-to-string (out)
    (loop for ch across path
          when (and (not (char= ch #\"))
                    (not (char= ch #\\))
                    (>= (char-code ch) 32))
            do (write-char ch out))))

(defun debug-normalize-path (path &key base-dir)
  "Normalize PATH to a repo-relative POSIX path with forward slashes only.
   Absolute host paths outside the repository root reduce to their basename so builds
   in two different temporary directories produce byte-identical debug records."
  (cond
    ((or (null path) (string= path "")) "")
    ((string= path "<input>") "<input>")
    (t
     (let* ((posix (debug-collapse-slashes
                    (debug-replace-char (string path) #\\ #\/)))
            (stripped nil))
       (dolist (root (debug-base-dir-candidates base-dir))
         (when (and (not stripped)
                    (or (debug-starts-with-p posix root)
                        (and (debug-drive-prefix-p posix)
                             (debug-drive-prefix-p root)
                             (>= (length posix) (length root))
                             (string-equal (subseq posix 0 (length root)) root))))
           (setf stripped (subseq posix (length root)))))
       (let ((rel (debug-strip-leading-dot-slash (or stripped posix))))
         (when (debug-absolute-or-host-path-p rel)
           (setf rel (debug-basename rel)))
         (when (debug-drive-prefix-p rel)
           (setf rel (string-left-trim "/" (subseq rel 2))))
         (debug-sanitize-line-path (debug-strip-leading-dot-slash rel)))))))

(defun debug-normalize-comp-dir (&optional raw)
  "Normalize the compilation directory. Defaults to empty string unless RAW or
   DROGEN_DEBUG_COMP_DIR specifies a non-empty value, which is normalized under the
   repo-relative POSIX path policy."
  (let ((value (or raw (ignore-errors (uiop:getenv "DROGEN_DEBUG_COMP_DIR")))))
    (if (or (null value) (string= value ""))
        ""
        (let ((norm (debug-normalize-path value)))
          (if (debug-absolute-or-host-path-p norm) "" norm)))))

(defun debug-find-drive-letter-in-text (text)
  "True when TEXT contains a Windows drive-letter path pattern such as C:/ or C:\\."
  (let ((len (length text)))
    (loop for i from 0 below (- len 2)
          when (and (alpha-char-p (char text i))
                    (char= (char text (1+ i)) #\:)
                    (let ((next (char text (+ i 2))))
                      (or (char= next #\/) (char= next #\\)))
                    (or (zerop i)
                        (not (alpha-char-p (char text (1- i))))))
            return t)))

(defun debug-path-policy-violations (text &key (allow-escapes nil))
  "Scan TEXT for path-policy violations and return a list of violation descriptions.
   When ALLOW-ESCAPES is true, JSON escape sequences are checked separately; by default
   any backslash is flagged as a violation."
  (let ((violations '()))
    (when (debug-find-drive-letter-in-text text)
      (push "contains Windows drive-letter path" violations))
    (when (and (not allow-escapes) (position #\\ text))
      (push "contains backslash separator" violations))
    (dolist (marker *debug-personal-path-markers*)
      (when (search marker text :test #'char-equal)
        (push (format nil "contains prohibited host path marker ~S" marker)
              violations)))
    (nreverse violations)))

(defun debug-bytes-path-policy-violations (bytes)
  "Extract printable ASCII runs from BYTES and scan them for path-policy violations."
  (let ((text (with-output-to-string (out)
                (loop for i from 0 below (length bytes)
                      for b = (aref bytes i)
                      do (write-char (if (and (>= b 32) (<= b 126))
                                         (code-char b)
                                         #\Space)
                                     out)))))
    (debug-path-policy-violations text)))

;;; -------------------------------------------------------------------------------------
;;; Binary encoding and decoding helpers (little-endian, pure ANSI CL)
;;; -------------------------------------------------------------------------------------

(defun debug-byte-vec ()
  "Create a fresh adjustable octet vector for binary section emission."
  (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))

(defun debug-freeze-bytes (vec)
  "Copy adjustable octet vector VEC into a simple octet vector."
  (let* ((len (length vec))
         (out (make-array len :element-type '(unsigned-byte 8))))
    (replace out vec)
    out))

(defun debug-emit-u8 (vec val)
  (vector-push-extend (logand val #xff) vec))

(defun debug-emit-s8 (vec val)
  (vector-push-extend (logand val #xff) vec))

(defun debug-emit-u16-le (vec val)
  (debug-emit-u8 vec val)
  (debug-emit-u8 vec (ash val -8)))

(defun debug-emit-u32-le (vec val)
  (debug-emit-u8 vec val)
  (debug-emit-u8 vec (ash val -8))
  (debug-emit-u8 vec (ash val -16))
  (debug-emit-u8 vec (ash val -24)))

(defun debug-emit-u64-le (vec val)
  (debug-emit-u32-le vec (logand val #xffffffff))
  (debug-emit-u32-le vec (logand (ash val -32) #xffffffff)))

(defun debug-emit-bytes (vec bytes)
  (loop for i from 0 below (length bytes)
        do (debug-emit-u8 vec (aref bytes i))))

(defun debug-emit-uleb128 (vec value)
  (let ((v value))
    (loop
      (let ((byte (logand v #x7f)))
        (setf v (ash v -7))
        (if (zerop v)
            (progn (debug-emit-u8 vec byte) (return))
            (debug-emit-u8 vec (logior byte #x80)))))))

(defun debug-emit-sleb128 (vec value)
  (let ((v value)
        (more t))
    (loop while more
          do (let ((byte (logand v #x7f)))
               (setf v (ash v -7))
               (if (or (and (zerop v) (zerop (logand byte #x40)))
                       (and (= v -1) (not (zerop (logand byte #x40)))))
                   (setf more nil)
                   (setf byte (logior byte #x80)))
               (debug-emit-u8 vec byte)))))

(defun debug-emit-cstr (vec text)
  (dolist (octet (query-utf8-octets text))
    (debug-emit-u8 vec octet))
  (debug-emit-u8 vec 0))

(defun debug-align4-emit (vec &optional (pad-byte 0))
  (loop while (not (zerop (mod (length vec) 4)))
        do (debug-emit-u8 vec pad-byte)))

(defun debug-read-u8 (bytes pos)
  (values (aref bytes pos) (1+ pos)))

(defun debug-read-u16-le (bytes pos)
  (values (logior (aref bytes pos)
                  (ash (aref bytes (+ pos 1)) 8))
          (+ pos 2)))

(defun debug-read-u32-le (bytes pos)
  (values (logior (aref bytes pos)
                  (ash (aref bytes (+ pos 1)) 8)
                  (ash (aref bytes (+ pos 2)) 16)
                  (ash (aref bytes (+ pos 3)) 24))
          (+ pos 4)))

(defun debug-read-u64-le (bytes pos)
  (multiple-value-bind (lo p1) (debug-read-u32-le bytes pos)
    (multiple-value-bind (hi p2) (debug-read-u32-le bytes p1)
      (values (logior lo (ash hi 32)) p2))))

(defun debug-read-uleb128 (bytes pos)
  (let ((result 0)
        (shift 0)
        (p pos))
    (loop
      (let ((byte (aref bytes p)))
        (incf p)
        (setf result (logior result (ash (logand byte #x7f) shift)))
        (when (< byte #x80)
          (return (values result p)))
        (incf shift 7)))))

(defun debug-read-sleb128 (bytes pos)
  (let ((result 0)
        (shift 0)
        (p pos)
        (byte 0))
    (loop
      (setf byte (aref bytes p))
      (incf p)
      (setf result (logior result (ash (logand byte #x7f) shift)))
      (incf shift 7)
      (when (< byte #x80)
        (return)))
    (when (not (zerop (logand byte #x40)))
      (setf result (logior result (ash -1 shift))))
    (values result p)))

(defun debug-read-cstr (bytes pos)
  (let ((end (loop for i from pos below (length bytes)
                   when (zerop (aref bytes i))
                     return i
                   finally (return (length bytes)))))
    (let ((text (with-output-to-string (out)
                  (loop for i from pos below end
                        do (write-char (code-char (aref bytes i)) out)))))
      (values text (min (1+ end) (length bytes))))))

(defun debug-hex-nibble (ch)
  (digit-char-p ch 16))

(defun debug-hex-to-bytes (hex &optional max-bytes)
  "Convert a hexadecimal string HEX to an octet vector, optionally truncated to MAX-BYTES."
  (let* ((pairs (floor (length hex) 2))
         (count (if max-bytes (min pairs max-bytes) pairs))
         (out (make-array count :element-type '(unsigned-byte 8) :initial-element 0)))
    (loop for i from 0 below count
          for hi = (debug-hex-nibble (char hex (* i 2)))
          for lo = (debug-hex-nibble (char hex (1+ (* i 2))))
          do (setf (aref out i) (logior (ash (or hi 0) 4) (or lo 0))))
    out))

(defun debug-bytes-to-hex (bytes)
  "Convert an octet vector BYTES to a lowercase hexadecimal string."
  (with-output-to-string (out)
    (loop for i from 0 below (length bytes)
          do (format out "~2,'0x" (aref bytes i)))))

;;; -------------------------------------------------------------------------------------
;;; Deterministic PDB GUID (docs/DEBUG_INFO.md section 5.2)
;;; -------------------------------------------------------------------------------------

(defun debug-pdb-guid (source-text source-file)
  "Derive a deterministic GUID string from SOURCE-TEXT and normalized SOURCE-FILE
   using query-sha256-hex. Zero randomness and zero clock dependency."
  (let* ((norm-file (debug-normalize-path source-file))
         (digest (query-sha256-hex
                  (concatenate 'string (or source-text "") (string #\Newline) norm-file)))
         (hex (subseq digest 0 32)))
    (format nil "~A-~A-~A-~A-~A"
            (subseq hex 0 8)
            (subseq hex 8 12)
            (subseq hex 12 16)
            (subseq hex 16 20)
            (subseq hex 20 32))))

;;; -------------------------------------------------------------------------------------
;;; Shared line table (docs/DEBUG_INFO.md section 6)
;;; -------------------------------------------------------------------------------------

(defun debug-build-line-table (sourcemap &key base-dir)
  "Construct the shared deterministic line table from SOURCEMAP.
   Consumes mappings in sourcemap-sort-mappings order, normalizes the source file path,
   enforces monotonically non-decreasing source lines within the file sequence, and marks
   END-SEQUENCE-P on the last row."
  (when (null sourcemap)
    (return-from debug-build-line-table '()))
  (let* ((norm-file (debug-normalize-path (sourcemap-source-file sourcemap)
                                          :base-dir base-dir))
         (mappings (sourcemap-sort-mappings (sourcemap-mappings sourcemap)))
         (rows '())
         (prev-line nil))
    (dolist (m mappings)
      (let* ((line (sourcemap-mapping-source-line m))
             (col (sourcemap-mapping-source-col m))
             (end-line (sourcemap-mapping-source-end-line m))
             (end-col (sourcemap-mapping-source-end-col m))
             (addr (or (sourcemap-mapping-target-offset m)
                       (sourcemap-mapping-target-line m)
                       0)))
        (when (and prev-line (< line prev-line))
          (error "line_table: non-monotonic source line for ~A (expected >= ~D, got ~D)"
                 (sourcemap-mapping-fn m) prev-line line))
        (setf prev-line line)
        (push (make-debug-line-row :address addr
                                   :file norm-file
                                   :line line
                                   :col col
                                   :end-line end-line
                                   :end-col end-col
                                   :fn (sourcemap-mapping-fn m)
                                   :end-sequence-p nil)
              rows)))
    (setf rows (nreverse rows))
    (when rows
      (setf (debug-line-row-end-sequence-p (car (last rows))) t))
    rows))

;;; -------------------------------------------------------------------------------------
;;; Type, struct member, and local span collection (--debug-level 2)
;;; -------------------------------------------------------------------------------------

(defun debug-collect-type-entries (ir)
  "Collect deterministic struct type entries with ABI field offsets from IR."
  (when (null ir)
    (return-from debug-collect-type-entries '()))
  (let* ((members (if (ir-node-list-p ir) (cddr (ir-children ir)) '()))
         (types-node (ir-member members "types"))
         (entries '()))
    (when types-node
      (dolist (entry (rest (ir-children types-node)))
        (let* ((kids (ir-children entry))
               (name (ir-symbol-name (second kids)))
               (type-node (third kids))
               (fields (and type-node (ir-type-fields type-node)))
               (span (ir-span entry)))
          (when (and name fields)
            (multiple-value-bind (layout total align) (ir-struct-layout fields)
              (when layout
                (push (make-debug-type-entry
                       :name name
                       :kind :struct
                       :size total
                       :align align
                       :fields (mapcar (lambda (f)
                                         (list (first f) (second f) (third f)))
                                       layout)
                       :line (if span (source-span-line-start span) 1)
                       :col (if span (source-span-col-start span) 1))
                      entries)))))))
    (sort entries #'string< :key #'debug-type-entry-name)))

(defun debug-walk-let-nodes (node fn-name seen acc)
  "Recursively collect (let name type expr) nodes from NODE into ACC."
  (when (ir-node-list-p node)
    (let ((head (ir-head node))
          (kids (ir-children node)))
      (when (and (equal head "let") (>= (length kids) 4))
        (let* ((name (ir-symbol-name (second kids)))
               (type-text (or (ir-canonical-type (third kids))
                              (ir-symbol-name (third kids))
                              "i32"))
               (span (ir-span node)))
          (when (and name (not (gethash name seen)))
            (setf (gethash name seen) t)
            (push (make-debug-local-entry
                   :fn fn-name
                   :name name
                   :type-text type-text
                   :kind :let
                   :line (if span (source-span-line-start span) 1)
                   :col (if span (source-span-col-start span) 1))
                  (car acc)))))
      (dolist (child (rest kids))
        (debug-walk-let-nodes child fn-name seen acc)))))

(defun debug-collect-local-entries (ir)
  "Collect deterministic parameter, let-binding, and local variable span records from IR."
  (when (null ir)
    (return-from debug-collect-local-entries '()))
  (let* ((members (if (ir-node-list-p ir) (cddr (ir-children ir)) '()))
         (fns-node (ir-member members "fns"))
         (entries '()))
    (when fns-node
      (dolist (fn-node (rest (ir-children fns-node)))
        (let* ((kids (ir-children fn-node))
               (fn-name (ir-symbol-name (second kids)))
               (fn-span (ir-span fn-node))
               (params-node (ir-member (cddr kids) "params"))
               (locals-node (ir-member (cddr kids) "locals"))
               (body-node (ir-member (cddr kids) "body"))
               (seen (make-hash-table :test #'equal))
               (acc (list nil)))
          (when fn-name
            (when params-node
              (dolist (param (rest (ir-children params-node)))
                (when (ir-node-list-p param)
                  (let* ((pkids (ir-children param))
                         (pname (ir-symbol-name (first pkids)))
                         (ptype (or (ir-canonical-type (second pkids))
                                    (ir-symbol-name (second pkids))
                                    "i32"))
                         (pspan (or (ir-span param) fn-span)))
                    (when pname
                      (setf (gethash pname seen) t)
                      (push (make-debug-local-entry
                             :fn fn-name
                             :name pname
                             :type-text ptype
                             :kind :param
                             :line (if pspan (source-span-line-start pspan) 1)
                             :col (if pspan (source-span-col-start pspan) 1))
                            entries))))))
            (when body-node
              (debug-walk-let-nodes body-node fn-name seen acc)
              (dolist (item (car acc))
                (push item entries)))
            (when locals-node
              (dolist (local (rest (ir-children locals-node)))
                (when (ir-node-list-p local)
                  (let* ((lkids (ir-children local))
                         (lname (ir-symbol-name (first lkids)))
                         (ltype (or (ir-canonical-type (second lkids))
                                    (ir-symbol-name (second lkids))
                                    "i32"))
                         (lspan (or (ir-span local) fn-span)))
                    (when (and lname (not (gethash lname seen)))
                      (setf (gethash lname seen) t)
                      (push (make-debug-local-entry
                             :fn fn-name
                             :name lname
                             :type-text ltype
                             :kind :local
                             :line (if lspan (source-span-line-start lspan) 1)
                             :col (if lspan (source-span-col-start lspan) 1))
                            entries))))))))))
    (sort entries
          (lambda (a b)
            (cond ((not (string= (debug-local-entry-fn a) (debug-local-entry-fn b)))
                   (string< (debug-local-entry-fn a) (debug-local-entry-fn b)))
                  ((/= (debug-local-entry-line a) (debug-local-entry-line b))
                   (< (debug-local-entry-line a) (debug-local-entry-line b)))
                  ((/= (debug-local-entry-col a) (debug-local-entry-col b))
                   (< (debug-local-entry-col a) (debug-local-entry-col b)))
                  (t (string< (debug-local-entry-name a) (debug-local-entry-name b))))))))

;;; -------------------------------------------------------------------------------------
;;; DWARF v5 constants (cleanroom from the public DWARF v5 standard)
;;; -------------------------------------------------------------------------------------

(defconstant +dw-ut-compile+ 1)
(defconstant +dw-lang-c99+ #x000c)

(defconstant +dw-tag-formal-parameter+ #x05)
(defconstant +dw-tag-member+ #x0d)
(defconstant +dw-tag-compile-unit+ #x11)
(defconstant +dw-tag-structure-type+ #x13)
(defconstant +dw-tag-base-type+ #x24)
(defconstant +dw-tag-subprogram+ #x2e)
(defconstant +dw-tag-variable+ #x34)

(defconstant +dw-children-no+ 0)
(defconstant +dw-children-yes+ 1)

(defconstant +dw-at-name+ #x03)
(defconstant +dw-at-byte-size+ #x0b)
(defconstant +dw-at-stmt-list+ #x10)
(defconstant +dw-at-low-pc+ #x11)
(defconstant +dw-at-high-pc+ #x12)
(defconstant +dw-at-language+ #x13)
(defconstant +dw-at-comp-dir+ #x1b)
(defconstant +dw-at-producer+ #x25)
(defconstant +dw-at-data-member-location+ #x38)
(defconstant +dw-at-decl-column+ #x39)
(defconstant +dw-at-decl-file+ #x3a)
(defconstant +dw-at-decl-line+ #x3b)
(defconstant +dw-at-encoding+ #x3e)

(defconstant +dw-form-addr+ #x01)
(defconstant +dw-form-data2+ #x05)
(defconstant +dw-form-string+ #x08)
(defconstant +dw-form-data1+ #x0b)
(defconstant +dw-form-strp+ #x0e)
(defconstant +dw-form-udata+ #x0f)
(defconstant +dw-form-sec-offset+ #x17)
(defconstant +dw-form-data16+ #x1e)

(defconstant +dw-lnct-path+ 1)
(defconstant +dw-lnct-directory-index+ 2)
(defconstant +dw-lnct-md5+ 5)

(defconstant +dw-lns-copy+ 1)
(defconstant +dw-lns-advance-pc+ 2)
(defconstant +dw-lns-advance-line+ 3)
(defconstant +dw-lns-set-file+ 4)
(defconstant +dw-lns-set-column+ 5)

(defconstant +dw-lne-end-sequence+ 1)
(defconstant +dw-lne-set-address+ 2)

(defconstant +dw-ate-boolean+ 2)
(defconstant +dw-ate-float+ 4)
(defconstant +dw-ate-signed+ 5)
(defconstant +dw-ate-unsigned+ 7)

;;; -------------------------------------------------------------------------------------
;;; DWARF v5 emitter (docs/DEBUG_INFO.md section 5.1)
;;; -------------------------------------------------------------------------------------

(defparameter *dwarf-abbrev-table*
  `((1 ,+dw-tag-compile-unit+ ,+dw-children-yes+
       ((,+dw-at-producer+ ,+dw-form-strp+)
        (,+dw-at-language+ ,+dw-form-data2+)
        (,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-comp-dir+ ,+dw-form-strp+)
        (,+dw-at-stmt-list+ ,+dw-form-sec-offset+)))
    (2 ,+dw-tag-subprogram+ ,+dw-children-no+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)
        (,+dw-at-decl-column+ ,+dw-form-udata+)
        (,+dw-at-low-pc+ ,+dw-form-addr+)
        (,+dw-at-high-pc+ ,+dw-form-udata+)))
    (3 ,+dw-tag-subprogram+ ,+dw-children-yes+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)
        (,+dw-at-decl-column+ ,+dw-form-udata+)
        (,+dw-at-low-pc+ ,+dw-form-addr+)
        (,+dw-at-high-pc+ ,+dw-form-udata+)))
    (4 ,+dw-tag-formal-parameter+ ,+dw-children-no+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)
        (,+dw-at-decl-column+ ,+dw-form-udata+)))
    (5 ,+dw-tag-variable+ ,+dw-children-no+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)
        (,+dw-at-decl-column+ ,+dw-form-udata+)))
    (6 ,+dw-tag-structure-type+ ,+dw-children-yes+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-byte-size+ ,+dw-form-udata+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)))
    (7 ,+dw-tag-member+ ,+dw-children-no+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-data-member-location+ ,+dw-form-udata+)
        (,+dw-at-decl-file+ ,+dw-form-udata+)
        (,+dw-at-decl-line+ ,+dw-form-udata+)))
    (8 ,+dw-tag-base-type+ ,+dw-children-no+
       ((,+dw-at-name+ ,+dw-form-strp+)
        (,+dw-at-byte-size+ ,+dw-form-udata+)
        (,+dw-at-encoding+ ,+dw-form-data1+))))
  "Deterministically sorted DWARF v5 abbreviation definitions.")

(defun dwarf-build-abbrev-section (&key (include-level2 nil))
  (let ((buf (debug-byte-vec)))
    (dolist (entry *dwarf-abbrev-table*)
      (let ((code (first entry))
            (tag (second entry))
            (has-children (third entry))
            (attrs (fourth entry)))
        (when (or include-level2 (<= code 2))
          (debug-emit-uleb128 buf code)
          (debug-emit-uleb128 buf tag)
          (debug-emit-u8 buf has-children)
          (dolist (attr attrs)
            (debug-emit-uleb128 buf (first attr))
            (debug-emit-uleb128 buf (second attr)))
          (debug-emit-u8 buf 0)
          (debug-emit-u8 buf 0))))
    (debug-emit-u8 buf 0)
    (debug-freeze-bytes buf)))

(defun dwarf-strtab-make ()
  (let ((buf (debug-byte-vec))
        (table (make-hash-table :test #'equal)))
    ;; Reserve offset 0 for the empty string.
    (setf (gethash "" table) 0)
    (debug-emit-u8 buf 0)
    (cons buf table)))

(defun dwarf-strtab-intern (strtab text)
  (let ((existing (gethash text (cdr strtab))))
    (if existing
        existing
        (let ((offset (length (car strtab))))
          (setf (gethash text (cdr strtab)) offset)
          (debug-emit-cstr (car strtab) text)
          offset))))

(defun dwarf-emit-addr (buf addr address-size)
  (if (= address-size 4)
      (debug-emit-u32-le buf addr)
      (debug-emit-u64-le buf addr)))

(defun dwarf-build-line-section (line-table source-file comp-dir source-sha256
                                 &key (address-size 8))
  (let ((header (debug-byte-vec))
        (program (debug-byte-vec))
        (md5-bytes (debug-hex-to-bytes (or source-sha256 "") 16)))
    ;; Line number program header payload (after header_length).
    (debug-emit-u8 header 1)   ;; minimum_instruction_length
    (debug-emit-u8 header 1)   ;; maximum_operations_per_instruction
    (debug-emit-u8 header 1)   ;; default_is_stmt
    (debug-emit-s8 header -5)  ;; line_base
    (debug-emit-u8 header 14)  ;; line_range
    (debug-emit-u8 header 13)  ;; opcode_base
    (dolist (len '(0 1 1 1 1 0 0 0 1 0 0 1))
      (debug-emit-u8 header len))
    ;; Directory entry format & table (1 entry: comp-dir).
    (debug-emit-u8 header 1)
    (debug-emit-uleb128 header +dw-lnct-path+)
    (debug-emit-uleb128 header +dw-form-string+)
    (debug-emit-uleb128 header 1)
    (debug-emit-cstr header comp-dir)
    ;; File entry format & table (1 entry: normalized source-file + deterministic digest).
    (debug-emit-u8 header 3)
    (debug-emit-uleb128 header +dw-lnct-path+)
    (debug-emit-uleb128 header +dw-form-string+)
    (debug-emit-uleb128 header +dw-lnct-directory-index+)
    (debug-emit-uleb128 header +dw-form-udata+)
    (debug-emit-uleb128 header +dw-lnct-md5+)
    (debug-emit-uleb128 header +dw-form-data16+)
    (debug-emit-uleb128 header 1)
    (debug-emit-cstr header source-file)
    (debug-emit-uleb128 header 0)
    (debug-emit-bytes header md5-bytes)
    ;; Line number program body.
    (let ((cur-line 1))
      (dolist (row line-table)
        (let ((addr (debug-line-row-address row))
              (line (debug-line-row-line row))
              (col (debug-line-row-col row)))
          (debug-emit-u8 program 0)
          (debug-emit-uleb128 program (1+ address-size))
          (debug-emit-u8 program +dw-lne-set-address+)
          (dwarf-emit-addr program addr address-size)
          (debug-emit-u8 program +dw-lns-set-file+)
          (debug-emit-uleb128 program 0)
          (debug-emit-u8 program +dw-lns-set-column+)
          (debug-emit-uleb128 program col)
          (debug-emit-u8 program +dw-lns-advance-line+)
          (debug-emit-sleb128 program (- line cur-line))
          (debug-emit-u8 program +dw-lns-copy+)
          (setf cur-line line)))
      (debug-emit-u8 program 0)
      (debug-emit-uleb128 program 1)
      (debug-emit-u8 program +dw-lne-end-sequence+))
    ;; Assemble final section with unit_length, version, address_size, seg_size, header_length.
    (let* ((body-len (+ 2 1 1 4 (length header) (length program)))
           (out (debug-byte-vec)))
      (debug-emit-u32-le out body-len)
      (debug-emit-u16-le out 5)
      (debug-emit-u8 out address-size)
      (debug-emit-u8 out 0)
      (debug-emit-u32-le out (length header))
      (debug-emit-bytes out header)
      (debug-emit-bytes out program)
      (debug-freeze-bytes out))))

(defun dwarf-base-type-records ()
  "Deterministic DWARF base type descriptors emitted at --debug-level 2."
  `(("i32" 4 ,+dw-ate-signed+)
    ("i64" 8 ,+dw-ate-signed+)
    ("u32" 4 ,+dw-ate-unsigned+)
    ("u64" 8 ,+dw-ate-unsigned+)
    ("f32" 4 ,+dw-ate-float+)
    ("f64" 8 ,+dw-ate-float+)
    ("bool" 1 ,+dw-ate-boolean+)))

(defun emit-dwarf-sections (line-table &key (source-file "") comp-dir source-sha256
                                            (debug-level 0) types locals (address-size 8)
                                            fn-sizes)
  "Emit deterministic standalone DWARF v5 sections (.debug_info, .debug_abbrev,
   .debug_line, .debug_str) from LINE-TABLE and optional level-2 TYPES/LOCALS."
  (let* ((norm-file (debug-normalize-path source-file))
         (norm-comp (debug-normalize-comp-dir comp-dir))
         (level2-p (>= debug-level 2))
         (strtab (dwarf-strtab-make))
         (abbrev (dwarf-build-abbrev-section :include-level2 level2-p))
         (line-sec (dwarf-build-line-section line-table norm-file norm-comp source-sha256
                                             :address-size address-size))
         (dies (debug-byte-vec)))
    ;; Compile unit DIE (abbrev 1).
    (debug-emit-uleb128 dies 1)
    (debug-emit-u32-le dies (dwarf-strtab-intern strtab "Drogen"))
    (debug-emit-u16-le dies +dw-lang-c99+)
    (debug-emit-u32-le dies (dwarf-strtab-intern strtab norm-file))
    (debug-emit-u32-le dies (dwarf-strtab-intern strtab norm-comp))
    (debug-emit-u32-le dies 0)
    ;; Optional base types and struct types at debug level 2.
    (when level2-p
      (dolist (bt (dwarf-base-type-records))
        (debug-emit-uleb128 dies 8)
        (debug-emit-u32-le dies (dwarf-strtab-intern strtab (first bt)))
        (debug-emit-uleb128 dies (second bt))
        (debug-emit-u8 dies (third bt)))
      (dolist (ty types)
        (debug-emit-uleb128 dies 6)
        (debug-emit-u32-le dies (dwarf-strtab-intern strtab (debug-type-entry-name ty)))
        (debug-emit-uleb128 dies (debug-type-entry-size ty))
        (debug-emit-uleb128 dies 0)
        (debug-emit-uleb128 dies (debug-type-entry-line ty))
        (dolist (field (debug-type-entry-fields ty))
          (debug-emit-uleb128 dies 7)
          (debug-emit-u32-le dies (dwarf-strtab-intern strtab (first field)))
          (debug-emit-uleb128 dies (third field))
          (debug-emit-uleb128 dies 0)
          (debug-emit-uleb128 dies (debug-type-entry-line ty)))
        (debug-emit-u8 dies 0)))
    ;; Subprogram DIEs in line-table order.
    (dolist (row line-table)
      (let* ((fn-name (debug-line-row-fn row))
             (fn-locals (when level2-p
                          (remove-if-not (lambda (loc)
                                           (string= (debug-local-entry-fn loc) fn-name))
                                         locals)))
             (abbrev-code (if fn-locals 3 2))
             (fn-size (or (and fn-sizes (cdr (assoc fn-name fn-sizes :test #'string=))) 1)))
        (debug-emit-uleb128 dies abbrev-code)
        (debug-emit-u32-le dies (dwarf-strtab-intern strtab fn-name))
        (debug-emit-uleb128 dies 0)
        (debug-emit-uleb128 dies (debug-line-row-line row))
        (debug-emit-uleb128 dies (debug-line-row-col row))
        (dwarf-emit-addr dies (debug-line-row-address row) address-size)
        (debug-emit-uleb128 dies (max 1 fn-size))
        (when fn-locals
          (dolist (loc fn-locals)
            (let ((loc-abbrev (if (eq (debug-local-entry-kind loc) :param) 4 5)))
              (debug-emit-uleb128 dies loc-abbrev)
              (debug-emit-u32-le dies (dwarf-strtab-intern strtab (debug-local-entry-name loc)))
              (debug-emit-uleb128 dies 0)
              (debug-emit-uleb128 dies (debug-local-entry-line loc))
              (debug-emit-uleb128 dies (debug-local-entry-col loc))))
          (debug-emit-u8 dies 0))))
    ;; Terminate compile unit children.
    (debug-emit-u8 dies 0)
    ;; Assemble .debug_info header.
    (let* ((body-len (+ 2 1 1 4 (length dies)))
           (info (debug-byte-vec)))
      (debug-emit-u32-le info body-len)
      (debug-emit-u16-le info 5)
      (debug-emit-u8 info +dw-ut-compile+)
      (debug-emit-u8 info address-size)
      (debug-emit-u32-le info 0)
      (debug-emit-bytes info dies)
      (make-dwarf-sections :debug-info (debug-freeze-bytes info)
                           :debug-abbrev abbrev
                           :debug-line line-sec
                           :debug-str (debug-freeze-bytes (car strtab))
                           :address-size address-size
                           :source-file norm-file
                           :comp-dir norm-comp))))

;;; -------------------------------------------------------------------------------------
;;; DWARF v5 structural reader (for round-trip verification)
;;; -------------------------------------------------------------------------------------

(defun dwarf-read-abbrev (bytes)
  (let ((table (make-hash-table :test #'eql))
        (pos 0)
        (len (length bytes)))
    (loop while (< pos len)
          do (multiple-value-bind (code p1) (debug-read-uleb128 bytes pos)
               (when (zerop code)
                 (return table))
               (multiple-value-bind (tag p2) (debug-read-uleb128 bytes p1)
                 (multiple-value-bind (has-children p3) (debug-read-u8 bytes p2)
                   (let ((attrs '())
                         (p p3))
                     (loop
                       (multiple-value-bind (name pa) (debug-read-uleb128 bytes p)
                         (multiple-value-bind (form pb) (debug-read-uleb128 bytes pa)
                           (setf p pb)
                           (when (and (zerop name) (zerop form))
                             (return))
                           (push (cons name form) attrs))))
                     (setf (gethash code table) (list tag has-children (nreverse attrs)))
                     (setf pos p))))))
    table))

(defun dwarf-read-form (bytes pos form str-bytes address-size)
  (cond
    ((= form +dw-form-addr+)
     (if (= address-size 4)
         (debug-read-u32-le bytes pos)
         (debug-read-u64-le bytes pos)))
    ((= form +dw-form-data1+) (debug-read-u8 bytes pos))
    ((= form +dw-form-data2+) (debug-read-u16-le bytes pos))
    ((= form +dw-form-data16+) (values (subseq bytes pos (+ pos 16)) (+ pos 16)))
    ((= form +dw-form-string+) (debug-read-cstr bytes pos))
    ((= form +dw-form-strp+)
     (multiple-value-bind (off p) (debug-read-u32-le bytes pos)
       (values (values (debug-read-cstr str-bytes off)) p)))
    ((= form +dw-form-udata+) (debug-read-uleb128 bytes pos))
    ((= form +dw-form-sec-offset+) (debug-read-u32-le bytes pos))
    (t (error "dwarf reader: unsupported form #x~x at offset ~D" form pos))))

(defun dwarf-read-line-section (bytes)
  (let ((pos 0))
    (multiple-value-bind (unit-length p1) (debug-read-u32-le bytes pos)
      (multiple-value-bind (version p2) (debug-read-u16-le bytes p1)
        (multiple-value-bind (address-size p3) (debug-read-u8 bytes p2)
          (multiple-value-bind (seg-size p4) (debug-read-u8 bytes p3)
            (declare (ignore seg-size))
            (multiple-value-bind (header-length p5) (debug-read-u32-le bytes p4)
              (let ((unit-end (+ p1 unit-length))
                    (prog-start (+ p5 header-length))
                    (p (+ p5 6)))
                ;; Skip opcode lengths (opcode_base - 1 = 12 bytes).
                (let ((opcode-base (aref bytes (+ p5 5))))
                  (incf p (1- opcode-base)))
                ;; Directory format & entries.
                (multiple-value-bind (dir-fmt-count p-df) (debug-read-u8 bytes p)
                  (let ((dir-fmts '())
                        (cur p-df))
                    (dotimes (i dir-fmt-count)
                      (multiple-value-bind (ct p-a) (debug-read-uleb128 bytes cur)
                        (multiple-value-bind (fm p-b) (debug-read-uleb128 bytes p-a)
                          (push (cons ct fm) dir-fmts)
                          (setf cur p-b))))
                    (setf dir-fmts (nreverse dir-fmts))
                    (multiple-value-bind (dir-count p-dc) (debug-read-uleb128 bytes cur)
                      (let ((dirs '())
                            (dcur p-dc))
                        (dotimes (i dir-count)
                          (let ((dir-path ""))
                            (dolist (fmt dir-fmts)
                              (multiple-value-bind (val p-next)
                                  (dwarf-read-form bytes dcur (cdr fmt) #() address-size)
                                (when (= (car fmt) +dw-lnct-path+)
                                  (setf dir-path val))
                                (setf dcur p-next)))
                            (push dir-path dirs)))
                        (setf dirs (nreverse dirs))
                        ;; File format & entries.
                        (multiple-value-bind (file-fmt-count p-ff) (debug-read-u8 bytes dcur)
                          (let ((file-fmts '())
                                (fcur p-ff))
                            (dotimes (i file-fmt-count)
                              (multiple-value-bind (ct p-a) (debug-read-uleb128 bytes fcur)
                                (multiple-value-bind (fm p-b) (debug-read-uleb128 bytes p-a)
                                  (push (cons ct fm) file-fmts)
                                  (setf fcur p-b))))
                            (setf file-fmts (nreverse file-fmts))
                            (multiple-value-bind (file-count p-fc) (debug-read-uleb128 bytes fcur)
                              (let ((files '())
                                    (ecur p-fc))
                                (dotimes (i file-count)
                                  (let ((fpath "")
                                        (fmd5 nil))
                                    (dolist (fmt file-fmts)
                                      (multiple-value-bind (val p-next)
                                          (dwarf-read-form bytes ecur (cdr fmt) #() address-size)
                                        (cond ((= (car fmt) +dw-lnct-path+) (setf fpath val))
                                              ((= (car fmt) +dw-lnct-md5+) (setf fmd5 val)))
                                        (setf ecur p-next)))
                                    (push (list :path fpath :md5 (and fmd5 (debug-bytes-to-hex fmd5)))
                                          files)))
                                (setf files (nreverse files))
                                ;; Execute line number program.
                                (let ((rows '())
                                      (addr 0)
                                      (file-idx 0)
                                      (line 1)
                                      (col 0)
                                      (pc prog-start))
                                  (loop while (< pc unit-end)
                                        do (let ((op (aref bytes pc)))
                                             (incf pc)
                                             (cond
                                               ((zerop op)
                                                (multiple-value-bind (ext-len p-e1)
                                                    (debug-read-uleb128 bytes pc)
                                                  (let ((ext-op (aref bytes p-e1))
                                                        (ext-arg (1+ p-e1)))
                                                    (cond
                                                      ((= ext-op +dw-lne-end-sequence+)
                                                       (when rows
                                                         (setf (getf (first rows) :end-sequence) t))
                                                       (setf addr 0 file-idx 0 line 1 col 0))
                                                      ((= ext-op +dw-lne-set-address+)
                                                       (setf addr (if (= address-size 4)
                                                                      (debug-read-u32-le bytes ext-arg)
                                                                      (debug-read-u64-le bytes ext-arg)))))
                                                    (setf pc (+ p-e1 ext-len)))))
                                               ((= op +dw-lns-copy+)
                                                (push (list :address addr
                                                            :file (getf (nth file-idx files) :path)
                                                            :line line
                                                            :col col
                                                            :end-sequence nil)
                                                      rows))
                                               ((= op +dw-lns-advance-pc+)
                                                (multiple-value-bind (delta p-n)
                                                    (debug-read-uleb128 bytes pc)
                                                  (incf addr delta)
                                                  (setf pc p-n)))
                                               ((= op +dw-lns-advance-line+)
                                                (multiple-value-bind (delta p-n)
                                                    (debug-read-sleb128 bytes pc)
                                                  (incf line delta)
                                                  (setf pc p-n)))
                                               ((= op +dw-lns-set-file+)
                                                (multiple-value-bind (idx p-n)
                                                    (debug-read-uleb128 bytes pc)
                                                  (setf file-idx idx)
                                                  (setf pc p-n)))
                                               ((= op +dw-lns-set-column+)
                                                (multiple-value-bind (c p-n)
                                                    (debug-read-uleb128 bytes pc)
                                                  (setf col c)
                                                  (setf pc p-n))))))
                                  (list :version version
                                        :address-size address-size
                                        :dirs dirs
                                        :files files
                                        :rows (nreverse rows)))))))))))))))))))

(defun read-dwarf-sections (sections)
  "Parse DWARF-SECTIONS back into a structured plist for round-trip verification."
  (let* ((abbrev (dwarf-read-abbrev (dwarf-sections-debug-abbrev sections)))
         (info (dwarf-sections-debug-info sections))
         (str-bytes (dwarf-sections-debug-str sections))
         (line-data (dwarf-read-line-section (dwarf-sections-debug-line sections)))
         (producer "")
         (cu-name "")
         (comp-dir "")
         (subprograms '())
         (structs '()))
    (multiple-value-bind (unit-length p1) (debug-read-u32-le info 0)
      (multiple-value-bind (version p2) (debug-read-u16-le info p1)
        (multiple-value-bind (unit-type p3) (debug-read-u8 info p2)
          (multiple-value-bind (address-size p4) (debug-read-u8 info p3)
            (multiple-value-bind (abbrev-off p5) (debug-read-u32-le info p4)
              (declare (ignore abbrev-off))
              (let ((unit-end (+ p1 unit-length))
                    (pos p5)
                    (stack '()))
                (loop while (< pos unit-end)
                      do (multiple-value-bind (code p-next) (debug-read-uleb128 info pos)
                           (setf pos p-next)
                           (if (zerop code)
                               (when stack
                                 (let ((finished (pop stack)))
                                   (cond ((eq (first finished) :subprogram)
                                          (push (second finished) subprograms))
                                         ((eq (first finished) :struct)
                                          (push (second finished) structs)))))
                               (let ((spec (gethash code abbrev)))
                                 (when (null spec)
                                   (error "dwarf reader: unknown abbrev code ~D" code))
                                 (let ((tag (first spec))
                                       (has-children (second spec))
                                       (attrs (third spec))
                                       (vals '()))
                                   (dolist (attr attrs)
                                     (multiple-value-bind (v pn)
                                         (dwarf-read-form info pos (cdr attr) str-bytes address-size)
                                       (push (cons (car attr) v) vals)
                                       (setf pos pn)))
                                   (flet ((aval (attr-code) (cdr (assoc attr-code vals))))
                                     (cond
                                       ((= tag +dw-tag-compile-unit+)
                                        (setf producer (or (aval +dw-at-producer+) "")
                                              cu-name (or (aval +dw-at-name+) "")
                                              comp-dir (or (aval +dw-at-comp-dir+) ""))
                                        (when (= has-children 1)
                                          (push (list :cu nil) stack)))
                                       ((= tag +dw-tag-subprogram+)
                                        (let ((entry (list :name (aval +dw-at-name+)
                                                           :file (aval +dw-at-decl-file+)
                                                           :line (aval +dw-at-decl-line+)
                                                           :col (aval +dw-at-decl-column+)
                                                           :address (aval +dw-at-low-pc+)
                                                           :size (aval +dw-at-high-pc+)
                                                           :params '()
                                                           :locals '())))
                                          (if (= has-children 1)
                                              (push (list :subprogram entry) stack)
                                              (push entry subprograms))))
                                       ((= tag +dw-tag-formal-parameter+)
                                        (when (and stack (eq (first (first stack)) :subprogram))
                                          (push (list :name (aval +dw-at-name+)
                                                      :line (aval +dw-at-decl-line+)
                                                      :col (aval +dw-at-decl-column+))
                                                (getf (second (first stack)) :params))))
                                       ((= tag +dw-tag-variable+)
                                        (when (and stack (eq (first (first stack)) :subprogram))
                                          (push (list :name (aval +dw-at-name+)
                                                      :line (aval +dw-at-decl-line+)
                                                      :col (aval +dw-at-decl-column+))
                                                (getf (second (first stack)) :locals))))
                                       ((= tag +dw-tag-structure-type+)
                                        (let ((entry (list :name (aval +dw-at-name+)
                                                           :byte-size (aval +dw-at-byte-size+)
                                                           :line (aval +dw-at-decl-line+)
                                                           :members '())))
                                          (if (= has-children 1)
                                              (push (list :struct entry) stack)
                                              (push entry structs))))
                                       ((= tag +dw-tag-member+)
                                        (when (and stack (eq (first (first stack)) :struct))
                                          (push (list :name (aval +dw-at-name+)
                                                      :offset (aval +dw-at-data-member-location+)
                                                      :line (aval +dw-at-decl-line+))
                                                (getf (second (first stack)) :members))))
                                       (t
                                        (when (= has-children 1)
                                          (push (list :other nil) stack))))))))))
                (dolist (sp subprograms)
                  (setf (getf sp :params) (nreverse (getf sp :params))
                        (getf sp :locals) (nreverse (getf sp :locals))))
                (dolist (st structs)
                  (setf (getf st :members) (nreverse (getf st :members))))
                (list :version version
                      :unit-type unit-type
                      :address-size address-size
                      :producer producer
                      :name cu-name
                      :comp-dir comp-dir
                      :subprograms (nreverse subprograms)
                      :structs (nreverse structs)
                      :line-rows (getf line-data :rows)
                      :line-files (getf line-data :files)
                      :line-dirs (getf line-data :dirs))))))))))

;;; -------------------------------------------------------------------------------------
;;; COFF CodeView constants (cleanroom from the public Microsoft CodeView specification)
;;; -------------------------------------------------------------------------------------

(defconstant +cv-signature-c13+ 4)

(defconstant +cv-debug-s-symbols+ #xf1)
(defconstant +cv-debug-s-lines+ #xf2)
(defconstant +cv-debug-s-stringtable+ #xf3)
(defconstant +cv-debug-s-filechksms+ #xf4)

(defconstant +cv-chksum-type-sha256+ 3)

(defconstant +cv-s-end+ #x0006)
(defconstant +cv-s-objname+ #x1101)
(defconstant +cv-s-gproc32+ #x1110)
(defconstant +cv-s-compile3+ #x113c)
(defconstant +cv-s-local+ #x113e)

(defconstant +cv-lf-fieldlist+ #x1203)
(defconstant +cv-lf-structure+ #x1505)
(defconstant +cv-lf-member+ #x150d)

(defun cv-builtin-type-index (type-text)
  "Map a Core IR scalar type name to its standard CodeView built-in type index."
  (cond
    ((equal type-text "bool") #x0030)
    ((equal type-text "f32") #x0040)
    ((equal type-text "f64") #x0041)
    ((equal type-text "i32") #x0074)
    ((equal type-text "u32") #x0075)
    ((equal type-text "i64") #x0076)
    ((equal type-text "u64") #x0077)
    (t #x0074)))

(defun cv-emit-type-record (buf kind payload)
  "Write one 4-byte-aligned CodeView type record into BUF."
  (let* ((raw-len (+ 2 (length payload)))
         (padded-len (* 4 (ceiling raw-len 4)))
         (pad-count (- padded-len raw-len)))
    (debug-emit-u16-le buf padded-len)
    (debug-emit-u16-le buf kind)
    (debug-emit-bytes buf payload)
    (loop for p from pad-count downto 1
          do (debug-emit-u8 buf (+ #xf0 p)))))

(defun cv-emit-symbol-record (buf kind payload)
  "Write one CodeView symbol record into BUF."
  (let ((rec-len (+ 2 (length payload))))
    (debug-emit-u16-le buf rec-len)
    (debug-emit-u16-le buf kind)
    (debug-emit-bytes buf payload)))

(defun cv-emit-subsection (buf sub-type payload)
  "Write one 4-byte-aligned C13 CodeView subsection into BUF."
  (debug-emit-u32-le buf sub-type)
  (debug-emit-u32-le buf (length payload))
  (debug-emit-bytes buf payload)
  (debug-align4-emit buf 0))

(defun cv-build-type-section (types &key (include-level2 nil))
  "Emit the deterministic .debug$T CodeView type record stream."
  (let ((buf (debug-byte-vec))
        (next-idx #x1000))
    (debug-emit-u32-le buf +cv-signature-c13+)
    (when include-level2
      (dolist (ty types)
        (let ((fieldlist-idx next-idx)
              (fl (debug-byte-vec)))
          (incf next-idx)
          (dolist (field (debug-type-entry-fields ty))
            (debug-emit-u16-le fl +cv-lf-member+)
            (debug-emit-u16-le fl 0) ;; attributes
            (debug-emit-u32-le fl (cv-builtin-type-index (second field)))
            (debug-emit-u16-le fl (third field))
            (debug-emit-cstr fl (first field))
            (debug-align4-emit fl #xf1))
          (cv-emit-type-record buf +cv-lf-fieldlist+ fl)
          (let ((st (debug-byte-vec)))
            (debug-emit-u16-le st (length (debug-type-entry-fields ty)))
            (debug-emit-u16-le st 0) ;; properties
            (debug-emit-u32-le st fieldlist-idx)
            (debug-emit-u32-le st 0) ;; derived
            (debug-emit-u32-le st 0) ;; vshape
            (debug-emit-u16-le st (debug-type-entry-size ty))
            (debug-emit-cstr st (debug-type-entry-name ty))
            (cv-emit-type-record buf +cv-lf-structure+ st)
            (incf next-idx)))))
    (debug-freeze-bytes buf)))

(defun cv-build-symbol-section (line-table source-file comp-dir source-sha256
                                &key (include-level2 nil) locals)
  "Emit the deterministic .debug$S CodeView symbol and line subsections."
  (let ((buf (debug-byte-vec))
        (strtab (debug-byte-vec))
        (chksms (debug-byte-vec))
        (syms (debug-byte-vec))
        (lines (debug-byte-vec))
        (sha-bytes (debug-hex-to-bytes (or source-sha256 "") 32)))
    (debug-emit-u32-le buf +cv-signature-c13+)
    ;; DEBUG_S_STRINGTABLE: offset 0 is empty string, followed by normalized source-file.
    (debug-emit-u8 strtab 0)
    (let ((file-str-off (length strtab)))
      (debug-emit-cstr strtab source-file)
      ;; Include comp-dir only if non-empty.
      (when (> (length comp-dir) 0)
        (debug-emit-cstr strtab comp-dir))
      ;; DEBUG_S_FILECHKSMS: one SHA-256 entry for the source file.
      (debug-emit-u32-le chksms file-str-off)
      (debug-emit-u8 chksms 32)
      (debug-emit-u8 chksms +cv-chksum-type-sha256+)
      (debug-emit-bytes chksms sha-bytes)
      (debug-align4-emit chksms 0))
    ;; DEBUG_S_SYMBOLS: S_OBJNAME, S_COMPILE3, and one S_GPROC32..S_END per row.
    (let ((obj (debug-byte-vec)))
      (debug-emit-u32-le obj 0)
      (debug-emit-cstr obj source-file)
      (cv-emit-symbol-record syms +cv-s-objname+ obj))
    (let ((comp (debug-byte-vec)))
      (debug-emit-u32-le comp 0)   ;; language + flags
      (debug-emit-u16-le comp #xd0) ;; x64 machine code
      (debug-emit-u16-le comp 0)   ;; frontend major
      (debug-emit-u16-le comp 3)   ;; frontend minor
      (debug-emit-u16-le comp 0)   ;; frontend build
      (debug-emit-u16-le comp 0)   ;; frontend qfe
      (debug-emit-u16-le comp 0)   ;; backend major
      (debug-emit-u16-le comp 3)   ;; backend minor
      (debug-emit-u16-le comp 0)   ;; backend build
      (debug-emit-u16-le comp 0)   ;; backend qfe
      (debug-emit-cstr comp "Drogen")
      (cv-emit-symbol-record syms +cv-s-compile3+ comp))
    (dolist (row line-table)
      (let ((proc (debug-byte-vec))
            (fn-name (debug-line-row-fn row)))
        (debug-emit-u32-le proc 0) ;; parent
        (debug-emit-u32-le proc 0) ;; end
        (debug-emit-u32-le proc 0) ;; next
        (debug-emit-u32-le proc 1) ;; length
        (debug-emit-u32-le proc 0) ;; debug start
        (debug-emit-u32-le proc 0) ;; debug end
        (debug-emit-u32-le proc 0) ;; type index
        (debug-emit-u32-le proc (debug-line-row-address row))
        (debug-emit-u16-le proc 1) ;; section index
        (debug-emit-u8 proc 0)     ;; flags
        (debug-emit-cstr proc fn-name)
        (cv-emit-symbol-record syms +cv-s-gproc32+ proc)
        (when include-level2
          (dolist (loc locals)
            (when (string= (debug-local-entry-fn loc) fn-name)
              (let ((lrec (debug-byte-vec)))
                (debug-emit-u32-le lrec (cv-builtin-type-index (debug-local-entry-type-text loc)))
                (debug-emit-u16-le lrec (if (eq (debug-local-entry-kind loc) :param) 1 0))
                (debug-emit-cstr lrec (debug-local-entry-name loc))
                (cv-emit-symbol-record syms +cv-s-local+ lrec)))))
        (cv-emit-symbol-record syms +cv-s-end+ #())))
    ;; DEBUG_S_LINES: header + single file block with line and column arrays.
    (let ((n (length line-table)))
      (debug-emit-u32-le lines 0) ;; off-con
      (debug-emit-u16-le lines 1) ;; seg-con
      (debug-emit-u16-le lines 1) ;; flags: CV_LINES_HAVE_COLUMNS
      (debug-emit-u32-le lines (if (plusp n) (1+ (debug-line-row-address (car (last line-table)))) 0))
      (when (plusp n)
        (let ((block-size (+ 12 (* n 12))))
          (debug-emit-u32-le lines 0) ;; file-id offset in DEBUG_S_FILECHKSMS
          (debug-emit-u32-le lines n)
          (debug-emit-u32-le lines block-size)
          (dolist (row line-table)
            (debug-emit-u32-le lines (debug-line-row-address row))
            (debug-emit-u32-le lines (logior (logand (debug-line-row-line row) #xffffff)
                                             #x80000000)))
          (dolist (row line-table)
            (debug-emit-u16-le lines (logand (debug-line-row-col row) #xffff))
            (debug-emit-u16-le lines (logand (debug-line-row-end-col row) #xffff))))))
    ;; Emit subsections in deterministic fixed order.
    (cv-emit-subsection buf +cv-debug-s-stringtable+ strtab)
    (cv-emit-subsection buf +cv-debug-s-filechksms+ chksms)
    (cv-emit-subsection buf +cv-debug-s-symbols+ syms)
    (cv-emit-subsection buf +cv-debug-s-lines+ lines)
    (debug-freeze-bytes buf)))

(defun emit-codeview-sections (line-table &key (source-file "") comp-dir source-sha256
                                               source-text (debug-level 0) types locals)
  "Emit deterministic standalone COFF CodeView sections (.debug$S, .debug$T) and the
   deterministic PDB GUID/age derived from query-sha256-hex."
  (let* ((norm-file (debug-normalize-path source-file))
         (norm-comp (debug-normalize-comp-dir comp-dir))
         (level2-p (>= debug-level 2))
         (sha (or source-sha256 (query-sha256-hex (or source-text ""))))
         (guid (debug-pdb-guid (or source-text sha) norm-file)))
    (make-codeview-sections
     :debug-s (cv-build-symbol-section line-table norm-file norm-comp sha
                                       :include-level2 level2-p :locals locals)
     :debug-t (cv-build-type-section types :include-level2 level2-p)
     :pdb-guid guid
     :pdb-age 1
     :source-file norm-file
     :comp-dir norm-comp)))

;;; -------------------------------------------------------------------------------------
;;; COFF CodeView structural reader (for round-trip verification)
;;; -------------------------------------------------------------------------------------

(defun cv-read-type-section (bytes)
  (let ((sig (debug-read-u32-le bytes 0))
        (pos 4)
        (len (length bytes))
        (pending-fields '())
        (types '()))
    (loop while (< pos len)
          do (multiple-value-bind (rec-len p1) (debug-read-u16-le bytes pos)
               (multiple-value-bind (kind p2) (debug-read-u16-le bytes p1)
                 (let ((rec-end (+ p1 rec-len)))
                   (cond
                     ((= kind +cv-lf-fieldlist+)
                      (let ((fp p2)
                            (members '()))
                        (loop while (< fp rec-end)
                              do (let ((b (aref bytes fp)))
                                   (if (>= b #xf0)
                                       (incf fp)
                                       (multiple-value-bind (mkind fp1) (debug-read-u16-le bytes fp)
                                         (when (= mkind +cv-lf-member+)
                                           (multiple-value-bind (type-idx fp2) (debug-read-u32-le bytes (+ fp1 2))
                                             (multiple-value-bind (offset fp3) (debug-read-u16-le bytes fp2)
                                               (multiple-value-bind (fname fp4) (debug-read-cstr bytes fp3)
                                                 (push (list :name fname :type-idx type-idx :offset offset)
                                                       members)
                                                 (setf fp fp4)))))))))
                        (setf pending-fields (nreverse members))))
                     ((= kind +cv-lf-structure+)
                      (multiple-value-bind (count sp1) (debug-read-u16-le bytes p2)
                        (declare (ignore count))
                        (multiple-value-bind (size sp2) (debug-read-u16-le bytes (+ sp1 14))
                          (multiple-value-bind (sname sp3) (debug-read-cstr bytes sp2)
                            (declare (ignore sp3))
                            (push (list :name sname :size size :members pending-fields) types)
                            (setf pending-fields '()))))))
                   (setf pos rec-end)))))
    (values sig (nreverse types))))

(defun read-codeview-sections (sections)
  "Parse CODEVIEW-SECTIONS back into a structured plist for round-trip verification."
  (let* ((sbytes (codeview-sections-debug-s sections))
         (tbytes (codeview-sections-debug-t sections))
         (sig (debug-read-u32-le sbytes 0))
         (strtab-bytes #())
         (checksums '())
         (objname "")
         (compiler "")
         (procedures '())
         (current-proc nil)
         (lines '())
         (pos 4)
         (len (length sbytes)))
    (loop while (< pos len)
          do (multiple-value-bind (sub-type p1) (debug-read-u32-le sbytes pos)
               (multiple-value-bind (sub-len p2) (debug-read-u32-le sbytes p1)
                 (let ((sub-end (+ p2 sub-len)))
                   (cond
                     ((= sub-type +cv-debug-s-stringtable+)
                      (setf strtab-bytes (subseq sbytes p2 sub-end)))
                     ((= sub-type +cv-debug-s-filechksms+)
                      (let ((cp p2))
                        (loop while (< (+ cp 6) sub-end)
                              do (multiple-value-bind (name-off c1) (debug-read-u32-le sbytes cp)
                                   (let ((clen (aref sbytes c1))
                                         (ctype (aref sbytes (1+ c1)))
                                         (hstart (+ c1 2)))
                                     (let ((fname (debug-read-cstr strtab-bytes name-off))
                                           (hex (debug-bytes-to-hex (subseq sbytes hstart (+ hstart clen)))))
                                       (push (list :file fname :type ctype :digest hex) checksums)
                                       (setf cp (+ hstart clen))
                                       (loop while (and (< cp sub-end)
                                                        (not (zerop (mod (- cp p2) 4))))
                                             do (incf cp))))))))
                     ((= sub-type +cv-debug-s-symbols+)
                      (let ((sp p2))
                        (loop while (< sp sub-end)
                              do (multiple-value-bind (rlen r1) (debug-read-u16-le sbytes sp)
                                   (multiple-value-bind (kind r2) (debug-read-u16-le sbytes r1)
                                     (let ((rend (+ r1 rlen)))
                                       (cond
                                         ((= kind +cv-s-objname+)
                                          (setf objname (debug-read-cstr sbytes (+ r2 4))))
                                         ((= kind +cv-s-compile3+)
                                          (setf compiler (debug-read-cstr sbytes (+ r2 22))))
                                         ((= kind +cv-s-gproc32+)
                                          (multiple-value-bind (addr a1) (debug-read-u32-le sbytes (+ r2 28))
                                            (multiple-value-bind (sec a2) (debug-read-u16-le sbytes a1)
                                              (let ((pname (debug-read-cstr sbytes (1+ a2))))
                                                (setf current-proc (list :name pname
                                                                         :address addr
                                                                         :section sec
                                                                         :locals '()))))))
                                         ((= kind +cv-s-local+)
                                          (when current-proc
                                            (multiple-value-bind (tidx l1) (debug-read-u32-le sbytes r2)
                                              (multiple-value-bind (flags l2) (debug-read-u16-le sbytes l1)
                                                (let ((lname (debug-read-cstr sbytes l2)))
                                                  (push (list :name lname
                                                              :type-idx tidx
                                                              :kind (if (zerop (logand flags 1)) :local :param))
                                                        (getf current-proc :locals)))))))
                                         ((= kind +cv-s-end+)
                                          (when current-proc
                                            (setf (getf current-proc :locals)
                                                  (nreverse (getf current-proc :locals)))
                                            (push current-proc procedures)
                                            (setf current-proc nil))))
                                       (setf sp rend)))))))
                     ((= sub-type +cv-debug-s-lines+)
                      (when (>= sub-len 24)
                        (let ((lp (+ p2 12)))
                          (multiple-value-bind (file-id l1) (debug-read-u32-le sbytes lp)
                            (declare (ignore file-id))
                            (multiple-value-bind (n-lines l2) (debug-read-u32-le sbytes l1)
                              (multiple-value-bind (bsize l3) (debug-read-u32-le sbytes l2)
                                (declare (ignore bsize))
                                (let ((col-base (+ l3 (* n-lines 8)))
                                      (fname (if checksums
                                                 (getf (first (last checksums)) :file)
                                                 "")))
                                  (dotimes (i n-lines)
                                    (multiple-value-bind (addr la) (debug-read-u32-le sbytes (+ l3 (* i 8)))
                                      (let* ((packed (debug-read-u32-le sbytes la))
                                             (line (logand packed #xffffff))
                                             (cstart (debug-read-u16-le sbytes (+ col-base (* i 4))))
                                             (cend (debug-read-u16-le sbytes (+ col-base (* i 4) 2))))
                                        (push (list :file fname
                                                    :address addr
                                                    :line line
                                                    :col-start cstart
                                                    :col-end cend)
                                              lines))))))))))))
                   (setf pos (+ sub-end (mod (- 4 (mod sub-len 4)) 4)))))))
    (multiple-value-bind (tsig types) (cv-read-type-section tbytes)
      (list :signature sig
            :type-signature tsig
            :file-checksums (nreverse checksums)
            :objname objname
            :compiler compiler
            :procedures (nreverse procedures)
            :lines (nreverse lines)
            :types types
            :pdb-guid (codeview-sections-pdb-guid sections)
            :pdb-age (codeview-sections-pdb-age sections)))))

;;; -------------------------------------------------------------------------------------
;;; Debug bundle builder and canonical JSON side-file emitter
;;; -------------------------------------------------------------------------------------

(defun build-debug-bundle (source-text sourcemap &key (debug-level 0) ir comp-dir
                                                      (address-size 8))
  "Build the complete deterministic DEBUG-BUNDLE from SOURCE-TEXT and SOURCEMAP."
  (let* ((norm-file (debug-normalize-path (sourcemap-source-file sourcemap)))
         (norm-comp (debug-normalize-comp-dir comp-dir))
         (sha (or (and (not (string= (sourcemap-source-sha256 sourcemap) ""))
                       (sourcemap-source-sha256 sourcemap))
                  (query-sha256-hex (or source-text ""))))
         (line-table (debug-build-line-table sourcemap))
         (level2-p (>= debug-level 2))
         (types (when level2-p (debug-collect-type-entries ir)))
         (locals (when level2-p (debug-collect-local-entries ir)))
         (dwarf (emit-dwarf-sections line-table
                                     :source-file norm-file
                                     :comp-dir norm-comp
                                     :source-sha256 sha
                                     :debug-level debug-level
                                     :types types
                                     :locals locals
                                     :address-size address-size))
         (cv (emit-codeview-sections line-table
                                     :source-file norm-file
                                     :comp-dir norm-comp
                                     :source-sha256 sha
                                     :source-text source-text
                                     :debug-level debug-level
                                     :types types
                                     :locals locals)))
    (make-debug-bundle :schema-version "0.1"
                       :debug-level debug-level
                       :target (sourcemap-target sourcemap)
                       :source-file norm-file
                       :comp-dir norm-comp
                       :source-sha256 sha
                       :pdb-guid (codeview-sections-pdb-guid cv)
                       :pdb-age (codeview-sections-pdb-age cv)
                       :line-table line-table
                       :dwarf dwarf
                       :codeview cv
                       :types (if types types '())
                       :locals (if locals locals '()))))

(defun debug-line-row-json-node (row)
  (json-object (cons "address" (debug-line-row-address row))
               (cons "file" (debug-line-row-file row))
               (cons "line" (debug-line-row-line row))
               (cons "col" (debug-line-row-col row))
               (cons "end_line" (debug-line-row-end-line row))
               (cons "end_col" (debug-line-row-end-col row))
               (cons "fn" (debug-line-row-fn row))
               (cons "end_sequence" (json-boolean (debug-line-row-end-sequence-p row)))))

(defun debug-type-json-node (ty)
  (json-object (cons "name" (debug-type-entry-name ty))
               (cons "kind" (string-downcase (symbol-name (debug-type-entry-kind ty))))
               (cons "size" (debug-type-entry-size ty))
               (cons "align" (debug-type-entry-align ty))
               (cons "line" (debug-type-entry-line ty))
               (cons "col" (debug-type-entry-col ty))
               (cons "fields"
                     (cons :array
                           (mapcar (lambda (f)
                                     (json-object (cons "name" (first f))
                                                  (cons "type" (second f))
                                                  (cons "offset" (third f))))
                                   (debug-type-entry-fields ty))))))

(defun debug-local-json-node (loc)
  (json-object (cons "fn" (debug-local-entry-fn loc))
               (cons "name" (debug-local-entry-name loc))
               (cons "kind" (string-downcase (symbol-name (debug-local-entry-kind loc))))
               (cons "type" (debug-local-entry-type-text loc))
               (cons "line" (debug-local-entry-line loc))
               (cons "col" (debug-local-entry-col loc))))

(defun debug-build-elf-dwarf-sections (source-text ir obj-input
                                       &key (file "<input>") (debug-level 0) comp-dir)
  "Build the deterministic DWARF v5 section alist ((name . bytes) ...) for embedding
   into an ELF64 relocatable object emitted from IR and OBJ-INPUT (#192).
   Uses the real .text offsets and sizes from OBJ-INPUT and reuses the sorted sourcemap
   mapping order and path policy of docs/DEBUG_INFO.md."
  (let* ((norm-file (debug-normalize-path file))
         (norm-comp (debug-normalize-comp-dir comp-dir))
         (sha (query-sha256-hex (or source-text "")))
         (syms (x64-object-input-symbols obj-input))
         (mappings '())
         (fn-sizes '()))
    (dolist (fn (sourcemap-ir-functions ir))
      (destructuring-bind (name line col end-line end-col) fn
        (let* ((sym-name (c99-function-id name))
               (sym (find-if (lambda (s)
                               (and (string= (x64-sym-name s) sym-name)
                                    (eq (x64-sym-section s) :text)
                                    (eq (x64-sym-sym-type s) :func)))
                             syms)))
          (when sym
            (push (cons name (x64-sym-size sym)) fn-sizes)
            (push (make-sourcemap-mapping :fn name
                                          :source-line line
                                          :source-col col
                                          :source-end-line end-line
                                          :source-end-col end-col
                                          :target-offset (x64-sym-offset sym)
                                          :target-line nil
                                          :target-size (x64-sym-size sym))
                  mappings)))))
    (let* ((sm (make-sourcemap :schema-version "0.1"
                               :source-file norm-file
                               :source-sha256 sha
                               :target "elf64"
                               :output-file ""
                               :mappings (sourcemap-sort-mappings mappings)))
           (line-table (debug-build-line-table sm))
           (level2-p (>= debug-level 2))
           (types (when level2-p (debug-collect-type-entries ir)))
           (locals (when level2-p (debug-collect-local-entries ir)))
           (dwarf (emit-dwarf-sections line-table
                                       :source-file norm-file
                                       :comp-dir norm-comp
                                       :source-sha256 sha
                                       :debug-level debug-level
                                       :types types
                                       :locals locals
                                       :address-size 8
                                       :fn-sizes fn-sizes)))
      (list (cons ".debug_info" (dwarf-sections-debug-info dwarf))
            (cons ".debug_abbrev" (dwarf-sections-debug-abbrev dwarf))
            (cons ".debug_line" (dwarf-sections-debug-line dwarf))
            (cons ".debug_str" (dwarf-sections-debug-str dwarf))))))

(defun emit-debug-info-json (bundle)
  "Serialize DEBUG-BUNDLE to its canonical deterministic JSON side-file text."
  (let* ((dwarf (debug-bundle-dwarf bundle))
         (cv (debug-bundle-codeview bundle))
         (doc (json-object
               (cons "schema_version" (debug-bundle-schema-version bundle))
               (cons "format" "drogen-debug")
               (cons "debug_level" (debug-bundle-debug-level bundle))
               (cons "target" (debug-bundle-target bundle))
               (cons "source_file" (debug-bundle-source-file bundle))
               (cons "comp_dir" (debug-bundle-comp-dir bundle))
               (cons "source_sha256" (debug-bundle-source-sha256 bundle))
               (cons "pdb_guid" (debug-bundle-pdb-guid bundle))
               (cons "pdb_age" (debug-bundle-pdb-age bundle))
               (cons "line_table"
                     (cons :array (mapcar #'debug-line-row-json-node
                                          (debug-bundle-line-table bundle))))
               (cons "dwarf"
                     (json-object
                      (cons "version" 5)
                      (cons "producer" "Drogen")
                      (cons "sections"
                            (json-object
                             (cons "debug_info_hex"
                                   (debug-bytes-to-hex (dwarf-sections-debug-info dwarf)))
                             (cons "debug_abbrev_hex"
                                   (debug-bytes-to-hex (dwarf-sections-debug-abbrev dwarf)))
                             (cons "debug_line_hex"
                                   (debug-bytes-to-hex (dwarf-sections-debug-line dwarf)))
                             (cons "debug_str_hex"
                                   (debug-bytes-to-hex (dwarf-sections-debug-str dwarf)))))))
               (cons "codeview"
                     (json-object
                      (cons "signature" +cv-signature-c13+)
                      (cons "sections"
                            (json-object
                             (cons "debug_s_hex"
                                   (debug-bytes-to-hex (codeview-sections-debug-s cv)))
                             (cons "debug_t_hex"
                                   (debug-bytes-to-hex (codeview-sections-debug-t cv)))))))
               (cons "types"
                     (cons :array (mapcar #'debug-type-json-node
                                          (debug-bundle-types bundle))))
               (cons "locals"
                     (cons :array (mapcar #'debug-local-json-node
                                          (debug-bundle-locals bundle)))))))
    (with-output-to-string (out)
      (write-json-value doc 0 out)
      (terpri out))))
