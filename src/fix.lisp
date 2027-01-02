;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Machine actionable repair edits and the drogen fix engine (#79).
;;;
;;; A repair edit is the plist (:span <source-span> :replacement <string>) that
;;; docs/DIAGNOSTICS.md section 2.4 defines as an element of the edits member of a repair
;;; hint. apply-text-edits turns a source text and a list of these edits into the repaired
;;; text: it maps every span onto the character offsets of the text, sorts the edits in
;;; reverse offset order, rejects every overlapping pair, and only then applies them, so
;;; applying one edit never shifts the offsets of the ones that remain.
;;;
;;; fix-source is the pure engine of the drogen fix subcommand. It reads and checks the
;;; source, collects the edits of the diagnostics that carry a mechanical repair, applies
;;; them completely or not at all, and reports what remains. Nothing here writes a file;
;;; the driver owns the one write of a --apply invocation.
;;;
;;; The edits come from three places, in this order:
;;;
;;;   1. The concrete edits a structured repair hint already carries. The reader attaches
;;;      one to DRG-E1005 when one width suffix turns a bare literal into a valid one.
;;;   2. The effect clause edits computed from the DRG-E3004 context of a missing effect.
;;;      They are computed here, from the enclosing function form and the missing tag the
;;;      record names, so the checker stays untouched.
;;;   3. The canonical formatting rewrite, offered only when the unit reads and checks
;;;      clean and no other edit applies.

;;; -------------------------------------------------------------------------------------
;;; Edits and spans
;;; -------------------------------------------------------------------------------------

(defun fix-edit-p (value)
  "True when VALUE is a repair edit: a plist with a source span and a string replacement."
  (and (listp value)
       (source-span-p (getf value :span))
       (stringp (getf value :replacement))))

(defun fix-line-starts (text)
  "A vector of the character offset at which each line of TEXT begins.
   The first line starts at offset zero, and every newline starts one more line."
  (let ((starts (list 0)))
    (loop for index from 0 below (length text)
          when (char= (char text index) #\Newline)
            do (push (1+ index) starts))
    (coerce (nreverse starts) 'vector)))

(defun fix-position-offset (text starts line col)
  "The character offset in TEXT of the one based LINE and COL.
   A column past the end of its line is clamped to the end of that line, so a zero width
   span at a line terminator still resolves to a defined position."
  (let* ((count (length starts))
         (index (min (max (1- line) 0) (1- count)))
         (start (aref starts index))
         (end (if (< (1+ index) count) (1- (aref starts (1+ index))) (length text)))
         (offset (+ start (max (1- col) 0))))
    (min (max offset start) end)))

(defun fix-span-offsets (text starts span)
  "The (start end) character offsets of SPAN in TEXT, or NIL when SPAN does not resolve.
   START is always less than or equal to END, because an edit that ends before it begins
   cannot be applied and is rejected instead of reversed."
  (when (and (source-span-p span)
             (integerp (source-span-line-start span))
             (integerp (source-span-col-start span))
             (integerp (source-span-line-end span))
             (integerp (source-span-col-end span)))
    (let ((start (fix-position-offset text starts
                                      (source-span-line-start span)
                                      (source-span-col-start span)))
          (end (fix-position-offset text starts
                                    (source-span-line-end span)
                                    (source-span-col-end span))))
      (when (<= start end)
        (list start end)))))

(defun fix-resolved-edit (text starts edit)
  "The resolved form (start end edit) of EDIT in TEXT, or NIL when EDIT does not resolve."
  (let ((offsets (and (fix-edit-p edit) (fix-span-offsets text starts (getf edit :span)))))
    (when offsets
      (list (first offsets) (second offsets) edit))))

(defun fix-resolved-conflict-p (a b)
  "True when the resolved edits A and B may not be applied together.
   Two edits conflict when their half open character ranges intersect, and two zero width
   insertions at the same point conflict because their relative order is undefined. Two
   edits that merely touch, where one ends where the next begins, do not conflict."
  (let ((start-a (first a))
        (end-a (second a))
        (start-b (first b))
        (end-b (second b)))
    (cond
      ((and (= start-a end-a) (= start-b end-b)) (= start-a start-b))
      (t (and (< start-a end-b) (< start-b end-a))))))

(defun fix-resolved-conflicts-p (resolved)
  "True when any two of the resolved edits RESOLVED conflict."
  (loop for rest on resolved
        thereis (loop for other in (rest rest)
                      thereis (fix-resolved-conflict-p (first rest) other))))

(defun fix-sort-resolved (resolved)
  "RESOLVED sorted in reverse offset order: highest start first, then highest end first.
   Reverse offset order is the order the edits are applied in, so an edit applied early
   never shifts the offsets of the edits that are applied after it."
  (stable-sort (copy-list resolved)
               (lambda (a b)
                 (or (> (first a) (first b))
                     (and (= (first a) (first b))
                          (> (second a) (second b)))))))

(defun apply-text-edits (source-text edits)
  "Apply the repair EDITS to SOURCE-TEXT and return (values new-text applied-edits).
   Every span is converted to the character offsets of SOURCE-TEXT through its one based
   line and column coordinates, the edits are sorted in reverse offset order, and the
   result is assembled in that order. applied-edits are the edits that were applied, in
   application order, so the caller can report exactly what changed.
   Returns (values nil nil) when any two edits overlap, when two insertions share a point,
   or when an edit does not resolve in SOURCE-TEXT, so a repair is never partly applied
   and the input is never corrupted."
  (let* ((text (if (stringp source-text) source-text ""))
         (starts (fix-line-starts text))
         (resolved (mapcar (lambda (edit) (fix-resolved-edit text starts edit)) edits)))
    (cond
      ((some #'null resolved) (values nil nil))
      (t
       (let ((ordered (fix-sort-resolved resolved)))
         (if (fix-resolved-conflicts-p ordered)
             (values nil nil)
             (let ((result text))
               (dolist (entry ordered)
                 (let ((edit (third entry)))
                   (setf result (concatenate 'string
                                             (subseq result 0 (first entry))
                                             (getf edit :replacement)
                                             (subseq result (second entry))))))
               (values result (mapcar #'third ordered)))))))))

;;; -------------------------------------------------------------------------------------
;;; Candidate edits from structured repair hints
;;; -------------------------------------------------------------------------------------

(defun fix-hint-edits (diagnostics)
  "The concrete edits the structured repair hints of DIAGNOSTICS carry.
   A hint that is a plain string carries no edit and contributes nothing."
  (let ((edits '()))
    (dolist (diag diagnostics)
      (let ((hint (diagnostic-repair-hint diag)))
        (when (listp hint)
          (dolist (edit (getf hint :edits))
            (when (fix-edit-p edit) (push edit edits))))))
    (nreverse edits)))

(defun fix-dedupe-edits (edits)
  "EDITS without repetitions, keeping the first occurrence of each edit."
  (let ((result '()))
    (dolist (edit edits (nreverse result))
      (unless (member edit result :test #'equal)
        (push edit result)))))

;;; -------------------------------------------------------------------------------------
;;; Effect clause edits of DRG-E3004
;;; -------------------------------------------------------------------------------------

(defparameter *fix-effect-tag-order*
  '("alloc" "io" "ffi" "panic" "fs" "env" "unsafe" "net" "clock" "proc" "threads" "conc")
  "The non pure effect tags a missing effect repair inserts, in canonical order.
   A repair never inserts pure, because pure may not be combined with another tag. The
   order is the canonical order of *ir-fn-effect-order* without pure, so a repaired effect
   set never reorders or drops the tags it already declared, including the fs and env
   capabilities of docs/CAPABILITIES.md, the unsafe capability of issue #181 at rank 7,
   the net capability of issue #185 at rank 8, the clock and proc capabilities of issue
   #186 at ranks 9 and 10, the threads capability of issue #188 at rank 11, and the conc
   capability of issue #187 at rank 12.")

(defun fix-missing-effect-tag (diag)
  "The effect tag DIAG reports as missing and that a repair can insert, or NIL.
   Only the record of a function that uses an effect it did not declare matches: the
   expected detail holds exactly the one missing tag, the found detail holds the declared
   tags, and the tag is neither pure nor already declared. Every other DRG-E3004 record,
   such as an unknown tag, a duplicated tag, or a capability mismatch, has no mechanical
   repair and is left alone."
  (when (and (stringp (diagnostic-code diag))
             (string= (diagnostic-code diag) "DRG-E3004"))
    (let ((expected (diagnostic-expected diag))
          (found (diagnostic-found diag)))
      (when (and (consp expected)
                 (null (rest expected))
                 (stringp (first expected))
                 (member (first expected) *fix-effect-tag-order* :test #'string=)
                 (listp found)
                 (every #'stringp found)
                 (not (member (first expected) found :test #'string=)))
        (first expected)))))

(defun fix-function-form-p (node)
  "True when NODE is a surface def-fn or a Core IR ir-fn form."
  (and (node-list-p node)
       (member (node-symbol-name (first (node-children node)))
               '("def-fn" "ir-fn")
               :test #'string=)))

(defun fix-covering-node (node start end)
  "The innermost function form of NODE that covers the byte range [START, END).
   Returns NIL when NODE does not cover the range, so a diagnostic whose span lies
   outside every function form, such as an exports record, gets no effect clause edit."
  (when (node-list-p node)
    (let ((span (ast-node-span node)))
      (when (and span
                 (<= (source-span-byte-start span) start)
                 (<= end (source-span-byte-end span)))
        (if (fix-function-form-p node)
            node
            (some (lambda (child) (fix-covering-node child start end))
                  (node-children node)))))))

(defun fix-effect-clause-node (fn)
  "The effect set node of the function form FN and whether it is the surface ! clause.
   The surface clause is the list that follows the ! marker of a def-fn signature, and
   the Core IR clause is the (effects ...) member. Returns (values nil nil) when FN
   carries no recognizable effect set."
  (let* ((kids (node-children fn))
         (head (and kids (node-symbol-name (first kids)))))
    (cond
      ((and (stringp head) (string= head "ir-fn"))
       (values (find-if (lambda (child)
                          (and (node-list-p child)
                               (equal (node-symbol-name (first (node-children child)))
                                      "effects")))
                        kids)
               nil))
      ((and (stringp head) (string= head "def-fn"))
       (values (loop for rest on kids
                     when (and (node-symbol-name (first rest))
                               (string= (node-symbol-name (first rest)) "!")
                               (consp (cdr rest))
                               (node-list-p (second rest)))
                       do (return (second rest)))
               t))
      (t (values nil nil)))))

(defun fix-point-span-after (span)
  "The zero width span at the end of SPAN."
  (make-span (source-span-file span)
             (source-span-byte-end span)
             (source-span-byte-end span)
             (source-span-line-end span)
             (source-span-col-end span)
             (source-span-line-end span)
             (source-span-col-end span)))

(defun fix-span-after-open-paren (span)
  "The zero width span immediately after the opening parenthesis of SPAN."
  (make-span (source-span-file span)
             (1+ (source-span-byte-start span))
             (1+ (source-span-byte-start span))
             (source-span-line-start span)
             (1+ (source-span-col-start span))
             (source-span-line-start span)
             (1+ (source-span-col-start span))))

(defun fix-join-effect-tags (tags)
  "TAGS as one space separated text, in the canonical effect tag order."
  (let ((ordered (loop for tag in *fix-effect-tag-order*
                       when (member tag tags :test #'string=)
                         collect tag)))
    (format nil "~{~A~^ ~}" ordered)))

(defun fix-effect-clause-edit (clause surface-p tags)
  "One edit that adds the missing effect TAGS to the effect set node CLAUSE, or NIL.
   SURFACE-P is true when CLAUSE is the surface ! (...) list, whose children are the tag
   nodes, and NIL when it is the Core IR (effects ...) member, whose first child is the
   effects symbol. A clause that declares pure is repaired by replacing its pure tag with
   the missing tags, because pure may not be combined with another tag; any other clause
   receives the missing tags after its last declared tag."
  (let* ((kids (node-children clause))
         (declared (if surface-p kids (rest kids)))
         (names (remove nil (mapcar #'node-symbol-name declared))))
    (cond
      ((null tags) nil)
      ((equal names '("pure"))
       (list :span (ast-node-span (first declared))
             :replacement (fix-join-effect-tags tags)))
      ((null declared)
       (let ((text (fix-join-effect-tags tags)))
         (if surface-p
             (list :span (fix-span-after-open-paren (ast-node-span clause))
                   :replacement text)
             (list :span (fix-point-span-after (ast-node-span (first kids)))
                   :replacement (concatenate 'string " " text)))))
      (t
       (list :span (fix-point-span-after (ast-node-span (car (last declared))))
             :replacement (concatenate 'string " " (fix-join-effect-tags tags)))))))

(defun fix-effect-clause-kind (clause surface-p)
  "The repair hint kind of one effect clause edit: replace when the clause declares only
   the pure tag, which is replaced, and insert otherwise."
  (let* ((kids (node-children clause))
         (declared (if surface-p kids (rest kids))))
    (if (equal (remove nil (mapcar #'node-symbol-name declared)) '("pure"))
        "replace"
        "insert")))

(defun fix-effect-groups (nodes diagnostics)
  "The effect set repairs computed from the DRG-E3004 records of DIAGNOSTICS.
   Every record that names exactly one missing effect tag contributes that tag to the
   effect set of the innermost function form covering its span. The tags of one effect
   set are merged into a single edit, so a function that misses two effects receives one
   edit that adds both, and the edits of one run never overlap. Each group is a plist
   with the clause node, whether it is the surface clause, the missing tags, the records
   that named them, and the merged edit."
  (let ((groups '()))
    (dolist (diag diagnostics)
      (let ((tag (fix-missing-effect-tag diag))
            (span (diagnostic-span diag)))
        (when (and tag (source-span-p span))
          (let* ((start (source-span-byte-start span))
                 (end (source-span-byte-end span))
                 (fn (some (lambda (node) (fix-covering-node node start end)) nodes)))
            (when fn
              (multiple-value-bind (clause surface-p) (fix-effect-clause-node fn)
                (when clause
                  (let* ((key (source-span-byte-start (ast-node-span clause)))
                         (entry (assoc key groups)))
                    (if entry
                        (progn
                          (pushnew tag (fourth entry) :test #'string=)
                          (push diag (fifth entry)))
                        (push (list key clause surface-p (list tag) (list diag))
                              groups))))))))))
    (let ((result '()))
      (dolist (group (nreverse groups))
        (push (list :clause (second group)
                    :surface-p (third group)
                    :tags (fourth group)
                    :diagnostics (reverse (fifth group))
                    :edit (fix-effect-clause-edit (second group)
                                                  (third group)
                                                  (fourth group)))
              result))
      (nreverse result))))

(defun fix-effect-edits (nodes diagnostics)
  "The merged effect clause edits of the DRG-E3004 records of DIAGNOSTICS."
  (remove nil
          (mapcar (lambda (group) (getf group :edit))
                  (fix-effect-groups nodes diagnostics))))

(defun fix-annotate-diagnostics (nodes diagnostics)
  "DIAGNOSTICS with the concrete repair edits of the engine in their repair hints.
   A record whose hint is already a structured hint with edits is kept as it is. A record
   whose effect set the engine can repair receives a structured hint that carries the one
   edit of its effect set and the summary text of its original hint. Every other record,
   including one with no safe repair, is kept unchanged."
  (let ((groups (fix-effect-groups nodes diagnostics)))
    (mapcar (lambda (diag)
              (let ((hint (diagnostic-repair-hint diag)))
                (if (and (listp hint) (getf hint :edits))
                    diag
                    (let ((group (find-if (lambda (candidate)
                                            (member diag (getf candidate :diagnostics)))
                                          groups)))
                      (if (null group)
                          diag
                          (let ((edit (getf group :edit)))
                            (if (null edit)
                                diag
                                (make-diagnostic
                                 :severity (diagnostic-severity diag)
                                 :code (diagnostic-code diag)
                                 :stage (diagnostic-stage diag)
                                 :span (diagnostic-span diag)
                                 :expected (diagnostic-expected diag)
                                 :found (diagnostic-found diag)
                                 :message (diagnostic-message diag)
                                 :repair-hint
                                 (list :kind (fix-effect-clause-kind
                                              (getf group :clause)
                                              (getf group :surface-p))
                                       :summary (if (stringp hint) hint "")
                                       :edits (list edit))))))))))
            diagnostics)))

;;; -------------------------------------------------------------------------------------
;;; Canonical formatting edit
;;; -------------------------------------------------------------------------------------

(defun fix-utf8-length (text)
  "The number of UTF-8 bytes the string TEXT encodes to."
  (loop for ch across text sum (utf8-byte-count ch)))

(defun fix-end-position (text)
  "The one based (values line col) of the position just past the last character of TEXT."
  (let ((line 1)
        (col 1))
    (loop for ch across text
          do (if (char= ch #\Newline)
                 (progn (incf line) (setf col 1))
                 (incf col)))
    (values line col)))

(defun fix-whole-file-span (text file)
  "The span that covers the whole of TEXT."
  (multiple-value-bind (line col) (fix-end-position text)
    (make-span file 0 (fix-utf8-length text) 1 1 line col)))

(defun fix-candidate-edits (text file nodes diagnostics)
  "The safe repair edits proposed for the annotated DIAGNOSTICS, in a deterministic order.
   Every concrete edit the structured repair hints carry is collected, without
   repetitions. When the reader accepted the unit, no diagnostic of any stage was
   recorded, and the canonical printing of NODES differs from TEXT, the single edit that
   replaces the unit with its canonical form is offered instead. The canonical printing
   drops comments, exactly as drogen format does, so the rewrite is offered only for a
   unit that is already clean."
  (let ((edits (fix-dedupe-edits (fix-hint-edits diagnostics))))
    (cond
      (edits edits)
      (diagnostics '())
      (t
       (let ((canonical (print-program nodes)))
         (if (string= canonical text)
             '()
             (list (list :span (fix-whole-file-span text file)
                         :replacement canonical))))))))

;;; -------------------------------------------------------------------------------------
;;; Reading and checking one source text
;;; -------------------------------------------------------------------------------------

(defun fix-surface-program-p (nodes)
  "True when NODES holds a surface Drogen program rather than a Core IR module.
   The rule is the one the driver uses: a top level module or def-macro form makes the
   unit a surface program."
  (not (null (some (lambda (node)
                     (and (node-list-p node)
                          (member (node-symbol-name (first (node-children node)))
                                  '("module" "def-macro")
                                  :test #'string=)))
                   nodes))))

(defun fix-form-count-diagnostic (stage forms)
  "The diagnostic reported when a source unit holds FORMS top level forms."
  (make-diagnostic
   :severity :error
   :code "DRG-E4001"
   :stage stage
   :expected "exactly one ir-module form"
   :found (format nil "~D top level forms" forms)
   :message "The command expects exactly one ir-module per source unit."
   :repair-hint "write exactly one ir-module in the source text"))

(defun fix-surface-module-imports (nodes)
  "The (imports ...) entries of the surface module form of NODES, or nil.
   A module with one or more import entries is loaded and linked by the multi-module
   loader of issue #69, exactly as the driver does, so the repair engine sees the same
   diagnostics as drogen check."
  (let ((module (find-if (lambda (node)
                           (and (node-list-p node)
                                (equal "module"
                                       (node-symbol-name (first (node-children node))))))
                         nodes)))
    (when module
      (let ((imports (find-if (lambda (child)
                                (and (node-list-p child)
                                     (equal "imports"
                                            (node-symbol-name
                                             (first (node-children child))))))
                              (cddr (node-children module)))))
        (when imports (rest (node-children imports)))))))

(defun fix-analyze (text file)
  "Read and check TEXT and return (values nodes diagnostics).
   The diagnostics are the reader records when reading failed, the lowering records of a
   surface program that did not lower, and the checker records of a Core IR unit
   otherwise. A surface module with a non-empty (imports ...) member is loaded and linked
   by the multi-module loader of issue #69, the same path the driver takes. NODES are the
   top level AST forms the reader produced, which the effect clause repairs need to find
   the function a diagnostic belongs to."
  (multiple-value-bind (nodes read-diagnostics) (read-source text :file file)
    (cond
      (read-diagnostics (values nodes read-diagnostics))
      ((fix-surface-program-p nodes)
       (if (fix-surface-module-imports nodes)
           (multiple-value-bind (ir linked-diagnostics) (load-linked-program file)
             (if linked-diagnostics
                 (values nodes linked-diagnostics)
                 (values nodes (nth-value 1 (check-ir-module ir)))))
           (multiple-value-bind (ir lower-diagnostics) (lower-module nodes)
             (if lower-diagnostics
                 (values nodes lower-diagnostics)
                 (values nodes (nth-value 1 (check-ir-module ir)))))))
      ((/= (length nodes) 1)
       (values nodes (list (fix-form-count-diagnostic "fix" (length nodes)))))
      (t (values nodes (nth-value 1 (check-ir-module (first nodes))))))))

(defun fix-diagnostics (source-text &key (file "<input>"))
  "The diagnostics of SOURCE-TEXT after reading and checking it, in stage order.
   Every record the engine can repair carries its concrete edits in a structured repair
   hint, so a machine consumer can apply them without parsing prose."
  (let* ((text (if (stringp source-text) source-text (princ-to-string source-text))))
    (multiple-value-bind (nodes diagnostics) (fix-analyze text file)
      (fix-annotate-diagnostics nodes diagnostics))))

;;; -------------------------------------------------------------------------------------
;;; Public entry point
;;; -------------------------------------------------------------------------------------

(defun fix-source (source-text &key (file "<input>"))
  "Repair SOURCE-TEXT and return the repaired text and the outcome of the repair.
   Returns five values: the fixed text, the applied edits in application order, the
   diagnostics that remain when the fixed text is read and checked again, and a boolean
   that is true when the text changed. When any two candidate edits conflict the input
   text is returned unchanged with no applied edit, so a repair is either applied
   completely or not at all and the source is never corrupted. The function is pure: it
   reads no file and writes no file."
  (let* ((text (if (stringp source-text) source-text (princ-to-string source-text))))
    (multiple-value-bind (nodes raw-diagnostics) (fix-analyze text file)
      (let* ((diagnostics (fix-annotate-diagnostics nodes raw-diagnostics))
             (candidates (fix-candidate-edits text file nodes diagnostics)))
        (multiple-value-bind (fixed applied) (apply-text-edits text candidates)
          (if (null fixed)
              (values text '() diagnostics nil)
              (let ((remaining (if (string= fixed text)
                                   diagnostics
                                   (fix-diagnostics fixed :file file))))
                (values fixed applied remaining (not (string= fixed text))))))))))
