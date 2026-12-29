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
| Canonical reader | `src/reader/` | Planned | #5 |
| Canonical printer | `src/printer/` | Planned | #5 |
| Hygienic macro expander | `src/expander/` | Planned | #6 |
| Typed Core IR | `src/ir/` | Planned | #7 |
| IR validator and type/effect checker | `src/checker/` | Planned | #8 |
| WebAssembly MVP backend emitter | `src/backend/wasm/` | Planned | #9 |
| Native backend strategy | `src/backend/native/` | Planned | #10 |
| End-to-end conformance test harness | `tests/` | Planned | #11 |

Implemented today: `src/package.lisp`, `tests/package.lisp`, and `tests/suite.lisp` only. These files
form the ASDF scaffold and the test suite skeleton. No compiler stage is implemented.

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
- [CLEANROOM.md](CLEANROOM.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
