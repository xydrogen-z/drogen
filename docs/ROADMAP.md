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

Stage 0 through Stage 3 are complete for the v0.1 scope: the scaffold and CI of #1, the
documentation of #2, #3, #4, #7, and #10, the reader and printer of #5, the Core IR validator and
type/effect checker of #8, the WebAssembly MVP emitter of #9, and the end-to-end conformance harness
of #11.

Two items are design complete and still need a follow-up milestone before their code exists: the
hygienic macro expander of #6 (`src/expander/` is not created yet) and the native C99 backend of
#10 (`src/backend/native/` is not created yet). The WebAssembly backend of #9 implements the MVP
subset of [BACKEND_WASM.md](BACKEND_WASM.md) only. See [ARCHITECTURE.md](ARCHITECTURE.md) for the
component map and the current status of every stage.
