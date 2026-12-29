;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(defpackage #:drogen
  (:use #:cl)
  (:export #:version))

(in-package #:drogen)

(defparameter *version* "0.1.0-dev")

(defun version ()
  *version*)
