;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(defpackage #:drogen
  (:use #:cl)
  (:export #:version
           ;; Source spans
           #:source-span
           #:source-span-file
           #:source-span-byte-start
           #:source-span-byte-end
           #:source-span-line-start
           #:source-span-col-start
           #:source-span-line-end
           #:source-span-col-end
           ;; Structured diagnostics
           #:diagnostic
           #:diagnostic-severity
           #:diagnostic-code
           #:diagnostic-stage
           #:diagnostic-span
           #:diagnostic-expected
           #:diagnostic-found
           #:diagnostic-message
           #:diagnostic-repair-hint
           ;; Diagnostic serialization
           #:sort-diagnostics
           #:format-diagnostics-json
           #:format-diagnostics-sexp
           #:drogen-error
           #:drogen-error-diag
           ;; Canonical AST
           #:ast-node
           #:ast-node-kind
           #:ast-node-value
           #:ast-node-span
           ;; Reader
           #:read-source
           #:read-source-bytes
           ;; Printer
           #:print-node
           #:print-program
           ;; Macro expander
           #:expansion-step
           #:expansion-step-step-id
           #:expansion-step-macro
           #:expansion-step-invocation-id
           #:expansion-step-depth
           #:expansion-step-span
           #:expansion-step-before
           #:expansion-step-after
           #:expansion-step-marks-added
           #:expand-module
           #:expand-source
           #:trace-module-name
           #:format-expansion-trace-json
           #:format-expansion-trace-sexp
           ;; Deterministic monomorphization of parametric generics (#87, #177)
           #:*generics-max-depth*
           #:*generics-max-specializations*
           #:generics-collect-module-decls
           #:monomorphize-module
           #:monomorphize-source
           ;; Explicit associated functions and qualified Type/method syntax (#175)
           #:assoc-fn-elaborate-module
           #:assoc-fn-elaborate-source
           ;; Explicit traits and bounded generics (#173)
           #:traits-fn-elaborate-module
           #:traits-fn-elaborate-source
           #:traits-elaborate-pre-monomorph
           #:traits-rewrite-post-monomorph
           #:traits-emitted-fn-names
           #:traits-collect-module-summary
           ;; Compile-time evaluation of const-fn, comptime, and static-assert (#176)
           #:comptime-eval-module
           ;; Surface to Core IR lowering
           #:lower-module
           #:lower-source
           ;; Core IR checker
           #:check-ir-module
           #:check-ir-source
           ;; Core IR optimizer
           #:optimize-ir-module
           ;; Deterministic SSA optimization pipeline (#189)
           #:optimize-ir-pipeline
           #:optimize-ir-pipeline-with-report
           ;; Bounds-check elimination, escape analysis, and --opt-report (#190)
           #:analyze-ir-bce
           #:analyze-ir-escape
           #:optimize-ir-bce-escape
           #:format-opt-report-json
           ;; Deterministic fuel metering (#96)
           #:instrument-ir-fuel
           #:fuel-remaining
           ;; WebAssembly MVP backend
           #:emit-wasm-module
           #:emit-wasm-source
           #:emit-wat-module
           #:write-wasm-file
           ;; C99 native backend
           #:emit-c99-module
           #:emit-c99-source
           #:write-c99-file
           ;; Direct native machine-code backend (x86-64 ELF64, #191)
           #:build-machine-module
           #:dump-machine-module
           #:dump-native-ir-source
           #:emit-native-module
           #:emit-native-source
           #:write-native-file
           #:verify-native-determinism
           #:elf64-read-object
           #:elf64-verify-object
           #:elf64-parsed-sections
           #:elf64-parsed-symbols
           #:elf64-parsed-text-relocs
           #:elf64-parsed-section-name
           #:elf64-parsed-section-type
           #:elf64-parsed-section-flags
           #:elf64-parsed-section-offset
           #:elf64-parsed-section-size
           #:elf64-parsed-section-addralign
           #:elf64-parsed-symbol-name
           #:elf64-parsed-symbol-binding
           #:elf64-parsed-reloc-symbol
           #:elf64-parsed-reloc-type
           ;; Content addressed AST hashing and module queries
           #:query-source
           #:query-sha256-hex
           ;; Deterministic source maps and trap backtraces (#104)
           #:build-sourcemap
           #:emit-sourcemap-json
           #:resolve-trap-location
           ;; Deterministic DWARF v5 and COFF CodeView debug info (#192)
           #:debug-normalize-path
           #:debug-normalize-comp-dir
           #:debug-path-policy-violations
           #:debug-bytes-path-policy-violations
           #:debug-pdb-guid
           #:debug-build-line-table
           #:debug-collect-type-entries
           #:debug-collect-local-entries
           #:debug-line-row-address
           #:debug-line-row-file
           #:debug-line-row-line
           #:debug-line-row-col
           #:debug-line-row-end-line
           #:debug-line-row-end-col
           #:debug-line-row-fn
           #:debug-line-row-end-sequence-p
           #:debug-type-entry-name
           #:debug-type-entry-size
           #:debug-type-entry-align
           #:debug-type-entry-fields
           #:debug-type-entry-line
           #:debug-local-entry-fn
           #:debug-local-entry-name
           #:debug-local-entry-type-text
           #:debug-local-entry-kind
           #:debug-local-entry-line
           #:debug-local-entry-col
           #:dwarf-sections-debug-info
           #:dwarf-sections-debug-abbrev
           #:dwarf-sections-debug-line
           #:dwarf-sections-debug-str
           #:emit-dwarf-sections
           #:read-dwarf-sections
           #:codeview-sections-debug-s
           #:codeview-sections-debug-t
           #:codeview-sections-pdb-guid
           #:codeview-sections-pdb-age
           #:emit-codeview-sections
           #:read-codeview-sections
           #:debug-bundle-dwarf
           #:debug-bundle-codeview
           #:debug-bundle-line-table
           #:debug-bundle-pdb-guid
           #:debug-bundle-pdb-age
           #:debug-bundle-types
           #:debug-bundle-locals
           #:build-debug-bundle
           #:debug-build-elf-dwarf-sections
           #:emit-debug-info-json
           ;; Content addressed package manifest and lockfile verification
           #:verify-package
           #:pkg-package-digest
           ;; Incremental content addressed build cache
           #:cache-key
           #:cache-lookup
           #:cache-store
           #:cache-clear
           #:cache-default-directory
           ;; Deterministic multi-module loading and linking (#69)
           #:loaded-program
           #:loaded-program-entry
           #:loaded-program-order
           #:loaded-module
           #:loaded-module-name
           #:loaded-module-file
           #:loaded-module-exports
           #:loaded-module-imports
           #:load-program-modules
           #:link-program
           #:load-linked-program
           ;; Machine actionable repair edits and the fix engine
           #:apply-text-edits
           #:fix-source
           #:fix-diagnostics
           ;; Deterministic source lint checks (#196)
           #:lint-source
           #:lint-file
           #:lint-path
           ;; Deterministic Markdown documentation generator (#196)
           #:doc-source-markdown
           #:generate-docs
           ;; C header binding generator (#183)
           #:bindgen-source
           #:bindgen-file
           #:bindgen-module-name
           ;; Drogen library header exporter (#183)
           #:c-lib-guard-name
           #:c-lib-module-name
           #:emit-c-lib-module
           ;; Built-in def-test blocks and the test runner (#80)
           #:extract-module-tests
           #:run-module-tests
           ;; Deterministic JSON coverage report of drogen test (#196)
           #:test-coverage-json
           ;; Model Context Protocol tool server
           #:mcp-serve
           #:mcp-handle-line
           ;; Language Server Protocol server (#195)
           #:lsp-serve
           ;; Command line driver
           #:cli-run
           #:main))

(in-package #:drogen)

(defparameter *version* "0.3.0")

(defun version ()
  *version*)
