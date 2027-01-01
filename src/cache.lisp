;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Incremental content addressed build cache (#110).
;;;
;;; This module is pure ANSI Common Lisp with zero external dependencies. It provides a
;;; deterministic, content addressed store for compiler artifacts:
;;;
;;;   cache-key          the SHA-256 digest of the compiler version, the target name, the
;;;                      linear memory page ceiling, the fuel metering budget, and the
;;;                      source text, as 64 lower case hex digits
;;;   cache-lookup       the path of the artifact stored under one key, or NIL
;;;   cache-store        write one artifact under one key, atomically
;;;   cache-clear        remove every artifact the cache itself wrote under one directory
;;;
;;; The key is a pure function of its inputs, so a cache hit can only ever return the
;;; exact bytes an unconditional build would have emitted: the same source text, the
;;; same target, and the same compiler version map to the same key and therefore to the
;;; same artifact. Any change to the source text changes the key, so a stale artifact is
;;; never returned for a modified source. Nothing here depends on hash table order,
;;; locale, time, or the host file system layout; the only host state read is the
;;; DROGEN_CACHE_DIR environment variable, which names the cache directory.

;;; -------------------------------------------------------------------------------------
;;; Cache directory
;;; -------------------------------------------------------------------------------------

(defparameter *cache-default-directory* "build/cache/"
  "The cache directory used when DROGEN_CACHE_DIR is unset.")

(defun cache-default-directory ()
  "The default cache directory: the DROGEN_CACHE_DIR environment variable when it is set
and non-empty, and build/cache/ otherwise. Returned as a string."
  (let ((configured (uiop:getenv "DROGEN_CACHE_DIR")))
    (if (and configured (> (length configured) 0))
        configured
        *cache-default-directory*)))

;;; -------------------------------------------------------------------------------------
;;; Keys
;;; -------------------------------------------------------------------------------------

(defun cache-text (value)
  "VALUE as a string."
  (if (stringp value) value (format nil "~A" value)))

(defun cache-opt-part (opt)
  "The bytes the optimization level OPT contributes to one cache key, as the canonical
level text of docs/SSA_OPTIMIZER.md section 2.4 followed by a newline, or the empty
string when OPT names the default level. A NIL OPT, an empty OPT, and the canonical O0
text all contribute nothing, so a build without a level flag, a build with an explicit
-O0, and every key of a build from before issue #189 all stay the same key."
  (let ((text (and opt (cache-text opt))))
    (if (and text (> (length text) 0) (not (string= text "O0")))
        (concatenate 'string text (string #\Newline))
        "")))

(defun cache-key (source-text target &key version max-mem max-fuel contracts opt)
  "The 64 character lower case SHA-256 digest of the compiler VERSION, the TARGET name,
the MAX-MEM linear memory page ceiling, the MAX-FUEL metering budget, the CONTRACTS
lowering mode, the OPT optimization level, and the SOURCE-TEXT, joined by newline
bytes. VERSION defaults to the
drogen version, so a compiler release that changes emission never reuses an older
artifact, and MAX-MEM is part of the key because the ceiling is written into the emitted
artifact, so two builds of one source with different --max-mem limits can never share an
artifact. MAX-FUEL is part of the key for the same reason: a metered build emits the fuel
global and one tick per function entry and loop body, so it can never share an artifact
with the unmetered build of the same source. MAX-MEM is a page count, and NIL records no
ceiling as 0; a MAX-FUEL of NIL records an unmetered build as 0, and a budget is always
positive, so the two cases can never collide. CONTRACTS is the contract lowering mode of
issue #77 when given; a NIL CONTRACTS leaves the key of a build without contract clauses
unchanged. OPT is the canonical optimization level text of issue #189, one of O1, O2, or
Os, and joins the digest only when it is not the default O0, so a NIL OPT, an explicit
-O0, and a build without a level flag all share one key."
  (let ((version-text (cache-text (or version (version))))
        (target-text (cache-text target))
        (memory-text (cache-text (or max-mem 0)))
        (fuel-text (cache-text (or max-fuel 0)))
        (contracts-part (if contracts
                            (concatenate 'string (cache-text contracts) (string #\Newline))
                            ""))
        (opt-part (cache-opt-part opt))
        (source (cache-text source-text)))
    (query-sha256-hex (concatenate 'string
                                   version-text
                                   (string #\Newline)
                                   target-text
                                   (string #\Newline)
                                   memory-text
                                   (string #\Newline)
                                   fuel-text
                                   (string #\Newline)
                                   contracts-part
                                   opt-part
                                   source))))

;;; -------------------------------------------------------------------------------------
;;; Paths
;;; -------------------------------------------------------------------------------------

(defparameter *cache-artifact-type* "art"
  "The file type of every artifact the cache writes.")

(defun cache-safe-segment (name)
  "NAME reduced to the lower case alphanumeric segment used as a cache subdirectory.
Every character that is not a letter or a digit becomes a hyphen, so a target name can
never escape the cache directory."
  (let ((text (string-downcase (cache-text name))))
    (with-output-to-string (out)
      (loop for ch across text
            do (write-char (if (alphanumericp ch) ch #\-) out)))))

(defun cache-base-directory (cache-dir)
  "CACHE-DIR as an absolute directory pathname. A relative CACHE-DIR is resolved against
  the current working directory once here, so every path this module hands to the file
  system is absolute."
  (let ((directory (uiop:ensure-directory-pathname cache-dir)))
    (if (uiop:absolute-pathname-p directory)
        directory
        (merge-pathnames directory (uiop:getcwd)))))

(defun cache-artifact-path (cache-dir key target)
  "The path of the artifact stored under KEY for TARGET inside CACHE-DIR."
  (merge-pathnames (make-pathname :directory (list :relative (cache-safe-segment target))
                                  :name (cache-text key)
                                  :type *cache-artifact-type*)
                   (cache-base-directory cache-dir)))

(defun cache-owned-file-p (path)
  "True when PATH names a file the cache itself wrote, either an artifact or a
temporary file left behind by an interrupted store."
  (let ((type (pathname-type path))
        (prefix *cache-artifact-type*))
    (and (stringp type)
         (>= (length type) (length prefix))
         (string= prefix (subseq type 0 (length prefix))))))

;;; -------------------------------------------------------------------------------------
;;; Bytes
;;; -------------------------------------------------------------------------------------

(defun cache-read-bytes (path)
  "The octets of the file PATH, or NIL when PATH cannot be read."
  (handler-case
      (with-open-file (stream path :direction :input :element-type '(unsigned-byte 8))
        (let* ((length (file-length stream))
               (buffer (make-array length :element-type '(unsigned-byte 8))))
          (read-sequence buffer stream)
          buffer))
    (error () nil)))

(defun cache-write-bytes (value path)
  "Write VALUE, a byte vector or a string, to PATH and return PATH. A string is written
as UTF-8 text, so a text artifact round trips byte for byte."
  (with-open-file (stream path
                          :direction :output
                          :element-type '(unsigned-byte 8)
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (if (stringp value)
        (dolist (octet (query-utf8-octets value))
          (write-byte octet stream))
        (let ((n (length value)))
          (loop for i from 0 below n
                do (write-byte (aref value i) stream)))))
  path)

;;; -------------------------------------------------------------------------------------
;;; Lookup, store, clear
;;; -------------------------------------------------------------------------------------

(defun cache-lookup (cache-dir key target)
  "The path of the artifact stored under KEY for TARGET in CACHE-DIR, or NIL when no such
artifact exists or it is empty."
  (let ((path (cache-artifact-path cache-dir key target)))
    (when (probe-file path)
      (let ((bytes (cache-read-bytes path)))
        (when (and bytes (> (length bytes) 0))
          path)))))

(defvar *cache-temp-counter* 0
  "Counter that makes every temporary store name unique inside one process.")

(defun cache-temp-path (final-path)
  "A fresh temporary path in the same directory as FINAL-PATH."
  (make-pathname :name (pathname-name final-path)
                 :type (format nil "~A.tmp~D-~D"
                               *cache-artifact-type*
                               (get-universal-time)
                               (incf *cache-temp-counter*))
                 :defaults final-path))

(defun cache-store (cache-dir key target bytes-or-string)
  "Store BYTES-OR-STRING under KEY for TARGET in CACHE-DIR and return the artifact path.
The bytes are written to a temporary file in the artifact directory and renamed onto the
artifact path, so a reader never observes a partially written artifact."
  (let* ((path (cache-artifact-path cache-dir key target))
         (temp (cache-temp-path path)))
    (ensure-directories-exist path)
    (cache-write-bytes bytes-or-string temp)
    (uiop:rename-file-overwriting-target temp path)
    path))

(defun cache-clear (cache-dir)
  "Remove every artifact the cache wrote under CACHE-DIR and return how many files were
removed. Only files inside CACHE-DIR whose type starts with art, the artifact naming of
this module, are deleted, and the emptied target subdirectories are removed too, so
nothing outside CACHE-DIR is ever touched."
  (let ((base (cache-base-directory cache-dir))
        (removed 0))
    (when (probe-file base)
      (let ((wild (merge-pathnames (make-pathname :directory '(:relative :wild-inferiors)
                                                  :name :wild
                                                  :type :wild)
                                   base)))
        (dolist (file (directory wild))
          (when (and (cache-owned-file-p file)
                     (ignore-errors (delete-file file) t))
            (incf removed))))
      (dolist (group (uiop:subdirectories base))
        (ignore-errors (uiop:delete-empty-directory group))))
    removed))
