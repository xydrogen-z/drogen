;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen/tests)

;;; Tests for the content addressed build cache (#110).
;;;
;;; The cache key tests are pure functions of their arguments. The store, lookup, and
;;; clear tests run against a fresh temporary directory per test, and the driver tests
;;; drive drogen:cli-run in process with captured output streams, so the whole cached
;;; build path is exercised without spawning a subprocess. Every test removes the
;;; temporary directory it created, whether it passed or not.

;;; -------------------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------------------

(defparameter *cache-test-source-a*
  (concatenate 'string
               "(module cache-demo" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports add)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn add ((a i32) (b i32)) -> i32 ! (pure)" (string #\Newline)
               "    (i32.add a b)))" (string #\Newline))
  "A small surface module that every backend accepts.")

(defparameter *cache-test-source-b*
  (concatenate 'string
               "(module cache-demo" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports add)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn add ((a i32) (b i32)) -> i32 ! (pure)" (string #\Newline)
               "    (i32.sub a b)))" (string #\Newline))
  "A second surface module that differs from the first in one operator.")

(defparameter *cache-test-source-mem*
  (concatenate 'string
               "(module cache-mem" (string #\Newline)
               "  (version \"0.1\")" (string #\Newline)
               "  (exports size)" (string #\Newline)
               "  (imports)" (string #\Newline)
               "  (def-fn size ((n i32)) -> i32 ! (alloc)" (string #\Newline)
               "    (alloc-bytes n)))" (string #\Newline))
  "A surface module whose linear memory ceiling is written into both backends, so two builds
   of it with different --max-mem limits emit different artifacts.")

(defparameter *cache-test-missing-key*
  (concatenate 'string
               (make-string 32 :initial-element #\a)
               (make-string 32 :initial-element #\b))
  "A well formed digest no cache can hold.")

(defun cache-test-invoke (args)
  "Run drogen:cli-run on ARGS and return (values code out-text err-text)."
  (let ((out (make-string-output-stream))
        (err (make-string-output-stream)))
    (let ((code (drogen:cli-run args :out out :err err)))
      (values code
              (get-output-stream-string out)
              (get-output-stream-string err)))))

(defun cache-test-expect (label expected actual)
  "Count one check and signal unless EXPECTED is equal to ACTUAL."
  (unless (equal expected actual)
    (error "cache test ~A failed: expected ~S but got ~S" label expected actual))
  1)

(defun cache-test-expect-true (label value)
  "Count one check and signal unless VALUE is true."
  (unless value
    (error "cache test ~A failed: expected a true value" label))
  1)

(defun cache-test-temp-directory (label)
  "Create and return a fresh unique temporary directory for one cache test."
  (let ((root (uiop:temporary-directory))
        (stamp (get-universal-time)))
    (loop for attempt from 0
          for name = (format nil "drogen-cache-test-~A-~D-~D" label stamp attempt)
          for directory = (merge-pathnames (make-pathname :directory (list :relative name)) root)
          unless (probe-file directory)
            do (ensure-directories-exist directory)
               (return directory))))

(defun cache-test-delete-directory (directory)
  "Delete DIRECTORY and every file under it, ignoring every error."
  (ignore-errors
    (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore)))

(defun cache-test-write-utf8 (text path)
  "Write TEXT to PATH as a UTF-8 file and return PATH."
  (with-open-file (stream path
                          :direction :output
                          :external-format :utf-8
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-string text stream))
  path)

(defun cache-test-bytes (path)
  "The octets of PATH, or NIL when PATH cannot be read."
  (handler-case
      (with-open-file (stream path :direction :input :element-type '(unsigned-byte 8))
        (let* ((length (file-length stream))
               (buffer (make-array length :element-type '(unsigned-byte 8))))
          (read-sequence buffer stream)
          buffer))
    (error () nil)))

(defun cache-test-same-bytes-p (first-path second-path)
  "True when the two files hold exactly the same octets."
  (let ((first-bytes (cache-test-bytes first-path))
        (second-bytes (cache-test-bytes second-path)))
    (and first-bytes second-bytes (equalp first-bytes second-bytes))))

(defun cache-test-cli-key (source-text target)
  "The cache key a drogen build of SOURCE-TEXT for TARGET computes with the default
   linear memory page ceiling, which is the ceiling a build without --max-mem uses."
  (drogen:cache-key source-text target :max-mem 16 :contracts "check"))

(defun cache-test-utf8-text (path)
  "The UTF-8 text of PATH, or NIL when PATH cannot be read."
  (handler-case (uiop:read-file-string path :external-format :utf-8)
    (error () nil)))

;;; -------------------------------------------------------------------------------------
;;; Keys
;;; -------------------------------------------------------------------------------------

(defun cache-test-key-determinism ()
  "The key of one source and target is stable and well formed."
  (let ((key (drogen:cache-key *cache-test-source-a* "wasm")))
    (+ (cache-test-expect "cache key is stable"
                          key
                          (drogen:cache-key *cache-test-source-a* "wasm"))
       (cache-test-expect "cache key is stable across an explicit version"
                          key
                          (drogen:cache-key *cache-test-source-a* "wasm"
                                            :version (drogen:version)))
       (cache-test-expect "cache key length" 64 (length key))
       (cache-test-expect-true "cache key is lower case hex"
                               (and (string= key (string-downcase key))
                                    (every (lambda (ch) (not (null (digit-char-p ch 16))))
                                           key))))))

(defun cache-test-key-sensitivity ()
  "The key changes with the source, the target, the version, and the field order."
  (let ((key (drogen:cache-key *cache-test-source-a* "wasm")))
    (+ (cache-test-expect-true "cache key is sensitive to the source"
                               (not (string= key
                                             (drogen:cache-key *cache-test-source-b* "wasm"))))
       (cache-test-expect-true "cache key is sensitive to the target"
                               (not (string= key
                                             (drogen:cache-key *cache-test-source-a* "c"))))
       (cache-test-expect-true "cache key is sensitive to the version"
                               (not (string= key
                                             (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :version "0.0.1"))))
       (cache-test-expect-true "cache key is sensitive to the max-mem ceiling"
                               (not (string= (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :max-mem 16)
                                             (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :max-mem 32))))
       (cache-test-expect-true "cache key separates the version, target, and source fields"
                               (not (string= (drogen:cache-key "source" "target"
                                                               :version "version")
                                             (drogen:cache-key "version" "target"
                                                               :version "source")))))))

;;; -------------------------------------------------------------------------------------
;;; Store, lookup, and clear
;;; -------------------------------------------------------------------------------------

(defun cache-test-store-roundtrip ()
  "A binary wasm artifact and a text c artifact both round trip through the cache."
  (let ((directory (cache-test-temp-directory "store"))
        (checks 0))
    (unwind-protect
         (let* ((wasm-key (drogen:cache-key *cache-test-source-a* "wasm"))
                (wasm-bytes (vector 0 97 255 1 2 3 128))
                (wasm-path (drogen:cache-store directory wasm-key "wasm" wasm-bytes))
                (wasm-hit (drogen:cache-lookup directory wasm-key "wasm"))
                (c-key (drogen:cache-key *cache-test-source-a* "c"))
                (c-text (concatenate 'string "int drg_fn_add(int a, int b) {"
                                     (string #\Newline)
                                     "  return a + b;" (string #\Newline)
                                     "}" (string #\Newline)))
                (c-path (drogen:cache-store directory c-key "c" c-text))
                (c-hit (drogen:cache-lookup directory c-key "c")))
           (incf checks (cache-test-expect-true "cache-store returns the artifact path"
                                                (and wasm-path (probe-file wasm-path))))
           (incf checks (cache-test-expect-true "cache-lookup finds the stored artifact"
                                                (and wasm-hit (probe-file wasm-hit))))
           (incf checks (cache-test-expect-true "stored binary bytes round trip"
                                                (equalp wasm-bytes (cache-test-bytes wasm-hit))))
           (incf checks (cache-test-expect-true "cache-store keeps a text artifact"
                                                (and c-path (probe-file c-path))))
           (incf checks (cache-test-expect "stored text round trips"
                                           c-text
                                           (cache-test-utf8-text c-hit)))
           (incf checks (cache-test-expect "cache-lookup misses an unknown key"
                                           nil
                                           (drogen:cache-lookup directory
                                                                *cache-test-missing-key*
                                                                "wasm")))
           (incf checks (cache-test-expect "cache-lookup misses a key of another target"
                                           nil
                                           (drogen:cache-lookup directory wasm-key "c"))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-clear ()
  "cache-clear removes the stored artifacts and leaves nothing behind."
  (let ((directory (cache-test-temp-directory "clear"))
        (checks 0))
    (unwind-protect
         (let* ((wasm-key (drogen:cache-key *cache-test-source-a* "wasm"))
                (c-key (drogen:cache-key *cache-test-source-a* "c")))
           (drogen:cache-store directory wasm-key "wasm" (vector 1 2 3))
           (drogen:cache-store directory c-key "c" "(void)0;")
           (incf checks (cache-test-expect "cache-clear removes every artifact"
                                           2
                                           (drogen:cache-clear directory)))
           (incf checks (cache-test-expect "cache-lookup misses after cache-clear"
                                           nil
                                           (drogen:cache-lookup directory wasm-key "wasm")))
           (incf checks (cache-test-expect "cache-lookup misses the text artifact after clear"
                                           nil
                                           (drogen:cache-lookup directory c-key "c")))
           (incf checks (cache-test-expect "cache-clear on a cleared cache removes nothing"
                                           0
                                           (drogen:cache-clear directory)))
           (incf checks (cache-test-expect "cache-clear of a missing directory removes nothing"
                                           0
                                           (drogen:cache-clear
                                            (merge-pathnames "missing/" directory)))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-default-directory ()
  "The default cache directory is a non-empty name."
  (cache-test-expect-true "cache default directory is a non-empty string"
                          (let ((name (drogen:cache-default-directory)))
                            (and (stringp name) (> (length name) 0)))))

;;; -------------------------------------------------------------------------------------
;;; Driver integration
;;; -------------------------------------------------------------------------------------

(defun cache-test-build-hit (target)
  "Build the same source twice for TARGET: the second build is a cache hit that
   reproduces the bytes of the first byte for byte."
  (let ((directory (cache-test-temp-directory (format nil "build-~A" target)))
        (checks 0))
    (unwind-protect
         (let* ((source (merge-pathnames "source.drg" directory))
                (cold (merge-pathnames "cold.out" directory))
                (warm (merge-pathnames "warm.out" directory))
                (cache-dir (merge-pathnames "cache/" directory))
                (key (cache-test-cli-key *cache-test-source-a* target)))
           (cache-test-write-utf8 *cache-test-source-a* source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        target
                                        "-o"
                                        (namestring cold)
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect (format nil "cache build ~A cold code" target)
                                             0 code))
             (incf checks (cache-test-expect (format nil "cache build ~A cold stderr" target)
                                             "" err)))
           (let ((stored (drogen:cache-lookup cache-dir key target)))
             (incf checks (cache-test-expect-true
                           (format nil "cache build ~A stores the artifact" target)
                           (and stored (probe-file stored))))
             (incf checks (cache-test-expect-true
                           (format nil "cache build ~A stores the emitted bytes" target)
                           (and stored (cache-test-same-bytes-p cold stored)))))
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        target
                                        "-o"
                                        (namestring warm)
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect (format nil "cache build ~A warm code" target)
                                             0 code))
             (incf checks (cache-test-expect (format nil "cache build ~A warm stderr" target)
                                             "" err)))
           (incf checks (cache-test-expect-true
                         (format nil "cache build ~A cold and warm are byte identical" target)
                         (cache-test-same-bytes-p cold warm))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-no-cache ()
  "--no-cache builds without consulting or filling the cache."
  (let ((directory (cache-test-temp-directory "no-cache"))
        (checks 0))
    (unwind-protect
         (let* ((source (merge-pathnames "source.drg" directory))
                (output (merge-pathnames "out.wasm" directory))
                (cache-dir (merge-pathnames "cache/" directory))
                (key (cache-test-cli-key *cache-test-source-a* "wasm")))
           (cache-test-write-utf8 *cache-test-source-a* source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        "wasm"
                                        "-o"
                                        (namestring output)
                                        "--no-cache"
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect "no-cache build code" 0 code))
             (incf checks (cache-test-expect "no-cache build stderr" "" err)))
           (incf checks (cache-test-expect-true "no-cache build writes the output"
                                                (and (probe-file output)
                                                     (> (length (cache-test-bytes output)) 0))))
           (incf checks (cache-test-expect "no-cache build stores nothing"
                                           nil
                                           (drogen:cache-lookup cache-dir key "wasm"))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-modified-source ()
  "A modified source never reuses the artifact of the source it replaced."
  (let ((directory (cache-test-temp-directory "modified"))
        (checks 0))
    (unwind-protect
         (let* ((source (merge-pathnames "source.drg" directory))
                (first-output (merge-pathnames "first.wasm" directory))
                (second-output (merge-pathnames "second.wasm" directory))
                (cache-dir (merge-pathnames "cache/" directory))
                (first-key (cache-test-cli-key *cache-test-source-a* "wasm"))
                (second-key (cache-test-cli-key *cache-test-source-b* "wasm")))
           (cache-test-write-utf8 *cache-test-source-a* source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        "wasm"
                                        "-o"
                                        (namestring first-output)
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect "modified source first build code" 0 code))
             (incf checks (cache-test-expect "modified source first build stderr" "" err)))
           (incf checks (cache-test-expect-true "modified source keys differ"
                                                (not (string= first-key second-key))))
           (incf checks (cache-test-expect "modified source has no cached artifact yet"
                                           nil
                                           (drogen:cache-lookup cache-dir second-key "wasm")))
           (cache-test-write-utf8 *cache-test-source-b* source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        "wasm"
                                        "-o"
                                        (namestring second-output)
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect "modified source second build code" 0 code))
             (incf checks (cache-test-expect "modified source second build stderr" "" err)))
           (incf checks (cache-test-expect-true
                         "modified source emits a new artifact"
                         (not (cache-test-same-bytes-p first-output second-output))))
           (incf checks (cache-test-expect-true "modified source stores its own artifact"
                                                (and (drogen:cache-lookup cache-dir
                                                                          second-key
                                                                          "wasm")
                                                     t))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-rejected-build ()
  "A rejected build is never stored in the cache."
  (let ((directory (cache-test-temp-directory "rejected"))
        (checks 0))
    (unwind-protect
         (let* ((source (merge-pathnames "bad.drg" directory))
                (output (merge-pathnames "bad.wasm" directory))
                (cache-dir (merge-pathnames "cache/" directory))
                (text (concatenate 'string
                                   "(module cache-bad" (string #\Newline)
                                   "  (version \"0.1\")" (string #\Newline)
                                   "  (exports add)" (string #\Newline)
                                   "  (imports)" (string #\Newline)
                                   "  (def-fn add ((a i32) (b i32)) -> i32 ! (pure)"
                                   (string #\Newline)
                                   "    (i32.add a)))" (string #\Newline)))
                (key (drogen:cache-key text "wasm")))
           (cache-test-write-utf8 text source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        "wasm"
                                        "-o"
                                        (namestring output)
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out err))
             (incf checks (cache-test-expect-true "rejected build reports a diagnostic"
                                                  (= code 1))))
           (incf checks (cache-test-expect "rejected build stores nothing"
                                           nil
                                           (drogen:cache-lookup cache-dir key "wasm"))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-max-mem (target)
  "Two builds of one source with different --max-mem ceilings never share an artifact."
  (let ((directory (cache-test-temp-directory (format nil "max-mem-~A" target)))
        (checks 0))
    (unwind-protect
         (let* ((source (merge-pathnames "source.drg" directory))
                (first-output (merge-pathnames (format nil "first.~A" target) directory))
                (second-output (merge-pathnames (format nil "second.~A" target) directory))
                (cache-dir (merge-pathnames "cache/" directory)))
           (cache-test-write-utf8 *cache-test-source-mem* source)
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        target
                                        "-o"
                                        (namestring first-output)
                                        "--max-mem"
                                        "16"
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect
                           (format nil "max-mem ~A first build code" target) 0 code))
             (incf checks (cache-test-expect
                           (format nil "max-mem ~A first build stderr" target) "" err)))
           (multiple-value-bind (code out err)
               (cache-test-invoke (list "build"
                                        (namestring source)
                                        "--target"
                                        target
                                        "-o"
                                        (namestring second-output)
                                        "--max-mem"
                                        "32"
                                        "--cache-dir"
                                        (namestring cache-dir)))
             (declare (ignore out))
             (incf checks (cache-test-expect
                           (format nil "max-mem ~A second build code" target) 0 code))
             (incf checks (cache-test-expect
                           (format nil "max-mem ~A second build stderr" target) "" err)))
           (incf checks (cache-test-expect-true
                         (format nil "max-mem ~A ceilings emit different artifacts" target)
                         (not (cache-test-same-bytes-p first-output second-output))))
           (let ((mem-key (drogen:cache-key *cache-test-source-mem* target :max-mem 16
                                              :contracts "check"))
                 (other-key (drogen:cache-key *cache-test-source-mem* target :max-mem 32
                                                :contracts "check")))
             (incf checks (cache-test-expect-true
                           (format nil "max-mem ~A keys differ" target)
                           (not (string= mem-key other-key))))
             (incf checks (cache-test-expect-true
                           (format nil "max-mem ~A caches one artifact per ceiling" target)
                           (and (drogen:cache-lookup cache-dir mem-key target)
                                (drogen:cache-lookup cache-dir other-key target))))))
      (cache-test-delete-directory directory))
    checks))

(defun cache-test-usage ()
  "The build usage summary documents both cache flags."
  (multiple-value-bind (code out err)
      (cache-test-invoke (list "build"))
    (declare (ignore out))
    (+ (cache-test-expect "cache build usage code" 2 code)
       (cache-test-expect-true "cache build usage names --no-cache"
                               (and (search "--no-cache" err) t))
       (cache-test-expect-true "cache build usage names --cache-dir"
                               (and (search "--cache-dir" err) t)))))


(defun cache-test-opt-level ()
  "The optimization level of docs/SSA_OPTIMIZER.md section 2.4 in the cache key."
  (let ((plain (drogen:cache-key *cache-test-source-a* "wasm")))
    (+ (cache-test-expect "cache key: an absent level is the default key"
                          plain
                          (drogen:cache-key *cache-test-source-a* "wasm" :opt nil))
       (cache-test-expect "cache key: an explicit O0 is the default key"
                          plain
                          (drogen:cache-key *cache-test-source-a* "wasm" :opt "O0"))
       (cache-test-expect-true "cache key: O1 is its own key"
                               (not (string= plain
                                             (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :opt "O1"))))
       (cache-test-expect-true "cache key: O2 is its own key"
                               (not (string= (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :opt "O1")
                                             (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :opt "O2"))))
       (cache-test-expect-true "cache key: Os is its own key"
                               (not (string= (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :opt "O2")
                                             (drogen:cache-key *cache-test-source-a* "wasm"
                                                               :opt "Os"))))
       (cache-test-expect "cache key: one level is stable"
                          (drogen:cache-key *cache-test-source-a* "wasm" :opt "O1")
                          (drogen:cache-key *cache-test-source-a* "wasm" :opt "O1")))))

(defun run-cache-tests ()
  "Run the build cache tests and return the number of checks performed."
  (+ (cache-test-key-determinism)
     (cache-test-key-sensitivity)
     (cache-test-opt-level)
     (cache-test-store-roundtrip)
     (cache-test-clear)
     (cache-test-default-directory)
     (cache-test-build-hit "wasm")
     (cache-test-build-hit "c")
     (cache-test-build-hit "wat")
     (cache-test-no-cache)
     (cache-test-modified-source)
     (cache-test-rejected-build)
     (cache-test-max-mem "wasm")
     (cache-test-max-mem "c")
     (cache-test-usage)))
