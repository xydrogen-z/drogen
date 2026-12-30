;;;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Build a standalone Drogen executable image (#47).
;;;
;;; Usage:
;;;   DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp
;;;
;;; DROGEN_OUT names the output path and defaults to "build/drogen". The script loads the
;;; drogen ASDF system, creates the parent directory of the output path when it is missing,
;;; and dumps a self-contained SBCL executable image whose toplevel is a zero argument
;;; wrapper around drogen:main, so the produced binary accepts the same subcommands as the
;;; in-process command line driver.

(require :asdf)

(push (truename ".") asdf:*central-registry*)

(asdf:load-system "drogen")

(defun build-cli-output-path ()
  "The path the standalone image is written to, from DROGEN_OUT or the default path."
  (let ((env (uiop:getenv "DROGEN_OUT")))
    (if (and env (> (length env) 0))
        env
        "build/drogen")))

(let* ((out (build-cli-output-path))
       (out-pathname (uiop:parse-native-namestring out)))
  (ensure-directories-exist out-pathname)
  (sb-ext:save-lisp-and-die out-pathname
                            :executable t
                            :toplevel (lambda ()
                                        (drogen:main))
                            :save-runtime-options t))
