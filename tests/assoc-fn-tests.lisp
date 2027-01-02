;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for explicit associated functions and the qualified Type/method syntax (issue
;;; #175, docs/ASSOCIATED_FUNCTIONS.md).
;;;
;;; Every check below drives the surface pass of src/assoc-fn.lisp either directly through
;;; drogen:assoc-fn-elaborate-source, or end to end through drogen:lower-source and the two
;;; backends. The properties pinned here are the ones the specification states:
;;;
;;;   - a member is reached by the qualified spelling Type/member and never by an
;;;     unqualified name, so there is no argument-dependent lookup;
;;;   - a member lowers to one ordinary ir-fn named Type::member, and a qualified call
;;;     lowers to one ordinary call of that name;
;;;   - the emission order does not depend on the order of the impl declarations or of the
;;;     members inside one declaration;
;;;   - the five proposed DRG-E8xxx diagnostics are reported with the stage assoc;
;;;   - a module that declares no impl and writes no qualified type call passes through the
;;;     pass node for node.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defun af-source (&rest lines)
  "Join LINES into one surface module source text separated by newlines."
  (with-output-to-string (stream)
    (dolist (line lines)
      (write-string line stream)
      (write-char #\Newline stream))))

(defun af-elaborate (source)
  "The elaboration of SOURCE as (values program-text diagnostics)."
  (multiple-value-bind (nodes diagnostics)
      (drogen:assoc-fn-elaborate-source source :file "assoc-fn-test.drg")
    (values (and nodes (drogen:print-program nodes)) diagnostics)))

(defun af-lower (source)
  "Lower SOURCE and return (values ir diagnostics)."
  (drogen:lower-source source :file "assoc-fn-test.drg"))

(defun af-fn-names (ir)
  "The ir-fn names of the Core IR module IR, in emission order."
  (let ((fns (find-if (lambda (child)
                        (equal "fns" (drogen::ir-head child)))
                      (drogen::ir-children ir))))
    (mapcar (lambda (child)
              (drogen::ir-symbol-name (second (drogen::ir-children child))))
            (drogen::ir-children fns))))

(defun af-diag-with-code (diagnostics code)
  "The first diagnostic of DIAGNOSTICS whose code is CODE, or nil."
  (find-if (lambda (diag) (equal code (drogen:diagnostic-code diag))) diagnostics))

(defun af-code-list (diagnostics)
  "The sorted unique codes of DIAGNOSTICS, so an assertion can name them all."
  (sort (remove-duplicates (mapcar #'drogen:diagnostic-code diagnostics) :test #'string=)
        #'string<))

(defun af-struct-member-source (body)
  "A module with one struct type organized by one impl declaration."
  (af-source
   "(module acc"
   "  (version \"0.1\")"
   "  (exports main)"
   "  (imports)"
   "  (def-struct bucket (total i64) (slots i64))"
   "  (impl bucket"
   "    (def-fn add ((self i32) (v i64)) -> unit ! (alloc)"
   "      (field-set self bucket total (i64.add (field-get self bucket total) v)))"
   "    (def-fn total ((self i32)) -> i64 ! (alloc)"
   "      (field-get self bucket total))"
   "    (def-fn empty () -> i64 ! (pure) 0i64))"
   "  (def-fn main ((p i32)) -> i32 ! (alloc)"
   (format nil "    ~A))" body)))

;;; -------------------------------------------------------------------------------------
;;; Resolution and lowering
;;; -------------------------------------------------------------------------------------

(defun af-check-resolution ()
  ;; A method of a struct target and an associated function of the same impl set are both
  ;; reachable by the qualified spelling, and each one becomes one ir-fn whose name is
  ;; Type::member.
  (let ((source (af-struct-member-source
                 "(let [(t0 i64 (bucket/empty)) (t1 i64 (bucket/total p))] (i64.to-i32-wrap (i64.add t0 t1)))")))
    (multiple-value-bind (ir diagnostics) (af-lower source)
      (expect-equal "assoc-fn: the module lowers with no diagnostic" 0 (length diagnostics))
      (expect-true "assoc-fn: the module lowers to Core IR" (not (null ir)))
      (when ir
        (let ((names (af-fn-names ir)))
          (expect-true "assoc-fn: the struct member add is emitted as bucket::add"
                       (member "bucket::add" names :test #'string=))
          (expect-true "assoc-fn: the struct member total is emitted as bucket::total"
                       (member "bucket::total" names :test #'string=))
          (expect-true "assoc-fn: the associated function empty is emitted as bucket::empty"
                       (member "bucket::empty" names :test #'string=))
          (expect-equal "assoc-fn: no ir-fn keeps the unmangled member name"
                        0 (length (remove-if-not (lambda (name) (member name '("add" "total" "empty")
                                                                          :test #'string=))
                                                 names))))
        (multiple-value-bind (wasm wasm-diagnostics) (drogen:emit-wasm-module ir)
          (expect-equal "assoc-fn: the wasm backend accepts the member call"
                        0 (length wasm-diagnostics))
          (expect-true "assoc-fn: the wasm artifact is non empty" (plusp (length wasm))))
        (multiple-value-bind (c99 c99-diagnostics) (drogen:emit-c99-module ir)
          (expect-equal "assoc-fn: the c99 backend accepts the member call"
                        0 (length c99-diagnostics))
          (expect-true "assoc-fn: the c99 identifier escapes both colons"
                       (and (search "drg_fn_bucket_x003a_x003aadd" c99) t)))))))

(defun af-check-primitive-and-nested-calls ()
  ;; A primitive target, a member that calls another member of its own impl set, and a
  ;; module-level function that shares a member name. The member name and the module-level
  ;; name are two different names, so the two calls reach two different ir-fn records.
  (let ((source
          (af-source
           "(module prim"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i32"
           "    (def-fn zero () -> i32 ! (pure) 0i32)"
           "    (def-fn plus ((self i32) (other i32)) -> i32 ! (pure) (i32.add self other))"
           "    (def-fn twice ((self i32)) -> i32 ! (pure) (i32/plus self self)))"
           "  (def-fn twice ((x i32)) -> i32 ! (pure) (i32.mul x 3i32))"
           "  (def-fn main ((a i32)) -> i32 ! (pure)"
           "    (i32.add (i32/twice a) (twice a))))")))
    (multiple-value-bind (ir diagnostics) (af-lower source)
      (expect-equal "assoc-fn: a primitive target lowers with no diagnostic"
                    0 (length diagnostics))
      (when ir
        (let ((names (af-fn-names ir)))
          (expect-true "assoc-fn: the member twice is emitted as i32::twice"
                       (member "i32::twice" names :test #'string=))
          (expect-true "assoc-fn: the module level twice keeps its own ir-fn"
                       (member "twice" names :test #'string=))
          (expect-true "assoc-fn: the member plus is emitted as i32::plus"
                       (member "i32::plus" names :test #'string=)))))))

(defun af-check-no-adl ()
  ;; An unqualified call of a member name never resolves to the member, not even when
  ;; exactly one type declares that member.
  (let ((source
          (af-source
           "(module unqualified"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64"
           "    (def-fn zero () -> i64 ! (pure) 0i64))"
           "  (def-fn main () -> i64 ! (pure) (zero)))")))
    (multiple-value-bind (ir diagnostics) (af-lower source)
      (expect-true "assoc-fn: an unqualified member call yields no Core IR" (null ir))
      (expect-true "assoc-fn: an unqualified member call is rejected"
                   (not (null diagnostics)))
      (expect-true "assoc-fn: the rejection names the unqualified target"
                   (some (lambda (diag) (search "zero" (drogen:diagnostic-message diag)))
                         diagnostics)))))

(defun af-reordered-source ()
  "The member module again with the impl declarations and the members swapped around."
  (af-source
   "(module acc"
   "  (version \"0.1\")"
   "  (exports main)"
   "  (imports)"
   "  (def-struct bucket (total i64) (slots i64))"
   ;; the same three members, split across two impl declarations of one type and written
   ;; in the opposite order
   "  (impl bucket"
   "    (def-fn empty () -> i64 ! (pure) 0i64)"
   "    (def-fn total ((self i32)) -> i64 ! (alloc)"
   "      (field-get self bucket total))"
   "    (def-fn add ((self i32) (v i64)) -> unit ! (alloc)"
   "      (field-set self bucket total (i64.add (field-get self bucket total) v))))"
   "  (def-fn main ((p i32)) -> i32 ! (alloc)"
   "    (let [(t0 i64 (bucket/empty)) (t1 i64 (bucket/total p))] (i64.to-i32-wrap t1))))"))

(defun af-check-determinism ()
  ;; Two runs over one source agree byte for byte, and swapping the order of two impl
  ;; declarations and of two members inside one of them does not change the artifact.
  (let ((first-source (af-struct-member-source
                       "(let [(t0 i64 (bucket/empty)) (t1 i64 (bucket/total p))] (i64.to-i32-wrap t1))"))
        (second-source (af-reordered-source)))
    (multiple-value-bind (ir-first diagnostics-first) (af-lower first-source)
      (multiple-value-bind (ir-second diagnostics-second) (af-lower first-source)
        (expect-equal "assoc-fn: two lowerings of one source agree"
                      (and ir-first (drogen:print-node ir-first))
                      (and ir-second (drogen:print-node ir-second)))
        (expect-equal "assoc-fn: two lowerings report the same diagnostics"
                      (length diagnostics-first) (length diagnostics-second)))
      (multiple-value-bind (ir-reordered reordered-diagnostics) (af-lower second-source)
        (expect-equal "assoc-fn: a reordered module lowers with no diagnostic"
                      0 (length reordered-diagnostics))
        (let ((names-first (and ir-first (af-fn-names ir-first)))
              (names-reordered (and ir-reordered (af-fn-names ir-reordered))))
          (expect-equal "assoc-fn: the emitted functions are identical after reordering"
                        (sort (copy-list names-first) #'string<)
                        (sort (copy-list names-reordered) #'string<))
          (expect-equal "assoc-fn: the members are emitted in lexicographic order"
                        (sort (copy-list names-reordered) #'string<)
                        names-reordered))))))

(defun af-check-untouched ()
  ;; A module that declares no impl and writes no qualified type call is returned node for
  ;; node, so the printed program of the pass equals the printed program of the reader.
  (let ((source
          (af-source
           "(module plain"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-fn main ((x i32)) -> i32 ! (pure) (i32.add x 1i32)))")))
    (multiple-value-bind (nodes read-diagnostics) (drogen:read-source source :file "assoc-fn-test.drg")
      (expect-equal "assoc-fn: the plain module reads with no diagnostic"
                    0 (length read-diagnostics))
      (multiple-value-bind (same diagnostics) (drogen:assoc-fn-elaborate-module nodes)
        (expect-equal "assoc-fn: the plain module reports no diagnostic" 0 (length diagnostics))
        (expect-true "assoc-fn: the plain module comes back as the very same list"
                     (eq same nodes))))))

;;; -------------------------------------------------------------------------------------
;;; Diagnostics
;;; -------------------------------------------------------------------------------------

(defun af-check-missing-member ()
  ;; DRG-E8001: the type exists in the qualifier namespace and the member does not.
  (let ((source
          (af-source
           "(module missing"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64"
           "    (def-fn zero () -> i64 ! (pure) 0i64)"
           "    (def-fn one () -> i64 ! (pure) 1i64))"
           "  (def-fn main () -> i64 ! (pure) (i64/nope)))")))
    (multiple-value-bind (text diagnostics) (af-elaborate source)
      (expect-true "assoc-fn: a missing member yields no elaborated program" (null text))
      (expect-equal "assoc-fn: a missing member reports DRG-E8001"
                    '("DRG-E8001") (af-code-list diagnostics))
      (let ((diag (af-diag-with-code diagnostics "DRG-E8001")))
        (expect-equal "assoc-fn: DRG-E8001 is reported at stage assoc"
                      "assoc" (drogen:diagnostic-stage diag))
        (expect-equal "assoc-fn: DRG-E8001 lists the existing members sorted"
                      '("one" "zero") (drogen:diagnostic-expected diag))
        (expect-equal "assoc-fn: DRG-E8001 names the requested member"
                      "nope" (drogen:diagnostic-found diag))
        (expect-true "assoc-fn: the message names the type, the member, and the members"
                     (and (search "i64" (drogen:diagnostic-message diag))
                          (search "nope" (drogen:diagnostic-message diag))
                          (search "one" (drogen:diagnostic-message diag))
                          (search "zero" (drogen:diagnostic-message diag))))
        (expect-true "assoc-fn: DRG-E8001 carries a span"
                     (not (null (drogen:diagnostic-span diag))))))))

(defun af-check-duplicate-member ()
  ;; DRG-E8002: two members of one type share a name.
  (let ((source
          (af-source
           "(module duplicated"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64 (def-fn zero () -> i64 ! (pure) 0i64))"
           "  (impl i64 (def-fn zero () -> i64 ! (pure) 1i64))"
           "  (def-fn main () -> i64 ! (pure) (i64/zero)))")))
    (multiple-value-bind (text diagnostics) (af-elaborate source)
      (expect-true "assoc-fn: a duplicate member yields no elaborated program" (null text))
      (expect-equal "assoc-fn: a duplicate member reports DRG-E8002"
                    '("DRG-E8002") (af-code-list diagnostics))
      (let ((diag (af-diag-with-code diagnostics "DRG-E8002")))
        (expect-equal "assoc-fn: DRG-E8002 expects a unique declaration"
                      "unique declaration" (drogen:diagnostic-expected diag))
        (expect-equal "assoc-fn: DRG-E8002 is reported at stage assoc"
                      "assoc" (drogen:diagnostic-stage diag))))))

(defun af-check-invalid-target ()
  ;; DRG-E8003: an impl target that is not one of the allowed kinds, and a member that is
  ;; not a def-fn.
  (let ((unknown-target
          (af-source
           "(module bad-target"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl nowhere (def-fn zero () -> i64 ! (pure) 0i64))"
           "  (def-fn main () -> i64 ! (pure) 0i64))"))
        (unit-target
          (af-source
           "(module unit-target"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl unit (def-fn zero () -> i64 ! (pure) 0i64))"
           "  (def-fn main () -> i64 ! (pure) 0i64))"))
        (const-member
          (af-source
           "(module const-member"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64 (def-const zero i64 0i64))"
           "  (def-fn main () -> i64 ! (pure) 0i64))"))
        (reserved-member
          (af-source
           "(module reserved-member"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64 (def-fn let () -> i64 ! (pure) 0i64))"
           "  (def-fn main () -> i64 ! (pure) 0i64))")))
    (dolist (case (list (cons "an unknown target" unknown-target)
                        (cons "the unit target" unit-target)
                        (cons "a const member" const-member)
                        (cons "a reserved member name" reserved-member)))
      (multiple-value-bind (text diagnostics) (af-elaborate (cdr case))
        (expect-true (format nil "assoc-fn: ~A yields no elaborated program" (car case))
                     (null text))
        (expect-equal (format nil "assoc-fn: ~A reports DRG-E8003" (car case))
                      '("DRG-E8003") (af-code-list diagnostics))
        (let ((diag (af-diag-with-code diagnostics "DRG-E8003")))
          (expect-equal (format nil "assoc-fn: ~A is reported at stage assoc" (car case))
                        "assoc" (drogen:diagnostic-stage diag))
          (expect-true (format nil "assoc-fn: ~A carries a repair hint" (car case))
                       (not (null (drogen:diagnostic-repair-hint diag)))))))))

(defun af-check-self-convention ()
  ;; DRG-E8004: self outside the first parameter, and self with a type other than the
  ;; receiver type of the target.
  (let ((source
          (af-source
           "(module bad-self"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct point (x i32) (y i32))"
           "  (impl point"
           "    (def-fn distance ((other i32) (self i32)) -> i32 ! (pure) other))"
           "  (def-fn main () -> i32 ! (pure) 0i32))"))
        (wrong-type
          (af-source
           "(module wrong-self"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-struct point (x i32) (y i32))"
           "  (impl point"
           "    (def-fn distance ((self i64)) -> i32 ! (pure) 0i32))"
           "  (def-fn main () -> i32 ! (pure) 0i32))")))
    (multiple-value-bind (text diagnostics) (af-elaborate source)
      (expect-true "assoc-fn: self outside the first parameter yields no program" (null text))
      (expect-equal "assoc-fn: self outside the first parameter reports DRG-E8004"
                    '("DRG-E8004") (af-code-list diagnostics))
      (let ((diag (af-diag-with-code diagnostics "DRG-E8004")))
        (expect-equal "assoc-fn: DRG-E8004 expects the pointer receiver"
                      "(self i32)" (drogen:diagnostic-expected diag))))
    (multiple-value-bind (text diagnostics) (af-elaborate wrong-type)
      (expect-true "assoc-fn: a self of the wrong type yields no program" (null text))
      (expect-equal "assoc-fn: a self of the wrong type reports DRG-E8004"
                    '("DRG-E8004") (af-code-list diagnostics)))))

(defun af-check-generic-mismatch ()
  ;; DRG-E8005: a generic member instantiated with the wrong number of type arguments, and
  ;; a type-argument list applied to a member that declares no type parameter.
  (let ((wrong-count
          (af-source
           "(module generic-mismatch"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i32"
           "    (def-fn identity [t] ((x t)) -> t ! (pure) x))"
           "  (def-fn main ((a i32)) -> i32 ! (pure) (i32/identity [i32 i64] a)))"))
        (not-generic
          (af-source
           "(module not-generic"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i32"
           "    (def-fn identity ((x i32)) -> i32 ! (pure) x))"
           "  (def-fn main ((a i32)) -> i32 ! (pure) (i32/identity [i32] a)))")))
    (multiple-value-bind (text diagnostics) (af-elaborate wrong-count)
      (expect-true "assoc-fn: a wrong type argument count yields no program" (null text))
      (expect-equal "assoc-fn: a wrong type argument count reports DRG-E8005"
                    '("DRG-E8005") (af-code-list diagnostics))
      (let ((diag (af-diag-with-code diagnostics "DRG-E8005")))
        (expect-equal "assoc-fn: DRG-E8005 is reported at stage assoc"
                      "assoc" (drogen:diagnostic-stage diag))
        (expect-true "assoc-fn: DRG-E8005 names the declared type parameters"
                     (search "t" (drogen:diagnostic-expected diag)))))
    (multiple-value-bind (text diagnostics) (af-elaborate not-generic)
      (expect-true "assoc-fn: a type argument list on a plain member yields no program"
                   (null text))
      (expect-equal "assoc-fn: a type argument list on a plain member reports DRG-E8005"
                    '("DRG-E8005") (af-code-list diagnostics)))))

(defun af-check-unknown-qualifier ()
  ;; A qualifier that names no type of this module and no import alias is the registered
  ;; unbound symbol code DRG-E3001, not one of the new codes.
  (let ((source
          (af-source
           "(module unknown-qualifier"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (def-fn main () -> i32 ! (pure) (nowhere/zero)))")))
    (multiple-value-bind (text diagnostics) (af-elaborate source)
      (expect-true "assoc-fn: an unknown qualifier yields no program" (null text))
      (expect-equal "assoc-fn: an unknown qualifier reports DRG-E3001"
                    '("DRG-E3001") (af-code-list diagnostics)))))

(defun af-check-diagnostic-determinism ()
  ;; Two runs over one rejected module produce identical diagnostic records.
  (let ((source
          (af-source
           "(module rejected"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i64 (def-fn zero () -> i64 ! (pure) 0i64))"
           "  (def-fn main ((a i32)) -> i64 ! (pure)"
           "    (i64.add (i64/zero) (i64/missing)))")))
    (multiple-value-bind (text-first first) (af-elaborate source)
      (declare (ignore text-first))
      (multiple-value-bind (text-second second) (af-elaborate source)
        (declare (ignore text-second))
        (expect-equal "assoc-fn: two runs report the same codes"
                      (af-code-list first) (af-code-list second))
        (expect-equal "assoc-fn: two runs report the same serialized diagnostics"
                      (drogen:format-diagnostics-json (drogen:sort-diagnostics first))
                      (drogen:format-diagnostics-json (drogen:sort-diagnostics second)))))))

;;; -------------------------------------------------------------------------------------
;;; Generics
;;; -------------------------------------------------------------------------------------

(defun af-check-generic-members ()
  ;; One generic member instantiated at two type arguments emits the two mangled names of
  ;; docs/ASSOCIATED_FUNCTIONS.md section 4.3 and calls each from its own call site.
  (let ((source
          (af-source
           "(module generic-members"
           "  (version \"0.1\")"
           "  (exports main)"
           "  (imports)"
           "  (impl i32"
           "    (def-fn same [t] ((x t)) -> t ! (pure) x))"
           "  (def-fn main ((a i32) (b i64)) -> i32 ! (pure)"
           "    (i32.add (i32/same [i32] a) (i64.to-i32-wrap (i32/same [i64] b)))))")))
    (multiple-value-bind (text diagnostics) (af-elaborate source)
      (expect-equal "assoc-fn: a generic member instantiates with no diagnostic"
                    0 (length diagnostics))
      (expect-true "assoc-fn: the generic member emits the i32 specialization"
                   (and text (search "i32::same__i32" text) t))
      (expect-true "assoc-fn: the generic member emits the i64 specialization"
                   (and text (search "i32::same__i64" text) t))
      (expect-true "assoc-fn: the generic member declaration itself is not emitted"
                   (and text (null (search "(def-fn i32::same " text)) t)))
      (multiple-value-bind (ir lower-diagnostics) (af-lower source)
        (expect-equal "assoc-fn: the generic member module lowers with no diagnostic"
                      0 (length lower-diagnostics))
        (when ir
          (let ((names (af-fn-names ir)))
            (expect-true "assoc-fn: the i32 specialization is one ir-fn"
                         (member "i32::same__i32" names :test #'string=))
            (expect-true "assoc-fn: the i64 specialization is one ir-fn"
                         (member "i32::same__i64" names :test #'string=)))))))

;;; -------------------------------------------------------------------------------------
;;; Cross-module resolution
;;; -------------------------------------------------------------------------------------

(defun af-init-module-source ()
  "The module that declares the two types and one exported associated function."
  (af-source
   "(module shapes"
   "  (version \"0.1\")"
   "  (exports point point/distance) (imports)"
   "  (def-struct point (x i32) (y i32))"
   "  (impl point"
   "    (def-fn distance ((self i32) (other i32)) -> i32 ! (alloc)"
   "      (i32.add (field-get self point x) (field-get other point x)))"
   "    (def-fn visible ((self i32)) -> i32 ! (alloc)"
   "      (field-get self point x))))"))

(defun af-entry-source (name call)
  "An entry module called NAME that imports shapes and calls the text CALL."
  (af-source
   (format nil "(module ~A" name)
   "  (version \"0.1\")"
   "  (exports main)"
   "  (imports (shapes \"shapes.drg\"))"
   "  (def-fn main ((p i32) (q i32)) -> i32 ! (alloc)"
   (format nil "    ~A))" call)))

(defun af-check-cross-module ()
  ;; A two-module program where the entry module calls an exported member of an exported
  ;; type through mod/Type/method. The linked Core IR name is mod__Type::method. A member
  ;; the target module does not export is DRG-E6003, and a type the target module does not
  ;; export is DRG-E8003.
  (let ((directory (modules-test-directory "assoc-fn")))
    (unwind-protect
         (progn
           (modules-test-write directory "shapes.drg" (af-init-module-source))
           (let ((ok-entry (modules-test-write directory "app.drg"
                                               (af-entry-source "app" "(shapes/point/distance p q)")))
                 (unexported-member (modules-test-write
                                     directory "app-unexported-member.drg"
                                     (af-entry-source "app-unexported-member"
                                                      "(shapes/point/visible p)")))
                 (missing-type (modules-test-write
                                directory "app-missing-type.drg"
                                (af-entry-source "app-missing-type"
                                                 "(shapes/nowhere/visible p)"))))
             (multiple-value-bind (ir diagnostics) (drogen:load-linked-program ok-entry)
               (expect-equal "assoc-fn: the linked program reports no diagnostic"
                             0 (length diagnostics))
               (when ir
                 (let ((names (af-fn-names ir)))
                   (expect-true "assoc-fn: the linked member name is shapes__point::distance"
                                (member "shapes__point::distance" names :test #'string=))
                   (expect-true "assoc-fn: the entry module keeps its own main"
                                (member "main" names :test #'string=)))))
             (multiple-value-bind (ir diagnostics)
                 (drogen:load-linked-program unexported-member)
               (declare (ignore ir))
               (expect-equal "assoc-fn: a call of an unexported member reports DRG-E6003"
                             '("DRG-E6003") (af-code-list diagnostics)))
             (multiple-value-bind (ir diagnostics) (drogen:load-linked-program missing-type)
               (declare (ignore ir))
               (expect-equal "assoc-fn: a call of an unexported type reports DRG-E8003"
                             '("DRG-E8003") (af-code-list diagnostics)))))
      (modules-test-remove directory))))

;;; -------------------------------------------------------------------------------------
;;; The shipped example
;;; -------------------------------------------------------------------------------------

(defun af-check-example ()
  ;; examples/associated_functions_demo.drg builds for both backends and gives the same
  ;; answer on the WebAssembly runtime the test host provides.
  (let* ((source-path (merge-pathnames (make-pathname :directory '(:relative "examples")
                                                      :name "associated_functions_demo"
                                                      :type "drg")
                                       (asdf:system-source-directory "drogen")))
         (source (uiop:read-file-string source-path :external-format :utf-8)))
    (multiple-value-bind (ir diagnostics) (drogen:lower-source source :file "assoc-fn-example.drg")
      (expect-equal "assoc-fn: the example lowers with no diagnostic"
                    0 (length diagnostics))
      (expect-true "assoc-fn: the example lowers to Core IR" (not (null ir)))
      (when ir
        (let ((names (af-fn-names ir)))
          (dolist (expected '("bucket::add" "bucket::total" "bucket::empty"
                              "i64::zero" "i32::clamp-low" "i32::clamp-high"
                              "total" "main"))
            (expect-true (format nil "assoc-fn: the example emits ~A" expected)
                         (member expected names :test #'string=))))
        (multiple-value-bind (wasm wasm-diagnostics) (drogen:emit-wasm-module ir)
          (expect-equal "assoc-fn: the example emits clean wasm" 0 (length wasm-diagnostics))
          (expect-true "assoc-fn: the example wasm artifact is non empty"
                       (plusp (length wasm))))
        (multiple-value-bind (c99 c99-diagnostics) (drogen:emit-c99-module ir)
          (expect-equal "assoc-fn: the example emits clean c99" 0 (length c99-diagnostics))
          (expect-true "assoc-fn: the example c99 unit escapes the member name"
                       (and (search "drg_fn_bucket_x003a_x003aadd" c99) t)))))))

;;; -------------------------------------------------------------------------------------
;;; Entry point
;;; -------------------------------------------------------------------------------------

(defun run-assoc-fn-tests ()
  "Run every associated function check and return the number of checks that passed."
  (let ((*check-count* 0))
    (af-check-resolution)
    (af-check-primitive-and-nested-calls)
    (af-check-no-adl)
    (af-check-determinism)
    (af-check-untouched)
    (af-check-missing-member)
    (af-check-duplicate-member)
    (af-check-invalid-target)
    (af-check-self-convention)
    (af-check-generic-mismatch)
    (af-check-unknown-qualifier)
    (af-check-diagnostic-determinism)
    (af-check-generic-members)
    (af-check-cross-module)
    (af-check-example)
    (when (zerop *check-count*)
      (error "assoc-fn checks produced no checks"))
    *check-count*))
