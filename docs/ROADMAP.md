# Roadmap

Milestones are staged and each item maps to exactly one GitHub issue. Every row of every wave
below records the state of that issue on `main`; the **v1.0.0 Readiness Checklist** at the end of
this document is the single normative statement of what is finished and what still gates the
v1.0.0 release.

Status legend: **Done** means implemented, tested, and covered by the SBCL suite and CI on
`main`. **In progress** means a branch or draft exists and the work is not merged. **Planned**
means specified only.

## Stage 0 - Foundation

| Issue | Item | Status |
| --- | --- | --- |
| #1 | Repository scaffold and CI | Done |
| #2 | Core documentation | Done |

## Stage 1 - Specifications

| Issue | Item | Status |
| --- | --- | --- |
| #3 | Language Specification v0.1 | Done |
| #4 | Structured diagnostic schema | Done |
| #6 | Hygienic macro model | Done (specification and expander, #24, plus multi-clause patterns, #71) |
| #7 | Typed Core IR and effects | Done |
| #10 | Native backend strategy | Done (specification and C99 backend, #25) |

## Stage 2 - Core Frontend

| Issue | Item | Status |
| --- | --- | --- |
| #5 | Canonical reader and printer | Done |
| #8 | Core IR validator and type/effect checker | Done |

## Stage 3 - Backends and Verification

| Issue | Item | Status |
| --- | --- | --- |
| #9 | WebAssembly MVP backend emitter | Done |
| #11 | End-to-end conformance test harness | Done |

## Wave 2 - Runtime, Expander, Native Backend, Driver

| Issue | Item | Status |
| --- | --- | --- |
| #23 | Structured diagnostic serialization | Done |
| #24 | Hygienic macro expander | Done |
| #25 | Portable C99 backend and `include/drogen_rt.h` | Done |
| #26 | Command line driver | Done |
| #27 | End-to-end Wasm validation and strict C99 compile verification in CI | Done |

## Wave 3 - Frontend Lowering

| Issue | Item | Status |
| --- | --- | --- |
| #33 | End-to-end execution of emitted Wasm and C99 units in CI | Done |
| #34 | SBCL style-warning cleanup in the command line driver | Done |
| #35 | Surface to Core IR lowering pass (v0.1 subset) | Done |
| #36 | Capability-gated `print-i32` shim in the Wasm and C99 backends | Done |
| #37 | Surface module compilation in the CLI and the `math_utils` dogfood example | Done |
| #44 | `math_utils` upgraded to real `i32` math and executed in CI | Done |

## Wave 4 - Reader, Examples, Loops, and Standalone Binary

| Issue | Item | Status |
| --- | --- | --- |
| #43 | Non-leading dots in symbol names | Done |
| #44 | `math_utils` upgraded to real `i32` math and executed in CI | Done |
| #45 | SBCL style-warning cleanup | Done |
| #46 | `loop`/`recur` lowering and Wasm/C99 codegen | Done |
| #47 | Standalone `drogen` binary build target | Done |

Wave 4 is complete: the reader accepts non-leading dots in symbol names (#43), the
`math_utils` dogfood example computes real `i32` arithmetic and is executed in CI (#44), the
remaining SBCL style-warnings are gone (#45), `loop`/`recur` lower to Core IR and codegen for
both the Wasm and C99 backends (#46), and `scripts/build-cli.lisp` builds a standalone
`drogen` executable image (#47).

The standalone binary of #47 is built with `DROGEN_OUT=build/drogen sbcl --non-interactive
--load scripts/build-cli.lisp`, which loads the ASDF system and calls
`sb-ext:save-lisp-and-die` with `:executable t` on a zero argument toplevel wrapping
`drogen:main`. The output path is read from `DROGEN_OUT` and defaults to `build/drogen`,
which is gitignored so the image is never committed. The `verify-backends` job of CI builds
the image and smoke-tests `version`, `check examples/math_utils.drg`, `check
examples/loops.drg`, and `build examples/loops.drg --target wasm` through the binary. The
driver itself is unchanged: `drogen:cli-run` stays a pure function of its argument list and
`drogen:main` stays the only entry point that quits.

The lowering pass of #35 lives in `src/lower/lower.lisp` and is covered by
`tests/lower-tests.lisp`. It lowers the v0.1 surface subset of `docs/SPEC.md` section 4 into
flat Core IR that passes `check-ir-module`, `emit-wasm-module`, and `emit-c99-module`, and it
rejects every other surface construct with DRG-E4001 at stage `lower`.

The command line driver of #37 now compiles a surface program end to end: `drogen check` and
`drogen build` detect a `(module ...)` program, expand and lower it with `lower-module`, and
validate or emit the resulting Core IR, while `(ir-module ...)` sources keep the unchanged Core
IR path. `examples/math_utils.drg` is the multi-function surface example used by
`tests/cli-tests.lisp`, and the `verify-backends` job validates its Wasm output with Node and
compiles its C99 output with `gcc -std=c99 -Wall -Wextra -Werror`.

Issue #44 upgraded `examples/math_utils.drg` to real `i32` arithmetic: the module now exports
`square`, `clamp-positive`, and `sum-of-squares`, built from `i32.mul`, `i32.lt`, and `i32.add`
with no `bool` stand-ins for comparisons. Both emitted artifacts are executed in the
`verify-backends` job: `tests/conformance/run_math_utils_wasm.mjs` runs the Wasm build in Node
and `tests/conformance/run_math_utils_c99.c` runs the C99 build under `gcc`, and the two harnesses
assert the same eight results.

Wave 3 is complete: the end-to-end execution of emitted Wasm and C99 units in CI (#33), the SBCL
style-warning cleanup in the command line driver (#34), the surface to Core IR lowering pass
(#35), the capability-gated `print-i32` shim (#36), and surface module compilation in the command
line driver with the `math_utils` dogfood example (#37).

Wave 2 is complete: the diagnostic serializers of #23, the hygienic macro expander of #24, the
portable C99 backend and its runtime header `include/drogen_rt.h` of #25, the command line driver of
#26, and the end-to-end Wasm validation and strict C99 compile verification in CI of #27.

Stage 0 through Stage 3 are complete for the v0.1 scope: the scaffold and CI of #1, the
documentation of #2, #3, #4, #7, and #10, the reader and printer of #5, the Core IR validator and
type/effect checker of #8, the WebAssembly MVP emitter of #9, and the end-to-end conformance harness
of #11.

The two design-complete items now have running implementations: the hygienic macro expander of #6
landed as #24 (`src/expander/`) and the native C99 backend of #10 landed as #25
(`src/backend/native/` and `include/`). The WebAssembly backend of #9 implements the MVP
subset of [BACKEND_WASM.md](BACKEND_WASM.md) only. See [ARCHITECTURE.md](ARCHITECTURE.md) for the
component map and the current status of every stage.

## Wave 5 - Aggregate Types, Memory Model, and Operators

| Issue | Item | Status |
| --- | --- | --- |
| #61 | Struct layouts and `field-get` / `field-set` / `struct-size` | Done |
| #62 | Fixed-size array type and bounds-checked indexing | Done |
| #63 | Tagged-union `enum` and exhaustive `match` | Done |
| #64 | `opt`, `res`, and explicit `try` propagation | Done |
| #65 | Linear memory load/store for every scalar width and `u8` | Done |
| #66 | Deterministic arena bump allocator | Done |
| #67 | UTF-8 `str` and byte `slice` fat pointers with a static data region | Done |
| #85 | Bitwise remainder and portable arithmetic shift helpers | Done |
| #86 | Explicit numeric conversion and cast operators | Done |
| #89 | `def-const` and typed module globals | Done |

## Wave 6 - Modules, Capabilities, and Machine Tooling

| Issue | Item | Status |
| --- | --- | --- |
| #69 | Deterministic multi-module imports and cross-module resolution | Done |
| #70 | First-class function references and `call-indirect` | Done |
| #71 | Multi-clause macro patterns and CLI expansion traces | Done |
| #72 | Deterministic Core IR constant folding and dead-code elimination | Done |
| #73 | Pure zero-dependency `stdlib/core.drg` | Done |
| #74 | io hooks `print-str`, `print-i64`, `print-f64`, `proc-exit` | Done |
| #75 | Capability-gated `fs` and `env` host shims | Done |
| #76 | Deterministic `def-extern` declarations and C ABI binding | Done |
| #77 | Executable `pre`, `post`, and `invariant` contract annotations | Done |
| #78 | AST hashing and the `drogen query` subcommand | Done |
| #79 | Machine actionable repair edits and the `drogen fix` subcommand | Done |
| #80 | Built-in `def-test` blocks and the `drogen test` command | Done |

## Wave 7 - Execution, Verification, and Performance

| Issue | Item | Status |
| --- | --- | --- |
| #81 | `drogen run` single-command compile and execute | Done |
| #83 | `crc32.drg` and `mini_vm.drg` benchmarks | Done |
| #96 | Deterministic fuel metering via `--max-fuel` | Done |
| #97 | Deterministic seeded compiler fuzz harness | Done |
| #98 | Differential Wasm-vs-C99 execution oracle | Done |
| #99 | Reproducible SHA-256 build verification in CI | Done |
| #100 | Draft 2020-12 JSON Schema validator for CLI outputs | Done |
| #107 | Dynamic linear memory growth with `mem-pages` and `mem-grow` | Done |
| #110 | Incremental content addressed build cache | Done |

## Wave 8 - Standard Library, Packaging, and Developer Surface

| Issue | Item | Status |
| --- | --- | --- |
| #91 | UTF-8 string and formatting library `stdlib/str.drg` | Done |
| #92 | Arena-backed `vec`, ring buffer, and `hash-map` collections | Done |
| #93 | `hash`, JSON, and S-expression codecs | Done |
| #94 | `stdlib/math.drg` and the IEEE-754 edge policy | Done |
| #102 | Content addressed package manifest and lockfile | Done |
| #103 | `drogen mcp` stdio Model Context Protocol tool server | Done |
| #104 | Deterministic source maps and structured trap backtraces | Done |
| #121 | Unit-typed `let` bindings in the Wasm and C99 emitters | Done |

## Wave 9 - Self-Hosting Bootstrap

| Issue | Item | Status |
| --- | --- | --- |
| #84 | Self-hosting bootstrap specification | Done |
| #108 | Self-hosted stage-1 canonical reader and printer | Done (milestone M1) |
| #88 | Closures and first-class lambdas | Done (PR #166) |
| #109 | Self-hosted stage-1 checker and WebAssembly emitter | Done (stage-1 scalar subset, PR #168) |

The stage-0 copy of the compiler under `src/`, loaded as the ASDF system `drogen`, remains the
only complete compiler. Milestone M1 of
[SELF_HOSTING.md](SELF_HOSTING.md) is done: `selfhost/reader.drg` and `selfhost/printer.drg`
read and print the v0.1 surface language and match the stage-0 `format` output byte for byte
(`#108`). Closures (`#88`, PR #166) and the stage-1 scalar Core IR checker and WebAssembly
emitter (`#109`, PR #168) are merged on `main`. Full `selfhost/` coverage and the Stage-2 ==
Stage-3 fixed point remain open and are tracked in `#193`.

## Wave 10 - Release Engineering and Documentation

| Issue | Item | Status |
| --- | --- | --- |
| #55 | `v0.1.0` release metadata and `CHANGELOG.md` | Done |
| #56 | Tagged GitHub Release workflow | Done |
| #82 | Windows and macOS standalone builds | Done |
| #101 | `SECURITY.md` threat model and supply chain policy | Done |
| #105 | Token-efficient AI agent cookbook | Done |
| #111 | Transparent SVG logo, banner, and README polish | Done |
| #137 | Cross-platform zero-dependency installers | Done |
| #142 | `v0.2.0` release metadata and changelog | Done |

## Wave 11 - Documentation Reconciliation

| Issue | Item | Status |
| --- | --- | --- |
| #68 | Deterministic memory layout and ABI specification | Done |
| #84 | Self-hosting bootstrap specification | Done |
| #90 | Diagnostic envelope status and the full code matrix | Done |
| #95 | Deterministic structured concurrency and actor model | Done (specification only, see [CONCURRENCY.md](CONCURRENCY.md)) |
| #106 | Full spec-to-implementation reconciliation for v1.0.0 readiness | This document |

Concurrency of #95 is specified and is **not** implemented: no `spawn`, `scope`, `chan`, `send`,
`recv`, `join`, `cancel`, or `conc` effect tag exists in the reader, the expander, the lowering
pass, the checker, or either backend.

## v1.0.0 Readiness Checklist

The release gate for `v1.0.0` is the list below. Every checked line has been verified against the
source tree on `main` (`e6cdc78`).

### Verified complete

- [x] Surface language: canonical single-form S-expressions, dotted operator symbols, `let`,
      two-armed `if`, `loop`/`recur`, `def-fn`, `def-extern`, `def-const`, `def-struct`,
      `def-array`, `def-enum`, `match`, `opt`/`res`/`try`, `str`/`slice`, `pre`/`post`/`invariant`
      contracts, parametric generics, and multi-module `imports`.
- [x] Static checker: type and effect checking over the whole surface, the capability lattice of
      [CAPABILITIES.md](CAPABILITIES.md), and the structured codes `DRG-E1001` .. `DRG-E6006`.
- [x] Both backends: WebAssembly MVP with WAT text output, and portable C99 with
      `include/drogen_rt.h`. Each rejects anything outside its subset with `DRG-E4001`.
- [x] Executable verification: Wasm and C99 execution harnesses for every example and stdlib
      module, the differential Wasm-vs-C99 oracle (`#98`), the seeded fuzz suite (`#97`), the
      JSON schema validator (`#100`), and the reproducible byte-identical build job (`#99`).
- [x] CLI: all eleven subcommands (`version`, `format`, `check`, `fix`, `expand`, `build`,
      `query`, `pkg verify`, `mcp`, `run`, `test`) and all fourteen flags documented in
      [README.md](../README.md) match `src/cli.lisp`.
- [x] Diagnostics: every `DRG-E*` code emitted anywhere in `src/` appears in the code matrix of
      [DIAGNOSTICS.md](DIAGNOSTICS.md), and every implemented code names the file and test that
      pin it.
- [x] Determinism: byte-identical output for repeated builds, content addressed build cache
      (`#110`), reproducible builds job (`#99`), deterministic source maps (`#104`).
- [x] Standard library: `stdlib/core.drg`, `stdlib/str.drg`, `stdlib/math.drg`,
      `stdlib/collections.drg`, `stdlib/hash.drg`, `stdlib/json.drg`, `stdlib/sexp.drg`, each
      pinned by a live Wasm and C99 conformance harness.
- [x] Closures and first-class lambdas (`#88`, PR #166).
- [x] Self-hosted stage-1 scalar checker and WebAssembly emitter (`#109`, PR #168, v0.1 scalar
      subset; full coverage remains gated by `#193`).
- [x] Distribution: prebuilt `linux-x64`, `macos-arm64`, and `windows-x64` binaries, one-line
      installers with SHA-256 verification (`#137`), and the tagged release workflow (`#56`).
- [x] Test suite: 4,366 checks passing across the SBCL test suite, with zero SBCL warnings.

### Remaining gates

- [ ] `#193` full `selfhost/` coverage and the Stage-2 == Stage-3 fixed point. `selfhost/`
      currently covers the reader and printer (M1) and the stage-1 scalar checker and Wasm
      emitter subset (PR #168); the stage-0 SBCL compiler remains the complete reference
      compiler.
- [ ] macOS release runner: the `macos-arm64` asset is published, but the release job is not
      pinned to a self-hosted runner, so a hosted runner outage still blocks a release.
- [ ] Structured concurrency (`#95`) is specified but unimplemented. It is not a v1.0.0 gate;
      the specification is normative for a later release.
