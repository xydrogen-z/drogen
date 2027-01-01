;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Built-in def-test blocks and the test runner (#80).
;;;
;;; A surface module may carry one or more
;;;
;;;   (def-test test-square-positive
;;;     (i32.eq (square 5i32) 25i32))
;;;
;;; members next to its def-fn declarations. The body of one def-test is a bool
;;; expression over the functions of the same module, and it is the only place where a
;;; test lives: the lowerer strips every def-test member, so check, build, and run emit
;;; artifacts that carry no test code and no test symbol at all.
;;;
;;; This file is the one consumer of the blocks. It extracts them in declaration order,
;;; synthesizes a module whose declarations are unchanged and that also exports one zero
;;; argument bool wrapper __drg_test_<name> per test, lowers and checks that module
;;; through the existing stages, and executes every wrapper through the executor the
;;; driver installs. The report is a pure function of the results, so the text, JSON,
;;; and S-expression encodings of one run are byte identical across machines.
;;;
;;; Diagnostics of this stage carry stage "test" and DRG-E3003, the code the lowerer
;;; already uses for a malformed form and for a name that is declared twice.
;;;
;;; The coverage report of issue #196 is the deterministic JSON document that --coverage
;;; requests. It measures the unit the runner just executed: every (def-test ...) block is
;;; a root, every top level (def-fn ...) the roots reach is covered, and the report names
;;; nothing that depends on the host.

;;; -------------------------------------------------------------------------------------
;;; Records
;;; -------------------------------------------------------------------------------------

(defparameter *test-wrapper-prefix* "__drg_test_"
  "The prefix of the exported zero argument wrapper function of one def-test block.")

(defvar *test-executor* nil
  "The function the runner calls to execute one wrapper function of the synthesized test
module. It is called with the validated ir-module node and the wrapper name and returns
(values status detail), where status is :pass, :fail, or :error and detail is a message
string that describes an execution failure. src/cli.lisp passes an executor built on the
backend probe of the run subcommand explicitly, so this default stays nil.")

(defun test-wrapper-name (name)
  "The exported wrapper function name that runs the test NAME."
  (concatenate 'string *test-wrapper-prefix* name))

(defun test-diag (node code message &key expected found repair-hint)
  "Build one diagnostic of stage test with CODE and the span of NODE."
  (make-diagnostic :severity :error
                   :code code
                   :stage "test"
                   :span (and node (ast-node-p node) (ast-node-span node))
                   :expected expected
                   :found found
                   :message message
                   :repair-hint repair-hint))

(defun test-node-head (node)
  "The head symbol name of the list NODE, or nil when NODE is not a list form."
  (and (node-list-p node)
       (node-symbol-name (first (node-children node)))))

(defun test-module-node (nodes)
  "The surface (module ...) node of the read NODES, or nil when there is none."
  (find-if (lambda (node) (equal "module" (test-node-head node))) nodes))

(defun test-def-test-member-p (node)
  "True when NODE is a surface (def-test ...) member."
  (and (node-list-p node)
       (equal "def-test" (test-node-head node))))

(defun test-module-imports (nodes)
  "The (imports ...) entries of the surface module form of NODES, or nil.
A module that holds one or more import entries is lowered through the multi-module
loader of issue #69, exactly like the driver does for check and build."
  (let ((module (test-module-node nodes)))
    (when module
      (let ((imports (find-if (lambda (child)
                                (and (node-list-p child)
                                     (equal "imports" (test-node-head child))))
                              (cddr (node-children module)))))
        (when imports (rest (node-children imports)))))))

;;; -------------------------------------------------------------------------------------
;;; Extraction
;;; -------------------------------------------------------------------------------------

(defun extract-module-tests (nodes)
  "Extract every (def-test name expr) member of the surface module form in NODES.
Returns (values tests diagnostics), where tests lists one (name body member) record per
test in declaration order and diagnostics is nil when every block is well formed. A block
of the wrong arity, a block that does not name its test with a symbol, or a name that
repeats an earlier test is reported as one DRG-E3003 diagnostic on the offending member,
and a rejected module yields no partial test list."
  (let ((module (test-module-node nodes))
        (tests '())
        (diagnostics '())
        (seen '()))
    (when module
      (dolist (member (cddr (node-children module)))
        (when (test-def-test-member-p member)
          (let* ((kids (node-children member))
                 (name-node (second kids))
                 (body-node (third kids))
                 (name (node-symbol-name name-node)))
            (cond
              ((/= (length kids) 3)
               (push (test-diag
                      member "DRG-E3003"
                      "A def-test member takes a test name and one bool expression."
                      :expected "(def-test name expr)"
                      :found (format nil "~D operands" (1- (length kids)))
                      :repair-hint
                      "write (def-test double-positive (i32.eq (double 2i32) 4i32))")
                     diagnostics))
              ((null name)
               (push (test-diag
                      name-node "DRG-E3003"
                      "A def-test member must name its test with a symbol."
                      :expected "a test name symbol"
                      :found "a form that is not a symbol"
                      :repair-hint
                      "write (def-test double-positive (i32.eq (double 2i32) 4i32))")
                     diagnostics))
              ((member name seen :test #'string=)
               (push (test-diag
                      name-node "DRG-E3003"
                      (format nil "The test name ~A is already declared in this module."
                              name)
                      :expected "a distinct test name"
                      :found name
                      :repair-hint "rename the duplicate test or remove it")
                     diagnostics))
              (t
               (push name seen)
               (push (list name body-node member) tests)))))))
    (if diagnostics
        (values '() (nreverse diagnostics))
        (values (nreverse tests) '()))))

;;; -------------------------------------------------------------------------------------
;;; Synthesized test module
;;; -------------------------------------------------------------------------------------
;;; The synthesized module is the source module with every def-test member removed, its
;;; exports extended by one wrapper name per test, and one wrapper declaration appended
;;; per test:
;;;
;;;   (def-fn __drg_test_<name> () -> bool ! (pure) <body>)
;;;
;;; Nothing else in the module changes, so the lowered functions, their order, and their
;;; effects are the ones the module declares.

(defun test-symbol-node (name)
  "A fresh symbol node that spells NAME, with no source span."
  (make-ast-node :symbol name nil))

(defun test-list-node (children)
  "A fresh list node that holds CHILDREN, with no source span."
  (make-ast-node :list children nil))

(defun test-exports-member (module-node)
  "The surface (exports ...) member of MODULE-NODE, or nil when it declares none."
  (find-if (lambda (child)
             (and (node-list-p child)
                  (equal "exports" (test-node-head child))))
           (cddr (node-children module-node))))

(defun test-exports-node (module-node tests)
  "The (exports ...) member of the synthesized module: the exported names of MODULE-NODE
in their declared order followed by the wrapper name of every test."
  (let* ((member (test-exports-member module-node))
         (entries (if member (rest (node-children member)) '()))
         (wrappers (mapcar (lambda (test)
                             (test-symbol-node (test-wrapper-name (first test))))
                           tests)))
    (test-list-node (cons (test-symbol-node "exports")
                          (append entries wrappers)))))

(defun test-wrapper-node (test)
  "The surface wrapper declaration of TEST, a (name body member) record."
  (test-list-node
   (list (test-symbol-node "def-fn")
         (test-symbol-node (test-wrapper-name (first test)))
         (test-list-node '())
         (test-symbol-node "->")
         (test-symbol-node "bool")
         (test-symbol-node "!")
         (test-list-node (list (test-symbol-node "pure")))
         (second test))))

(defun test-synthesize-module (module-node tests)
  "The surface module node of MODULE-NODE with every def-test member removed, the exports
member extended in place, and one wrapper declaration appended per test."
  (let* ((kids (node-children module-node))
         (kept (remove-if #'test-def-test-member-p (cddr kids)))
         (exports (test-exports-node module-node tests))
         (members (mapcar (lambda (member)
                            (if (and (node-list-p member)
                                     (equal "exports" (test-node-head member)))
                                exports
                                member))
                          kept)))
    (test-list-node
     (append (list (first kids) (second kids))
             (if (member exports members :test #'eq)
                 members
                 (append members (list exports)))
             (mapcar #'test-wrapper-node tests)))))

(defun test-synthesize-nodes (nodes tests)
  "The read NODES with the surface module form replaced by its synthesized test module.
Every other top level form, such as a def-macro that precedes the module, is kept in
place."
  (let ((module (test-module-node nodes)))
    (mapcar (lambda (node)
              (if (eq node module)
                  (test-synthesize-module module tests)
                  node))
            nodes)))

(defun test-lower (nodes tests file &key (contracts :check))
  "Lower the synthesized test module of the read NODES and return (values ir diagnostics).
A module with a non-empty (imports ...) member is linked by the multi-module loader of
issue #69, with the entry module replaced by its synthesized form, so a test can call a
function an imported module exports. CONTRACTS is the contract lowering mode."
  (let ((*lower-contracts-mode* contracts)
        (synthesized (test-synthesize-nodes nodes tests)))
    (if (test-module-imports nodes)
        (multiple-value-bind (program diagnostics) (load-program-modules file)
          (if diagnostics
              (values nil diagnostics)
              (let* ((entry (loaded-program-entry program))
                     (copy (copy-loaded-module entry)))
                (setf (loaded-module-nodes copy) synthesized
                      (loaded-module-form copy) (test-module-node synthesized))
                (link-program
                 (make-loaded-program
                  copy
                  (mapcar (lambda (module) (if (eq module entry) copy module))
                          (loaded-program-order program)))))))
        (lower-module synthesized))))

;;; -------------------------------------------------------------------------------------
;;; Report
;;; -------------------------------------------------------------------------------------
;;; One report carries the status of every test in declaration order. ENTRIES is a list
;;; of (name status) pairs, where status is "pass" or "fail". The record is the value
;;; tree of the query module, so both encodings of one run go through the shared writers.

(defun test-report-passed (entries)
  "The number of tests of ENTRIES whose status is pass."
  (count "pass" entries :key #'second :test #'string=))

(defun test-report-failed (entries)
  "The number of tests of ENTRIES whose status is fail."
  (count "fail" entries :key #'second :test #'string=))

(defun test-report-status (entries error-p)
  "The status string of one report: error when the stage failed or a test failed."
  (if (or error-p (> (test-report-failed entries) 0)) "error" "ok"))

(defun test-report-record (entries error-p)
  "The report value tree of ENTRIES, with ERROR-P for a stage that never ran a test."
  (json-object
   (cons "schema_version" "0.1")
   (cons "status" (json-bare (test-report-status entries error-p)))
   (cons "passed" (test-report-passed entries))
   (cons "failed" (test-report-failed entries))
   (cons "tests"
         (cons :array
               (mapcar (lambda (entry)
                         (json-object (cons "name" (first entry))
                                      (cons "status" (json-bare (second entry)))))
                       entries)))))

(defun test-report-json (entries error-p)
  "The canonical JSON report of ENTRIES with one trailing newline."
  (with-output-to-string (out)
    (write-json-value (test-report-record entries error-p) 0 out)
    (terpri out)))

(defun test-report-sexp (entries error-p)
  "The canonical S-expression report of ENTRIES with one trailing newline. It mirrors
the JSON report member for member, with underscores written as hyphens."
  (with-output-to-string (out)
    (write-string "(test-report" out)
    (terpri out)
    (write-spaces out 2)
    (write-string "(schema-version \"0.1\")" out)
    (terpri out)
    (write-spaces out 2)
    (format out "(status ~A)" (test-report-status entries error-p))
    (terpri out)
    (write-spaces out 2)
    (format out "(passed ~D)" (test-report-passed entries))
    (terpri out)
    (write-spaces out 2)
    (format out "(failed ~D)" (test-report-failed entries))
    (terpri out)
    (write-spaces out 2)
    (write-string "(tests" out)
    (dolist (entry entries)
      (terpri out)
      (write-spaces out 4)
      (write-string "(test" out)
      (terpri out)
      (write-spaces out 6)
      (write-string "(name " out)
      (write-string (json-quoted (first entry)) out)
      (write-char #\) out)
      (terpri out)
      (write-spaces out 6)
      (format out "(status ~A)" (second entry))
      (write-char #\) out))
    (write-char #\) out)
    (terpri out)
    (write-char #\) out)
    (terpri out)))

(defun test-report-text (entries details error-p)
  "The human readable report of ENTRIES: one PASS or FAIL line per test in declaration
order, an indented detail line under a test whose execution failed, and one summary
line. DETAILS holds one message string per entry."
  (with-output-to-string (out)
    (loop for entry in entries
          for detail in details
          do (format out "~A ~A~%"
                     (if (string= (second entry) "pass") "PASS" "FAIL")
                     (first entry))
             (when (and (stringp detail) (> (length detail) 0))
               (format out "  ~A~%" detail)))
    (format out "drogen test: ~D passed, ~D failed, ~D total~%"
            (test-report-passed entries)
            (test-report-failed entries)
            (length entries))
    (when error-p
      (write-string "drogen test: no test was executed" out)
      (terpri out))))

(defun test-report-encode (entries format &key details (error-p nil))
  "Encode the report of ENTRIES in FORMAT, which is text, json, or sexp."
  (cond
    ((string= format "json") (test-report-json entries error-p))
    ((string= format "sexp") (test-report-sexp entries error-p))
    (t (test-report-text entries details error-p))))

;;; -------------------------------------------------------------------------------------
;;; Coverage (#196, stage 3)
;;; -------------------------------------------------------------------------------------
;;; Coverage is the static reachability measure of the unit that drogen test ran. Every
;;; (def-test ...) block is a root, because the runner executes each one of them, and a
;;; top level (def-fn ...) definition is covered when a root reaches it through the name
;;; references of the module. A definition covers every source line that its form spans,
;;; and a branch is one arm of an (if ...) form or one arm of a (match ...) form inside a
;;; definition: a covered definition covers every branch it holds.
;;;
;;; The report is a pure function of the canonical AST. Files sort byte-wise by their
;;; normalized path, functions sort byte-wise by name, uncovered lines sort ascending, and
;;; no timestamp, host path, or hash table iteration order reaches the output, so two runs
;;; over the same source produce byte-identical JSON.

(defparameter *test-coverage-schema* "drogen-coverage/v1"
  "The schema name of the deterministic coverage report of drogen test --coverage.")

(defun test-coverage-path (file)
  "The normalized report path of FILE.
A relative path keeps every directory it names, with forward slashes, so the report reads
naming nothing about the host. An absolute path, which names the directories of the host
that ran the tool, is reduced to its final component."
  (let* ((text (if (and (stringp file) (> (length file) 0)) file "<input>"))
         (slashed (map 'string (lambda (ch) (if (char= ch #\\) #\/ ch)) text))
         (absolute (or (char= (char slashed 0) #\/)
                       (and (> (length slashed) 1)
                            (char= (char slashed 1) #\:))))
         (cut (and absolute
                   (reduce #'max
                           (list (or (position #\/ slashed :from-end t) -1)
                                 (or (position #\: slashed :from-end t) -1)))))
         (trimmed (if cut (subseq slashed (1+ cut)) slashed)))
    (if (> (length trimmed) 0) trimmed "<input>")))

(defun test-coverage-fn-members (module)
  "The (name . member) pairs of the (def-fn ...) members of MODULE, in source order."
  (let ((found '()))
    (dolist (member (cddr (node-children module)) (nreverse found))
      (when (and (node-list-p member) (equal "def-fn" (test-node-head member)))
        (let ((name (node-symbol-name (second (node-children member)))))
          (when name (push (cons name member) found)))))))

(defun test-coverage-walk-names (node names)
  "NAMES plus every symbol name that the subtree of NODE references.
The binding names and the type annotations of a surface let are skipped, because a
binding introduces a name instead of using one; its init expressions and its body are
still walked."
  (cond
    ((null node) names)
    ((not (node-list-p node))
     (let ((name (node-symbol-name node)))
       (if name (adjoin name names :test #'string=) names)))
    ((equal "let" (test-node-head node))
     (let* ((kids (node-children node))
            (clauses-node (second kids))
            (clauses (if (node-list-p clauses-node) (node-children clauses-node) '()))
            (result names))
       (dolist (clause clauses)
         (when (node-list-p clause)
           (let ((parts (node-children clause)))
             (dolist (expr (if (= (length parts) 2) (cdr parts) (cddr parts)))
               (setf result (test-coverage-walk-names expr result))))))
       (dolist (body (cddr kids) result)
         (setf result (test-coverage-walk-names body result)))))
    (t
     (let ((result names))
       (dolist (kid (node-children node) result)
         (setf result (test-coverage-walk-names kid result)))))))

(defun test-coverage-member-names (member)
  "Every symbol name that the body of MEMBER references.
The head and the declared name of MEMBER are skipped, so a definition never covers
itself."
  (if (not (node-list-p member))
      '()
      (let ((result '()))
        (dolist (kid (cddr (node-children member)) result)
          (setf result (test-coverage-walk-names kid result))))))

(defun test-coverage-reachable (tests fns)
  "The sorted names of the functions of FNS that the test bodies of TESTS reach.
TESTS holds the (name body member) records of extract-module-tests and FNS the
(name . member) pairs of test-coverage-fn-members. The frontier walk terminates on the
first visit of a name, so a recursive definition costs nothing and the result never
depends on the walk order."
  (let ((queue '())
        (reached '()))
    (dolist (test tests)
      (dolist (name (test-coverage-member-names (third test)))
        (push name queue)))
    (loop while queue
          do (let* ((name (pop queue))
                    (member (cdr (assoc name fns :test #'string=))))
               (when (and member (not (member name reached :test #'string=)))
                 (push name reached)
                 (dolist (ref (test-coverage-member-names member))
                   (unless (member ref reached :test #'string=)
                     (push ref queue))))))
    (sort (remove-duplicates reached :test #'string=) #'string<)))

(defun test-coverage-member-lines (member)
  "The ascending source lines that the form MEMBER spans, or NIL when it has no span."
  (let ((span (and (ast-node-p member) (ast-node-span member))))
    (when span
      (let ((first (or (source-span-line-start span) 1))
            (last (or (source-span-line-end span) (source-span-line-start span) 1)))
        (loop for line from first to (max first last) collect line)))))

(defun test-coverage-branch-total (node)
  "The number of branches in the subtree of NODE.
An (if ...) form contributes its two arms and a (match ...) form one arm per arm form, so
the count depends on the source shape alone and never on evaluation."
  (if (not (node-list-p node))
      0
      (let ((own (cond
                   ((equal "if" (test-node-head node)) 2)
                   ((equal "match" (test-node-head node))
                    (max 0 (- (length (node-children node)) 3)))
                   (t 0))))
        (+ own
           (loop for kid in (node-children node)
                 sum (test-coverage-branch-total kid))))))

(defun test-coverage-entry-less-p (a b)
  "True when the function entry A sorts before the function entry B by name."
  (string< (getf a :name) (getf b :name)))

(defun test-coverage-measure (module tests file)
  "The measurement record of the surface MODULE with the extracted TESTS.
The record is a plist with the keys :path, :lines-total, :lines-covered,
:branches-total, :branches-covered, :functions-total, :functions-covered,
:uncovered-lines, and :functions. The :functions value holds one plist per (def-fn ...)
member with the keys :name, :line, :lines, and :covered, sorted byte-wise by name."
  (let* ((fns (test-coverage-fn-members module))
         (reached (test-coverage-reachable tests fns))
         (all-lines '())
         (covered-lines '())
         (entries '())
         (branches-total 0)
         (branches-covered 0)
         (functions-covered 0))
    (dolist (entry fns)
      (let* ((name (car entry))
             (member (cdr entry))
             (lines (test-coverage-member-lines member))
             (covered (not (null (member name reached :test #'string=))))
             (branches (test-coverage-branch-total member)))
        (setf all-lines (append all-lines lines))
        (incf branches-total branches)
        (when covered
          (incf functions-covered)
          (incf branches-covered branches)
          (setf covered-lines (append covered-lines lines)))
        (push (list :name name
                    :line (or (first lines) 0)
                    :lines (length lines)
                    :covered covered)
              entries)))
    (dolist (test tests)
      (let* ((member (third test))
             (lines (test-coverage-member-lines member))
             (branches (test-coverage-branch-total member)))
        (setf all-lines (append all-lines lines))
        (setf covered-lines (append covered-lines lines))
        (incf branches-total branches)
        (incf branches-covered branches)))
    (let* ((every-line (sort (remove-duplicates all-lines) #'<))
           (covered (remove-duplicates covered-lines))
           (uncovered (remove-if (lambda (line) (member line covered)) every-line)))
      (list :path (test-coverage-path file)
            :lines-total (length every-line)
            :lines-covered (- (length every-line) (length uncovered))
            :branches-total branches-total
            :branches-covered branches-covered
            :functions-total (length fns)
            :functions-covered functions-covered
            :uncovered-lines uncovered
            :functions (sort entries #'test-coverage-entry-less-p)))))

(defun test-coverage-fn-node (entry)
  "The JSON object node of one function entry of a coverage measurement."
  (json-object (cons "name" (getf entry :name))
               (cons "line" (getf entry :line))
               (cons "lines" (getf entry :lines))
               (cons "covered" (json-boolean (getf entry :covered)))))

(defun test-coverage-file-node (measurement)
  "The JSON object node of one measured file."
  (json-object (cons "path" (getf measurement :path))
               (cons "lines_total" (getf measurement :lines-total))
               (cons "lines_covered" (getf measurement :lines-covered))
               (cons "branches_total" (getf measurement :branches-total))
               (cons "branches_covered" (getf measurement :branches-covered))
               (cons "functions_total" (getf measurement :functions-total))
               (cons "functions_covered" (getf measurement :functions-covered))
               (cons "uncovered_lines"
                     (cons :array (getf measurement :uncovered-lines)))
               (cons "functions"
                     (cons :array (mapcar #'test-coverage-fn-node
                                          (getf measurement :functions))))))

(defun test-coverage-sum (measurements key)
  "The sum of KEY over MEASUREMENTS."
  (loop for measurement in measurements sum (getf measurement key)))

(defun test-coverage-totals-node (measurements)
  "The JSON object node of the sums over MEASUREMENTS."
  (json-object (cons "files" (length measurements))
               (cons "lines_total" (test-coverage-sum measurements :lines-total))
               (cons "lines_covered" (test-coverage-sum measurements :lines-covered))
               (cons "branches_total" (test-coverage-sum measurements :branches-total))
               (cons "branches_covered"
                     (test-coverage-sum measurements :branches-covered))
               (cons "functions_total" (test-coverage-sum measurements :functions-total))
               (cons "functions_covered"
                     (test-coverage-sum measurements :functions-covered))))

(defun test-coverage-record (source file)
  "The coverage value tree of the Drogen SOURCE read as FILE.
A unit that the reader rejects, and a unit that carries no surface module, contributes no
file record: the report still carries its schema and a totals object of zeros."
  (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
    (let* ((module (and (null read-diagnostics) (test-module-node nodes)))
           (tests (if module
                      (multiple-value-bind (extracted diagnostics)
                          (extract-module-tests nodes)
                        (if diagnostics '() extracted))
                      '()))
           (measurements (if module
                             (list (test-coverage-measure module tests file))
                             '())))
      (json-object
       (cons "schema" *test-coverage-schema*)
       (cons "files" (cons :array (mapcar #'test-coverage-file-node measurements)))
       (cons "totals" (test-coverage-totals-node measurements))))))

(defun test-coverage-json (source &key (file "<input>"))
  "The deterministic coverage JSON report of the Drogen SOURCE with one trailing newline.
The report carries the schema drogen-coverage/v1, one record per tested unit, and one
totals object. FILE names the unit with forward slashes and never with an absolute host
path."
  (with-output-to-string (out)
    (write-json-value (test-coverage-record source file) 0 out)
    (terpri out)))

;;; -------------------------------------------------------------------------------------
;;; Runner
;;; -------------------------------------------------------------------------------------

(defun test-run-entries (tests ir executor)
  "Execute every test of TESTS in declaration order through EXECUTOR and return
(values entries details). entries holds one (name status) pair per test and details one
message string per entry, empty unless the execution of that test failed."
  (let ((entries '())
        (details '()))
    (dolist (test tests)
      (let ((name (first test)))
        (multiple-value-bind (status detail)
            (funcall executor ir (test-wrapper-name name))
          (push (list name (if (eq status :pass) "pass" "fail")) entries)
          (push (if (eq status :pass) "" (or detail "")) details))))
    (values (nreverse entries) (nreverse details))))

(defun run-module-tests (source &key (file "<input>") (format "text") executor
                                      (contracts :check))
  "Extract, compile, and execute every (def-test ...) block of the surface module in
SOURCE. FORMAT is text, json, or sexp. EXECUTOR is the function that runs one compiled
wrapper function and returns (values status detail); it defaults to *test-executor*.
CONTRACTS is the contract lowering mode of issue #77. Returns (values report-text
diagnostics exit-code), where exit-code is 0 when every test passed, 1 when any test
failed or the synthesized module was rejected, and diagnostics holds the structured
diagnostics of a rejected module for the caller to report."
  (let ((run (or executor *test-executor*)))
    (unless run
      (error "drogen: no test executor is registered"))
    (multiple-value-bind (nodes read-diagnostics) (read-source source :file file)
      (cond
        (read-diagnostics
         (values (test-report-encode '() format :error-p t) read-diagnostics 1))
        ((null (test-module-node nodes))
         (values (test-report-encode '() format :error-p t)
                 (list (test-diag nil "DRG-E3003"
                                  "The test runner expects one surface module per source unit."
                                  :expected "one (module ...) form"
                                  :found "no surface module form"
                                  :repair-hint
                                  "wrap the program in (module name (version \"0.1\") ...)"))
                 1))
        (t
         (multiple-value-bind (tests extract-diagnostics) (extract-module-tests nodes)
           (if extract-diagnostics
               (values (test-report-encode '() format :error-p t) extract-diagnostics 1)
               (multiple-value-bind (ir lower-diagnostics)
                   (test-lower nodes tests file :contracts contracts)
                 (if lower-diagnostics
                     (values (test-report-encode '() format :error-p t) lower-diagnostics 1)
                     (multiple-value-bind (ok check-diagnostics) (check-ir-module ir)
                       (if (not ok)
                           (values (test-report-encode '() format :error-p t)
                                   check-diagnostics
                                   1)
                           (multiple-value-bind (entries details)
                               (test-run-entries tests ir run)
                             (values (test-report-encode entries format :details details)
                                     nil
                                     (if (> (test-report-failed entries) 0) 1 0))))))))))))))
