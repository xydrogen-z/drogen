# Roadmap

Milestones are staged and each item maps to exactly one GitHub issue.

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
| #6 | Hygienic macro model | Specification done, expander implementation is a follow-up milestone |
| #7 | Typed Core IR and effects | Done |
| #10 | Native backend strategy | Specification done, C99 backend implementation is a follow-up milestone |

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
(#35), the capability-gated `print-i32` shim (#36), and surface module compilation in the
command line driver with the `math_utils` dogfood example (#37).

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

The planned self-hosting bootstrap of the compiler is specified in
[SELF_HOSTING.md](SELF_HOSTING.md) (#84).

The planned deterministic structured concurrency and actor model is specified in
[CONCURRENCY.md](CONCURRENCY.md) (#95).
