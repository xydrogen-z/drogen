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
| #35 | Surface to Core IR lowering pass (v0.1 subset) | Done |

The lowering pass of #35 lives in `src/lower/lower.lisp` and is covered by
`tests/lower-tests.lisp`. It lowers the v0.1 surface subset of `docs/SPEC.md` section 4 into
flat Core IR that passes `check-ir-module`, `emit-wasm-module`, and `emit-c99-module`, and it
rejects every other surface construct with DRG-E4001 at stage `lower`.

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
