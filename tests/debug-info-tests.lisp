;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for deterministic DWARF v5, COFF CodeView, and C99 #line debug info (#192).
;;;
;;; Covers:
;;;   1. Shared line-table construction and round-trip back to resolve-trap-location
;;;      (both DWARF v5 .debug_line and CodeView DEBUG_S_LINES).
;;;   2. Two-temp-dir byte-level determinism for DWARF v5, CodeView, PDB GUID, side JSON,
;;;      and C99 #line output.
;;;   3. Default build byte-equality, unchanged cache key when --debug is absent, cache
;;;      bypass when --debug is set, and wasm --debug no-op acceptance.
;;;   4. Strict path-policy scan across binary sections, JSON side file, and C99 #line.
;;;   5. --debug-level 2 type, struct member offset, and param/local/let span checks.
;;;   6. Non-monotonic line-table rejection and CLI usage error handling.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun dbg-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun dbg-test-read-text (path)
  (when (probe-file path)
    (uiop:read-file-string path)))

(defun dbg-test-read-bytes (path)
  (when (probe-file path)
    (with-open-file (stream path :direction :input :element-type '(unsigned-byte 8))
      (let* ((len (file-length stream))
             (buf (make-array len :element-type '(unsigned-byte 8))))
        (read-sequence buf stream)
        buf))))

(defun dbg-test-write-text (path text)
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun dbg-test-temp-dir (label)
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-debug-test-~A-~D-~D" label stamp attempt)
          for dir = (merge-pathnames (make-pathname :directory (list :relative name)) root)
          unless (probe-file dir)
            do (ensure-directories-exist dir)
               (return dir))))

(defun dbg-test-delete-dir (dir)
  (ignore-errors
    (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore)))

(defun dbg-test-example (name)
  (merge-pathnames (make-pathname :directory '(:relative "examples")
                                  :name name
                                  :type "drg")
                   (asdf:system-source-directory "drogen/tests")))

(defun dbg-test-line-directives (c-text)
  "Extract every #line directive line from C-TEXT."
  (let ((directives '())
        (start 0)
        (len (length c-text)))
    (loop for i from 0 below len
          when (char= (char c-text i) #\Newline)
            do (let ((line (subseq c-text start i)))
                 (when (and (>= (length line) 5)
                            (string= (subseq line 0 5) "#line"))
                   (push line directives)))
               (setf start (1+ i)))
    (nreverse directives)))

;;; -------------------------------------------------------------------------------------
;;; 1. Line-table round-trip back to resolve-trap-location
;;; -------------------------------------------------------------------------------------

(defun dbg-check-roundtrip ()
  (let* ((source-path (dbg-test-example "math_utils"))
         (source (dbg-test-read-text (namestring source-path)))
         (rel-file "examples/math_utils.drg")
         (dir (dbg-test-temp-dir "roundtrip"))
         (c-out (merge-pathnames "math.c" dir)))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "c"
                                      "--debug"
                                      "-o" (namestring c-out)))
             (declare (ignore out))
             (expect-equal "debug roundtrip: build code" 0 code)
             (expect-equal "debug roundtrip: build stderr" "" err))
           (let* ((c-text (dbg-test-read-text (namestring c-out)))
                  (sm (drogen:build-sourcemap source
                                              :file rel-file
                                              :target "c"
                                              :output-file "math.c"
                                              :text c-text))
                  (bundle (drogen:build-debug-bundle source sm :debug-level 0))
                  (line-table (drogen:debug-bundle-line-table bundle))
                  (dwarf-parsed (drogen:read-dwarf-sections
                                 (drogen:debug-bundle-dwarf bundle)))
                  (cv-parsed (drogen:read-codeview-sections
                              (drogen:debug-bundle-codeview bundle))))
             ;; DWARF header and metadata checks.
             (expect-equal "debug dwarf: version 5" 5 (getf dwarf-parsed :version))
             (expect-equal "debug dwarf: producer" "Drogen" (getf dwarf-parsed :producer))
             (expect-equal "debug dwarf: default comp-dir empty" "" (getf dwarf-parsed :comp-dir))
             (expect-equal "debug dwarf: cu name" rel-file (getf dwarf-parsed :name))
             ;; CodeView header and metadata checks.
             (expect-equal "debug codeview: signature C13" 4 (getf cv-parsed :signature))
             (expect-equal "debug codeview: type signature C13" 4 (getf cv-parsed :type-signature))
             (expect-equal "debug codeview: compiler" "Drogen" (getf cv-parsed :compiler))
             (expect-equal "debug codeview: objname" rel-file (getf cv-parsed :objname))
             (expect-equal "debug codeview: pdb age" 1 (getf cv-parsed :pdb-age))
             ;; Every shared line-table row matches DWARF and CodeView and resolves
             ;; identically via resolve-trap-location.
             (let ((dwarf-rows (getf dwarf-parsed :line-rows))
                   (cv-rows (getf cv-parsed :lines))
                   (expected-count (length line-table)))
               (expect-true "debug roundtrip: non-empty line table" (plusp expected-count))
               (expect-equal "debug dwarf: line row count" expected-count (length dwarf-rows))
               (expect-equal "debug codeview: line row count" expected-count (length cv-rows))
               (loop for row in line-table
                     for drow in dwarf-rows
                     for crow in cv-rows
                     for loc = (drogen:resolve-trap-location sm (drogen:debug-line-row-address row))
                     for dloc = (drogen:resolve-trap-location sm (getf drow :address))
                     for cloc = (drogen:resolve-trap-location sm (getf crow :address))
                     do (expect-equal "debug dwarf: line roundtrip fn"
                                      (getf loc :fn) (getf dloc :fn))
                        (expect-equal "debug dwarf: line roundtrip line"
                                      (getf loc :line) (getf dloc :line))
                        (expect-equal "debug dwarf: line roundtrip col"
                                      (getf loc :col) (getf dloc :col))
                        (expect-equal "debug dwarf: line matches col"
                                      (getf loc :col) (getf drow :col))
                        (expect-equal "debug codeview: line roundtrip fn"
                                      (getf loc :fn) (getf cloc :fn))
                        (expect-equal "debug codeview: line roundtrip line"
                                      (getf loc :line) (getf cloc :line))
                        (expect-equal "debug codeview: line roundtrip col"
                                      (getf loc :col) (getf cloc :col))
                        (expect-equal "debug codeview: line matches col"
                                      (getf loc :col) (getf crow :col-start))))
             ;; End-sequence bit is set on the final DWARF row.
             (expect-true "debug dwarf: last row end_sequence"
                          (getf (car (last (getf dwarf-parsed :line-rows))) :end-sequence))
             (expect-true "debug line table: last row end_sequence"
                          (drogen:debug-line-row-end-sequence-p (car (last line-table))))))
      (dbg-test-delete-dir dir))))

;;; -------------------------------------------------------------------------------------
;;; 2. Two-temp-dir determinism byte check (DWARF v5, CodeView, JSON, and C99 #line)
;;; -------------------------------------------------------------------------------------

(defun dbg-check-determinism ()
  (let* ((source-text (dbg-test-read-text (namestring (dbg-test-example "math_utils"))))
         (dir-a (dbg-test-temp-dir "det-a"))
         (dir-b (dbg-test-temp-dir "det-b"))
         (src-a (merge-pathnames "sample.drg" dir-a))
         (src-b (merge-pathnames "sample.drg" dir-b))
         (c-a (merge-pathnames "sample.c" dir-a))
         (c-b (merge-pathnames "sample.c" dir-b))
         (dbg-a (merge-pathnames "debug.json" dir-a))
         (dbg-b (merge-pathnames "debug.json" dir-b)))
    (unwind-protect
         (progn
           (dbg-test-write-text src-a source-text)
           (dbg-test-write-text src-b source-text)
           (multiple-value-bind (code-a out-a err-a)
               (dbg-test-invoke (list "build" (namestring src-a)
                                      "--target" "c"
                                      "--debug" "--debug-level" "2"
                                      "--emit-debug" (namestring dbg-a)
                                      "-o" (namestring c-a)))
             (declare (ignore out-a))
             (expect-equal "debug det: run A code" 0 code-a)
             (expect-equal "debug det: run A stderr" "" err-a))
           (multiple-value-bind (code-b out-b err-b)
               (dbg-test-invoke (list "build" (namestring src-b)
                                      "--target" "c"
                                      "--debug" "--debug-level" "2"
                                      "--emit-debug" (namestring dbg-b)
                                      "-o" (namestring c-b)))
             (declare (ignore out-b))
             (expect-equal "debug det: run B code" 0 code-b)
             (expect-equal "debug det: run B stderr" "" err-b))
           ;; C99 outputs and JSON side files are byte-identical across different temp dirs.
           (expect-true "debug det: C99 #line output byte-identical"
                        (equalp (dbg-test-read-bytes (namestring c-a))
                                (dbg-test-read-bytes (namestring c-b))))
           (expect-true "debug det: JSON side file byte-identical"
                        (equalp (dbg-test-read-bytes (namestring dbg-a))
                                (dbg-test-read-bytes (namestring dbg-b))))
           ;; Also assert binary section equality directly for DWARF v5 and CodeView.
           (let* ((sm-a (drogen:build-sourcemap source-text
                                                :file (namestring src-a)
                                                :target "c"
                                                :output-file (namestring c-a)
                                                :text (dbg-test-read-text (namestring c-a))))
                  (sm-b (drogen:build-sourcemap source-text
                                                :file (namestring src-b)
                                                :target "c"
                                                :output-file (namestring c-b)
                                                :text (dbg-test-read-text (namestring c-b))))
                  (ba (drogen:build-debug-bundle source-text sm-a :debug-level 2))
                  (bb (drogen:build-debug-bundle source-text sm-b :debug-level 2))
                  (da (drogen:debug-bundle-dwarf ba))
                  (db (drogen:debug-bundle-dwarf bb))
                  (ca (drogen:debug-bundle-codeview ba))
                  (cb (drogen:debug-bundle-codeview bb)))
             (expect-true "debug det: .debug_info identical"
                          (equalp (drogen:dwarf-sections-debug-info da)
                                  (drogen:dwarf-sections-debug-info db)))
             (expect-true "debug det: .debug_abbrev identical"
                          (equalp (drogen:dwarf-sections-debug-abbrev da)
                                  (drogen:dwarf-sections-debug-abbrev db)))
             (expect-true "debug det: .debug_line identical"
                          (equalp (drogen:dwarf-sections-debug-line da)
                                  (drogen:dwarf-sections-debug-line db)))
             (expect-true "debug det: .debug_str identical"
                          (equalp (drogen:dwarf-sections-debug-str da)
                                  (drogen:dwarf-sections-debug-str db)))
             (expect-true "debug det: .debug$S identical"
                          (equalp (drogen:codeview-sections-debug-s ca)
                                  (drogen:codeview-sections-debug-s cb)))
             (expect-true "debug det: .debug$T identical"
                          (equalp (drogen:codeview-sections-debug-t ca)
                                  (drogen:codeview-sections-debug-t cb)))
             (expect-equal "debug det: PDB GUID identical"
                           (drogen:codeview-sections-pdb-guid ca)
                           (drogen:codeview-sections-pdb-guid cb))
             (expect-equal "debug det: PDB age identical"
                           (drogen:codeview-sections-pdb-age ca)
                           (drogen:codeview-sections-pdb-age cb))))
      (dbg-test-delete-dir dir-a)
      (dbg-test-delete-dir dir-b))))

;;; -------------------------------------------------------------------------------------
;;; 3. Default build byte-equality, cache key stability, cache bypass, and wasm no-op
;;; -------------------------------------------------------------------------------------

(defun dbg-check-default-and-cache ()
  (let* ((source-path (dbg-test-example "math_utils"))
         (source-text (dbg-test-read-text (namestring source-path)))
         (dir (dbg-test-temp-dir "default-cache"))
         (cache-dir (merge-pathnames "cache/" dir))
         (plain-c (merge-pathnames "plain.c" dir))
         (debug-c (merge-pathnames "debug.c" dir))
         (default-side (merge-pathnames "debug.c.debug.json" dir))
         (plain-wasm (merge-pathnames "plain.wasm" dir))
         (debug-wasm (merge-pathnames "debug.wasm" dir))
         (wasm-side (merge-pathnames "debug.wasm.debug.json" dir)))
    (unwind-protect
         (progn
           ;; Default build emits zero #line directives and populates the cache.
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "c"
                                      "--cache-dir" (namestring cache-dir)
                                      "-o" (namestring plain-c)))
             (declare (ignore out))
             (expect-equal "debug default: plain c build code" 0 code)
             (expect-equal "debug default: plain c stderr" "" err))
           (let ((plain-text (dbg-test-read-text (namestring plain-c))))
             (expect-equal "debug default: zero #line in default C99"
                           0 (length (dbg-test-line-directives plain-text))))
           ;; Direct emitter without :debug-lines matches default CLI build byte-for-byte.
           (multiple-value-bind (nodes read-diags)
               (drogen:read-source source-text :file (namestring source-path))
             (expect-true "debug default: read ok" (null read-diags))
             (multiple-value-bind (ir lower-diags) (drogen:lower-module nodes)
               (expect-true "debug default: lower ok" (null lower-diags))
               (multiple-value-bind (direct-c emit-diags) (drogen:emit-c99-module ir)
                 (expect-true "debug default: direct emit ok" (null emit-diags))
                 (expect-equal "debug default: CLI matches direct emit byte-for-byte"
                               direct-c
                               (dbg-test-read-text (namestring plain-c))))))
           ;; Cache key is unchanged when no debug flag is passed.
           (let ((expected-key (drogen:cache-key source-text "c"
                                                 :max-mem 16
                                                 :contracts "check"
                                                 :opt "O0")))
             (expect-true "debug cache: default build cached under unchanged key"
                          (not (null (drogen:cache-lookup (namestring cache-dir)
                                                          expected-key "c")))))
           ;; --debug bypasses cache and emits #line + default side file beside output.
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "c"
                                      "--debug"
                                      "--cache-dir" (namestring cache-dir)
                                      "-o" (namestring debug-c)))
             (declare (ignore out))
             (expect-equal "debug default: debug c build code" 0 code)
             (expect-equal "debug default: debug c stderr" "" err))
           (let ((directives (dbg-test-line-directives
                              (dbg-test-read-text (namestring debug-c)))))
             (expect-equal "debug c99: three #line directives for math_utils"
                           3 (length directives))
             (expect-true "debug c99: square #line 24"
                          (member "#line 24 \"examples/math_utils.drg\""
                                  directives :test #'string=)))
           (expect-true "debug default: side file written beside artifact"
                        (not (null (probe-file default-side))))
           ;; --debug on wasm is accepted, emits no debug side file, and stays byte-identical.
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "wasm"
                                      "--no-cache"
                                      "-o" (namestring plain-wasm)))
             (declare (ignore out))
             (expect-equal "debug wasm: plain build code" 0 code)
             (expect-equal "debug wasm: plain stderr" "" err))
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "wasm"
                                      "--debug"
                                      "--no-cache"
                                      "-o" (namestring debug-wasm)))
             (declare (ignore out))
             (expect-equal "debug wasm: debug build code" 0 code)
             (expect-equal "debug wasm: debug stderr" "" err))
           (expect-true "debug wasm: byte-identical with --debug"
                        (equalp (dbg-test-read-bytes (namestring plain-wasm))
                                (dbg-test-read-bytes (namestring debug-wasm))))
           (expect-true "debug wasm: no debug side file emitted"
                        (null (probe-file wasm-side))))
      (dbg-test-delete-dir dir))))

;;; -------------------------------------------------------------------------------------
;;; 4. Strict path-policy scan across sections, side file, and C99 #line directives
;;; -------------------------------------------------------------------------------------

(defun dbg-check-path-policy ()
  (let* ((source-path (dbg-test-example "math_utils"))
         (source-text (dbg-test-read-text (namestring source-path)))
         (dir (dbg-test-temp-dir "path-policy"))
         (c-out (merge-pathnames "math.c" dir))
         (dbg-out (merge-pathnames "debug.json" dir)))
    (unwind-protect
         (progn
           ;; Unit checks for path normalizer.
           (expect-equal "debug path: windows personal path stripped"
                         "sample.drg"
                         (drogen:debug-normalize-path
                          (concatenate 'string "C:" "\\" "Users" "\\" "alice" "\\" "tmp" "\\" "sample.drg")))
           (expect-equal "debug path: posix home path stripped"
                         "sample.drg"
                         (drogen:debug-normalize-path
                          (concatenate 'string "/" "home" "/" "alice" "/" "work" "/" "sample.drg")))
           (expect-equal "debug path: repo relative preserved"
                         "examples/math_utils.drg"
                         (drogen:debug-normalize-path (namestring source-path)))
           (expect-equal "debug path: comp-dir default empty"
                         ""
                         (drogen:debug-normalize-comp-dir ""))
           (expect-true "debug path: detector catches drive letter"
                        (not (null (drogen:debug-path-policy-violations "C:/foo/bar.drg"))))
           (expect-true "debug path: detector catches backslash"
                        (not (null (drogen:debug-path-policy-violations "a\\b.drg"))))
           ;; End-to-end build scan.
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring source-path)
                                      "--target" "c"
                                      "--debug" "--debug-level" "2"
                                      "--emit-debug" (namestring dbg-out)
                                      "-o" (namestring c-out)))
             (declare (ignore out))
             (expect-equal "debug path: build code" 0 code)
             (expect-equal "debug path: build stderr" "" err))
           (let* ((c-text (dbg-test-read-text (namestring c-out)))
                  (json-text (dbg-test-read-text (namestring dbg-out)))
                  (sm (drogen:build-sourcemap source-text
                                              :file (namestring source-path)
                                              :target "c"
                                              :output-file (namestring c-out)
                                              :text c-text))
                  (bundle (drogen:build-debug-bundle source-text sm :debug-level 2))
                  (dwarf (drogen:debug-bundle-dwarf bundle))
                  (cv (drogen:debug-bundle-codeview bundle)))
             (dolist (line (dbg-test-line-directives c-text))
               (expect-equal "debug path: #line clean"
                             '() (drogen:debug-path-policy-violations line)))
             (expect-equal "debug path: JSON side file clean"
                           '() (drogen:debug-path-policy-violations json-text))
             (expect-equal "debug path: .debug_info clean"
                           '() (drogen:debug-bytes-path-policy-violations
                                (drogen:dwarf-sections-debug-info dwarf)))
             (expect-equal "debug path: .debug_line clean"
                           '() (drogen:debug-bytes-path-policy-violations
                                (drogen:dwarf-sections-debug-line dwarf)))
             (expect-equal "debug path: .debug_str clean"
                           '() (drogen:debug-bytes-path-policy-violations
                                (drogen:dwarf-sections-debug-str dwarf)))
             (expect-equal "debug path: .debug$S clean"
                           '() (drogen:debug-bytes-path-policy-violations
                                (drogen:codeview-sections-debug-s cv)))
             (expect-equal "debug path: .debug$T clean"
                           '() (drogen:debug-bytes-path-policy-violations
                                (drogen:codeview-sections-debug-t cv)))))
      (dbg-test-delete-dir dir))))

;;; -------------------------------------------------------------------------------------
;;; 5. --debug-level 2 types, struct members, and local variable spans
;;; -------------------------------------------------------------------------------------

(defun dbg-check-level2 ()
  ;; Surface module with let bindings (examples/math_utils.drg).
  (let* ((math-path (dbg-test-example "math_utils"))
         (dir (dbg-test-temp-dir "level2"))
         (math-c (merge-pathnames "math.c" dir))
         (math-dbg (merge-pathnames "math.debug.json" dir))
         (structs-path (dbg-test-example "structs_demo"))
         (structs-text (dbg-test-read-text (namestring structs-path)))
         (structs-c (merge-pathnames "structs.c" dir))
         (structs-dbg (merge-pathnames "structs.debug.json" dir)))
    (unwind-protect
         (progn
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring math-path)
                                      "--target" "c"
                                      "--debug" "--debug-level" "2"
                                      "--emit-debug" (namestring math-dbg)
                                      "-o" (namestring math-c)))
             (declare (ignore out))
             (expect-equal "debug level2 math: build code" 0 code)
             (expect-equal "debug level2 math: stderr" "" err))
           (let ((json (dbg-test-read-text (namestring math-dbg))))
             (expect-true "debug level2 math: debug_level 2 in JSON"
                          (search "\"debug_level\": 2" json))
             (expect-true "debug level2 math: let local sa present"
                          (search "\"name\": \"sa\"" json))
             (expect-true "debug level2 math: let local sb present"
                          (search "\"name\": \"sb\"" json)))
           ;; Direct check on structs_demo Core IR (structs, ABI offsets, locals).
           (multiple-value-bind (code out err)
               (dbg-test-invoke (list "build" (namestring structs-path)
                                      "--target" "c"
                                      "--debug" "--debug-level" "2"
                                      "--emit-debug" (namestring structs-dbg)
                                      "-o" (namestring structs-c)))
             (declare (ignore out))
             (expect-equal "debug level2 structs: build code" 0 code)
             (expect-equal "debug level2 structs: stderr" "" err))
           (multiple-value-bind (nodes read-diags)
               (drogen:read-source structs-text :file "examples/structs_demo.drg")
             (expect-true "debug level2 structs: read ok" (null read-diags))
             (let* ((ir (first nodes))
                    (c-text (dbg-test-read-text (namestring structs-c)))
                    (sm (drogen:build-sourcemap structs-text
                                                :file "examples/structs_demo.drg"
                                                :target "c"
                                                :output-file "structs.c"
                                                :text c-text))
                    (bundle (drogen:build-debug-bundle structs-text sm
                                                       :debug-level 2
                                                       :ir ir))
                    (dwarf-parsed (drogen:read-dwarf-sections
                                   (drogen:debug-bundle-dwarf bundle)))
                    (cv-parsed (drogen:read-codeview-sections
                                (drogen:debug-bundle-codeview bundle))))
               ;; DWARF structs and ABI member offsets.
               (let* ((structs (getf dwarf-parsed :structs))
                      (mixed (find "mixed" structs
                                   :key (lambda (s) (getf s :name))
                                   :test #'string=))
                      (point (find "point" structs
                                   :key (lambda (s) (getf s :name))
                                   :test #'string=)))
                 (expect-true "debug level2 dwarf: point struct present" (not (null point)))
                 (expect-equal "debug level2 dwarf: point size 8" 8 (getf point :byte-size))
                 (expect-true "debug level2 dwarf: mixed struct present" (not (null mixed)))
                 (expect-equal "debug level2 dwarf: mixed size 24" 24 (getf mixed :byte-size))
                 (expect-equal "debug level2 dwarf: mixed.b offset 8"
                               8
                               (getf (find "b" (getf mixed :members)
                                           :key (lambda (m) (getf m :name))
                                           :test #'string=)
                                     :offset)))
               ;; DWARF subprogram params and locals with declaration line numbers.
               (let* ((sub (find "point-round-trip" (getf dwarf-parsed :subprograms)
                                 :key (lambda (s) (getf s :name))
                                 :test #'string=))
                      (px (find "px" (getf sub :params)
                                :key (lambda (p) (getf p :name))
                                :test #'string=))
                      (loc-m (find "m" (getf sub :locals)
                                   :key (lambda (v) (getf v :name))
                                   :test #'string=)))
                 (expect-true "debug level2 dwarf: subprogram param px" (not (null px)))
                 (expect-true "debug level2 dwarf: subprogram local m" (not (null loc-m)))
                 (expect-true "debug level2 dwarf: local m has decl line"
                              (plusp (getf loc-m :line))))
               ;; CodeView structs and member offsets.
               (let* ((cv-types (getf cv-parsed :types))
                      (cv-mixed (find "mixed" cv-types
                                      :key (lambda (s) (getf s :name))
                                      :test #'string=))
                      (cv-proc (find "point-round-trip" (getf cv-parsed :procedures)
                                     :key (lambda (p) (getf p :name))
                                     :test #'string=)))
                 (expect-true "debug level2 codeview: mixed struct present" (not (null cv-mixed)))
                 (expect-equal "debug level2 codeview: mixed size 24" 24 (getf cv-mixed :size))
                 (expect-equal "debug level2 codeview: mixed.c offset 16"
                               16
                               (getf (find "c" (getf cv-mixed :members)
                                           :key (lambda (m) (getf m :name))
                                           :test #'string=)
                                     :offset))
                 (expect-true "debug level2 codeview: S_LOCAL m present"
                              (not (null (find "m" (getf cv-proc :locals)
                                               :key (lambda (v) (getf v :name))
                                               :test #'string=)))))
               ;; JSON side file includes types and locals.
               (let ((json (dbg-test-read-text (namestring structs-dbg))))
                 (expect-true "debug level2 structs json: mixed struct"
                              (search "\"name\": \"mixed\"" json))
                 (expect-true "debug level2 structs json: field offset 8"
                              (search "\"offset\": 8" json))
                 (expect-true "debug level2 structs json: local m"
                              (search "\"name\": \"m\"" json))))))
      (dbg-test-delete-dir dir))))

;;; -------------------------------------------------------------------------------------
;;; 6. Non-monotonic line table error & CLI usage errors
;;; -------------------------------------------------------------------------------------

(defun dbg-check-errors ()
  (let* ((bad-map (drogen::make-sourcemap
                   :schema-version "0.1"
                   :source-file "examples/bad.drg"
                   :source-sha256 "00"
                   :target "c"
                   :output-file "bad.c"
                   :mappings (list (drogen::make-sourcemap-mapping
                                    :fn "first" :source-line 20 :source-col 1
                                    :target-line 10)
                                   (drogen::make-sourcemap-mapping
                                    :fn "second" :source-line 10 :source-col 1
                                    :target-line 20))))
         (caught nil))
    (handler-case
        (drogen:debug-build-line-table bad-map)
      (error (c)
        (setf caught (princ-to-string c))))
    (expect-true "debug line-table: non-monotonic error raised"
                 (and caught (search "line_table" caught))))
  (let ((src (namestring (dbg-test-example "math_utils"))))
    (multiple-value-bind (code out err)
        (dbg-test-invoke (list "build" src "--target" "c"
                               "--emit-debug" "out.json" "-o" "out.c"))
      (declare (ignore out))
      (expect-equal "debug usage: --emit-debug without --debug exits 2" 2 code)
      (expect-true "debug usage: mentions --debug" (search "--debug" err)))
    (multiple-value-bind (code out err)
        (dbg-test-invoke (list "build" src "--target" "c"
                               "--debug" "--emit-debug"))
      (declare (ignore out))
      (expect-equal "debug usage: --emit-debug missing path exits 2" 2 code)
      (expect-true "debug usage: missing -o or path reported" (plusp (length err))))
    (multiple-value-bind (code out err)
        (dbg-test-invoke (list "build" src "--target" "c"
                               "--debug" "--debug-level" "3" "-o" "out.c"))
      (declare (ignore out))
      (expect-equal "debug usage: invalid --debug-level exits 2" 2 code)
      (expect-true "debug usage: mentions --debug-level" (search "--debug-level" err)))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-debug-info-tests ()
  "Run every debug info check and return the number of checks that passed."
  (let ((*check-count* 0))
    (dbg-check-roundtrip)
    (dbg-check-determinism)
    (dbg-check-default-and-cache)
    (dbg-check-path-policy)
    (dbg-check-level2)
    (dbg-check-errors)
    (when (zerop *check-count*)
      (error "debug-info checks produced no checks"))
    *check-count*))
