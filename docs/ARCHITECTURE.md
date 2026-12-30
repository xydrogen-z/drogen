# Architecture

## Compiler pipeline

```
source (.drg)
    |
    v
canonical reader
    |
    v
macro expander
    |
    v
Typed Core IR
    |
    v
static type/effect checker
    |
    v
WebAssembly MVP / native backend
```

Every stage is deterministic: the same input must produce the same output bytes on every run and on
every machine.

## Components

| Stage | Planned directory | Current status | Tracking issue |
| --- | --- | --- | --- |
| Language specification v0.1 | none (documents) | Planned | #3 |
| Structured diagnostic schema | none (documents) | Planned | #4 |
| Structured diagnostics runtime | `src/diagnostics.lisp` | Implemented (v0.1) | #5 |
| Structured diagnostic serialization | `src/diagnostics-format.lisp` | Implemented (v0.1) | #23 |
| Canonical reader | `src/reader/` | Implemented (v0.1) | #5 |
| Canonical printer | `src/printer/` | Implemented (v0.1) | #5 |
| Hygienic macro expander | `src/expander/` | Implemented (v0.1) | #24 |
| Typed Core IR | `src/ir/` | Planned | #7 |
| IR validator and type/effect checker | `src/checker/` | Implemented (v0.1) | #8 |
| WebAssembly MVP backend emitter | `src/backend/wasm/` | Implemented (v0.1 MVP) | #9 |
| Native backend strategy | `src/backend/native/` | Planned | #10 |
| End-to-end conformance test harness | `tests/conformance/` | Implemented (v0.1) | #11 |

Implemented today: the ASDF scaffold (`src/package.lisp`, `tests/package.lisp`, `tests/suite.lisp`),
the structured diagnostics runtime (`src/diagnostics.lisp`), the canonical diagnostic
serializers for the v0.1 JSON envelope and its S-expression mirror
(`src/diagnostics-format.lisp`, specified in [DIAGNOSTICS.md](DIAGNOSTICS.md)), the
canonical reader (`src/reader/ast.lisp`, `src/reader/reader.lisp`), the canonical printer
(`src/printer/printer.lisp`), the deterministic hygienic macro expander
(`src/expander/expander.lisp`, specified in [MACROS.md](MACROS.md)), the Core IR validator
and type/effect checker
(`src/checker/ir-checker.lisp`), and the WebAssembly MVP backend emitter
(`src/backend/wasm/wasm-emitter.lisp`, described in [BACKEND_WASM.md](BACKEND_WASM.md)) with
their tests in `tests/reader-printer-tests.lisp`, `tests/checker-tests.lisp`, and
`tests/wasm-backend-tests.lisp`; the diagnostic serializers are covered by
`tests/diagnostics-format-tests.lisp` and the macro expander by
`tests/expander-tests.lisp`. The end-to-end conformance harness of #11 lives in
`tests/conformance-tests.lisp` and drives the fixtures under `tests/conformance/fixtures/`
through the public pipeline. The expander implements the subset of
[MACROS.md](MACROS.md) listed in its status section; the IR builder and the native backend
are still planned. The WebAssembly backend implements the MVP subset of
[BACKEND_WASM.md](BACKEND_WASM.md) only.

## Design constraints

- Deterministic, byte-identical outputs: compiler output must not depend on hash iteration order, time,
  host locale, or filesystem ordering.
- Machine-readable diagnostics: every error has a stable code and structured fields, defined by the
  diagnostic schema specification in #4.
- Explicit types and effects: no implicit inference that changes program meaning.
- Common Lisp (SBCL) bootstrap host: the compiler itself is written in portable Common Lisp and
  loaded as the ASDF system `drogen`.
- SHA-256 Git repository: `xydrogen-z/drogen` uses the SHA-256 Git object format. CI therefore clones
  with `git clone` instead of `actions/checkout@v4`.
- Cleanroom provenance: see [CLEANROOM.md](CLEANROOM.md).

## Related documents

- [ROADMAP.md](ROADMAP.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [CLEANROOM.md](CLEANROOM.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
