;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Content addressed AST hashing and module metadata queries (#78).
;;;
;;; This module is pure ANSI Common Lisp with zero external dependencies. It provides:
;;;
;;;   query-sha256-hex    the SHA-256 digest of a string, as 64 lower case hex digits
;;;   query-source        the deterministic metadata record of one Drogen source unit
;;;   query-format-json   the JSON encoding of that record
;;;   query-format-sexp   the S-expression encoding of that record
;;;
;;; The digest is content addressed: it hashes the canonical printed form of the read
;;; AST, never the raw bytes of the file. Because the reader drops comments and
;;; whitespace and the printer emits one canonical spelling of every node, reformatting
;;; a module or adding comments to it leaves the module digest and every per function
;;; digest byte identical. Nothing here depends on hash table order, locale, time, or
;;; the host file system.

;;; -------------------------------------------------------------------------------------
;;; SHA-256 (FIPS 180-4)
;;; -------------------------------------------------------------------------------------

(defparameter *query-sha256-k*
  (vector #x428a2f98 #x71374491 #xb5c0fbcf #xe9b5dba5
          #x3956c25b #x59f111f1 #x923f82a4 #xab1c5ed5
          #xd807aa98 #x12835b01 #x243185be #x550c7dc3
          #x72be5d74 #x80deb1fe #x9bdc06a7 #xc19bf174
          #xe49b69c1 #xefbe4786 #x0fc19dc6 #x240ca1cc
          #x2de92c6f #x4a7484aa #x5cb0a9dc #x76f988da
          #x983e5152 #xa831c66d #xb00327c8 #xbf597fc7
          #xc6e00bf3 #xd5a79147 #x06ca6351 #x14292967
          #x27b70a85 #x2e1b2138 #x4d2c6dfc #x53380d13
          #x650a7354 #x766a0abb #x81c2c92e #x92722c85
          #xa2bfe8a1 #xa81a664b #xc24b8b70 #xc76c51a3
          #xd192e819 #xd6990624 #xf40e3585 #x106aa070
          #x19a4c116 #x1e376c08 #x2748774c #x34b0bcb5
          #x391c0cb3 #x4ed8aa4a #x5b9cca4f #x682e6ff3
          #x748f82ee #x78a5636f #x84c87814 #x8cc70208
          #x90befffa #xa4506ceb #xbef9a3f7 #xc67178f2)
  "The sixty four round constants of SHA-256.")

(defparameter *query-sha256-initial*
  (vector #x6a09e667 #xbb67ae85 #x3c6ef372 #xa54ff53a
          #x510e527f #x9b05688c #x1f83d9ab #x5be0cd19)
  "The eight initial hash words of SHA-256.")

(defun query-u32 (value)
  "VALUE reduced to an unsigned thirty two bit word."
  (logand value #xffffffff))

(defun query-rotr (value count)
  "VALUE rotated right by COUNT bits inside a thirty two bit word."
  (let ((word (query-u32 value)))
    (query-u32 (logior (ash word (- count))
                       (ash word (- 32 count))))))

(defun query-utf8-octets (text)
  "The UTF-8 encoding of TEXT as a fresh list of octets in 0..255."
  (let ((octets '()))
    (flet ((emit (octet) (push octet octets)))
      (loop for ch across (string text)
            for code = (char-code ch)
            do (cond
                 ((< code #x80) (emit code))
                 ((< code #x800)
                  (emit (logior #x80 (logand code #x3f)))
                  (emit (logior #xc0 (ash code -6))))
                 ((< code #x10000)
                  (emit (logior #x80 (logand code #x3f)))
                  (emit (logior #x80 (logand (ash code -6) #x3f)))
                  (emit (logior #xe0 (ash code -12))))
                 (t
                  (emit (logior #x80 (logand code #x3f)))
                  (emit (logior #x80 (logand (ash code -6) #x3f)))
                  (emit (logior #x80 (logand (ash code -12) #x3f)))
                  (emit (logior #xf0 (ash code -18)))))))
    (nreverse octets)))

(defun query-sha256-pad (octets)
  "The padded message bytes of OCTETS: the 0x80 terminator, zero bytes, and a big endian
sixty four bit bit length, so the total length is a multiple of sixty four bytes."
  (let* ((length (length octets))
         (bit-length (* length 8))
         (zero-count (let ((size (+ length 1)))
                       (loop while (/= (mod size 64) 56) do (incf size))
                       (- size (+ length 1)))))
    (append octets
            (list #x80)
            (make-list zero-count :initial-element 0)
            (loop for shift from 56 downto 0 by 8
                  collect (logand (ash bit-length (- shift)) #xff)))))

(defun query-sha256-block-words (bytes offset)
  "The sixty four round words of the block at OFFSET, with the first sixteen filled from
its big endian message words and the rest left for query-sha256-extend."
  (let ((words (make-array 64 :initial-element 0)))
    (dotimes (i 16 words)
      (let ((base (+ offset (* i 4))))
        (setf (aref words i)
              (logior (ash (nth base bytes) 24)
                      (ash (nth (+ base 1) bytes) 16)
                      (ash (nth (+ base 2) bytes) 8)
                      (nth (+ base 3) bytes)))))))

(defun query-sha256-extend (w)
  "Extend the sixteen message words in W to the full sixty four round words."
  (loop for i from 16 below 64
        do (let* ((w15 (aref w (- i 15)))
                  (w2 (aref w (- i 2)))
                  (s0 (logxor (query-rotr w15 7)
                              (query-rotr w15 18)
                              (query-u32 (ash w15 -3))))
                  (s1 (logxor (query-rotr w2 17)
                              (query-rotr w2 19)
                              (query-u32 (ash w2 -10)))))
             (setf (aref w i)
                   (query-u32 (+ (aref w (- i 16)) s0 (aref w (- i 7)) s1)))))
  w)

(defun query-sha256-compress (h w)
  "Run the sixty four compression rounds of one block and fold the result into H."
  (let ((a (aref h 0)) (b (aref h 1)) (c (aref h 2)) (d (aref h 3))
        (e (aref h 4)) (f (aref h 5)) (g (aref h 6)) (hh (aref h 7)))
    (dotimes (i 64)
      (let* ((s1 (logxor (query-rotr e 6) (query-rotr e 11) (query-rotr e 25)))
             (ch (logxor (logand e f) (logand (query-u32 (lognot e)) g)))
             (t1 (query-u32 (+ hh s1 ch (aref *query-sha256-k* i) (aref w i))))
             (s0 (logxor (query-rotr a 2) (query-rotr a 13) (query-rotr a 22)))
             (maj (logxor (logand a b) (logand a c) (logand b c)))
             (t2 (query-u32 (+ s0 maj))))
        (setf hh g
              g f
              f e
              e (query-u32 (+ d t1))
              d c
              c b
              b a
              a (query-u32 (+ t1 t2)))))
    (setf (aref h 0) (query-u32 (+ (aref h 0) a))
          (aref h 1) (query-u32 (+ (aref h 1) b))
          (aref h 2) (query-u32 (+ (aref h 2) c))
          (aref h 3) (query-u32 (+ (aref h 3) d))
          (aref h 4) (query-u32 (+ (aref h 4) e))
          (aref h 5) (query-u32 (+ (aref h 5) f))
          (aref h 6) (query-u32 (+ (aref h 6) g))
          (aref h 7) (query-u32 (+ (aref h 7) hh)))
    h))

(defun query-sha256-octets-hex (octets)
  "The sixty four character lower case hexadecimal SHA-256 digest of OCTETS."
  (let ((h (copy-seq *query-sha256-initial*))
        (padded (query-sha256-pad octets)))
    (loop for offset from 0 below (length padded) by 64
          do (query-sha256-compress h (query-sha256-extend (query-sha256-block-words padded offset))))
    (with-output-to-string (out)
      (dotimes (i 8)
        ;; ~X is upper case on some hosts, so the hex digits are lowered explicitly
        (write-string (string-downcase (format nil "~8,'0X" (query-u32 (aref h i)))) out)))))

(defun query-sha256-hex (text)
  "The SHA-256 digest of TEXT, read as UTF-8, as 64 lower case hexadecimal characters.
The empty string digests to
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 and \"abc\" digests to
ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad, the FIPS 180-4 vectors."
  (query-sha256-octets-hex (query-utf8-octets (if (stringp text) text (format nil "~A" text)))))

;;; -------------------------------------------------------------------------------------
;;; AST metadata extraction
;;; -------------------------------------------------------------------------------------

;;; A module is either a surface program, whose top level forms include (module name ...),
;;; or a Core IR unit, whose top level form is (ir-module name ...). Both kinds carry the
;;; same metadata record, so a caller never needs to know which surface it queried.

(defun query-node-head (node)
  "The symbol name of the head of the list NODE, or NIL when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun query-member (node name)
  "The first child of NODE whose head symbol is NAME, or NIL when there is none."
  (find-if (lambda (child) (equal name (query-node-head child)))
           (node-children node)))

(defun query-node-string (node)
  "The printed text of NODE, which is the empty string when NODE is NIL."
  (if node (print-node node) ""))

(defun query-param-strings (param-nodes)
  "The parameter spellings of PARAM-NODES, one string per parameter node.
Each parameter is written as its name and its type separated by one space, so both the
surface (x i32) pair and the Core IR pair produce the same string."
  (let ((result '()))
    (dolist (param param-nodes)
      (push (if (node-list-p param)
                (format nil "~{~A~^ ~}" (mapcar #'print-node (node-children param)))
                (query-node-string param))
            result))
    (nreverse result)))

(defun query-effect-strings (effect-nodes)
  "The effect names declared by EFFECT-NODES, in declaration order."
  (let ((result '()))
    (dolist (effect effect-nodes)
      (let ((text (query-node-string effect)))
        (unless (string= text "")
          (push text result))))
    (nreverse result)))

(defun query-surface-function-effects (node)
  "The effect names declared by the ! clause of one surface (def-fn ...) NODE, in
declaration order, or nil when the function declares none."
  (let ((remaining (cddr (node-children node))))
    (loop while remaining
          do (let ((item (first remaining)))
               (if (equal "!" (node-symbol-name item))
                   (return (and (second remaining)
                                (query-effect-strings
                                 (node-children (second remaining)))))
                   (setf remaining (cdr remaining))))
          finally (return nil))))

(defparameter *query-non-call-heads*
  '("let" "if" "return" "block" "loop" "br" "br_if" "set" "unreachable" "nop"
    "unsafe")
  "Control flow forms whose head is a keyword of the surface, not a callee. The unsafe
   block of issue #181 is a keyword too, so it never becomes an edge of the call graph.")

(defun query-walk-calls (node acc)
  "Collect the head symbol names of every call form inside NODE into ACC and return the
resulting list. A let binding form (name type value) contributes only its value forms,
so a binding name is never reported as a callee."
  (if (node-list-p node)
      (let* ((children (node-children node))
             (head (query-node-head node)))
        (cond
          ((and head (string= head "let"))
           (let ((bindings (second children)))
             (when (node-list-p bindings)
               (dolist (binding (node-children bindings))
                 (when (node-list-p binding)
                   (dolist (part (cddr (node-children binding)))
                     (setf acc (query-walk-calls part acc)))))))
           (dolist (form (cddr children))
             (setf acc (query-walk-calls form acc)))
           acc)
          (t
           (when (and head
                      (not (member head *query-non-call-heads* :test #'string=)))
             (pushnew head acc :test #'string=))
           (dolist (child children)
             (when (node-list-p child)
               (setf acc (query-walk-calls child acc))))
           acc)))
      acc))

(defun query-call-names (nodes)
  "The deduplicated callee symbol names referenced by any form in NODES, sorted ascending."
  (let ((acc '()))
    (dolist (node nodes)
      (setf acc (query-walk-calls node acc)))
    (sort acc #'string<)))

;;; -------------------------------------------------------------------------------------
;;; Function records
;;; -------------------------------------------------------------------------------------

(defun query-function-record (name sha256 params ret effects calls)
  "The value tree node for one function metadata record."
  (json-object (cons "name" (or name ""))
               (cons "sha256" sha256)
               (cons "params" (cons :array params))
               (cons "ret" (or ret ""))
               (cons "effects" (cons :array effects))
               (cons "calls" (cons :array calls))))

(defun query-surface-function-record (node)
  "The metadata record of one surface (def-fn ...) NODE.
The signature of a def-fn is (def-fn name (params) -> ret ! (effects) body...)."
  (let ((params nil)
        (params-seen nil)
        (ret "")
        (effects '())
        (body '())
        (remaining (cddr (node-children node))))
    (loop while remaining
          do (let ((item (first remaining)))
               (cond
                 ((equal (node-symbol-name item) "->")
                  (setf ret (query-node-string (second remaining)))
                  (setf remaining (cddr remaining)))
                 ((equal (node-symbol-name item) "!")
                  (setf effects (query-effect-strings (node-children (second remaining))))
                  (setf remaining (cddr remaining)))
                 ((and (node-list-p item) (not params-seen))
                  (setf params (query-param-strings (node-children item)))
                  (setf params-seen t)
                  (setf remaining (cdr remaining)))
                 (t
                  (push item body)
                  (setf remaining (cdr remaining))))))
    (let ((name (node-symbol-name (second (node-children node)))))
      (query-function-record name
                             (query-sha256-hex (print-node node))
                             params
                             ret
                             effects
                             (query-call-names (nreverse body))))))

(defun query-ir-function-record (node)
  "The metadata record of one Core IR (ir-fn ...) NODE."
  (let* ((name (node-symbol-name (second (node-children node))))
         (params-node (query-member node "params"))
         (ret-node (query-member node "ret"))
         (effects-node (query-member node "effects"))
         (body-node (query-member node "body")))
    (query-function-record name
                           (query-sha256-hex (print-node node))
                           (query-param-strings (rest (node-children params-node)))
                           (if ret-node
                               (query-node-string (second (node-children ret-node)))
                               "")
                           (query-effect-strings (rest (node-children effects-node)))
                           (query-call-names (node-children body-node)))))

;;; -------------------------------------------------------------------------------------
;;; Module records
;;; -------------------------------------------------------------------------------------

(defun query-name-strings (nodes)
  "The name spellings of NODES. A list item contributes its own members, so the Core IR
shape (exports (add)) and the surface shape (exports add) both yield one name."
  (let ((result '()))
    (dolist (item nodes)
      (if (node-list-p item)
          (dolist (inner (node-children item))
            (let ((text (query-node-string inner)))
              (unless (string= text "")
                (push text result))))
          (let ((text (query-node-string item)))
            (unless (string= text "")
              (push text result)))))
    (nreverse result)))

(defun query-export-strings (module-node)
  "The exported names declared by the (exports ...) member of MODULE-NODE."
  (let ((exports-node (query-member module-node "exports")))
    (if exports-node
        (query-name-strings (rest (node-children exports-node)))
        '())))

;;; -------------------------------------------------------------------------------------
;;; The unsafe surface of a module (issue #181)
;;; -------------------------------------------------------------------------------------
;;; docs/CAPABILITIES.md section 8.5 adds exactly one member to the metadata record, named
;;; unsafe, and moves nothing else. The member holds every surface (unsafe ...) block of
;;; the module and every function whose declared effect set names the unsafe capability, in
;;; source order, so two runs over the same source produce the same bytes. The member is
;;; omitted when the module holds neither, so a program that uses no unsafe operation
;;; queries byte for byte as it did before the extension landed. The hook only reports: it
;;; rewrites nothing and emits no diagnostic.

(defparameter *query-unsafe-kind-table*
  '(("unsafe-cast" . "raw-pointer-cast")
    ("unchecked-get" . "unchecked-index")
    ("unchecked-set" . "unchecked-index")
    ("ptr-add-unchecked" . "unchecked-pointer-arithmetic")
    ("ptr-sub-unchecked" . "unchecked-pointer-arithmetic"))
  "The surface spellings of the operation kinds of docs/CAPABILITIES.md section 8.2 that
this stage gives a spelling, and the operation kind each one reports. The spellings are
the ones the surface lowerer of src/lower/lower.lisp gates with DRG-E3004.")

(defparameter *query-unsafe-kind-order*
  '("raw-pointer-cast" "unchecked-index" "unchecked-pointer-arithmetic" "bit-pun"
    "inline-intrinsic")
  "The canonical order of the operation kinds of docs/CAPABILITIES.md section 8.5.")

(defun query-unsafe-kinds-in (node acc)
  "Collect the operation kinds of *query-unsafe-kind-table* inside NODE into ACC."
  (if (node-list-p node)
      (let* ((head (query-node-head node))
             (kind (and head
                        (cdr (assoc head *query-unsafe-kind-table* :test #'string=))))
             (found (if (and kind (not (member kind acc :test #'string=)))
                        (cons kind acc)
                        acc)))
        (dolist (child (node-children node) found)
          (when (node-list-p child)
            (setf found (query-unsafe-kinds-in child found)))))
      acc))

(defun query-unsafe-operation-kinds (node)
  "The operation kinds of docs/CAPABILITIES.md section 8.2 that the unsafe block NODE
holds, in the canonical order raw-pointer-cast, unchecked-index,
unchecked-pointer-arithmetic, bit-pun, inline-intrinsic,
each listed once. The scan reads the surface forms of the block at any depth, so a nested
block and a nested closure report the kinds they hold, and the list is ordered by the
canonical kind order, never by the order the forms appear in."
  (let ((found (query-unsafe-kinds-in node '())))
    (remove-if-not (lambda (kind) (member kind found :test #'string=))
                   *query-unsafe-kind-order*)))

(defun query-unsafe-block-record (function-name node)
  "The value tree node of one surface (unsafe ...) form NODE inside FUNCTION-NAME."
  (json-object (cons "function" (or function-name ""))
               (cons "span" (span-node (ast-node-span node)))
               (cons "kinds" (cons :array (query-unsafe-operation-kinds node)))))

(defun query-unsafe-block-nodes (node acc)
  "Collect every (unsafe ...) form inside NODE into ACC, deepest first.
A nested block is reported as well, because every (unsafe ...) form of the module has its
own entry. A form whose head is the symbol unsafe and that holds no other child is the
effect set of a closure type, not a block, so it is skipped."
  (if (node-list-p node)
      (let* ((children (node-children node))
             (head (query-node-head node))
             (collected (if (and head (string= head "unsafe") (rest children))
                            (cons node acc)
                            acc)))
        (dolist (child children collected)
          (when (node-list-p child)
            (setf collected (query-unsafe-block-nodes child collected)))))
      acc))

(defun query-unsafe-block-records (module-node)
  "The block records of every surface (unsafe ...) form inside a def-fn of MODULE-NODE,
ordered by source span."
  (let ((records '()))
    (dolist (child (node-children module-node))
      (when (equal "def-fn" (query-node-head child))
        (let ((name (node-symbol-name (second (node-children child)))))
          (dolist (node (nreverse (query-unsafe-block-nodes child nil)))
            (push (query-unsafe-block-record name node) records)))))
    (nreverse records)))

(defun query-unsafe-function-record (name effects)
  "The value tree node of one function whose declared effect set names unsafe.
The effects are rendered in the canonical rank order of docs/CAPABILITIES.md section 1, so
unsafe is last."
  (json-object (cons "name" (or name ""))
               (cons "effects" (cons :array
                                     (ir-fn-type-canonical-effects effects)))))

(defun query-unsafe-node (blocks functions)
  "The value tree node of the unsafe member, or nil when BLOCKS and FUNCTIONS are empty."
  (when (or blocks functions)
    (json-object (cons "blocks" (cons :array blocks))
                 (cons "functions" (cons :array functions)))))

(defun query-surface-unsafe-member (module-node)
  "The unsafe member pair of the surface module MODULE-NODE, or nil."
  (let ((functions '()))
    (dolist (child (node-children module-node))
      (when (equal "def-fn" (query-node-head child))
        (let ((effects (query-surface-function-effects child)))
          (when (member "unsafe" effects :test #'string=)
            (push (query-unsafe-function-record
                   (node-symbol-name (second (node-children child)))
                   effects)
                  functions)))))
    (let ((node (query-unsafe-node (query-unsafe-block-records module-node)
                                   (nreverse functions))))
      (when node (cons "unsafe" node)))))

(defun query-ir-unsafe-member (module-node fns)
  "The unsafe member pair of the Core IR module MODULE-NODE, or nil.
A Core IR module spells no (unsafe ...) block, so the member reports its functions only."
  (let ((functions '()))
    (dolist (fn fns)
      (let ((effects-node (query-member fn "effects")))
        (when (and effects-node
                   (member "unsafe"
                           (query-effect-strings (rest (node-children effects-node)))
                           :test #'string=))
          (push (query-unsafe-function-record
                 (node-symbol-name (second (node-children fn)))
                 (query-effect-strings (rest (node-children effects-node))))
                functions))))
    (let ((node (query-unsafe-node '() (nreverse functions))))
      (when node (cons "unsafe" node)))))

(defun query-surface-module-record (module-node nodes)
  "The metadata record of the surface module form MODULE-NODE inside NODES."
  (let* ((fns (remove-if-not (lambda (child)
                               (equal "def-fn" (query-node-head child)))
                             (node-children module-node)))
         (unsafe (query-surface-unsafe-member module-node)))
    (apply #'json-object
           (append
            (list (cons "module" (or (node-symbol-name (second (node-children module-node))) ""))
                  (cons "kind" (json-bare "surface"))
                  (cons "module_sha256" (query-sha256-hex (print-program nodes)))
                  (cons "exports" (cons :array (query-export-strings module-node)))
                  (cons "functions"
                        (cons :array (mapcar #'query-surface-function-record fns))))
            (if unsafe (list unsafe) '())))))

(defun query-ir-module-record (module-node nodes)
  "The metadata record of the Core IR module form MODULE-NODE inside NODES."
  (let* ((fns-node (query-member module-node "fns"))
         (fns (remove-if-not (lambda (child)
                               (equal "ir-fn" (query-node-head child)))
                             (node-children fns-node)))
         (unsafe (query-ir-unsafe-member module-node fns)))
    (apply #'json-object
           (append
            (list (cons "module" (or (node-symbol-name (second (node-children module-node))) ""))
                  (cons "kind" (json-bare "core-ir"))
                  (cons "module_sha256" (query-sha256-hex (print-program nodes)))
                  (cons "exports" (cons :array (query-export-strings module-node)))
                  (cons "functions"
                        (cons :array (mapcar #'query-ir-function-record fns))))
            (if unsafe (list unsafe) '())))))

(defun query-no-module-diagnostic (file)
  "The diagnostic reported when a source unit holds neither a module nor an ir-module."
  (make-diagnostic
   :severity :error
   :code "DRG-E4003"
   :stage "query"
   :span (make-span (or file "<input>") 0 0 1 1 1 1)
   :expected "a top level (module ...) or (ir-module ...) form"
   :found "no module form"
   :message "The query command expects one module or ir-module per source unit."
   :repair-hint "add a top level (module name ...) or (ir-module name ...) form"))

(defun query-module-record (nodes file)
  "The metadata record value tree of the read NODES, or NIL when NODES has no module.
Returns (values record diagnostics)."
  (let ((surface (find-if (lambda (node) (equal "module" (query-node-head node))) nodes))
        (ir (find-if (lambda (node) (equal "ir-module" (query-node-head node))) nodes)))
    (cond
      (surface (values (query-surface-module-record surface nodes) nil))
      (ir (values (query-ir-module-record ir nodes) nil))
      (t (values nil (list (query-no-module-diagnostic file)))))))

;;; -------------------------------------------------------------------------------------
;;; Serialization
;;; -------------------------------------------------------------------------------------

(defun query-format-json (record)
  "The canonical JSON encoding of the metadata RECORD, with one trailing newline."
  (with-output-to-string (out)
    (write-json-value record 0 out)
    (terpri out)))

(defun query-sexp-key (key)
  "The S-expression spelling of the JSON member KEY: underscores become hyphens so the
output matches the hyphenated style of every other Drogen S-expression document."
  (with-output-to-string (out)
    (loop for ch across key
          do (write-char (if (char= ch #\_) #\- ch) out))))

(defun query-write-sexp-value (value indent stream)
  "Write VALUE as a canonical S-expression at INDENT nesting levels, two spaces each."
  (cond
    ((eq value :null) (write-string "nil" stream))
    ((stringp value) (write-string (json-quoted value) stream))
    ((integerp value) (format stream "~D" value))
    ((and (consp value) (eq (car value) :bare)) (write-string (cdr value) stream))
    ((and (consp value) (eq (car value) :array))
     (let ((items (cdr value)))
       (cond
         ((null items) (write-string "()" stream))
         ((some (lambda (item) (and (consp item) (eq (car item) :object))) items)
          (write-char #\( stream)
          (dolist (item items)
            (terpri stream)
            (write-spaces stream (* 2 (1+ indent)))
            (query-write-sexp-value item (1+ indent) stream))
          (write-char #\) stream))
         (t
          (write-char #\( stream)
          (loop for item in items
                for firstp = t then nil
                do (unless firstp (write-char #\Space stream))
                   (query-write-sexp-value item indent stream))
          (write-char #\) stream)))))
    ((and (consp value) (eq (car value) :object))
     (let ((pairs (cdr value)))
       (if (null pairs)
           (write-string "()" stream)
           (progn
             (write-char #\( stream)
             (loop for pair in pairs
                   for firstp = t then nil
                   do (unless firstp
                        (terpri stream)
                        (write-spaces stream (* 2 (1+ indent))))
                      (write-string (query-sexp-key (car pair)) stream)
                      (write-char #\Space stream)
                      (query-write-sexp-value (cdr pair) (1+ indent) stream))
             (write-char #\) stream)))))
    (t (write-string (json-quoted (format nil "~A" value)) stream))))

(defun query-format-sexp (record)
  "The canonical S-expression encoding of the metadata RECORD, with one trailing newline.
Member names use hyphens, strings use the shared JSON escapes, and the result is readable
by the Drogen reader without any reader extension."
  (with-output-to-string (out)
    (write-string "(query" out)
    (dolist (pair (cdr record))
      (terpri out)
      (write-spaces out 2)
      (write-string (query-sexp-key (car pair)) out)
      (write-char #\Space out)
      (query-write-sexp-value (cdr pair) 1 out))
    (write-char #\) out)
    (terpri out)))

;;; -------------------------------------------------------------------------------------
;;; Public entry point
;;; -------------------------------------------------------------------------------------

(defun query-encode (record encoding)
  "Encode RECORD in ENCODING, which is either json or sexp."
  (if (equal (string-downcase (format nil "~A" encoding)) "sexp")
      (query-format-sexp record)
      (query-format-json record)))

(defun query-source (source &key (file "<input>") (format "json"))
  "The content addressed metadata record of the Drogen SOURCE text.
Returns (values text diagnostics). TEXT is the record encoded in FORMAT, either the JSON
or the S-expression encoding, and DIAGNOSTICS is NIL when the source was accepted. When
the reader rejects SOURCE, or SOURCE holds no module, TEXT is NIL and DIAGNOSTICS holds
the structured diagnostics; this function never signals on malformed input."
  (multiple-value-bind (nodes diagnostics) (read-source source :file file)
    (if diagnostics
        (values nil diagnostics)
        (multiple-value-bind (record more) (query-module-record nodes file)
          (if more
              (values nil more)
              (values (query-encode record format) nil))))))
