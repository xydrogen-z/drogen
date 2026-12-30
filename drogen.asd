;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(asdf:defsystem "drogen"
  :license "AGPL-3.0-or-later"
  :serial t
  :components ((:file "src/package")
               (:file "src/diagnostics")
               (:file "src/diagnostics-format")
               (:file "src/reader/ast")
               (:file "src/reader/reader")
               (:file "src/printer/printer")
               (:file "src/expander/expander")
               (:file "src/checker/ir-checker")
               (:file "src/backend/wasm/wasm-emitter"))
  :in-order-to ((test-op (test-op "drogen/tests"))))

(asdf:defsystem "drogen/tests"
  :depends-on ("drogen")
  :serial t
  :components ((:file "tests/package")
               (:file "tests/reader-printer-tests")
               (:file "tests/checker-tests")
               (:file "tests/wasm-backend-tests")
               (:file "tests/conformance-tests")
               (:file "tests/diagnostics-format-tests")
               (:file "tests/expander-tests")
               (:file "tests/suite"))
  :perform (test-op (o s)
             (uiop:symbol-call :drogen/tests :run)))
