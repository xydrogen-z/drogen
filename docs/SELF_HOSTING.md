# Drogen Self-Hosting Bootstrap Specification v0.1

| Field | Value |
| --- | --- |
| Status | Specification with milestone M1 implemented (#108) and stage-1 scalar M2/M3 subset implemented (#109); full M2/M3 gates are planned |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #84 (Write self-hosting bootstrap specification) |
| Depends on | `docs/ARCHITECTURE.md`, `docs/CORE_IR.md`, `docs/ABI.md` |

This document specifies the self-hosting bootstrap of the Drogen compiler. It fixes
the stage definitions, the required language features, the module layout of
`selfhost/`, the fixed-point verification protocol, and the exit criteria for every
self-hosting milestone.

**Self-hosting is partially implemented.** The only working compiler is the stage-0 Common
Lisp (SBCL) bootstrap compiler under `src/`, loaded as the ASDF system `drogen`, and it
produces the stage-1 artifacts. Milestone M1 landed in issue #108: `selfhost/reader.drg`
and `selfhost/printer.drg` read and print the canonical surface language, verified byte for
byte against the stage-0 reader and printer by
`tests/conformance/run_selfhost_reader_printer.mjs` and
`tests/conformance/run_selfhost_reader_printer_c99.c`. Issue #109 landed the stage-1
scalar Core IR checker `selfhost/checker.drg` and the stage-1 WebAssembly MVP emitter
`selfhost/wasm.drg`, verified over the 40 byte reader node table by
`tests/conformance/run_selfhost_stage2.mjs` and
`tests/conformance/run_selfhost_stage2_c99.c`. That is a v0.1 scalar subset only: there is
still no `selfhost/cli.drg`, no full Stage 1 binary, no `selfhost/diag.drg`, and no full
Stage 2 to Stage 3 fixed-point build in this repository yet. Every remaining item below is
a roadmap plan until the corresponding tracking issue lands with tests. Nothing in this
document MAY be read as a claim that the full fixed-point build or any later milestone is
implemented.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Goals and Non-Goals

### 1.1 Goals

1. **Prove completeness of the language design.** A self-hosted compiler exercises every
   construct the compiler itself depends on: the reader and printer surface, the type and
   effect checker, the aggregate and view types of `docs/ABI.md`, and both backends. If a
   construct needed by the compiler cannot be expressed cleanly in Drogen, the surface or
   the Core IR is defective and MUST be fixed before the self-hosting milestone is claimed.
2. **Prove determinism end to end.** The bootstrap MUST reach a fixed point: compiling the
   self-hosted sources with two successive compiler stages MUST produce byte-identical
   WebAssembly output, as defined in section 5.
3. **Remove the host SBCL dependency only after fixed-point verification.** The Common Lisp
   compiler stays the reference implementation until the fixed point of section 5 holds on
   every CI run. Only then MAY the archival decision of milestone M4 be proposed.
4. **Keep one semantics.** The self-hosted compiler MUST implement the same language,
   the same Core IR invariants of `docs/CORE_IR.md`, the same ABI of `docs/ABI.md`, and the
   same structured diagnostics as the stage-0 compiler. A semantic difference is a bug in
   whichever stage disagrees with the specifications.

### 1.2 Non-Goals

- Rushing self-hosting before core semantics stabilize. Self-hosting MUST NOT start on a
  language surface that is still changing per wave, and a feature marked planned in
  `docs/ABI.md` MUST NOT be pulled into the self-hosted compiler before it lands in the
  stage-0 compiler and both backends.
- Bootstrapping against a C host compiler as the reference semantics. The C99 output of the
  native backend is a target artifact, not the definition of Drogen semantics.
- Changing the language surface to make the compiler easier to write. The canonical
  S-expression surface and the invariants in the repository guide are frozen for this
  effort.
- A self-hosted macro expander in the first fixed point. The expander used to build the
  stages is the stage-0 expander; self-hosting the expander is a follow-up milestone that
  requires its own specification.

## 2. Stage Definitions

| Stage | Definition | Produced by | Artifact |
| --- | --- | --- | --- |
| Stage 0 | Common Lisp (SBCL) bootstrap compiler in `src/`. Compiles `.drg` sources to `.wasm` and `.c`. | The host SBCL runtime and the ASDF system `drogen`. | `drogen` standalone image (`scripts/build-cli.lisp`) or in-process `drogen:cli-run`. |
| Stage 1 | Self-hosted compiler sources `selfhost/*.drg` compiled by Stage 0. | Stage 0. | `drogen-stage1.wasm` and a native C99 build. |
| Stage 2 | `selfhost/*.drg` compiled by Stage 1. | Stage 1 running on a WebAssembly host (or the Stage 1 C99 build). | `drogen-stage2.wasm`. |
| Stage 3 | `selfhost/*.drg` compiled by Stage 2. Fixed-point check stage. | Stage 2. | `drogen-stage3.wasm`. |

Rules:

- **Stage 0** is the only stage that exists today. It is the reference semantics for the
  reader, the printer, the macro expander, the lowering pass, the checker, the diagnostics,
  and both backends.
- **Stage 1** MUST be produced by the unchanged Stage 0 compiler from one commit, with no
  hand edits to any emitted `.wasm` or `.c` file. A native C99 build of the Stage 1
  compiler is REQUIRED alongside `drogen-stage1.wasm` so that a bug in the WebAssembly host
  shim cannot mask or cause a mismatch.
- **Stage 2** MUST be produced by running Stage 1 on the same `selfhost/*.drg` sources and
  the same invocation used for Stage 1.
- **Stage 3 (Fixed-Point Check)** MUST be produced by running Stage 2 on the same sources.
  The fixed point holds if and only if:
  `sha256(drogen-stage2.wasm) == sha256(drogen-stage3.wasm)` on two independent runs, and
  the two Stage 3 runs also produce identical digests.

## 3. Required Language Feature Checklist

The self-hosted compiler cannot be written until every feature below exists in the stage-0
compiler, is specified, and is covered by tests. Each row maps to one tracking issue. Every
row below is **merged on `main`** and pinned by the SBCL test suite, so the feature
checklist is satisfied apart from the closures row noted at the end of this section; an issue
landing does not by itself complete this checklist until the feature is documented and
tested.

### 3.1 Aggregates

| Feature | Issue | Needed for |
| --- | --- | --- |
| `struct` declarations, deterministic layout, `field-get`/`field-set` | #61 | AST nodes, Core IR nodes, diagnostic records |
| Fixed-size `array` with bounds-checked indexing | #62 | Token and byte buffers, opcode tables, symbol tables |
| `enum` tagged union with exhaustive `match` | #63 | AST variants, Core IR instruction variants, diagnostic codes |
| `opt`, `res`, and explicit `try` propagation | #64 | Reader and checker fallible results without hidden traps |

### 3.2 Memory and Strings

| Feature | Issue | Needed for |
| --- | --- | --- |
| Full-width load/store for `i64`, `u32`, `u64`, `f32`, `f64`, and byte lanes | #65 | Constant pools, source buffers, f64 literal encoding |
| Arena bump allocator (`alloc-bytes`, region reset) and bounds traps | #66 | All compiler allocations with deterministic lifetime |
| UTF-8 `str`, `bytes`, and `slice` views with length and indexing primitives | #67 | Source text, symbol names, emitted output buffers |
| Dynamic `memory.grow` and arena growth | #107 | Compiling inputs larger than the fixed initial memory |

### 3.3 Modules and Tooling

| Feature | Issue | Needed for |
| --- | --- | --- |
| Multi-module imports, exports, and cross-module symbol resolution | #69 | The compiler split across `selfhost/*.drg` modules |
| First-class function references and `call-indirect` | #70 | Dispatch tables for AST and instruction visitors |
| Core standard library `stdlib/core.drg` | #73 | Shared scalar helpers and option/result plumbing |
| Codec standard library `stdlib/hash.drg`, `stdlib/json.drg`, `stdlib/sexp.drg` | #93 | Content addressed digests, JSON scanning and number text, and surface tokenizing |
| UTF-8 string and formatting library `stdlib/str.drg` | #91 | Diagnostics, symbol interning, emitted text |
| Arena-backed core collections `stdlib/collections.drg` | #92 | Symbol maps, temporary tables, interners |

### 3.4 Capabilities

| Feature | Issue | Needed for |
| --- | --- | --- |
| Expanded `io`: `print-str`, `print-i64`, `print-f64`, and exit code | #74 | CLI output and error exit codes |
| Capability-gated `fs`, `env`, and `argv` host shims (WASI and C99) | #75 | Reading source files and CLI arguments |

### 3.5 Determinism and Verification

| Feature | Issue | Needed for |
| --- | --- | --- |
| Reproducible build SHA-256 verification job in CI | #99 | The fixed-point gate of section 5 |
| Differential Wasm-vs-C99 execution oracle in CI | #98 | Proving Stage 1 Wasm and Stage 1 C99 agree on every fixture |

### 3.6 Closures

| Feature | Issue | Needed for |
| --- | --- | --- |
| Closures and first-class lambdas | #88 | Visitor callbacks the stage-1 checker and emitter want to pass around |

Closures of issue #88 are **not merged**. The stage-1 reader and printer of milestone M1 do
not need them, which is why M1 landed first; the stage-1 checker and Wasm emitter of
milestones M2 and M3 are gated on them.

The self-hosted compiler MUST NOT use a feature that is still marked planned in
`docs/ABI.md` or refused with `DRG-E4001` by either backend. The checklist is complete only
when every listed issue is closed and every row is verified by the test suite.

## 4. Module Architecture of `selfhost/`

The planned layout mirrors the deterministic single-pass pipeline of
`docs/ARCHITECTURE.md`: reader, macro expander, lowering, typed Core IR, checker, backends.
Each module is one `.drg` file under `selfhost/` and communicates only through the explicit
Core IR types and declared effect sets of `docs/CORE_IR.md`. No module reads global mutable
state outside the arena tree of its caller.

| Module | Responsibility | State | Tracking issue |
| --- | --- | --- | --- |
| `selfhost/reader.drg` | Canonical reader: UTF-8 bytes in linear memory to a flat arena node table with spans and structured diagnostics (section 4.1). | Implemented | #108 |
| `selfhost/printer.drg` | Canonical printer: the reader node table back to canonical UTF-8 bytes, byte-identical to `src/printer/printer.lisp` (section 4.1). | Implemented | #108 |
| `selfhost/ast.drg` | Surface AST and Core IR node types as `struct` and `enum` declarations, with the canonical layout from `docs/ABI.md`. | Planned | Follow-up under #84 |
| `selfhost/checker.drg` | Core IR validator and static type/effect checker over the reader node table (v0.1 scalar subset), producing structured diagnostics. | Implemented (v0.1 scalar subset) | #109 |
| `selfhost/wasm.drg` | Core IR to WebAssembly MVP binary emitter over the reader node table (v0.1 scalar subset). | Implemented (v0.1 scalar subset) | #109 |
| `selfhost/c99.drg` | Core IR to strict C99 emitter over the same node table, with the same scalar subset as `selfhost/wasm.drg` and the explicit runtime helpers of `include/drogen_rt.h` (section 4.3). | Implemented (v0.1 scalar subset) | #193 |
| `selfhost/diag.drg` | Diagnostic records, codes, and the JSON and S-expression serializers matching `docs/DIAGNOSTICS.md`. | Planned | Follow-up under #84 |
| `selfhost/cli.drg` | Subcommand dispatch matching `src/cli.lisp`: `version`, `format`, `check`, `expand`, `build`, returning an integer exit code. | Planned | Follow-up under #84 |

The per-construct coverage of every implemented module and the order in which the
remaining gaps close lives in `docs/SELFHOST_COVERAGE.md`.

Rules:

- The module split MUST keep the pipeline order of `docs/ARCHITECTURE.md`. A later module
  MUST NOT reach back into an earlier module's internal representation; it consumes the
  canonical Core IR only.
- The macro expander is not listed as a `selfhost/` module because the first fixed point
  uses the stage-0 expander (section 1.2). `selfhost/ast.drg` and `selfhost/reader.drg` MUST
  therefore work from expanded or directly constructed Core IR.
- Every module MUST declare its effect set explicitly, and only `selfhost/cli.drg` MAY
  carry the `io`, `fs`, `env`, and `argv` capabilities of section 3.4.
- The exact file list, the ownership of `selfhost/wasm.drg` between the Wasm and C99
  emitters, and the symbol naming across modules are finalized by the milestone issues
  (#108, #109) and MUST be recorded in this document when they land.

### 4.1 Stage-1 Reader and Printer (issue #108)

The milestone M1 file list is `selfhost/reader.drg`, `selfhost/printer.drg`,
`tests/conformance/run_selfhost_reader_printer.mjs`, and
`tests/conformance/run_selfhost_reader_printer_c99.c`. Both modules are pure v0.1 surface
modules with an empty import list, and both build with `drogen check` and with
`drogen build --target wasm|c`. The v0.1 surface language has no imports, so the two
modules never share a symbol: the printer consumes the node table of the reader through an
explicit binding.

`selfhost/reader.drg` keeps its state in one fixed context block at `0xFF00` of the 64 KiB
page (92 bytes) and allocates the node table and the decoded string and byte payloads from
the bump arena. Its exported entry points are:

| Entry point | Signature | Result |
| --- | --- | --- |
| `sh-read-init` | `() -> i32` | resets the context and hands the previous arena suffix back to the bump pointer |
| `sh-read-source` | `(ptr i32) (len i32) -> i32` | `0` on success, the numeric part of the first diagnostic (`1001` .. `1006`) on a malformed source, `99` before `sh-read-init`, `-1` when the parse does not fit below the context block |
| `sh-node-count` | `() -> i32` | number of nodes in the node table |
| `sh-node-kind` | `(idx i32) -> i32` | node kind of one node |
| `sh-node-table` | `() -> i32` | base address of the node table |
| `sh-root-head`, `sh-root-count` | `() -> i32` | index of the first top level node, and the number of top level forms |
| `sh-node-line`, `sh-node-col` | `(idx i32) -> i32` | 1-based line and column of the span start |
| `sh-node-span-start`, `sh-node-span-end` | `(idx i32) -> i32` | byte offsets of the span |
| `sh-node-payload-ptr`, `sh-node-payload-len` | `(idx i32) -> i32` | payload slice of one node |
| `sh-node-first-child`, `sh-node-next-sibling` | `(idx i32) -> i32` | child and sibling links |
| `sh-diag-code`, `sh-diag-line`, `sh-diag-col`, `sh-diag-byte` | `() -> i32` | first diagnostic: code, span start line, column, and byte offset |
| `sh-peek`, `sh-poke` | `(addr i32) -> u32`, `(addr i32) (b u32) -> unit` | one byte read and one byte write for a host harness |

One node is a 40 byte arena record `(kind, span-start, span-end, line, col, payload-ptr,
payload-len, first-child, next-sibling)` plus four bytes of padding, stored in one flat
table indexed from 0 in source order (a parent is indexed before its children). The kinds
are `1` list, `2` bracket-list, `3` symbol, `4` keyword, `5` bool, `6` unit, `7` int, `8`
float, `9` string, and `10` bytes. Symbol, keyword, int, and float payloads are slices of
the source buffer; a string payload is its decoded UTF-8 bytes in the arena; a byte vector
payload is one decoded byte value per payload byte; a bool stores `1` for `#t` and `0` for
`#f` in `payload-len`. `sh-read-source` validates UTF-8 first (DRG-E1001), then runs the
reader in count mode to size the table and report the first diagnostic, then runs the same
reader in emit mode to fill the exact-size table, so the two passes agree on every node
index. The first diagnostic is the smallest one by `(byte-start, byte-end, code)`, the order
in which the stage-0 serializers of `docs/DIAGNOSTICS.md` sort diagnostics. The reader
rejects a source whose node table would reach the context block at `0xFF00` with `-1`,
which is the one bounded resource of the module today.

`selfhost/printer.drg` formats a node table back to canonical bytes, byte-identical to
`print-program` of `src/printer/printer.lisp` (single space between siblings, top level
newline after every form, so the program ends with one LF). Its exported entry points are
`sh-print-bind(nodes-ptr, root-head, src-ptr) -> i32`, which parks the node table base, the
first root index, and the source address in three cells at `0xFE00`, `sh-print-program(out-ptr,
out-cap) -> i32`, which returns the number of bytes written, `-1` when the output does not
fit, or `-2` when nothing is bound, and the byte helpers `sh-print-peek(addr) -> u32` and
`sh-print-poke(addr, b) -> unit`. The printer allocates nothing from the arena.

The conformance harness runs both backends over every `tests/conformance/fixtures/*.drg`
fixture, `examples/math_utils.drg`, `examples/loops.drg`, `stdlib/core.drg`, and a table of
token parity vectors covering DRG-E1001 .. DRG-E1006 and every accepted literal spelling:

```
drogen build selfhost/reader.drg --target wasm -o /tmp/reader.wasm
drogen build selfhost/printer.drg --target wasm -o /tmp/printer.wasm
drogen build selfhost/reader.drg --target c -o /tmp/reader.c
drogen build selfhost/printer.drg --target c -o /tmp/printer.c
clang -std=c99 -Wall -Wextra -Werror -Iinclude \
  -DDRG_READER_UNIT='"/tmp/reader.c"' -DDRG_PRINTER_UNIT='"/tmp/printer.c"' \
  tests/conformance/run_selfhost_reader_printer_c99.c -o /tmp/run_selfhost_c99
node tests/conformance/run_selfhost_reader_printer.mjs /tmp /tmp/run_selfhost_c99
```

The JavaScript harness takes the artifact directory as its first argument (default
`build/selfhost`) and the compiled C99 runner as its second, and it finds the stage-0 CLI
through `--cli <path>`, `$DROGEN_CLI`, `build/drogen.exe`, `build/drogen`, or `/tmp/drogen`.

### 4.2 Stage-1 Core IR Checker and Wasm Emitter (issue #109)

The milestone M2/M3 stage-1 files are `selfhost/checker.drg`, `selfhost/wasm.drg`,
`tests/conformance/run_selfhost_stage2.mjs`, and
`tests/conformance/run_selfhost_stage2_c99.c`. Both modules are pure v0.1 surface modules
with an empty import list and consume the exact 40 byte node table of `selfhost/reader.drg`
through an explicit binding. Neither module allocates from the reader arena.

`selfhost/checker.drg` keeps its context at `0xFD00`, a function table at `0xE000`, and a
scope table at `0xE800`. Its exported entry points are:

| Entry point | Signature | Result |
| --- | --- | --- |
| `sh-check-bind` | `(nodes i32) (root i32) (src i32) -> i32` | binds the node table base, the first root index, and the source address; returns `0` |
| `sh-check-module` | `() -> i32` | `0` on a valid module, numeric `3001` .. `3004` on rejection, `-2` before a bind |
| `sh-check-diag-code` | `() -> i32` | numeric diagnostic code of the first rejection |
| `sh-check-diag-line`, `sh-check-diag-col` | `() -> i32` | 1-based line and column of the diagnostic span start |
| `sh-check-peek`, `sh-check-poke` | `(addr i32) -> u32`, `(addr i32) (b i32) -> unit` | one byte read and one byte write for a host harness |

The checker subset covers the scalar types `i32`, `i64`, `u32`, `u64`, `f32`, `f64`,
`bool`, and `unit` (plus `str` and `bytes` as data types), the `ir-module` and `ir-fn`
members `params`, `ret`, `effects`, `locals`, and `body`, simple `let` and `const`
bindings, `if` with `then` and `else` arms, `return`, `call` with forward function lookup,
typed operators and explicit conversions, and the io, linear memory, and arena built-ins.
It reports `DRG-E3001` for an unbound symbol, unknown function, duplicate name, or unknown
export, `DRG-E3002` for a call or operator arity mismatch, `DRG-E3003` for a type mismatch
or malformed form, and `DRG-E3004` for an undeclared effect or malformed effect set,
including `print-i32` without `io`, `i32.div-s` without `panic`, and `mem-load-i32` without
`alloc`. Aggregates, loops, globals, types, imports, and the diagnostic JSON serializers
are not part of this stage-1 checker subset yet.

`selfhost/wasm.drg` keeps its context at `0xFC00`, its function table at `0xF000`, and its
section and body scratch buffers at `0xF600` and `0xFA00`. Its exported entry points are:

| Entry point | Signature | Result |
| --- | --- | --- |
| `sh-wasm-bind` | `(nodes i32) (root i32) (src i32) -> i32` | binds the node table base, the first root index, and the source address; returns `0` |
| `sh-wasm-emit` | `(out i32) (cap i32) -> i32` | exact emitted byte count, `-1` on output or scratch overflow, `-2` before a bind, `-3` on an unsupported or malformed node |
| `sh-wasm-peek`, `sh-wasm-poke` | `(addr i32) -> u32`, `(addr i32) (b i32) -> unit` | one byte read and one byte write for a host harness |

The emitter writes a cleanroom WebAssembly MVP binary with the magic and version, the Type
section (1), the Function section (3), the Export section (7), and the Code section (10),
using unsigned and signed LEB128 encoding. It lowers the scalar `i32`, `i64`, `u32`,
`u64`, `bool`, and `unit` function subset: parameters, locals, `let`, `if`/`else` with the
fallthrough `unreachable` guard, `call`, `return`, and the core integer, bitwise,
comparison, and boolean opcodes. Float literals, conversions, memory instructions, globals,
and aggregates are rejected by this stage-1 emitter subset.

The stage2 harness drives the three WebAssembly modules in order and is pinned to the C99
build of the same modules:

```
drogen build selfhost/reader.drg --target wasm -o build/selfhost/reader.wasm
drogen build selfhost/checker.drg --target wasm -o build/selfhost/checker.wasm
drogen build selfhost/wasm.drg --target wasm -o build/selfhost/wasm.wasm
drogen build selfhost/reader.drg --target c -o build/selfhost/reader.c
drogen build selfhost/checker.drg --target c -o build/selfhost/checker.c
drogen build selfhost/wasm.drg --target c -o build/selfhost/wasm.c
clang -std=c99 -Wall -Wextra -Werror -Iinclude \
  -DDRG_READER_UNIT='"build/selfhost/reader.c"' \
  -DDRG_CHECKER_UNIT='"build/selfhost/checker.c"' \
  -DDRG_WASM_UNIT='"build/selfhost/wasm.c"' \
  tests/conformance/run_selfhost_stage2_c99.c -o build/selfhost/run_selfhost_stage2_c99
node tests/conformance/run_selfhost_stage2.mjs build/selfhost \
  build/selfhost/run_selfhost_stage2_c99 --cli build/drogen
```

For every positive fixture (`pos-add`, `pos-branch`, `pos-call`) and the inline `let`,
comparison/`if`, and `i64` cases the harness requires a zero checker status, a module
accepted by `WebAssembly.validate`, execution results equal to the stage-0 SBCL-compiled
module on the same arguments, and byte-identical and SHA-256-identical emitted `.wasm`
bytes across two independent runs and between the Wasm and C99 paths. For every negative
fixture (`neg-type-mismatch`, `neg-pure-io`, `neg-unbound`) and the inline `print-i32`
without `io`, `i32.div-s` without `panic`, `mem-load-i32` without `alloc`, and arity
mismatch cases it requires the same diagnostic code, line, and column as stage 0.

### 4.3 Stage-1 Strict C99 Emitter (issue #193)

The strict C99 sibling of `selfhost/wasm.drg` is `selfhost/c99.drg`. It consumes the same
40 byte node table, covers the same scalar Core IR subset, and answers the same question
for the C99 target that `selfhost/wasm.drg` answers for WebAssembly. Its memory layout
inside the single 64 KiB page is a context block at `0xD000` and a function table at
`0xC000`, chosen so the reader, printer, checker, Wasm emitter, and C99 emitter can all
share one page with no overlap.

| Entry point | Signature | Result |
| --- | --- | --- |
| `sh-c99-bind` | `(nodes i32) (root i32) (src i32) -> i32` | binds the node table base, the first root index, and the source address; returns `0` |
| `sh-c99-emit` | `(out i32) (cap i32) -> i32` | exact emitted byte count, `-1` on output overflow, `-2` before a bind, `-3` on an unsupported or malformed node |
| `sh-c99-peek`, `sh-c99-poke` | `(addr i32) -> u32`, `(addr i32) (b u32) -> unit` | one byte read and one byte write for a host harness |

The emitted translation unit opens with one fixed comment line and the
`#include "drogen_rt.h"` line, then one forward declaration per function, then one
definition per function, in source order. Signed arithmetic is never emitted as a bare C
operator: every wrapping integer operation reaches the `drg_i32_*` or `drg_i64_*` helper
of `include/drogen_rt.h`, every comparison casts both operands explicitly, and every
parameter and local is marked used so a unit built with `-std=c99 -Wall -Wextra -Werror`
is clean. `clz` and `ctz` are rejected with `-3`, because the runtime header has no
count-leading-zeros helper yet; that is the one operator `selfhost/wasm.drg` accepts and
`selfhost/c99.drg` does not. The full per-construct coverage is in
`docs/SELFHOST_COVERAGE.md`.

The conformance harness is `tests/conformance/run_selfhost_c99_c99.c`:

```
drogen build selfhost/c99.drg --target wasm -o build/selfhost/c99.wasm
drogen build selfhost/c99.drg --target c -o build/selfhost/c99.c
gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
  -DDRG_READER_UNIT='"build/selfhost/reader.c"' \
  -DDRG_CHECKER_UNIT='"build/selfhost/checker.c"' \
  -DDRG_WASM_UNIT='"build/selfhost/wasm.c"' \
  -DDRG_C99_UNIT='"build/selfhost/c99.c"' \
  tests/conformance/run_selfhost_c99_c99.c -o build/selfhost/run_selfhost_c99_c99
build/selfhost/run_selfhost_c99_c99 . build/selfhost/c99out \
  tests/conformance/fixtures/pos-add.drg \
  tests/conformance/fixtures/pos-branch.drg \
  tests/conformance/fixtures/pos-call.drg
```

Over the three positive fixtures and the inline `let`, comparison/`if`, and `i64` cases
the harness requires that the two stage-1 emitters accept the same modules, that the
strict C99 text is identical across two runs, and that every emitted unit compiles under
`-std=c99 -Wall -Wextra -Werror`. Because `selfhost/c99.drg` is the one stage-1 module
with a static data blob, the harness binds it before the reader allocates, so the blob is
placed and the bump heap base is raised before the first node table exists.

## 5. Fixed-Point Verification Protocol and CI Gate

### 5.1 Artifact flow

The bootstrap flow is exactly:

```
selfhost/*.drg
    |  stage0: drogen build --target wasm -o build/selfhost/drogen-stage1.wasm
    v
drogen-stage1.wasm      (and the native C99 build of stage 1)
    |  run stage1 on selfhost/*.drg
    v
drogen-stage2.wasm
    |  run stage2 on selfhost/*.drg
    v
drogen-stage3.wasm
```

The concrete shell flow in the CI gate is a sequence of three build invocations and four
SHA-256 digests:

```
mkdir -p build/selfhost
./build/drogen build selfhost/cli.drg --target wasm -o build/selfhost/drogen-stage1.wasm
./build/drogen build selfhost/cli.drg --target c -o build/selfhost/drogen-stage1.c
# stage 1 runs the same build command against selfhost/cli.drg to produce stage 2,
# stage 2 runs it again to produce stage 3 (the two runs are independent).
sha256sum build/selfhost/drogen-stage2.wasm
sha256sum build/selfhost/drogen-stage3.wasm
```

The exact host command used to execute a stage MAY differ between the WebAssembly host and
the native C99 build, but the same command MUST be used for both independent runs of Stage 2
and Stage 3.

### 5.2 Gate conditions

The CI gate MUST enforce all of the following:

1. `sha256(drogen-stage2.wasm) == sha256(drogen-stage3.wasm)` from the first run pair.
2. The second independent run pair produces the same two digests, so two runs agree with
   each other and with themselves.
3. `drogen-stage1.wasm` and the Stage 1 C99 build, when executed on the same `selfhost/*.drg`
   sources, produce byte-identical `drogen-stage2.wasm` output; any difference fails the
   gate before the fixed point is evaluated.
4. No compiler output contains a timestamp, a host absolute path, a user name, a locale
   dependent string, a random identifier, or a value derived from hash iteration order.
   Module maps, symbol tables, and temporaries MUST be emitted in a deterministic order
   fixed by the source, never by a hash table walk.
5. Building the same source twice in the same environment already produces identical bytes
   for every stage artifact, as required by `docs/ARCHITECTURE.md`.

### 5.3 Failure triage procedure

When the fixed point fails, the triage compares the three stages and isolates the first
divergent stage:

1. **Compare the stage digests.** Record `sha256(drogen-stage1.wasm)`,
   `sha256(drogen-stage2.wasm)`, and `sha256(drogen-stage3.wasm)`. If two runs of Stage 0
   produce different Stage 1 bytes for the same source, the bug is in Stage 0 or in the
   build environment, not in the self-hosted compiler. If Stage 2 equals Stage 1 but Stage
   3 differs, the self-hosted compiler is not deterministic or not idempotent on its own
   input.
2. **Compile to WAT and diff.** Rebuild the divergent stages with the WebAssembly text
   output (`--target wat`) and diff the two WAT files. The first differing instruction
   identifies the module, function, and temporary index responsible.
3. **Minimize.** Reduce the input to the smallest `selfhost/*.drg` function or source
   snippet that reproduces the divergence, and add it as a regression fixture under the
   conformance harness.
4. **Assign the defect.** If the divergence traces to a language rule, fix the specification
   first and then the stage that disagrees. If it traces to a `docs/ABI.md` layout rule, the
   backend that disagrees with the ABI is defective. The Stage 0 compiler is the reference
   only where the specifications are silent, and any such silence MUST become a documented
   rule.
5. **Re-run both independent runs.** A fix is accepted only after the full gate of section
   5.2 passes twice from a clean build directory.

## 6. Exit Criteria per Milestone

Each milestone is complete only when every listed gate passes on CI. A partial pass is a
fail.

### 6.1 Self-Host M1: Reader and Printer (#108)

**State:** the reader and the printer landed in issue #108; see section 4.1 for the module
layout, the entry points, and the harness commands. The exit criteria verified today are:

- `selfhost/reader.drg` reads every conformance fixture and every `selfhost/*.drg` source,
  and its printer output is byte-identical to the Stage 0 printer output on every input.
- Round-trip parity: reading, printing, and reading again produces the identical canonical
  S-expression tree for every fixture, and the printed bytes match the Stage 0 `format`
  output byte for byte.
- Reader and printer diagnostics carry the same stable codes and structured fields as the
  Stage 0 diagnostics, serialized in both the JSON and S-expression forms.

What the harness compares today: for every fixture, `examples/math_utils.drg`,
`examples/loops.drg`, `stdlib/core.drg`, and every token parity vector, the printed bytes
against the Stage 0 `format` output, the first diagnostic code, line, column, and byte
offset against `check --diag-format json` (a sibling `.expected` file pins the code text
when one exists), the round-trip tree node by node, and the printed bytes against the
emitted C99 build of the same two modules. The two invalid UTF-8 vectors state their
expectation in the harness itself, because the stage-0 CLI reads a source file with a UTF-8
external format and refuses those files before the reader runs; the expectations are the
first diagnostic of the stage-0 `read-source-bytes` entry point for the same octets. The
JSON and S-expression diagnostic serializers of `selfhost/diag.drg` and the harness wiring
into CI are follow-up work.

### 6.2 Self-Host M2: Checker (#84 follow-up)

**State:** the stage-1 scalar checker of issue #109 landed in `selfhost/checker.drg`. It
accepts the positive fixtures and rejects the negative fixtures with the same diagnostic
code, line, and column as the Stage 0 checker, and its effect checks cover `print-i32`
without `io`, `i32.div-s` without `panic`, and `mem-load-i32` without `alloc`. The full M2
gate below, including diagnostic JSON byte parity and the remaining Core IR forms, is
still planned.

- `selfhost/checker.drg` accepts every positive fixture and rejects every negative fixture
  with the same stable diagnostic code as the Stage 0 checker.
- **Diagnostic JSON parity:** for every negative fixture, the serialized diagnostic JSON
  output is byte-identical to the Stage 0 `check --diag-format json` output.
- Effect and capability checking matches `docs/CORE_IR.md` section 5, including
  `DRG-E3004` violation cases.

### 6.3 Self-Host M3: Wasm Emitter Fixed Point (#109)

**State:** the stage-1 scalar Wasm emitter of issue #109 landed in `selfhost/wasm.drg`. It
emits valid WebAssembly for the positive fixtures and the inline scalar cases, the emitted
modules execute with the same results as the stage-0 modules, and the Wasm and C99
pipeline runs produce byte-identical `.wasm` binaries with identical SHA-256 digests. The
Stage 2 to Stage 3 fixed point through `selfhost/cli.drg` and the full fixture coverage of
the gate below remain planned.

- `selfhost/wasm.drg` emits WebAssembly for every conformance fixture that passes Stage 0
  type validation, with a valid module per `WebAssembly.validate`.
- The native C99 emitter path is exercised by the differential oracle of #98, and the Wasm
  and C99 outputs agree on every executed fixture.
- **Fixed point:** `sha256(drogen-stage2.wasm) == sha256(drogen-stage3.wasm)` on two
  independent runs, as specified in section 5.2. This is the gate that opens M4.

### 6.4 Self-Host M4: Stage 0 Archival Decision

- Owner approval is REQUIRED. This milestone MUST NOT be closed by an automated change.
- The decision record MUST state whether the Common Lisp Stage 0 compiler moves to an
  archived directory or stays as the reference implementation, and what the maintenance
  policy for the archived or retained stage is.
- Before the decision is proposed, the repository MUST contain a green CI run with the M1,
  M2, and M3 gates and the reproducible build job of #99, and this document MUST be updated
  to mark self-hosting as implemented with the exact commit and digests of the fixed point.

## 7. Related Documents

- [ARCHITECTURE.md](ARCHITECTURE.md)
- [CORE_IR.md](CORE_IR.md)
- [ABI.md](ABI.md)
- [ROADMAP.md](ROADMAP.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [CLEANROOM.md](CLEANROOM.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
