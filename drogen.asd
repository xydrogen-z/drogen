;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(asdf:defsystem "drogen"
  :license "AGPL-3.0-or-later"
  :serial t
  :components ((:file "src/package"))
  :in-order-to ((test-op (test-op "drogen/tests"))))

(asdf:defsystem "drogen/tests"
  :depends-on ("drogen")
  :serial t
  :components ((:file "tests/package")
               (:file "tests/suite"))
  :perform (test-op (o s)
             (uiop:symbol-call :drogen/tests :run)))
