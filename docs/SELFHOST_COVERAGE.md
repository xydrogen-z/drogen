# Self-Hosted Compiler Coverage Audit

| Field | Value |
| --- | --- |
| Status | Audit of the stage-1 modules on `main` after issue #193 part 1 |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Issue | #193 (Expand `selfhost/` to full language coverage) |
| Depends on | `docs/SELF_HOSTING.md`, `docs/SPEC.md`, `docs/ABI.md`, `docs/CORE_IR.md` |

This document audits, module by module, what the stage-1 sources under `selfhost/`
actually cover today, what remains before Stage 1 can compile the whole language, and
the order in which the remaining gaps close so that Stage 2 and Stage 3 can reach a
fixed point. It records only what is implemented and tested on `main`; every row that is
not marked implemented is a plan, not a claim.

The executable pipeline that exists after issue #193 part 1 is:

```
source bytes
  -> selfhost/reader.drg      40 byte node table (stage-1 surface reader)
  -> selfhost/printer.drg     canonical bytes (stage-1 printer, byte-identical to stage 0)
  -> selfhost/checker.drg     validation and diagnostics over the node table
  -> selfhost/wasm.drg        WebAssembly MVP binary
  -> selfhost/c99.drg         strict C99 translation unit
```

## 1. Module coverage as implemented

### 1.1 `selfhost/reader.drg` (issue #108)

| Surface construct | Covered | Notes |
| --- | --- | --- |
| Lists, bracket lists, symbols, keywords | Yes | Node kinds 1, 2, 3, 4 of the node table. |
| `#t`, `#f`, `#unit`, `#b[...]` byte vectors | Yes | Node kinds 5, 6, 10. |
| Typed integers `i32`, `i64`, `u32`, `u64` | Yes | Node kind 7, canonical source text kept as the payload. |
| Typed floats `f32`, `f64` with exponent form | Yes | Node kind 8. |
| Strings with `\\`, `\"`, `\n`, `\t`, `\r`, `\u{HEX}` | Yes | Node kind 9, decoded UTF-8 payload in the arena. |
| `;;` comments and invalid single `;` | Yes | `DRG-E1004`. |
| UTF-8 validation of the whole source | Yes | `DRG-E1001`. |
| Spans: byte offset, 1-based line and column | Yes | Node record fields +4 .. +16. |
| First diagnostic ordered by `(byte-start, byte-end, code)` | Yes | Same order as `docs/DIAGNOSTICS.md`. |
| Reader macros `,`, backtick, `,`, `@` | Yes, rejected | `DRG-E1004`, as stage 0 does. |
| Input larger than the fixed 64 KiB page | No | `sh-read-source` returns `-1`; growth is issue #107 follow-up. |

The reader is the one stage-1 module that is already feature complete against the
surface language of `docs/SPEC.md`: the surface has not changed since milestone M1, and
the printer round trip is pinned byte for byte against stage 0.

### 1.2 `selfhost/printer.drg` (issue #108)

| Construct | Covered | Notes |
| --- | --- | --- |
| Every node kind the reader produces | Yes | Byte-identical to `print-program` of `src/printer/printer.lisp`. |
| Canonical single-space sibling layout and one LF per top level form | Yes | |
| Diagnostics and spans | Not applicable | The printer allocates nothing and emits no diagnostics. |

### 1.3 `selfhost/checker.drg` (issue #109)

| Core IR construct | Covered | Notes |
| --- | --- | --- |
| Scalars `i32 i64 u32 u64 f32 f64 bool unit` | Yes | `str` and `bytes` accepted as data types only. |
| `ir-module` members `version`, `fns`, `exports` | Yes | `imports`, `globals`, `types` ignored. |
| `ir-fn` members `params`, `ret`, `effects`, `locals`, `body` | Yes | |
| `let`, `const`, `if`/`then`/`else`, `return`, `call` | Yes | |
| Typed operators and explicit conversions | Yes | Arity and type checked; `DRG-E3002`, `DRG-E3003`. |
| Effect checking (`io`, `alloc`, `panic`) | Yes | `DRG-E3004`. |
| `print-*`, `proc-exit`, `mem-*`, `alloc-bytes`, `mem-grow` | Yes | Capability gated. |
| Duplicate names, unknown functions, unknown exports | Yes | `DRG-E3001`. |
| `globals`, `types`, `imports` members | No | Rejected as unsupported for now. |
| `struct`, `enum`, `array`, `opt`, `res`, `try` | No | Needs the aggregate types of `docs/ABI.md`. |
| Loops (`loop`/`recur`), `match`, `while` | No | |
| Modules, imports, exports of a linked program | No | Needs `selfhost/modules.drg`. |
| Contracts and `requires`/`ensures` clauses | No | |
| Diagnostic JSON and S-expression serializers | No | Needs `selfhost/diag.drg`. |

### 1.4 `selfhost/wasm.drg` (issue #109)

| Core IR construct | Covered | Notes |
| --- | --- | --- |
| `i32`, `i64`, `u32`, `u64`, `bool`, `unit` functions | Yes | |
| `f32`, `f64` parameters and results | Partial | Valtype and operator tables exist; float literals are rejected. |
| `params`, `locals`, `let`, `if`/`else`, `call`, `return` | Yes | `unreachable` guard on every fallthrough. |
| Integer arithmetic, bitwise, comparison, boolean operators | Yes | 36 opcodes. |
| Conversions | No | `i32.to-i64-s` and friends are rejected with `-3`. |
| Memory instructions, globals, aggregates | No | |
| Export section | Yes | One function export per `(exports ...)` entry. |
| Data section, tables, `call-indirect` | No | Needs static data and first-class function references. |

### 1.5 `selfhost/c99.drg` (issue #193, part 1)

`selfhost/c99.drg` is the strict C99 sibling of `selfhost/wasm.drg`. It consumes the same
40 byte node table, keeps its context block at `0xD000` and its function table at
`0xC000`, and exports `sh-c99-bind`, `sh-c99-emit`, `sh-c99-peek`, and `sh-c99-poke`.

| Core IR construct | Covered | Notes |
| --- | --- | --- |
| `params`, `locals`, `let`, `if`/`else`, `call`, `return` | Yes | Same statement grammar as `selfhost/wasm.drg`. |
| `unreachable`, `trap` | Yes | `drg_trap("unreachable");`. |
| Integer literals `i32`, `i64`, `u32`, `u64` | Yes | Suffixed `LL`, `u`, `ULL` as needed. |
| Boolean literals | Yes | `1` and `0` on an `int32_t` carrier. |
| Integer add, sub, mul, div, rem, and, or, xor | Yes | `drg_i32_*` / `drg_i64_*` helpers of `include/drogen_rt.h`. |
| Shifts `shl`, `shr`, `shr-s`, `shr-u` | Yes | Masked to the type width; `shr-s` goes through the helper. |
| Comparisons `eq`, `ne`, `lt`, `le`, `gt`, `ge` and `-s`/`-u` forms | Yes | Explicit signed or unsigned casts on both operands. |
| `eqz`, `neg`, `abs`, `not` | Yes | Integer negation and absolute value wrap through an unsigned type. |
| Float arithmetic and comparisons, `neg`, `abs` | Yes | Plain C operators on `float` and `double`. |
| `clz`, `ctz` | No | `include/drogen_rt.h` has no count-leading-zeros helper yet, so the emitter rejects them with `-3`. |
| Float literals, conversions, memory, globals, aggregates | No | Same boundary as `selfhost/wasm.drg`. |

Parity with `selfhost/wasm.drg` on the shared fixtures is asserted by
`tests/conformance/run_selfhost_c99_c99.c`: both stage-1 emitters accept and reject the
same modules, the strict C99 unit is byte identical across two runs, and every emitted
unit compiles under `-std=c99 -Wall -Wextra -Werror`.

## 2. What remains for full language coverage

The gaps below are grouped by the milestone that closes them. Each row names the
language feature, the Core IR surface it needs, and the module that grows.

### 2.1 Aggregates

| Feature | Issue | Module | Needed for |
| --- | --- | --- | --- |
| `struct` layout, `field-get`, `field-set` | #61 | checker, both emitters | AST nodes, Core IR nodes, diagnostic records |
| Fixed-size `array` with bounds checks | #62 | checker, both emitters | Token buffers, opcode tables, symbol tables |
| `enum` tagged union with exhaustive `match` | #63 | checker, both emitters | AST and instruction variants |
| `opt`, `res`, and `try` propagation | #64 | checker, both emitters | Fallible reader and checker results |

### 2.2 Memory and strings

| Feature | Issue | Module | Needed for |
| --- | --- | --- | --- |
| Full-width load and store | #65 | both emitters | Constant pools, source buffers |
| Arena bump allocator and region reset | #66 | both emitters | Compiler allocations |
| `str`, `bytes`, and `slice` views | #67 | checker, both emitters | Source text interning, emitted output buffers |
| Dynamic `memory.grow` | #107 | both emitters | Inputs larger than the fixed page |

### 2.3 Control flow and surfaces

| Feature | Module | Notes |
| --- | --- | --- |
| `loop` and `recur` | checker, both emitters | Every scanning loop of the stage-1 sources itself uses `loop`; the emitters must lower it. |
| `match` on an `enum` | checker, both emitters | |
| `const` bindings and module globals | checker, both emitters | |
| Contracts (`requires`, `ensures`) | checker | See `docs/CONTRACTS.md`. |
| Macros and the expander | new `selfhost/expand.drg` | Out of scope for the first fixed point (`docs/SELF_HOSTING.md` section 1.2). |

### 2.4 Modules and tooling

| Feature | Issue | Module | Needed for |
| --- | --- | --- | --- |
| Multi-module imports and linking | #69 | new `selfhost/modules.drg` | Splitting the compiler across `selfhost/*.drg` modules |
| First-class function references and `call-indirect` | #70 | checker, both emitters | Visitor dispatch tables |
| Diagnostic records and serializers | #84 follow-up | new `selfhost/diag.drg` | JSON and S-expression parity with stage 0 |
| CLI dispatch | #84 follow-up | new `selfhost/cli.drg` | The stage-1 binary itself |
| Core and codec standard libraries | #73, #93, #91, #92 | `stdlib/*.drg` | Symbol interning, formatting, output buffers |

### 2.5 Capabilities

| Feature | Issue | Module | Needed for |
| --- | --- | --- | --- |
| `io` primitives and exit code | #74 | checker, both emitters | Stage-1 CLI output |
| Capability-gated `fs`, `env`, `argv` | #75 | checker, both emitters | Reading source files and arguments |

## 3. Stage 2 to Stage 3 fixed-point plan

The fixed point of `docs/SELF_HOSTING.md` section 5 holds only when the whole compiler is
self-hosted. This is the concrete order in which the remaining work closes.

### Step 1: close the emitter subset gaps

1. Lower `loop`/`recur` in both emitters. The stage-1 sources are written as tail
   recursive loops, so neither emitter can compile the other three modules until this
   lands.
2. Add the `clz` and `ctz` runtime helpers to `include/drogen_rt.h` and map them in
   `selfhost/c99.drg`, so the two emitters agree on the full operator table.
3. Add float literals, the explicit conversions, and the memory primitives to both
   emitters, in that order, each pinned by a fixture pair.

### Step 2: close the checker subset gaps

4. `struct`, `array`, `enum`, `opt`, `res`, globals, and `match`, with the layout rules of
   `docs/ABI.md` section 5 in both emitters when the layout is needed.
5. Diagnostics with structured fields and the JSON serializer, so `selfhost/diag.drg` can
   be shared by the checker and the CLI.

### Step 3: build the stage-1 driver

6. `selfhost/cli.drg` dispatching `version`, `format`, `check`, `expand`, and `build`,
   with the `fs`, `env`, and `argv` shims of issue #75. This is the first artifact that
   can be handed to itself.

### Step 4: reach the fixed point

7. Build Stage 1 with the unchanged stage-0 compiler from one commit, in both the
   WebAssembly and the native C99 form, with no hand edits to any emitted file.
8. Run Stage 1 on `selfhost/*.drg` to produce Stage 2, twice independently, and require
   byte-identical output for every artifact the stage produces.
9. Run Stage 2 on the same sources to produce Stage 3, twice independently, and require
   `sha256(drogen-stage2.wasm) == sha256(drogen-stage3.wasm)` in both runs, exactly as
   `docs/SELF_HOSTING.md` section 5.2 specifies.
10. Freeze the four digests and the commit in this document, so the gate can be rerun.

### Step 5: candidate for archival

11. Propose the Stage 0 archival decision of milestone M4 with the green gate of steps
    7 through 9 recorded. The decision is a separate issue with an owner sign-off.

## 4. Related Documents

- [SELF_HOSTING.md](SELF_HOSTING.md)
- [SPEC.md](SPEC.md)
- [ABI.md](ABI.md)
- [CORE_IR.md](CORE_IR.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
