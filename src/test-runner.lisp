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
