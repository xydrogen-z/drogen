;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(in-package #:drogen)

;;; Cleanroom deterministic ELF64 relocatable object writer and structural self-reader
;;; (issue #191, docs/NATIVE_CODEGEN.md sections 5.1, 5.2, 6.1, 6.4).
;;;
;;; Produces ET_REL / EM_X86_64 object bytes directly from pure Common Lisp byte arrays:
;;;   - Zero external assembler/linker calls.
;;;   - Zero timestamps, UUIDs, build IDs, host paths, or hash-order iteration.
;;;   - Zero uninitialized padding bytes (every alignment gap is explicitly 0x00).
;;;   - Fixed section order:
;;;       0: NULL
;;;       1: .text       (SHT_PROGBITS, ALLOC|EXECINSTR, align 16)
;;;       2: .rodata     (SHT_PROGBITS, ALLOC, align 8)
;;;       3: .data       (SHT_PROGBITS, ALLOC|WRITE, align 8)
;;;       4: .bss        (SHT_NOBITS,   ALLOC|WRITE, align 8)
;;;       5: .symtab     (SHT_SYMTAB,   align 8)
;;;       6: .strtab     (SHT_STRTAB,   align 1)
;;;       7: .rela.text  (SHT_RELA,     align 8)
;;;       8: .shstrtab   (SHT_STRTAB,   align 1)
;;;   - Optional deterministic DWARF v5 debug sections (.debug_info, .debug_abbrev,
;;;     .debug_line, .debug_str) may be appended after .rela.text and before .shstrtab
;;;     when --debug is requested (issue #192). Omitting them keeps default output
;;;     byte-identical with the fixed 9-section layout.
;;;   - Built-in structural self-reader compares every emitted header field, section,
;;;     padding byte, symbol, and relocation against the writer's input lists.

;;; -------------------------------------------------------------------------------------
;;; ELF64 constants (System V gABI & AMD64 psABI)
;;; -------------------------------------------------------------------------------------

(defconstant +elf-et-rel+ 1)
(defconstant +elf-em-x86-64+ 62)

(defconstant +sht-null+ 0)
(defconstant +sht-progbits+ 1)
(defconstant +sht-symtab+ 2)
(defconstant +sht-strtab+ 3)
(defconstant +sht-rela+ 4)
(defconstant +sht-nobits+ 8)

(defconstant +shf-write+ 1)
(defconstant +shf-alloc+ 2)
(defconstant +shf-execinstr+ 4)

(defconstant +stb-local+ 0)
(defconstant +stb-global+ 1)

(defconstant +stt-notype+ 0)
(defconstant +stt-object+ 1)
(defconstant +stt-func+ 2)

(defconstant +r-x86-64-pc32+ 2)
(defconstant +r-x86-64-plt32+ 4)

(defparameter *elf64-section-names*
  '("" ".text" ".rodata" ".data" ".bss" ".symtab" ".strtab" ".rela.text" ".shstrtab"))

;;; -------------------------------------------------------------------------------------
;;; Byte encoding / decoding helpers
;;; -------------------------------------------------------------------------------------

(defun elf-put-u16 (buf val)
  (let ((v (ldb (byte 16 0) val)))
    (x64-u8 buf (ldb (byte 8 0) v))
    (x64-u8 buf (ldb (byte 8 8) v))))

(defun elf-put-u32 (buf val)
  (x64-u32 buf val))

(defun elf-put-u64 (buf val)
  (x64-u64 buf val))

(defun elf-get-u16 (bytes off)
  (logior (aref bytes off)
          (ash (aref bytes (+ off 1)) 8)))

(defun elf-get-u32 (bytes off)
  (logior (aref bytes off)
          (ash (aref bytes (+ off 1)) 8)
          (ash (aref bytes (+ off 2)) 16)
          (ash (aref bytes (+ off 3)) 24)))

(defun elf-get-u64 (bytes off)
  (logior (elf-get-u32 bytes off)
          (ash (elf-get-u32 bytes (+ off 4)) 32)))

(defun elf-get-i64 (bytes off)
  (let ((u (elf-get-u64 bytes off)))
    (if (>= u (ash 1 63))
        (- u (ash 1 64))
        u)))

(defun elf-read-cstr (bytes start off)
  "Read a NUL-terminated ASCII string from BYTES starting at (+ START OFF)."
  (let ((pos (+ start off))
        (end (length bytes)))
    (with-output-to-string (out)
      (loop while (and (< pos end) (/= (aref bytes pos) 0))
            do (write-char (code-char (aref bytes pos)) out)
               (incf pos)))))

(defun elf-strtab-add (buf str-offsets text)
  "Add TEXT to string table BUF once (preserving insertion order) and return its offset."
  (let ((existing (assoc text (car str-offsets) :test #'string=)))
    (if existing
        (cdr existing)
        (let ((off (x64-pos buf)))
          (x64-append-cstr buf text)
          (push (cons text off) (car str-offsets))
          off))))

(defun elf-section-index (sec-kw)
  (case sec-kw
    (:undef  0)
    (:text   1)
    (:rodata 2)
    (:data   3)
    (:bss    4)
    (t (error "elf64: unknown section ~S" sec-kw))))

(defun elf-binding-code (b)
  (if (eq b :local) +stb-local+ +stb-global+))

(defun elf-symtype-code (ty)
  (case ty
    (:func +stt-func+)
    (:object +stt-object+)
    (t +stt-notype+)))

(defun elf-reloc-code (ty)
  (case ty
    (:pc32 +r-x86-64-pc32+)
    (:plt32 +r-x86-64-plt32+)
    (t (error "elf64: unknown relocation type ~S" ty))))

(defun elf-reloc-keyword (code)
  (cond
    ((= code +r-x86-64-pc32+) :pc32)
    ((= code +r-x86-64-plt32+) :plt32)
    (t code)))

;;; -------------------------------------------------------------------------------------
;;; ELF64 writer
;;; -------------------------------------------------------------------------------------

(defun elf-write-shdr (buf &key (name 0) (type 0) (flags 0) (addr 0)
                                (offset 0) (size 0) (link 0) (info 0)
                                (addralign 0) (entsize 0))
  (elf-put-u32 buf name)
  (elf-put-u32 buf type)
  (elf-put-u64 buf flags)
  (elf-put-u64 buf addr)
  (elf-put-u64 buf offset)
  (elf-put-u64 buf size)
  (elf-put-u32 buf link)
  (elf-put-u32 buf info)
  (elf-put-u64 buf addralign)
  (elf-put-u64 buf entsize))

(defun elf-section-names-with-debug (debug-sections)
  "Return the fixed ELF64 section name list, inserting any DEBUG-SECTIONS after
   .rela.text and before .shstrtab."
  (if (null debug-sections)
      *elf64-section-names*
      (append (butlast *elf64-section-names*)
              (mapcar #'car debug-sections)
              (last *elf64-section-names*))))

(defun elf-debug-section-name-p (name)
  "True when NAME is a DWARF debug section name starting with \".debug_\"."
  (and (stringp name)
       (>= (length name) 7)
       (string= ".debug_" name :end2 7)))

(defun elf64-write-object (obj-input &key debug-sections)
  "Serialize X64-OBJECT-INPUT into a deterministic ELF64 byte vector.
   When DEBUG-SECTIONS is a list of (name . byte-vector) pairs, each is emitted as a
   non-allocatable SHT_PROGBITS section (align 1) after .rela.text and before .shstrtab."
  (let* ((text (x64-object-input-text obj-input))
         (rodata (x64-object-input-rodata obj-input))
         (data (x64-object-input-data obj-input))
         (bss-size (x64-object-input-bss-size obj-input))
         (locals (remove-if-not (lambda (s) (eq (x64-sym-binding s) :local))
                                (x64-object-input-symbols obj-input)))
         (globals (remove-if-not (lambda (s) (eq (x64-sym-binding s) :global))
                                 (x64-object-input-symbols obj-input)))
         (ordered-syms (append locals globals))
         (first-global (1+ (length locals)))
         (sec-names (elf-section-names-with-debug debug-sections))
         (shstr-idx (1- (length sec-names)))
         (strtab (make-x64-buf))
         (str-map (list nil))
         (shstrtab (make-x64-buf))
         (shstr-map (list nil))
         (symtab (make-x64-buf))
         (relatab (make-x64-buf))
         (sym-indices '()))
    ;; String tables always begin with NUL byte at offset 0.
    (x64-u8 strtab 0)
    (x64-u8 shstrtab 0)
    ;; Section header string offsets in fixed order.
    (let ((sh-names (mapcar (lambda (n)
                              (if (string= n "") 0 (elf-strtab-add shstrtab shstr-map n)))
                            sec-names)))
      ;; Symbol index 0: STN_UNDEF (24 zero bytes).
      (dotimes (i 24) (x64-u8 symtab 0))
      ;; Emit local symbols then global symbols in exact declaration order.
      (let ((idx 1))
        (dolist (sym ordered-syms)
          (let* ((name-off (elf-strtab-add strtab str-map (x64-sym-name sym)))
                 (info (logior (ash (elf-binding-code (x64-sym-binding sym)) 4)
                               (elf-symtype-code (x64-sym-sym-type sym))))
                 (shndx (elf-section-index (x64-sym-section sym))))
            (push (cons (x64-sym-name sym) idx) sym-indices)
            (elf-put-u32 symtab name-off)
            (x64-u8 symtab info)
            (x64-u8 symtab 0) ; st_other = STV_DEFAULT
            (elf-put-u16 symtab shndx)
            (elf-put-u64 symtab (x64-sym-offset sym))
            (elf-put-u64 symtab (x64-sym-size sym))
            (incf idx))))
      ;; Emit .rela.text entries in exact instruction order.
      (dolist (rel (x64-object-input-text-relocs obj-input))
        (let ((sidx (cdr (assoc (x64-reloc-symbol rel) sym-indices :test #'string=))))
          (unless sidx
            (error "elf64: relocation references unknown symbol ~S" (x64-reloc-symbol rel)))
          (let ((rinfo (logior (ash sidx 32) (elf-reloc-code (x64-reloc-type rel)))))
            (elf-put-u64 relatab (x64-reloc-offset rel))
            (elf-put-u64 relatab rinfo)
            (elf-put-u64 relatab (ldb (byte 64 0) (x64-reloc-addend rel))))))
      ;; Assemble full ELF64 file with zero-filled explicit alignment padding.
      (let ((out (make-x64-buf))
            (shoff 0)
            (text-off 0)
            (rodata-off 0)
            (data-off 0)
            (symtab-off 0)
            (strtab-off 0)
            (rela-off 0)
            (debug-offs '())
            (shstr-off 0))
        ;; Placeholder 64-byte ELF64 header (written after shoff is known).
        (dotimes (i 64) (x64-u8 out 0))
        ;; 1. .text (align 16)
        (x64-align out 16)
        (setf text-off (x64-pos out))
        (x64-append-vec out text)
        ;; 2. .rodata (align 8)
        (x64-align out 8)
        (setf rodata-off (x64-pos out))
        (x64-append-vec out rodata)
        ;; 3. .data (align 8)
        (x64-align out 8)
        (setf data-off (x64-pos out))
        (x64-append-vec out data)
        ;; 5. .symtab (align 8)
        (x64-align out 8)
        (setf symtab-off (x64-pos out))
        (x64-append-vec out (x64-buf-bytes symtab))
        ;; 6. .strtab (align 1)
        (setf strtab-off (x64-pos out))
        (x64-append-vec out (x64-buf-bytes strtab))
        ;; 7. .rela.text (align 8)
        (x64-align out 8)
        (setf rela-off (x64-pos out))
        (x64-append-vec out (x64-buf-bytes relatab))
        ;; Optional debug sections (align 1, non-allocatable SHT_PROGBITS).
        (dolist (dbg debug-sections)
          (push (x64-pos out) debug-offs)
          (x64-append-vec out (cdr dbg)))
        (setf debug-offs (nreverse debug-offs))
        ;; Final section: .shstrtab (align 1)
        (setf shstr-off (x64-pos out))
        (x64-append-vec out (x64-buf-bytes shstrtab))
        ;; Section header table (align 8)
        (x64-align out 8)
        (setf shoff (x64-pos out))
        ;; 0: SHT_NULL
        (elf-write-shdr out)
        ;; 1: .text
        (elf-write-shdr out :name (nth 1 sh-names) :type +sht-progbits+
                            :flags (logior +shf-alloc+ +shf-execinstr+)
                            :offset text-off :size (length text) :addralign 16)
        ;; 2: .rodata
        (elf-write-shdr out :name (nth 2 sh-names) :type +sht-progbits+
                            :flags +shf-alloc+
                            :offset rodata-off :size (length rodata) :addralign 8)
        ;; 3: .data
        (elf-write-shdr out :name (nth 3 sh-names) :type +sht-progbits+
                            :flags (logior +shf-alloc+ +shf-write+)
                            :offset data-off :size (length data) :addralign 8)
        ;; 4: .bss
        (elf-write-shdr out :name (nth 4 sh-names) :type +sht-nobits+
                            :flags (logior +shf-alloc+ +shf-write+)
                            :offset data-off :size bss-size :addralign 8)
        ;; 5: .symtab
        (elf-write-shdr out :name (nth 5 sh-names) :type +sht-symtab+
                            :offset symtab-off :size (x64-pos symtab)
                            :link 6 :info first-global
                            :addralign 8 :entsize 24)
        ;; 6: .strtab
        (elf-write-shdr out :name (nth 6 sh-names) :type +sht-strtab+
                            :offset strtab-off :size (x64-pos strtab)
                            :addralign 1)
        ;; 7: .rela.text
        (elf-write-shdr out :name (nth 7 sh-names) :type +sht-rela+
                            :offset rela-off :size (x64-pos relatab)
                            :link 5 :info 1
                            :addralign 8 :entsize 24)
        ;; Optional debug section headers (indices 8 .. 8 + K - 1).
        (loop for dbg in debug-sections
              for doff in debug-offs
              for idx from 8
              do (elf-write-shdr out :name (nth idx sh-names) :type +sht-progbits+
                                     :flags 0
                                     :offset doff :size (length (cdr dbg))
                                     :addralign 1))
        ;; Final section: .shstrtab
        (elf-write-shdr out :name (nth shstr-idx sh-names) :type +sht-strtab+
                            :offset shstr-off :size (x64-pos shstrtab)
                            :addralign 1)
        ;; Patch the 64-byte ELF64 header at offset 0.
        (let ((hdr (make-x64-buf)))
          ;; e_ident: \x7fELF, ELFCLASS64=2, ELFDATA2LSB=1, EV_CURRENT=1, OSABI=0, zeros
          (x64-bytes hdr #x7F #x45 #x4C #x46 2 1 1 0 0 0 0 0 0 0 0 0)
          (elf-put-u16 hdr +elf-et-rel+)    ; e_type
          (elf-put-u16 hdr +elf-em-x86-64+) ; e_machine
          (elf-put-u32 hdr 1)               ; e_version
          (elf-put-u64 hdr 0)               ; e_entry
          (elf-put-u64 hdr 0)               ; e_phoff
          (elf-put-u64 hdr shoff)           ; e_shoff
          (elf-put-u32 hdr 0)               ; e_flags
          (elf-put-u16 hdr 64)              ; e_ehsize
          (elf-put-u16 hdr 0)               ; e_phentsize
          (elf-put-u16 hdr 0)               ; e_phnum
          (elf-put-u16 hdr 64)              ; e_shentsize
          (elf-put-u16 hdr (length sec-names)) ; e_shnum
          (elf-put-u16 hdr shstr-idx)       ; e_shstrndx
          (replace (x64-buf-bytes out) (x64-buf-bytes hdr) :start1 0 :end1 64))
        (x64-vec-copy (x64-buf-bytes out))))))

;;; -------------------------------------------------------------------------------------
;;; Cleanroom structural ELF64 self-reader (docs/NATIVE_CODEGEN.md section 6.4)
;;; -------------------------------------------------------------------------------------

(defstruct elf64-parsed-section
  (index 0 :type integer)
  (name "" :type string)
  (type 0 :type integer)
  (flags 0 :type integer)
  (offset 0 :type integer)
  (size 0 :type integer)
  (link 0 :type integer)
  (info 0 :type integer)
  (addralign 0 :type integer)
  (entsize 0 :type integer))

(defstruct elf64-parsed-symbol
  (index 0 :type integer)
  (name "" :type string)
  (binding :local :type symbol)
  (sym-type :notype :type symbol)
  (shndx 0 :type integer)
  (value 0 :type integer)
  (size 0 :type integer))

(defstruct elf64-parsed-reloc
  (offset 0 :type integer)
  (symbol "" :type string)
  (sym-index 0 :type integer)
  (type :pc32)
  (addend 0 :type integer))

(defstruct elf64-parsed
  (shoff 0 :type integer)
  (sections '())
  (symbols '())
  (text-relocs '()))

(defun elf64-read-object (bytes)
  "Parse an ELF64 relocatable object byte vector back into structured tables.
   Returns (values parsed error-message)."
  (when (< (length bytes) 64)
    (return-from elf64-read-object (values nil "file shorter than 64-byte ELF64 header")))
  (unless (and (= (aref bytes 0) #x7F) (= (aref bytes 1) #x45)
               (= (aref bytes 2) #x4C) (= (aref bytes 3) #x46))
    (return-from elf64-read-object (values nil "invalid ELF magic")))
  (unless (and (= (aref bytes 4) 2) (= (aref bytes 5) 1) (= (aref bytes 6) 1))
    (return-from elf64-read-object (values nil "not ELF64 little-endian version 1")))
  (loop for i from 7 below 16
        when (/= (aref bytes i) 0)
        do (return-from elf64-read-object
             (values nil (format nil "non-zero header e_ident byte ~D" i))))
  (let ((e-type (elf-get-u16 bytes 16))
        (e-machine (elf-get-u16 bytes 18))
        (e-version (elf-get-u32 bytes 20))
        (e-entry (elf-get-u64 bytes 24))
        (e-phoff (elf-get-u64 bytes 32))
        (e-shoff (elf-get-u64 bytes 40))
        (e-flags (elf-get-u32 bytes 48))
        (e-ehsize (elf-get-u16 bytes 52))
        (e-shentsize (elf-get-u16 bytes 58))
        (e-shnum (elf-get-u16 bytes 60))
        (e-shstrndx (elf-get-u16 bytes 62)))
    (unless (= e-type +elf-et-rel+)
      (return-from elf64-read-object (values nil "e_type is not ET_REL")))
    (unless (= e-machine +elf-em-x86-64+)
      (return-from elf64-read-object (values nil "e_machine is not EM_X86_64")))
    (unless (= e-version 1)
      (return-from elf64-read-object (values nil "e_version is not 1")))
    (unless (and (= e-entry 0) (= e-phoff 0) (= e-flags 0))
      (return-from elf64-read-object (values nil "non-zero entry/phoff/flags in ET_REL")))
    (unless (and (= e-ehsize 64) (= e-shentsize 64))
      (return-from elf64-read-object (values nil "unexpected header/shdr size")))
    (when (> (+ e-shoff (* e-shnum 64)) (length bytes))
      (return-from elf64-read-object (values nil "section header table truncated")))
    (when (>= e-shstrndx e-shnum)
      (return-from elf64-read-object (values nil "e_shstrndx out of range")))
    (let* ((shstr-off-hdr (+ e-shoff (* e-shstrndx 64)))
           (shstr-start (elf-get-u64 bytes (+ shstr-off-hdr 24)))
           (sections '()))
      (dotimes (i e-shnum)
        (let* ((so (+ e-shoff (* i 64)))
               (name-off (elf-get-u32 bytes so))
               (sec-name (elf-read-cstr bytes shstr-start name-off)))
          (push (make-elf64-parsed-section
                 :index i
                 :name sec-name
                 :type (elf-get-u32 bytes (+ so 4))
                 :flags (elf-get-u64 bytes (+ so 8))
                 :offset (elf-get-u64 bytes (+ so 24))
                 :size (elf-get-u64 bytes (+ so 32))
                 :link (elf-get-u32 bytes (+ so 40))
                 :info (elf-get-u32 bytes (+ so 44))
                 :addralign (elf-get-u64 bytes (+ so 48))
                 :entsize (elf-get-u64 bytes (+ so 56)))
                sections)))
      (setf sections (nreverse sections))
      ;; Verify alignment padding bytes between all file-backed sections are zero,
      ;; bounds stay within file, and any embedded .debug_* section is non-alloc PROGBITS.
      (let ((prev-end 64))
        (dolist (sec sections)
          (let ((stype (elf64-parsed-section-type sec))
                (sname (elf64-parsed-section-name sec))
                (start (elf64-parsed-section-offset sec))
                (size (elf64-parsed-section-size sec)))
            (when (and (/= stype +sht-null+) (/= stype +sht-nobits+))
              (when (> (+ start size) (length bytes))
                (return-from elf64-read-object
                  (values nil (format nil "section ~A extends past end of file" sname))))
              (when (and (elf-debug-section-name-p sname)
                         (or (/= stype +sht-progbits+)
                             (/= (elf64-parsed-section-flags sec) 0)))
                (return-from elf64-read-object
                  (values nil (format nil "debug section ~A must be non-alloc SHT_PROGBITS" sname))))
              (loop for p from prev-end below start
                    when (/= (aref bytes p) 0)
                    do (return-from elf64-read-object
                         (values nil (format nil "non-zero padding byte at offset ~D" p))))
              (setf prev-end (+ start size)))))
        (loop for p from prev-end below e-shoff
              when (/= (aref bytes p) 0)
              do (return-from elf64-read-object
                   (values nil (format nil "non-zero padding byte before shdr at ~D" p)))))
      ;; Read .symtab + .strtab + .rela.text
      (let* ((sym-sec (find ".symtab" sections :key #'elf64-parsed-section-name :test #'string=))
             (str-sec (find ".strtab" sections :key #'elf64-parsed-section-name :test #'string=))
             (rela-sec (find ".rela.text" sections :key #'elf64-parsed-section-name :test #'string=))
             (symbols '())
             (relocs '()))
        (when (and sym-sec str-sec)
          (let ((start (elf64-parsed-section-offset sym-sec))
                (count (floor (elf64-parsed-section-size sym-sec) 24))
                (str-start (elf64-parsed-section-offset str-sec)))
            (dotimes (i count)
              (let* ((so (+ start (* i 24)))
                     (name (elf-read-cstr bytes str-start (elf-get-u32 bytes so)))
                     (info (aref bytes (+ so 4)))
                     (bind (if (= (ash info -4) +stb-local+) :local :global))
                     (styp (let ((c (logand info #xF)))
                             (cond ((= c +stt-func+) :func)
                                   ((= c +stt-object+) :object)
                                   (t :notype)))))
                (push (make-elf64-parsed-symbol
                       :index i
                       :name name
                       :binding bind
                       :sym-type styp
                       :shndx (elf-get-u16 bytes (+ so 6))
                       :value (elf-get-u64 bytes (+ so 8))
                       :size (elf-get-u64 bytes (+ so 16)))
                      symbols))))
          (setf symbols (nreverse symbols)))
        (when rela-sec
          (let ((start (elf64-parsed-section-offset rela-sec))
                (count (floor (elf64-parsed-section-size rela-sec) 24)))
            (dotimes (i count)
              (let* ((ro (+ start (* i 24)))
                     (off (elf-get-u64 bytes ro))
                     (info (elf-get-u64 bytes (+ ro 8)))
                     (addend (elf-get-i64 bytes (+ ro 16)))
                     (sidx (ash info -32))
                     (rtype (elf-reloc-keyword (logand info #xFFFFFFFF)))
                     (sym (nth sidx symbols)))
                (push (make-elf64-parsed-reloc
                       :offset off
                       :sym-index sidx
                       :symbol (if sym (elf64-parsed-symbol-name sym) "")
                       :type rtype
                       :addend addend)
                      relocs))))
          (setf relocs (nreverse relocs)))
        (values (make-elf64-parsed :shoff e-shoff
                                   :sections sections
                                   :symbols symbols
                                   :text-relocs relocs)
                nil)))))

(defun elf64-verify-object (bytes obj-input &key debug-sections)
  "Read BYTES back with the cleanroom reader and verify every section, symbol, and
   relocation matches OBJ-INPUT (and optional DEBUG-SECTIONS) field-by-field.
   Returns (values ok error-message)."
  (multiple-value-bind (parsed err) (elf64-read-object bytes)
    (when err
      (return-from elf64-verify-object (values nil err)))
    ;; 1. Verify exact section order.
    (let ((actual-names (mapcar #'elf64-parsed-section-name (elf64-parsed-sections parsed)))
          (expected-names (elf-section-names-with-debug debug-sections)))
      (unless (equal actual-names expected-names)
        (return-from elf64-verify-object
          (values nil (format nil "section order mismatch: ~S vs ~S"
                              actual-names expected-names)))))
    ;; 2. Verify section contents / sizes.
    (flet ((check-sec (name expected)
             (let* ((sec (find name (elf64-parsed-sections parsed)
                               :key #'elf64-parsed-section-name :test #'string=))
                    (off (elf64-parsed-section-offset sec))
                    (sz (elf64-parsed-section-size sec)))
               (unless (= sz (length expected))
                 (return-from elf64-verify-object
                   (values nil (format nil "section ~A size mismatch: ~D vs ~D"
                                       name sz (length expected)))))
               (dotimes (i sz)
                 (unless (= (aref bytes (+ off i)) (aref expected i))
                   (return-from elf64-verify-object
                     (values nil (format nil "section ~A byte mismatch at ~D" name i))))))))
      (check-sec ".text" (x64-object-input-text obj-input))
      (check-sec ".rodata" (x64-object-input-rodata obj-input))
      (check-sec ".data" (x64-object-input-data obj-input))
      (dolist (dbg debug-sections)
        (let* ((dname (car dbg))
               (sec (find dname (elf64-parsed-sections parsed)
                          :key #'elf64-parsed-section-name :test #'string=)))
          (unless (and (= (elf64-parsed-section-type sec) +sht-progbits+)
                       (= (elf64-parsed-section-flags sec) 0)
                       (= (elf64-parsed-section-addralign sec) 1))
            (return-from elf64-verify-object
              (values nil (format nil "debug section ~A header mismatch" dname))))
          (check-sec dname (cdr dbg)))))
    (let ((bss (find ".bss" (elf64-parsed-sections parsed)
                     :key #'elf64-parsed-section-name :test #'string=)))
      (unless (= (elf64-parsed-section-size bss) (x64-object-input-bss-size obj-input))
        (return-from elf64-verify-object (values nil ".bss size mismatch"))))
    ;; 3. Verify symbol table order and fields (locals first, then globals).
    (let* ((locals (remove-if-not (lambda (s) (eq (x64-sym-binding s) :local))
                                  (x64-object-input-symbols obj-input)))
           (globals (remove-if-not (lambda (s) (eq (x64-sym-binding s) :global))
                                   (x64-object-input-symbols obj-input)))
           (expected-syms (append locals globals))
           (actual-syms (rest (elf64-parsed-symbols parsed)))) ; skip STN_UNDEF
      (unless (= (length actual-syms) (length expected-syms))
        (return-from elf64-verify-object (values nil "symbol count mismatch")))
      (loop for a in actual-syms
            for e in expected-syms
            do (unless (and (string= (elf64-parsed-symbol-name a) (x64-sym-name e))
                            (eq (elf64-parsed-symbol-binding a) (x64-sym-binding e))
                            (eq (elf64-parsed-symbol-sym-type a) (x64-sym-sym-type e))
                            (= (elf64-parsed-symbol-shndx a)
                               (elf-section-index (x64-sym-section e)))
                            (= (elf64-parsed-symbol-value a) (x64-sym-offset e))
                            (= (elf64-parsed-symbol-size a) (x64-sym-size e)))
                 (return-from elf64-verify-object
                   (values nil (format nil "symbol mismatch for ~A" (x64-sym-name e)))))))
    ;; 4. Verify .rela.text entries in instruction order.
    (let ((expected-rels (x64-object-input-text-relocs obj-input))
          (actual-rels (elf64-parsed-text-relocs parsed)))
      (unless (= (length actual-rels) (length expected-rels))
        (return-from elf64-verify-object (values nil "relocation count mismatch")))
      (loop for a in actual-rels
            for e in expected-rels
            do (unless (and (= (elf64-parsed-reloc-offset a) (x64-reloc-offset e))
                            (string= (elf64-parsed-reloc-symbol a) (x64-reloc-symbol e))
                            (eq (elf64-parsed-reloc-type a) (x64-reloc-type e))
                            (= (elf64-parsed-reloc-addend a) (x64-reloc-addend e)))
                 (return-from elf64-verify-object
                   (values nil (format nil "relocation mismatch at offset ~D"
                                       (x64-reloc-offset e)))))))
    (values t nil)))

;;; -------------------------------------------------------------------------------------
;;; Public direct native backend API
;;; -------------------------------------------------------------------------------------

(defun emit-native-module (node &key max-fuel (verify t) debug-sections debug-builder)
  "Compile validated Core IR module NODE directly to deterministic x86-64 ELF64 bytes.
   Returns (values bytes diagnostics). Zero external tools or FFI are used.
   When DEBUG-SECTIONS is given, or DEBUG-BUILDER returns a list of (name . bytes)
   debug sections for the compiled x64-object-input, those sections are embedded in the
   emitted ELF64 object (issue #192)."
  (multiple-value-bind (mmod mir-diags) (build-machine-module node :max-fuel max-fuel)
    (when mir-diags
      (return-from emit-native-module (values nil mir-diags)))
    (multiple-value-bind (obj-input x64-diags) (x64-compile-module mmod)
      (when x64-diags
        (return-from emit-native-module (values nil x64-diags)))
      (let* ((dbg (or debug-sections
                      (and debug-builder (funcall debug-builder obj-input))))
             (bytes (elf64-write-object obj-input :debug-sections dbg)))
        (when verify
          (multiple-value-bind (ok err)
              (elf64-verify-object bytes obj-input :debug-sections dbg)
            (unless ok
              (let ((*native-diagnostics* nil))
                (native-determinism-fail nil (format nil "ELF64 self-reader failed: ~A" err))
                (return-from emit-native-module (values nil *native-diagnostics*))))))
        (values bytes nil)))))

(defun verify-native-determinism (node &key max-fuel debug-sections debug-builder)
  "Double-emit NODE through MIR dump, regalloc/frame layout, and ELF64 bytes.
   Returns (values ok bytes diagnostics), emitting DRG-E4003 on any difference."
  (multiple-value-bind (m1 d1) (build-machine-module node :max-fuel max-fuel)
    (when d1 (return-from verify-native-determinism (values nil nil d1)))
    (multiple-value-bind (m2 d2) (build-machine-module node :max-fuel max-fuel)
      (when d2 (return-from verify-native-determinism (values nil nil d2)))
      (unless (string= (dump-machine-module m1) (dump-machine-module m2))
        (let ((*native-diagnostics* nil))
          (native-determinism-fail nil "MIR/regalloc/frame dump differs across two runs")
          (return-from verify-native-determinism (values nil nil *native-diagnostics*))))
      (multiple-value-bind (b1 e1) (emit-native-module node :max-fuel max-fuel :verify t
                                                            :debug-sections debug-sections
                                                            :debug-builder debug-builder)
        (when e1 (return-from verify-native-determinism (values nil nil e1)))
        (multiple-value-bind (b2 e2) (emit-native-module node :max-fuel max-fuel :verify t
                                                              :debug-sections debug-sections
                                                              :debug-builder debug-builder)
          (when e2 (return-from verify-native-determinism (values nil nil e2)))
          (unless (and (= (length b1) (length b2))
                       (equalp b1 b2))
            (let ((*native-diagnostics* nil))
              (native-determinism-fail nil "ELF64 bytes differ across two runs")
              (return-from verify-native-determinism (values nil nil *native-diagnostics*))))
          (values t b1 nil))))))

(defun emit-native-source (source &key (file "<input>") max-fuel (verify t)
                                       debug-sections debug-builder)
  "Read, validate, and emit deterministic x86-64 ELF64 object bytes for Core IR SOURCE."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (cond
      (reader-diagnostics (values nil reader-diagnostics))
      ((/= (length nodes) 1)
       (values nil
               (list (make-diagnostic
                      :severity :error
                      :code "DRG-E4001"
                      :stage "backend-native"
                      :expected "exactly one ir-module form"
                      :found (format nil "~D top level forms" (length nodes))
                      :message "The direct native backend emits exactly one ir-module per source unit."
                      :repair-hint "write exactly one ir-module in the source text"))))
      (t (emit-native-module (first nodes) :max-fuel max-fuel :verify verify
                                           :debug-sections debug-sections
                                           :debug-builder debug-builder)))))

(defun dump-native-ir-source (source &key (file "<input>") max-fuel)
  "Read, lower to MIR/regalloc/frame, and return the deterministic text dump."
  (multiple-value-bind (nodes reader-diagnostics) (read-source source :file file)
    (cond
      (reader-diagnostics (values nil reader-diagnostics))
      ((/= (length nodes) 1)
       (values nil
               (list (make-diagnostic
                      :severity :error
                      :code "DRG-E4001"
                      :stage "backend-native"
                      :expected "exactly one ir-module form"
                      :found (format nil "~D top level forms" (length nodes))
                      :message "The direct native backend expects exactly one ir-module per source unit."
                      :repair-hint "write exactly one ir-module in the source text"))))
      (t
       (multiple-value-bind (mmod diags) (build-machine-module (first nodes) :max-fuel max-fuel)
         (if diags
             (values nil diags)
             (values (dump-machine-module mmod) nil)))))))

(defun write-native-file (bytes path)
  "Write raw ELF64 object BYTES to PATH as a binary file and return PATH."
  (with-open-file (stream path
                          :direction :output
                          :element-type '(unsigned-byte 8)
                          :if-exists :supersede
                          :if-does-not-exist :create)
    (write-sequence bytes stream))
  path)
