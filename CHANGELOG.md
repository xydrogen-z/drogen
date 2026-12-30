# Changelog

All notable changes to Drogen are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
semantic versioning once it reaches 1.0.0. Until then the minor line tracks the language scope
released from `docs/SPEC.md`.

## [0.3.0] - 2026-12-30

### Added

- Type surface completed (`#64`, `#67`, `#89`):
  - `(opt T)` and `(res T E)` with the `opt/none`, `opt/some`, `res/ok`, and `res/err`
    constructors, an explicit `(try expr (x T) (er E) body)` propagation, and exhaustive
    `match` over both (`examples/errors_demo.drg`). A `try` whose enclosing function does not
    return the matching `(opt R)` or `(res R E)` is `DRG-E3003`.
  - UTF-8 `str` and byte `slice` fat pointers over a static data region written into linear
    memory at a fixed offset, with the `str-len`, `bytes-len`, `bytes-get`, `slice-len`, and
    `slice-get` primitives (`examples/strings_demo.drg`).
  - `(def-const name T literal)` immutable module constants and `(def-global name T literal)`
    mutable module globals read with a bare symbol and written with `(global-set name value)`,
    lowered through every pass and emitted by both backends (`examples/globals_demo.drg`).
    Writing a `def-const` is `DRG-E3003` and a name declared twice across `def-fn`,
    `def-const`, and `def-global` is `DRG-E3003`.
- Multi-module imports and first-class functions (`#69`, `#70`):
  - `(imports (alias "relative/path.drg") ...)` loads each reachable file once, orders the
    graph by Kahn's algorithm with lexicographic tie breaks, rejects a cycle with `DRG-E6002`
    and a missing file with `DRG-E6001`, and flattens the graph into one Core IR module whose
    imported declarations are mangled to `<module>__<name>` (`src/modules/loader.lisp`,
    `tests/conformance/multimod/`). A call of an unexported name is `DRG-E6003`, an ambiguous
    call is `DRG-E6004`, a malformed entry is `DRG-E6005`, and a link collision is
    `DRG-E6006`.
  - `(fn-ref name)` takes a first-class function reference and `(call-indirect callee arg ...)`
    calls through it. Both backends number the referenced functions from zero in `(fns ...)`
    declaration order, so one module uses the same slot numbers everywhere
    (`examples/higher_order_demo.drg`).
- Capabilities, FFI, and contracts (`#74`, `#75`, `#76`, `#77`):
  - The io capability grows to five hooks: `print-i32`, `print-str`, `print-i64`, `print-f64`,
    and `proc-exit` (`examples/io_demo.drg`).
  - The capability-gated `fs` and `env` host shims `fs-read-file`, `fs-write-file`,
    `env-argc`, `env-get-arg`, and `env-get-var`, each returning the byte count it transferred
    or `-1i32`, with the `fs` and `env` effect tags and `(capability fs)` /
    `(capability env)` on an export (`examples/fs_env_demo.drg`, `docs/CAPABILITIES.md`).
  - `(def-extern name ((p T) ...) -> R ! (ffi) "c_symbol")` deterministic foreign declarations
    and their C ABI binding, with the `ffi` effect required at every call site
    (`docs/FFI.md`).
  - Executable `(pre expr)`, `(post expr)`, and loop `(invariant expr)` contract clauses that
    lower to deterministic traps under `--contracts check` and are removed under
    `--contracts strip` (`examples/contracts_demo.drg`).
- Standard library (`#91`, `#92`, `#93`):
  - `stdlib/str.drg` UTF-8 string and formatting helpers.
  - `stdlib/collections.drg` arena-backed `vec`, ring buffer, and `hash-map`.
  - `stdlib/hash.drg`, `stdlib/json.drg`, and `stdlib/sexp.drg` codecs.
  - Each module is pinned by a live Wasm and C99 conformance harness under
    `tests/conformance/`.
- Tooling (`#79`, `#102`, `#103`, `#110`):
  - `drogen fix <file> [--apply] [--format json|sexp|text]` computes the machine actionable
    repair edits the structured hints of a diagnostic carry, applies them in reverse offset
    order, and rejects every overlap (`src/fix.lisp`).
  - `drogen pkg verify [<dir>] [--format json|sexp]` recomputes the SHA-256 digest of every
    declared entrypoint and dependency of a content addressed `drogen.pkg.drg` manifest and
    `drogen.lock` lockfile (`src/pkg.lisp`, `docs/PACKAGES.md`).
  - `drogen mcp` serves newline delimited JSON-RPC 2.0 (Model Context Protocol) over stdin and
    stdout and exposes `drogen_version`, `drogen_check`, `drogen_format`, `drogen_expand`,
    `drogen_query`, `drogen_build`, and `drogen_pkg_verify` (`src/mcp/server.lisp`).
  - The incremental content addressed build cache of `src/cache.lisp`, keyed by
    `SHA-256(version + target + max-mem + max-fuel + contracts + source text)`, with
    `--no-cache` and `--cache-dir` and the `DROGEN_CACHE_DIR` environment variable.

- Deterministic source maps and structured runtime trap backtraces (`#104`):
  - `drogen build <file> --target wasm|c|wat -o <out> --emit-sourcemap <path>` writes a
    v0.1 JSON source map beside the artifact, with the source file, its SHA-256 digest,
    the target, the output file, and one sorted mapping per function carrying the
    originating `def-fn` span and the Wasm Code section body byte offset or the C99 or
    WAT definition line (`src/sourcemap.lisp`, docs/DIAGNOSTICS.md section 8).
  - `drogen:build-sourcemap`, `drogen:emit-sourcemap-json`, and
    `drogen:resolve-trap-location` are the pure entry points, and the last one maps a Wasm
    trap offset or a C99 line back to `{ file, fn, line, col }`.
  - A build with `--emit-sourcemap` bypasses the build cache so the map always matches the
    artifact, and a build without the flag keeps its artifact byte identical to the build
    emitted before source maps existed.
- Explicit closures with declared capture lists and effects (`#88`):
  - A closure declares every binding it captures and its type:
    `(closure (captures (k i32)) ((x i32)) -> i32 ! (pure) (i32.add x k))`.
    Nothing is captured implicitly, so a body that reads another binding of the enclosing
    function is `DRG-E3001`.
  - The closure type `(closure [T...] -> R ! (eff...))` names the same signature and effect
    set a function type names and is never interchangeable with it. A closure value is the
    `i32` byte offset of one environment record of `docs/ABI.md` section 6.7, whose first
    field is the function slot of the lifted trampoline and whose remaining fields are the
    captures in declaration order, laid out by the deterministic struct rules of issue #61.
  - Lowering lifts the body into a top level trampoline that takes the environment pointer
    and the declared parameters, and emits `(closure-make EnvType ClosureType slot capture
    ...)` at the creation site. The instruction allocates the record out of the arena of
    issue #66 and requires the `alloc` effect, so building a closure is never a hidden
    allocation.
  - `(closure-call c arg ...)`, and `(c arg ...)` for a binding of closure type, lower to
    the `call-indirect` of issue #70. Calling a closure checks the arity as `DRG-E3002`,
    the argument types as `DRG-E3003`, and the effect set of the closure type as
    `DRG-E3004`.
  - Both backends reuse the existing table, memory, and arena machinery: the WebAssembly
    backend emits the allocation, one `i32.store` per record field, and a `call_indirect`
    of the trampoline signature, and the C99 backend emits one `drg_closure_<env>`
    constructor per environment record type. A module that mentions no closure keeps its
    byte identical output (`examples/closures_demo.drg`).
- Parametric generics and their deterministic monomorphization (`#87`):
  - A `def-fn` or a `def-struct` may declare type parameters in a square bracket list
    right after its name, and an instantiation names its type arguments the same way, with
    no inference: `(def-fn identity [t] ((x t)) -> t ! (pure) x)` is called as
    `(identity [i32] 42i32)`, and `(def-struct pair [a b] (first a) (second b))` is
    instantiated where a type name is expected as `(struct-size (pair [i32 i64]))`.
  - The surface to surface pass of `src/generics.lisp` runs before lowering and turns
    every instantiation into one concrete specialization whose mangled name is the
    declared name, two underscores, and the type arguments joined by underscores
    (`identity__i32`, `pair__i32_i64`). It deduplicates identical instantiations, emits
    the specializations in lexicographic order of their mangled names, resolves generic
    to generic calls transitively, and removes every generic declaration, so the lowerer,
    the checker, both backends, and both runtimes only see concrete declarations
    (`examples/generics_demo.drg`).
  - A call of a non generic name with type arguments, a type argument that is not a
    concrete type name, and a repeated type parameter are `DRG-E3003`; a wrong type
    argument count is `DRG-E3002`; a type error inside an instantiation is the ordinary
    `DRG-E3003` of the checker once the specialization is concrete.
  - A module without a generic declaration and without an instantiation passes through the
    pass node for node, so a non generic module keeps its byte identical output.
- Self-hosted canonical reader and printer (`#108`, `docs/SELF_HOSTING.md` milestone M1):
  - `selfhost/reader.drg` is a pure v0.1 surface module that reads UTF-8 bytes in linear
    memory into one flat arena table of 40 byte nodes `(kind, span-start, span-end, line,
    col, payload-ptr, payload-len, first-child, next-sibling)`, covering lists, bracket
    lists, symbols, keywords, typed integers and floats, strings with `\" \\ \n \t \r`
    and `\u{HEX}` escapes, `#t`, `#f`, `#unit`, `#b[...]` byte vectors, and `;;` comments,
    and exporting `sh-read-init`, `sh-read-source`, `sh-node-count`, `sh-node-kind`,
    `sh-diag-code`, `sh-diag-line`, and `sh-diag-col` beside its table accessors.
  - `selfhost/printer.drg` formats that node table back into canonical UTF-8 bytes through
    `sh-print-bind` and `sh-print-program(out-ptr, out-cap)`, byte-identical to the stage-0
    `format` output.
  - Both modules report the reader diagnostics `DRG-E1001` .. `DRG-E1006` with the byte
    offset, line, and column of the span the stage-0 diagnostics sort first.
  - `tests/conformance/run_selfhost_reader_printer.mjs` and
    `tests/conformance/run_selfhost_reader_printer_c99.c` compare the Wasm and C99 builds
    against the stage-0 `format` and `check` output on every fixture,
    `examples/math_utils.drg`, `examples/loops.drg`, `stdlib/core.drg`, and a table of
    token parity vectors, and check round-trip tree equality and printed idempotence.
- Built-in `(def-test name expr)` blocks and the `drogen test` command (`#80`):
  - A surface module may carry `(def-test name expr)` members whose body is a `bool`
    expression over the functions of the same module; a repeated test name is `DRG-E3003`
    (`examples/tested_math.drg`).
  - Normal lowering strips every `def-test` member, so `check`, `build`, and `run` emit
    artifacts that carry no test code and no `__drg_test_` symbol.
  - `drogen test <file> [--target wasm|c] [--format json|sexp|text]` compiles the module
    with one exported zero argument wrapper per test, runs them in declaration order, and
    reports `PASS`/`FAIL` lines or the JSON and S-expression record, exiting `0` when every
    test passed, `1` when one failed or the module was rejected, and `2` on invalid usage.
- Deterministic fuel metering (`#96`):
  - The optional Core IR pass `instrument-ir-fuel` of `src/opt/fuel.lisp` appends one mutable
    `i64` budget global after every declared global and charges it through a `(fuel-tick)` at
    the entry of every function body and at the head of every loop body.
  - `drogen build --max-fuel <ticks>` and `drogen run --max-fuel <ticks>` meter both backends,
    which turn an empty budget into their own deterministic trap: WebAssembly `unreachable` and
    C99 `drg_trap`. An invalid budget exits `2`, and a build without the flag emits the
    byte-identical artifact it emitted before (`examples/fuel_demo.drg`).
  - The build cache key covers the budget, so a metered build can never reuse the artifact of an
    unmetered one.
- Dynamic linear memory growth (`#107`):
  - `(mem-pages)` and `(mem-grow delta)` Core IR primitives with the `alloc` effect, checked
    from the shared built-in table, lowered to `memory.size` and `memory.grow` on Wasm and to
    `drg_mem_size_pages()` and `drg_mem_grow(delta)` on C99 (`examples/mem_grow_demo.drg`).
  - `alloc-bytes` grows the linear memory for exactly the pages an allocation needs and traps
    only when the growth would pass the ceiling.
  - A deterministic page ceiling of sixteen pages, one MiB, declared as the maximum of the
    Wasm Memory section and as `DRG_MEM_MAX_PAGES` in `include/drogen_rt.h`, and settable with
    `drogen build --max-mem <pages>` and `drogen run --max-mem <pages>`.

## [0.2.0] - 2026-12-30

Major language, backend, tooling, and distribution release. Drogen now ships prebuilt standalone
binaries for Linux x64, macOS arm64, and Windows x64, one-line installers, aggregate types
(`struct`, fixed-size `array`, tagged-union `enum` with exhaustive `match`), an arena bump
allocator, Core IR optimizations, macro pattern matching with expansion traces, a differential
Wasm-vs-C99 oracle, reproducible builds, and the start of the standard library.

### Added

- Aggregate types and memory model:
  - `def-struct` with deterministic field layout, `field-get`, `field-set`, and `struct-size`
    (`examples/structs_demo.drg`, `#61`).
  - `def-array` fixed-size arrays with bounds-checked `array-get`, `array-set`, `array-size`, and
    `array-len` (`examples/arrays_demo.drg`, `#62`).
  - `def-enum` tagged unions and exhaustive `match` with `DRG-E3005` (`examples/enums_demo.drg`,
    `#63`).
  - Full-width linear memory load/store for `i32`, `u32`, `i64`, `u64`, `f32`, `f64`, and `u8`
    (`examples/memory_widths.drg`, `#65`).
  - Deterministic arena bump allocator with `alloc-bytes`, `arena-mark`, and `arena-reset`
    (`examples/arena_demo.drg`, `#66`).
- Arithmetic and conversions:
  - Bitwise remainder (`rem-s`, `rem-u`) and portable arithmetic right shift helpers in C99
    (`examples/bitwise_ops.drg`, `#85`).
  - Canonical numeric conversion table, 21 Wasm opcodes (`0xA7`-`0xBB`), and 8 bounds-checked C99
    float-to-int truncation helpers (`examples/casts.drg`, `#86`).
- Compiler and macro expander:
  - Deterministic Core IR optimization pass in `src/opt/optimize.lisp` (constant folding, trivial
    branch folding, dead pure temporary elimination, `#72`).
  - Multi-clause structural pattern matching in `def-macro` with `DRG-E2001` and CLI expansion
    traces via `drogen expand --trace --trace-format json|sexp` (`#71`).
- Standard library and benchmarks:
  - `stdlib/core.drg` (`#73`) and `stdlib/math.drg` (`#94`) with live Wasm and C99 conformance
    harnesses.
  - Real-world benchmarks: `examples/crc32.drg` (`0xCBF43926`) and `examples/mini_vm.drg` (`#83`).
- CLI and distribution:
  - `drogen query --format json|sexp` with pure ANSI Common Lisp SHA-256 and AST metadata
    (`src/query.lisp`, `#78`).
  - `drogen run <file> [--target wasm|c] [--fn <name>] [--args ...]` single-command compile and
    execute (`#81`).
  - Multi-OS release workflow (`.github/workflows/release.yml`, `#82`) publishing
    `drogen-linux-x64`, `drogen-macos-arm64`, `drogen-windows-x64.exe`, `drogen_rt.h`, `LICENSE`,
    and `SHA256SUMS.txt`.
  - Cross-platform zero-dependency installers `scripts/install.sh` and `scripts/install.ps1` with
    SHA-256 verification (`#137`).
- Verification and security:
  - Deterministic compiler fuzz suite in `tests/fuzz-tests.lisp` (`#97`).
  - Differential Wasm-vs-C99 execution oracle (871 bit-exact vectors, `#98`).
  - Reproducible builds CI job verifying 42/42 byte-identical artifacts across `wasm`, `wat`, and
    `c` (`#99`).
  - Draft 2020-12 JSON schema validator in `tests/conformance/validate_diagnostics.py` (`#100`).
  - 2,749 total checks passing across the SBCL test suite.
- Documentation and branding:
  - `docs/ABI.md` (`#68`), `docs/SELF_HOSTING.md` (`#84`), `docs/CONCURRENCY.md` (`#95`),
    `SECURITY.md` (`#101`), `docs/AI_COOKBOOK.md` (`#105`).
  - Reconciled `docs/DIAGNOSTICS.md` envelope status (`ok`/`error`) and 19-code coverage matrix
    (`#90`), and matched `docs/MACROS.md` to `ok`/`error`.
  - Pure-vector SVG logo (`assets/drogen-logo.svg`), banner (`assets/drogen-banner.jpg`), and
    updated `README.md` (`#111`).

### Fixed

- Surface `let` binding of a `unit` value no longer crashes the Wasm or C99 emitter (`#121`).
- Windows release job now adds the Chocolatey SBCL install directory to `GITHUB_PATH` defensively.

### Known Limitations

- Single-module compilation only; multi-module imports (`#69`) and `call-indirect` (`#70`) land
  in the next release.
- Built-in `opt`/`res`/`try` error propagation (`#64`), UTF-8 `str`/`slice` literals (`#67`),
  and package manifests (`#102`) land in the next release.
- Linear memory starts at a fixed 64 KiB page; dynamic `memory.grow` (`#107`) lands in the next
  release.

## [0.1.0] - 2026-12-30

First release of the Drogen bootstrap compiler. It covers the v0.1 subset of the surface language
end to end: source text in, validated Core IR in the middle, WebAssembly MVP and portable C99 out,
plus a command line driver and a conformance suite that executes both emitted artifacts.

### Added

- AI-native Lisp language specification in `docs/SPEC.md`, describing the canonical single-form
  S-expressions, explicit types and effects, deterministic output, and structured diagnostics.
- Structured diagnostics in `docs/DIAGNOSTICS.md` with stable machine-readable codes and structured
  fields, implemented in `src/diagnostics.lisp`, and JSON and S-expression serializers in
  `src/diagnostics-format.lisp`.
- Canonical reader and printer (`src/reader/`, `src/printer/`) with source spans and no read-time
  sugar.
- Hygienic macro expander in `src/expander/expander.lisp`, specified in `docs/MACROS.md`, with
  expansion traces and per-step hygiene marks.
- Typed Core IR and static type and effect checker in `docs/CORE_IR.md` and
  `src/checker/ir-checker.lisp`.
- Surface to Core IR lowering pass in `src/lower/lower.lisp` for the v0.1 surface subset, rejecting
  unsupported constructs with `DRG-E4001` at stage `lower`.
- Dotted symbol support, so typed operators such as `i32.add` and `f64.mul` read and expand as
  single symbols.
- Structured `loop` and `recur`, lowered to Core IR and emitted by both backends.
- Capability-gated `print-i32` shim behind the `io` capability in the Wasm and C99 backends.
- Linear memory support: `mem-load-i32` and `mem-store-i32` behind the `alloc` capability over the
  64 KiB linear memory of both backends.
- Cleanroom WebAssembly MVP emitter in `src/backend/wasm/wasm-emitter.lisp` with WAT output.
- Cleanroom portable C99 emitter in `src/backend/native/c99-emitter.lisp` and the runtime header
  `include/drogen_rt.h`.
- Command line driver in `src/cli.lisp` exposing `version`, `format`, `check`, `expand`, and
  `build --target wasm|c|wat`, with `drogen:cli-run` as a pure exit code function and
  `drogen:main` as the only quitting entry point.
- Standalone executable image build in `scripts/build-cli.lisp`, honouring `DROGEN_OUT`.
- Conformance test suite across the reader, printer, expander, lowering, checker, both backends,
  diagnostics serialization, and the command line driver; the repository runs the whole suite with
  zero SBCL warnings.
- Live Wasm and C99 execution in CI: `examples/math_utils.drg`, `examples/float_math.drg`, and
  `examples/loops.drg` are compiled and executed by the `verify-backends` job.

### Known Limitations

- v0.1.0 covers the scalar types `i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `bool`, and `unit` only.
- Compilation is single module: there are no module imports or cross-module linking yet.
- The only host hook is `print-i32` behind the `io` capability.
- Linear memory is a fixed 64 KiB region addressed by `i32` load and store instructions.
- Aggregate types (`struct`, `enum`, `slice`), multi-module imports, and garbage collection or
  allocator strategies beyond the bump and static arena are planned for future releases.

[0.3.0]: https://github.com/xydrogen-z/drogen/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/xydrogen-z/drogen/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/xydrogen-z/drogen/releases/tag/v0.1.0
