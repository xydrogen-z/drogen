;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Deterministic fuel metering of Core IR (issue #96).
;;;
;;; instrument-ir-fuel is a pure function of one Core IR module node and one budget. It
;;; never signals on a valid module, never reads the host, never reorders an instruction,
;;; and never mutates its input: it rebuilds the nodes it rewrites and shares the nodes it
;;; does not, so the result depends only on the input AST and the budget.
;;;
;;; The instrumentation emits three shapes:
;;;
;;;   the fuel global   a mutable i64 module global (global __drg_fuel i64 (init i64 N)
;;;                     (mut)) appended after every existing global, so the arena bump
;;;                     pointer stays at global index zero and every declared global keeps
;;;                     the index it already had
;;;   the fuel tick     the (fuel-tick) instruction, which both backends emit as a
;;;                     decrement of that global followed by a deterministic trap when the
;;;                     new value is negative: WebAssembly unreachable, C99 drg_trap
;;;   the fuel budget   the initial value N of that global, which is the number of ticks
;;;                     the module may charge before the next one traps
;;;
;;; A tick is placed at the entry of every user function body and at the head of every
;;; loop body. A loop body head is its back edge, because a (recur ...) restarts the loop
;;; through the body and every iteration passes the head exactly once, so a metered
;;; program charges one unit per call and one unit per iteration.
;;;
;;; The budget arithmetic is fixed: decrement, then trap when the result is negative. A
;;; module metered with budget N therefore runs at most N ticks and then stops, and a
;;; budget of one still allows one function entry or one loop iteration.
;;;
;;; A build without a budget never calls this pass, so every source that is built without
;;; --max-fuel keeps the bytes it emitted before issue #96.

;;; -------------------------------------------------------------------------------------
;;; Names and node helpers
;;; -------------------------------------------------------------------------------------

(defparameter *fuel-global-name* "__drg_fuel"
  "The Core IR name of the mutable i64 global the fuel meter charges. The leading
underscores keep the name outside the surface naming style, so a surface module can never
declare it by accident.")

(defparameter *fuel-tick-head* "fuel-tick"
  "The Core IR instruction head of one fuel tick.")

(defun fuel-symbol-node (name)
  "A Core IR symbol node named NAME with no source span."
  (make-ast-node :symbol name nil))

(defun fuel-list-node (children)
  "A Core IR list node holding CHILDREN with no source span."
  (make-ast-node :list children nil))

(defun fuel-int-node (value)
  "A Core IR i64 literal node holding VALUE with no source span."
  (make-ast-node :int (list :type "i64" :value value) nil))

(defun fuel-tick-node ()
  "The (fuel-tick) instruction node the meter inserts."
  (fuel-list-node (list (fuel-symbol-node *fuel-tick-head*))))

(defun fuel-global-node (max-fuel)
  "The (global __drg_fuel i64 (init i64 MAX-FUEL) (mut)) declaration node."
  (fuel-list-node
   (list (fuel-symbol-node "global")
         (fuel-symbol-node *fuel-global-name*)
         (fuel-symbol-node "i64")
         (fuel-list-node (list (fuel-symbol-node "init")
                               (fuel-symbol-node "i64")
                               (fuel-int-node max-fuel)))
         (fuel-list-node (list (fuel-symbol-node "mut"))))))

(defun fuel-rebuild (node children)
  "NODE with CHILDREN, keeping the node kind and the source span."
  (make-ast-node (ast-node-kind node) children (ast-node-span node)))

;;; -------------------------------------------------------------------------------------
;;; Ticks at function entries and loop back edges
;;; -------------------------------------------------------------------------------------

(defun fuel-body-with-tick (node kids)
  "The (body ...) node NODE, whose children are KIDS, with a fuel tick after its head."
  (fuel-rebuild node (cons (first kids) (cons (fuel-tick-node) (rest kids)))))

(defun fuel-loop-with-tick (node kids)
  "The (loop ...) node NODE, whose children are KIDS, with a fuel tick after its header.
   The header of a (loop [(var T init) ...] body ...) form is the binding list that follows
   the head, and the header of a (loop $label body ...) form is its label, so the tick
   lands at the head of the loop body in both shapes and every iteration charges one unit."
  (if (< (length kids) 2)
      node
      (fuel-rebuild node (append (list (first kids) (second kids) (fuel-tick-node))
                                 (cddr kids)))))

(defun fuel-instrument-node (node)
  "NODE with a fuel tick prepended to every function body and every loop body inside it.
   A node that is not a list node is shared unchanged, and a list node that is neither a
   body nor a loop only has its children rewritten."
  (if (not (ir-node-list-p node))
      node
      (let* ((head (ir-head node))
             (kids (mapcar #'fuel-instrument-node (ir-children node))))
        (cond
          ((equal head "body") (fuel-body-with-tick node kids))
          ((equal head "loop") (fuel-loop-with-tick node kids))
          (t (fuel-rebuild node kids))))))

;;; -------------------------------------------------------------------------------------
;;; The fuel global
;;; -------------------------------------------------------------------------------------

(defun fuel-global-declared-p (members)
  "True when MEMBERS holds a global named *fuel-global-name* already."
  (let ((globals-node (ir-member members "globals")))
    (and globals-node
         (some (lambda (entry)
                 (equal (ir-symbol-name (second (ir-children entry)))
                        *fuel-global-name*))
               (rest (ir-children globals-node))))))

(defun fuel-members-with-global (members max-fuel)
  "MEMBERS with the fuel global of budget MAX-FUEL appended to its (globals ...) member.
   The declaration goes after every existing global, so global index zero and every index
   an existing global already holds stay unchanged. A module without a (globals ...)
   member gets one as its last member."
  (let ((globals-node (ir-member members "globals"))
        (declaration (fuel-global-node max-fuel)))
    (if (null globals-node)
        (append members
                (list (fuel-list-node (list (fuel-symbol-node "globals") declaration))))
        (mapcar (lambda (member)
                  (if (eq member globals-node)
                      (fuel-rebuild member
                                    (append (ir-children member) (list declaration)))
                      member))
                members))))

(defun instrument-ir-fuel (ir max-fuel)
  "Return the Core IR module node IR with deterministic fuel metering at budget MAX-FUEL.
   A mutable i64 global that starts at MAX-FUEL is appended after every existing global,
   and a (fuel-tick) is placed at the entry of every user function body and at the head of
   every loop body, so a program that would run forever traps deterministically once the
   budget is spent instead of hanging. A module with no function body has nothing to meter
   and is returned unchanged. MAX-FUEL must be a positive integer."
  (unless (and (integerp max-fuel) (plusp max-fuel))
    (error "instrument-ir-fuel needs a positive integer fuel budget, got ~S" max-fuel))
  (unless (and (ir-node-list-p ir) (equal "ir-module" (ir-head ir)))
    (error "instrument-ir-fuel needs an ir-module node, got ~S" (ir-describe ir)))
  (let* ((kids (ir-children ir))
         (members (cddr kids))
         (fns-node (ir-member members "fns")))
    (if (or (null fns-node) (null (rest (ir-children fns-node))))
        ir
        (let* ((metered-fns (fuel-instrument-node fns-node))
               (metered-members (mapcar (lambda (member)
                                          (if (eq member fns-node) metered-fns member))
                                        members)))
          (fuel-rebuild
           ir
           (append (list (first kids) (second kids))
                   (if (fuel-global-declared-p metered-members)
                       metered-members
                       (fuel-members-with-global metered-members max-fuel))))))))

(defun fuel-remaining (ir)
  "The tick budget the fuel global of the Core IR module IR starts with, or NIL when IR
   carries no fuel global, which is the case for every module that was not instrumented."
  (let* ((members (if (and (ir-node-list-p ir) (equal "ir-module" (ir-head ir)))
                      (cddr (ir-children ir))
                      '()))
         (globals-node (ir-member members "globals"))
         (entry (and globals-node
                     (find *fuel-global-name*
                           (rest (ir-children globals-node))
                           :key (lambda (node) (ir-symbol-name (second (ir-children node))))
                           :test #'equal))))
    (when entry
      (let* ((init-node (fourth (ir-children entry)))
             (value-node (third (ir-children init-node))))
        (and value-node
             (eq :int (ast-node-kind value-node))
             (getf (ast-node-value value-node) :value))))))
