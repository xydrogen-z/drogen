;;;; SPDX-License-Identifier: AGPL-3.0-or-later

(asdf:defsystem "drogen"
  :version "0.3.0"
  :license "AGPL-3.0-or-later"
  :serial t
  :components ((:file "src/package")
               (:file "src/diagnostics")
               (:file "src/diagnostics-format")
               ;; the query module reuses the JSON string escaping and the canonical
               ;; printer, so it loads after diagnostics-format and before the driver
               (:file "src/query")
               (:file "src/reader/ast")
               (:file "src/reader/reader")
               (:file "src/printer/printer")
               (:file "src/expander/expander")
               ;; the checker owns the shared *ir-memory-ops* table the lowerer and both
               ;; backends read, so it is loaded before the stages that consult it
               (:file "src/checker/ir-checker")
               (:file "src/opt/optimize")
               ;; value numbering, inlining, loop motion, and unreachable function
               ;; elimination reuse the SSA scaffolding and the per function passes of
               ;; src/opt/optimize, and the driver of the optimization levels lives at
               ;; the bottom of this file, so it loads right after it
               (:file "src/opt/passes")
               ;; bounds-check elimination, escape analysis, arena-to-stack promotion,
               ;; and the deterministic --opt-report JSON formatter of issue #190
               (:file "src/opt/bce-escape")
               ;; the fuel meter reads the Core IR shape the checker fixes and the emitters
               ;; honour, and the driver threads its budget into both backends, so it
               ;; loads after the checker and before the backends
               (:file "src/opt/fuel")
               ;; deterministic monomorphization of issue #87 runs on the surface AST before
               ;; the lowerer, so it loads after the reader it reuses and before lower
               (:file "src/generics")
               ;; associated functions of issue #175 run right after the generic pass and right
               ;; before lowering, so the pass reuses the substitution and mangling helpers of
               ;; src/generics.lisp and the lowerer never sees an impl declaration
               (:file "src/assoc-fn")
               ;; explicit traits of issue #173 run right after the assoc-fn pass and right
               ;; before lowering, so the lowerer never sees an impl or def-trait declaration
               (:file "src/traits")
               ;; compile-time evaluation of issue #176 runs on the monomorphic surface AST
               ;; before lowering, so it loads after the generics pass it reuses
               (:file "src/comptime/eval")
               (:file "src/lower/lower")
               (:file "src/backend/wasm/wasm-emitter")
               ;; guest WebAssembly executor for isolated-arena actors and channels (#187)
               (:file "src/backend/wasm/wasm-actors")
               (:file "src/backend/native/c99-emitter")
               ;; direct native machine-code backend (x86-64 ELF64, #191)
               (:file "src/backend/native/machine-ir")
               (:file "src/backend/native/x86-64")
               (:file "src/backend/native/elf64")
               ;; the source map generator reuses the source and query digests, the IR
               ;; spans, and the C99 and WAT function name spellings, and the driver
               ;; writes a map behind --emit-sourcemap, so it loads after both backends
               ;; and before cli
               (:file "src/sourcemap")
               ;; deterministic DWARF v5, COFF CodeView, and debug side-file emitters
               ;; reuse src/sourcemap spans and query-sha256-hex (#192)
               (:file "src/debug-info")
               ;; the pkg module reuses the SHA-256 of the query module and the reader,
               ;; and the driver dispatches its verify command, so it loads before the driver
               (:file "src/pkg")
               ;; the build cache reuses the SHA-256 of the query module and the version,
               ;; and the driver stores and looks up artifacts, so it loads before cli
               (:file "src/cache")
               ;; the multi-module loader lowers and links imported modules through the
               ;; reader, the lowerer, and the checker tables, and the driver dispatch
               ;; of issue #69 consults it, so it loads after both and before the driver
               (:file "src/modules/loader")
               ;; the fix engine reuses the reader, the lowerer, the checker, and the
               ;; printer, and the driver dispatches its fix command, so it loads before cli
               (:file "src/fix")
               ;; the test runner reuses the reader, the lowerer, the checker, the loader,
               ;; and the shared JSON and S-expression writers, and the driver dispatches
               ;; its test command with the executor the run probe builds, so it loads
               ;; before cli
               (:file "src/test-runner")
               ;; the linter reuses the reader and the shared diagnostic writers, and the
               ;; driver dispatches its lint command, so it loads before cli
               (:file "src/lint")
               ;; the documentation generator reuses the reader and the linter directory
               ;; walk, and the driver dispatches its doc command, so it loads before cli
               (:file "src/doc")
               ;; the C header binding generator reuses the shared diagnostic writers and
               ;; the canonical printer, and the driver dispatches its bindgen command, so
               ;; it loads before cli
               (:file "src/bindgen")
               (:file "src/cli")
               ;; the MCP tool server answers with the driver and its subcommands, so it
               ;; loads after cli and before the test system that drives it
               (:file "src/mcp/server")
               ;; the LSP server reuses the JSON parser and compact writer of the MCP
               ;; server plus the compiler modules, and the driver dispatches its lsp
               ;; command, so it loads after both and before the test system that drives it
               (:file "src/lsp/server"))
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
               (:file "tests/c99-backend-tests")
               ;; direct native machine-code backend tests (#191)
               (:file "tests/native-codegen-tests")
               (:file "tests/cli-tests")
               (:file "tests/lower-tests")
               (:file "tests/fuzz-tests")
               (:file "tests/opt-tests")
               ;; bounds-check elimination and escape analysis tests (#190)
               (:file "tests/opt-analysis-tests")
               (:file "tests/pkg-tests")
               (:file "tests/modules-tests")
               (:file "tests/mcp-tests")
               (:file "tests/lsp-tests")
               (:file "tests/cache-tests")
               (:file "tests/fix-tests")
               (:file "tests/test-runner-tests")
               (:file "tests/fuel-tests")
               (:file "tests/contracts-tests")
               (:file "tests/generics-tests")
               ;; extended parametric generics (#177)
               (:file "tests/generics-ext-tests")
               (:file "tests/assoc-fn-tests")
               ;; explicit traits of issue #173
               (:file "tests/traits-tests")
               ;; dynamic trait objects and fat-pointer vtables of issue #174
               (:file "tests/dyn-traits-tests")
               ;; linear ownership and move checking of issue #180
               (:file "tests/ownership-tests")
               (:file "tests/comptime-tests")
               (:file "tests/sourcemap-tests")
               ;; DWARF v5, CodeView, C99 #line, determinism, and path-policy tests (#192)
               (:file "tests/debug-info-tests")
               (:file "tests/stack-aggregates-tests")
               (:file "tests/lint-tests")
               (:file "tests/doc-tests")
               (:file "tests/stdlib-alloc-tests")
               (:file "tests/bindgen-tests")
               ;; extended FFI: structs, pointers, views, and callbacks (#182)
               (:file "tests/ffi-ext-tests")
               ;; capability gated POSIX/Win32 fd and directory I/O (#184)
               (:file "tests/fs-io-tests")
               ;; capability gated TCP/UDP sockets and polling (#185)
               (:file "tests/net-io-tests")
               ;; capability gated clocks, timers, process spawning, signals (#186)
               (:file "tests/os-runtime-tests")
               ;; capability gated OS threads, atomics, mutexes, condvars (#188)
               (:file "tests/threads-tests")
               ;; isolated-arena actors, typed channels, deterministic scheduler (#187)
               (:file "tests/actors-tests")
               ;; stage-1 self-hosted strict C99 emitter (#193)
               (:file "tests/selfhost-c99-tests")
               (:file "tests/suite"))
  :perform (test-op (o s)
             (uiop:symbol-call :drogen/tests :run)))
