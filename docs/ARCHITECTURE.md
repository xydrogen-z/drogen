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
surface to Core IR lowering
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
| Surface to Core IR lowering | `src/lower/` | Implemented (v0.1 subset) | #35 |
| IR validator and type/effect checker | `src/checker/` | Implemented (v0.1) | #8 |
| WebAssembly MVP backend emitter | `src/backend/wasm/` | Implemented (v0.1 MVP) | #9 |
| C99 native backend emitter and runtime header | `src/backend/native/`, `include/` | Implemented (v0.1 MVP) | #25 |
| End-to-end conformance test harness | `tests/conformance/` | Implemented (v0.1) | #11 |
| Command line driver | `src/cli.lisp` | Implemented (v0.1) | #26 |
| Backend artifact verification in CI | `.github/workflows/ci.yml` | Implemented (v0.1) | #27 |
| Deterministic memory layout and ABI specification | none (documents) | Specification (v0.1 draft), see [ABI.md](ABI.md) | #68 |
| Package manifest and lockfile verification | `src/pkg.lisp` | Implemented (v0.1), see [PACKAGES.md](PACKAGES.md) | #102 |
| Deterministic multi-module loader and linker | `src/modules/loader.lisp` | Implemented (v0.1 subset), see SPEC.md section 4.6 | #69 |
| Deterministic fuel metering | `src/opt/fuel.lisp` | Implemented (v0.1), see SPEC.md section 8.1 | #96 |
| Deterministic FFI declarations and C ABI binding | `src/lower/lower.lisp`, `src/checker/ir-checker.lisp`, both backends | Implemented (v0.1), see [FFI.md](FFI.md) | #76 |
| Capability gated fs and env host shims | `src/checker/ir-checker.lisp`, `src/lower/lower.lisp`, both backends | Implemented (v0.1), see [CAPABILITIES.md](CAPABILITIES.md) | #75 |

Implemented today: the ASDF scaffold (`src/package.lisp`, `tests/package.lisp`, `tests/suite.lisp`),
the structured diagnostics runtime (`src/diagnostics.lisp`), the canonical diagnostic
serializers for the v0.1 JSON envelope and its S-expression mirror
(`src/diagnostics-format.lisp`, specified in [DIAGNOSTICS.md](DIAGNOSTICS.md)), the
canonical reader (`src/reader/ast.lisp`, `src/reader/reader.lisp`), the canonical printer
(`src/printer/printer.lisp`), the deterministic hygienic macro expander
(`src/expander/expander.lisp`, specified in [MACROS.md](MACROS.md)), the surface to Core IR
lowering pass
(`src/lower/lower.lisp`, v0.1 subset, issue #35), the Core IR validator
and type/effect checker
(`src/checker/ir-checker.lisp`), and the WebAssembly MVP backend emitter
(`src/backend/wasm/wasm-emitter.lisp`, described in [BACKEND_WASM.md](BACKEND_WASM.md)), and the
cleanroom C99 emitter (`src/backend/native/c99-emitter.lisp`) with its runtime header
(`include/drogen_rt.h`), described in [BACKEND_NATIVE.md](BACKEND_NATIVE.md), with their tests in
`tests/reader-printer-tests.lisp`, `tests/checker-tests.lisp`, `tests/wasm-backend-tests.lisp`,
and `tests/c99-backend-tests.lisp`; the diagnostic serializers are covered by
`tests/diagnostics-format-tests.lisp`, the macro expander by
`tests/expander-tests.lisp`, the lowering pass by `tests/lower-tests.lisp`, and the
multi-module loader and linker by `tests/modules-tests.lisp`. The
end-to-end conformance harness of #11 lives in
`tests/conformance-tests.lisp` and drives the fixtures under `tests/conformance/fixtures/`
through the public pipeline. The expander implements the subset of
[MACROS.md](MACROS.md) listed in its status section. The lowering pass of #35 implements the
v0.1 subset listed in its source header: the surface module form, `def-fn`, literals, symbol
references, nested typed operators, calls, `let`, a two armed `if`, and the `loop` and
`recur` contract of #46, lowering every nested expression into monotonic `%t0`, `%t1`, ...
temporaries that are declared in the `locals` member of their function. A
`(loop [(var T init) ...] body)` header declares its loop variables as locals of the
function and lowers to the Core IR `(loop [(var T init) ...] body ...)`, whose
`(recur expr ...)` forms the checker validates against the innermost loop header and both
backends render as a real loop back edge. Every other surface construct is rejected with DRG-E4001 at stage
`lower`. The IR builder of #7 is still planned. The
WebAssembly backend implements the MVP subset of [BACKEND_WASM.md](BACKEND_WASM.md) only, and
the C99 backend implements the MVP subset of [BACKEND_NATIVE.md](BACKEND_NATIVE.md) only. Both
backends share the same supported Core IR instruction set, and each rejects every other
construct with a structured DRG-E4001 diagnostic. The command line driver of #26 exposes the
`version`, `format`, `check`, `expand`, `build`, `query`, `pkg`, and `run` subcommands through
`drogen:cli-run` and `drogen:main`. The package module of #102
(`src/pkg.lisp`, specified in [PACKAGES.md](PACKAGES.md)) reads the content addressed
manifest `drogen.pkg.drg` and lockfile `drogen.lock` with the same canonical reader and
recomputes every SHA-256 digest with the implementation of `src/query.lisp`, so
`drogen pkg verify` fails deterministically on any changed byte. Its tests live in
`tests/pkg-tests.lisp`. The effect lattice and the host boundary are specified in
[CAPABILITIES.md](CAPABILITIES.md): the checker of `src/checker/ir-checker.lisp` owns the
effect tag table and the two host tables (`*ir-io-builtins*` for the io hooks of issue #74
and `*ir-host-builtins*` for the fs and env shims of issue #75), the surface lowerer mirrors
the same tags so a surface function can declare `! (fs)` and `! (env)` exactly like
`! (io)`, and every caller that reaches `fs-read-file`, `fs-write-file`, `env-argc`,
`env-get-arg`, or `env-get-var` without the effect the shim carries is rejected with
`DRG-E3004`. Its tests live in `tests/checker-tests.lisp`, `tests/lower-tests.lisp`, and
both backend test files, and `tests/conformance/run_fs_env_demo_wasm.mjs` and
`tests/conformance/run_fs_env_demo_c99.c` execute both emitted artifacts of
`examples/fs_env_demo.drg`. The fuel meter of #96 (`src/opt/fuel.lisp`, specified in SPEC.md section 8.1) is a pure Core
IR pass that appends one mutable i64 global to the module and charges it at the entry of every
function body and at the head of every loop body, so `drogen build --max-fuel <N>` and `drogen
run --max-fuel <N>` emit artifacts that trap deterministically instead of hanging. A build
without the flag never runs the pass, so its bytes are unchanged. Its tests live in
`tests/fuel-tests.lisp`, and `tests/conformance/run_fuel_demo_wasm.mjs` and
`tests/conformance/run_fuel_demo_c99.c` execute the metered build of
`examples/fuel_demo.drg` under `timeout 5`. The multi-module loader of #69
(`src/modules/loader.lisp`) resolves the `(imports (alias "relative/path.drg") ...)` entries
of a surface module,
loads every reachable file once, orders the graph deterministically by Kahn's algorithm
with lexicographic tie breaks, rejects import cycles with `DRG-E6002` and missing files
with `DRG-E6001`, and links the lowered modules into one flat Core IR module where the
entry module keeps its exported names and imported declarations are mangled to
`<module>__<name>`. A module with an empty `(imports)` member stays on the unchanged
single-module path; the multi-module fixture lives in `tests/conformance/multimod/`.

Wave 2 is complete: the diagnostic serializers of #23, the hygienic macro expander of #24, the
portable C99 backend and runtime header `include/drogen_rt.h` of #25, the command line driver of
#26, and the end-to-end Wasm validation and strict C99 compile verification in CI of #27. The
`verify-backends` CI job builds every `tests/conformance/fixtures/pos-*.drg` fixture to a `.wasm`
binary, validates it with Node's `WebAssembly.validate`, then builds the same fixture to a `.c`
translation unit and compiles it with `gcc -std=c99 -Wall -Wextra -Werror`. The same job
builds and executes the surface examples `examples/math_utils.drg` (#44) and
`examples/loops.drg` (#46) on both backends, asserting `sum-to(0) == 0`, `sum-to(5) == 15`,
`sum-to(10) == 55`, `fact(0) == 1`, and `fact(5) == 120`.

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
- [ABI.md](ABI.md)
- [FFI.md](FFI.md)
- [CAPABILITIES.md](CAPABILITIES.md)
- [CONCURRENCY.md](CONCURRENCY.md)
- [PACKAGES.md](PACKAGES.md)
- [CLEANROOM.md](CLEANROOM.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
