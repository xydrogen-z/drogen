# Drogen Self-Host Full Coverage and Strict C99 Fixed-Point Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Planned (#193), not yet implemented on `main`** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #193 (Expand `selfhost/` to full language coverage and emit strict C99) |
| Implementation state | Planned. `selfhost/` on `main` holds the stage-1 reader and printer of issue #108 and the stage-1 scalar Core IR checker and scalar WebAssembly emitter of issue #109. There is no `selfhost/c99.drg`, no full language coverage, no `selfhost/cli.drg`, and no Stage-2 to Stage-3 fixed point. Every module, entry point, memory map, and gate named below is planned, and existing files stay unchanged until the tracking issues land. |
| Depends on | `docs/SELF_HOSTING.md`, `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/ABI.md`, `docs/BACKEND_NATIVE.md`, `docs/BACKEND_WASM.md`, `docs/DIAGNOSTICS.md`, `docs/CLEANROOM.md` |

This document specifies the remaining self-hosting work that issue #193 scopes: lifting the
stage-1 `selfhost/*.drg` modules from the v0.1 scalar subset to the whole Drogen language,
adding `selfhost/c99.drg` so the compiler can emit its own strict C99 translation unit, and
closing the loop with a CI gate that proves the Stage-2 and Stage-3 digests are equal.

Nothing here describes shipped behaviour. `docs/SELF_HOSTING.md` stays the normative record
of the implemented self-hosting milestones, and this document is normative only for the
planned scope it names. A construct described here reaches a user only when the module that
implements it and its conformance harness exist on `main`.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 0. Scope and Status Rule

| Item | State |
| --- | --- |
| Stage-1 reader and printer | Implemented (#108), unchanged by this document |
| Stage-1 scalar Core IR checker and Wasm emitter | Implemented (#109), unchanged by this document |
| Stage-1 full language coverage across `selfhost/` | Planned (#193) |
| `selfhost/c99.drg` strict C99 emitter | Planned (#193) |
| `selfhost/ast.drg`, `selfhost/diag.drg`, `selfhost/cli.drg` | Planned (follow-up under #84, needed by #193) |
| Stage-0 SBCL to Stage-1 bootstrap | Implemented as a stage definition, gated on the full `selfhost/` coverage |
| Stage-2 to Stage-3 fixed point (`SHA-256(stage2) == SHA-256(stage3)`) | Planned (#193, gate job `selfhost-fixed-point`) |
| Removal of the SBCL Stage-0 toolchain from the build | Out of scope (milestone M4 owner decision, see `docs/SELF_HOSTING.md` section 6.4) |

The rule of `docs/ABI.md` section 0.3 applies: no sentence of this document MAY be read as a
claim that a feature exists. Until the modules land, both implemented backends keep refusing
the unimplemented surface with a structured diagnostic.

## 1. Goal and Non-Goals

### 1.1 Goal

1. **Cover the language the compiler is written in.** The self-hosted compiler MUST accept and
   reject the same program set as the Stage-0 SBCL compiler over the whole surface language of
   `docs/SPEC.md`, including the aggregate, generic, trait, closure, module, contract, FFI, and
   macro forms enumerated in section 3.
2. **Emit strict C99 for the compiler itself.** `selfhost/c99.drg` MUST compile
   `selfhost/*.drg` to strict C99 that a hosted C compiler accepts with
   `-std=c99 -Wall -Wextra -Werror -pedantic` and that a hosted C compiler can link into a
   standalone executable `drogen-stage1-c99`. The generated C MUST depend on no SBCL image,
   no WASI host, and no Drogen-specific extension beyond `include/drogen_rt.h`.
3. **Reach a deterministic fixed point.** Compiling `selfhost/*.drg` with Stage 2 and again
   with Stage 3 MUST produce byte-identical WebAssembly and byte-identical C99 text, so that
   `SHA-256(drogen-stage2.wasm) == SHA-256(drogen-stage3.wasm)` holds on two independent runs.
4. **Keep one semantics.** Any semantic difference between a stage and the specification is a
   defect in the stage, not an accepted variation. The Stage-0 compiler is the reference only
   where the specifications are silent, and such a silence MUST become a documented rule
   before it is relied on.

### 1.2 Non-Goals

- Archiving the Common Lisp Stage-0 compiler. That is milestone M4 of `docs/SELF_HOSTING.md`
  and requires an owner decision record; this document neither performs nor proposes it.
- Hand-writing or hand-patching any emitted `.wasm` or `.c` artifact. Every stage artifact
  MUST be produced by a compiler invocation from one commit.
- Optimizing the self-hosted code. The fixed point is a correctness property, not a
  performance target; an optimization pass MUST NOT be introduced into the fixed-point loop
  before the loop is green, because it would confound the triage of section 6.4.
- A self-hosted macro expander in the first fixed point. `docs/SELF_HOSTING.md` section 1.2
  keeps the Stage-0 expander for the bootstrap build. Macro *support* in the checker and both
  emitters means the expanded Core IR forms of `docs/MACROS.md` are handled; expanding
  surface macro definitions inside `selfhost/` is a follow-up with its own specification.
- Structured concurrency (`docs/CONCURRENCY.md`, issue #95). It is specified but unimplemented
  in Stage 0, so by the ordering rule of section 3.2 it MUST NOT enter `selfhost/`.
- Cross-compilation. The fixed-point gate is a same-environment, same-host comparison; a
  cross-compiled artifact is out of scope and MUST NOT be used to define a digest.

## 2. Current Stage-1 Coverage on `main`

### 2.1 What exists

`selfhost/` on `main` holds four modules, all of them v0.1 surface modules with an empty
import list, all of them built by `drogen build --target wasm|c`:

| File | Lines (v0.1) | State | Coverage |
| --- | --- | --- | --- |
| `selfhost/reader.drg` | 1274 | Implemented (#108) | UTF-8 bytes to the 40 byte node table, `DRG-E1001` .. `DRG-E1006` |
| `selfhost/printer.drg` | 330 | Implemented (#108) | node table to canonical bytes, byte-identical to the Stage-0 printer |
| `selfhost/checker.drg` | 1321 | Implemented (#109), scalar subset | scalar types, `let`/`const`, two-armed `if`, `return`, `call`, conversions, `DRG-E3001` .. `DRG-E3004` |
| `selfhost/wasm.drg` | 1264 | Implemented (#109), scalar subset | Wasm MVP type, function, export, and code sections for scalar `i32`, `i64`, `u32`, `u64`, `bool`, `unit` |

Each module owns a fixed context block in the top of the first 64 KiB page (`0xFF00` reader,
`0xFE00` printer, `0xFD00` checker, `0xFC00` wasm emitter) and communicates with a host
harness through `sh-*-bind`, a `sh-*-emit` or `sh-check-module` entry point, and one byte
`sh-*-peek` / `sh-*-poke` pair. None of them imports another; the node table is passed as an
explicit `i32` binding.

### 2.2 What is missing

The scalar subset stops at the first form that needs an aggregate, a control-flow construct
outside `if`, or a type not in the scalar table. The concrete gaps are:

- **Aggregate types.** `def-struct`, `def-array`, and `def-enum` declarations, their layout,
  `field-get` / `field-set`, bounds-checked indexing, and exhaustive `match` over an enum.
- **Loops, globals, and constants.** `loop` / `recur`, `def-global`, `def-const`, and the
  linear memory and arena built-ins beyond the io set the checker already knows.
- **Float and conversion codegen.** The stage-1 emitter rejects float literals, conversions,
  memory instructions, and globals.
- **Generics and traits.** Parametric instantiation of `docs/SPEC.md` section 4.9, trait
  bounds and dictionaries of `docs/TRAITS.md`, and the fat-pointer vtables of
  `docs/DYN_TRAITS.md`.
- **Closures and function references.** Closure record construction, `call-indirect`, and the
  lifted trampolines of issue #88 and `docs/ABI.md` section 5.
- **Modules.** `imports` and `exports` across several `.drg` files, symbol resolution, and the
  deterministic export order.
- **Contracts.** `pre` / `post` / `invariant` clauses of `docs/SPEC.md` section 4.8 and the
  `--contracts check|strip` lowering split.
- **FFI and macros.** `def-extern` calls of `docs/FFI.md`, and the expanded forms a macro
  definition produces.
- **Driver.** No `selfhost/cli.drg`, so no stage-1 binary exists that can be handed a file
  path and a target flag. Without it, Stage 1 cannot build Stage 2, which is the one hard
  blocker on the fixed point.
- **Diagnostics.** No `selfhost/diag.drg`, so the JSON and S-expression serializers are absent
  from the self-hosted path and diagnostic byte parity is unproven.

## 3. Required Language Coverage Matrix

### 3.1 Coverage rows

Every row MUST be satisfied before the fixed-point gate of section 6 MAY be enabled. The
`selfhost/` column names the module that consumes the feature; the `Refusal today` column
records the diagnostic the self-hosted subset produces now.

| Feature | Surface form and Core IR | Specification | Stage-0 state | Consumed by | Refusal today |
| --- | --- | --- | --- | --- | --- |
| Structs | `def-struct`, `field-get`, `field-set`, deterministic field order | `docs/SPEC.md` section 4, `docs/ABI.md` sections 2 and 4 | Implemented (#61) | `selfhost/ast.drg`, `selfhost/checker.drg`, `selfhost/c99.drg` | rejected as an unsupported node by `sh-wasm-emit` (`-3`) |
| Enums | `def-enum` tagged union, exhaustive `match` | `docs/SPEC.md` section 4, `docs/PATTERNS.md` | Implemented (#63) | `selfhost/ast.drg`, `selfhost/checker.drg`, both emitters | as above |
| Arrays | `def-array`, bounds-checked indexing, `len` | `docs/SPEC.md` section 4, `docs/ABI.md` section 4 | Implemented (#62) | `selfhost/reader.drg` buffers, both emitters | as above |
| `opt` / `res` / `try` | option and result enums, `try` propagation | `docs/SPEC.md` section 3, `docs/CORE_IR.md` | Implemented (#64) | `selfhost/reader.drg`, `selfhost/checker.drg` diagnostics | as above |
| Generics | `def-fn` / `def-struct` type parameters, explicit instantiation | `docs/SPEC.md` section 4.9 | Implemented | `selfhost/checker.drg`, both emitters | as above |
| Traits | `def-trait`, `impl`, bounded generic resolution | `docs/TRAITS.md` | Specification (planned) | `selfhost/checker.drg` | as above |
| Dynamic traits | trait objects, fat-pointer vtables | `docs/DYN_TRAITS.md` | Specification (planned) | `selfhost/checker.drg`, both emitters | as above |
| Closures | first-class lambdas, capture records, `call-indirect` | `docs/ABI.md` section 5, issue #88 | Implemented (#88, PR #166) | `selfhost/checker.drg`, both emitters | as above |
| Modules | `imports` / `exports`, cross-module symbol resolution | `docs/SPEC.md` section 4, `docs/PACKAGES.md` | Implemented (#69) | `selfhost/cli.drg` | as above |
| Contracts | `pre` / `post` / `invariant`, `--contracts check\|strip` | `docs/SPEC.md` section 4.8, `docs/CORE_IR.md` | Implemented | `selfhost/reader.drg`, `selfhost/checker.drg` | as above |
| FFI | `def-extern` calls, host shim names | `docs/FFI.md`, `docs/ABI.md` section 7 | Implemented (#76) | `selfhost/c99.drg`, `selfhost/cli.drg` | as above |
| Macros | expanded forms of `docs/MACROS.md`, multi-clause patterns | `docs/MACROS.md` | Implemented (#24, #71) | `selfhost/checker.drg`, both emitters | as above |
| Loops and globals | `loop`, `recur`, `def-global`, `def-const` | `docs/SPEC.md` section 4, `docs/CORE_IR.md` | Implemented (#46) | every `selfhost/*.drg` module | rejected by `sh-wasm-emit` (`-3`) |
| Memory and arena | full-width load and store, `alloc-bytes`, `memory.grow` | `docs/ABI.md` section 3, `docs/CORE_IR.md` section 4 | Implemented (#65, #66, #107) | every `selfhost/*.drg` module | rejected by the stage-1 checker |
| Capabilities | `io`, `fs`, `env`, `argv` host shims | `docs/CAPABILITIES.md`, `docs/SPEC.md` section 5 | Implemented (#74, #75) | `selfhost/cli.drg` only | not in the stage-1 subset |
| String and collections | `str` / `bytes` / `slice`, `stdlib/core.drg`, `stdlib/collections.drg`, `stdlib/str.drg` | `docs/SPEC.md` section 3 | Implemented (#67, #73, #91, #92) | every `selfhost/*.drg` module | as above |

### 3.2 Ordering rule

A feature MUST NOT enter `selfhost/` before it is implemented, specified, and pinned by the
SBCL test suite in Stage 0, and before both implemented Stage-0 backends accept it. The
coverage work is therefore ordered as a ladder, and each rung is its own pull request with
its own harness:

1. Aggregates and control flow (structs, enums, arrays, loops, globals, constants).
2. Memory, arena, and string surface, plus `stdlib/core.drg`, `stdlib/str.drg`,
   `stdlib/collections.drg`, and `stdlib/hash.drg`.
3. Modules, diagnostics serialization, and the CLI driver (`selfhost/cli.drg`).
4. Closures, function references, and `call-indirect`.
5. Generics, traits, and dynamic trait objects (gated on `docs/TRAITS.md` and
   `docs/DYN_TRAITS.md` landing in Stage 0).
6. Contracts, FFI, and the expanded macro forms.
7. `selfhost/c99.drg` and the fixed-point gate.

Rung 3 is what unlocks the gate: until `selfhost/cli.drg` can read a source path, run the
pipeline, and write an artifact, there is no Stage-1 to Stage-2 transition to measure.

## 4. `selfhost/c99.drg` Architecture and Strict C99 Parity

### 4.1 Module layout

The full pipeline keeps the module split of `docs/SELF_HOSTING.md` section 4 and adds one
emitter. Each file is one `.drg` module, and each module communicates only through the Core
IR types and declared effect sets of `docs/CORE_IR.md`.

| Module | Responsibility | Effect set | State |
| --- | --- | --- | --- |
| `selfhost/reader.drg` | UTF-8 bytes to the flat node table, spans, and first diagnostic | pure | Implemented (#108), extended by rung 1 |
| `selfhost/printer.drg` | node table to canonical bytes | pure | Implemented (#108) |
| `selfhost/ast.drg` | surface AST and Core IR node types as `struct` and `enum` declarations | pure | Planned |
| `selfhost/checker.drg` | Core IR validator plus type and effect checker | pure | Implemented as a scalar subset (#109), extended by rungs 1 to 6 |
| `selfhost/diag.drg` | diagnostic records, codes, JSON and S-expression serializers | pure | Planned |
| `selfhost/wasm.drg` | Core IR to WebAssembly MVP binary | pure | Implemented as a scalar subset (#109), extended by rungs 1 to 6 |
| `selfhost/c99.drg` | Core IR to strict C99 text | pure | Planned (#193) |
| `selfhost/cli.drg` | `version`, `format`, `check`, `expand`, `build` dispatch and exit code | `io`, `fs`, `env`, `argv` | Planned |

Rules:

- Only `selfhost/cli.drg` MAY carry a capability. Every other module MUST be pure, so that a
  stage build is a function of its input bytes alone.
- `selfhost/c99.drg` MUST consume the same canonical Core IR that `selfhost/wasm.drg`
  consumes. It MUST NOT re-run inference, repair an effect set, or emit a module the checker
  would reject.
- The macro expander stays outside `selfhost/` for the first fixed point
  (`docs/SELF_HOSTING.md` section 1.2).

### 4.2 Entry points

`selfhost/c99.drg` mirrors the harness shape of `selfhost/wasm.drg`, so one host harness can
drive both emitters the same way:

| Entry point | Signature | Result |
| --- | --- | --- |
| `sh-c99-bind` | `(nodes i32) (root i32) (src i32) -> i32` | binds the node table base, first root index, and source address; returns `0` |
| `sh-c99-emit` | `(out i32) (cap i32) -> i32` | exact emitted byte count, `-1` on output or scratch overflow, `-2` before a bind, `-3` on an unsupported or malformed node |
| `sh-c99-peek` | `(addr i32) -> u32` | one byte read for a host harness |
| `sh-c99-poke` | `(addr i32) (b i32) -> unit` | one byte write for a host harness |

The status codes keep the meaning they have in `sh-wasm-emit`. The emitter writes only into
the caller supplied buffer, keeps its scratch inside its own context block, and MUST NOT touch
the node table.

### 4.3 Strict C99 parity obligations

The C99 translation unit that `selfhost/c99.drg` emits MUST match, rule for rule, the shape
that `src/backend/native/c99-emitter.lisp` produces today, as recorded in
`docs/BACKEND_NATIVE.md` section 0:

1. **Banner.** Line 1 is exactly `/* Generated by Drogen v0.1 (cleanroom C99 backend) */`.
2. **Include.** The unit includes `drogen_rt.h` and nothing else. No system header MAY be
   included by generated code; the runtime header owns the fixed-width type aliases.
3. **Declaration order.** Every function of the module is forward declared in declaration
   order before any definition, and one definition per function follows in the same order.
4. **Naming.** Generated identifiers use the runtime's `drg_` prefix, or the module's own
   symbol spelling where the Stage-0 emitter uses it. No identifier MAY embed a counter
   derived from a hash table walk, a memory address, or a clock value.
5. **Language level.** The output MUST compile under
   `-std=c99 -Wall -Wextra -Werror -pedantic`. Variable length arrays, nested functions,
   statement expressions, compiler attributes, `#pragma`, `//` comments, implicit narrowing,
   unused parameters, and every extension are forbidden; section 7.4 makes a `-pedantic`
   warning a failure.
6. **Determinism.** The emitted bytes are a pure function of the validated module: the same
   module produces the same bytes on any host, in any locale, at any time, under any output
   path. No timestamp, absolute path, user name, host name, temporary directory name, or
   locale-dependent number spelling MAY appear in the output, including in a comment.
7. **Integer and float spelling.** Numeric literals use the C99 suffix forms that do not depend
   on the width of `int` on the target (`i64`, `u32`, `u64`), and an `f64` literal is emitted
   as its exact hexadecimal bit pattern rendered by the runtime header helper, so that no libc
   text parser rounding enters the artifact.
8. **Runtime use.** Allocation, memory access, traps, and capability shims go through
   `include/drogen_rt.h` exactly as the Stage-0 emitter calls them. `selfhost/c99.drg` MUST NOT
   invent a second spelling of a runtime entry point.

Any divergence between `selfhost/c99.drg` output and `src/backend/native/c99-emitter.lisp`
output for the same Core IR module is a defect in whichever stage disagrees with
`docs/BACKEND_NATIVE.md`, and MUST be resolved by fixing the specification first and then the
stage, per section 6.4.

### 4.4 Memory map of the linked stage-1 compiler

When `selfhost/cli.drg` links the modules into one stage-1 binary, the fixed context blocks of
the individual modules share one linear memory. The planned map reserves the top of the first
64 KiB page for context blocks in a fixed order and gives the rest to the arena:

| Region | Address range | Owner |
| --- | --- | --- |
| `cli` context | `0xFF80` .. `0xFFFF` | `selfhost/cli.drg` (planned) |
| `reader` context | `0xFF00` .. `0xFF7F` | `selfhost/reader.drg` (implemented) |
| `printer` context | `0xFE00` .. `0xFEFF` | `selfhost/printer.drg` (implemented) |
| `checker` context | `0xFD00` .. `0xFDFF` | `selfhost/checker.drg` (implemented) |
| `wasm` context | `0xFC00` .. `0xFCFF` | `selfhost/wasm.drg` (implemented) |
| `c99` context | `0xFB00` .. `0xFBFF` | `selfhost/c99.drg` (planned) |
| `diag` context | `0xFA00` .. `0xFAFF` | `selfhost/diag.drg` (planned) |
| shared function table | `0xF000` .. `0xF9FF` | all modules, one slot assignment per module in source order |
| arena | below `0xF000` | the bump arena of `docs/CORE_IR.md` section 4 |

A module MUST NOT write outside its own context block and the buffers its caller passes. The
map MUST be recorded in this table before a module claims a new block, and the boundary the
implemented emitters check today (their `-1` return) MUST become a check against the arena
limit of this map.

## 5. Bootstrap Stages

### 5.1 Stage definitions

| Stage | Definition | Produced by | Artifacts |
| --- | --- | --- | --- |
| Stage 0 | Common Lisp (SBCL) bootstrap compiler in `src/` | the host SBCL runtime and the ASDF system `drogen` | the `drogen` executable of `scripts/build-cli.lisp`, or in-process `drogen:cli-run` |
| Stage 1 | `selfhost/*.drg` compiled by Stage 0 | Stage 0, from one commit, with no hand edit | `drogen-stage1.wasm`, `drogen-stage1.c`, and the `drogen-stage1-c99` executable built from that C file |
| Stage 2 | `selfhost/*.drg` compiled by Stage 1 | Stage 1, on the same sources and the same invocation | `drogen-stage2.wasm` and `drogen-stage2.c` |
| Stage 3 | `selfhost/*.drg` compiled by Stage 2 | Stage 2, on the same sources and the same invocation | `drogen-stage3.wasm` and `drogen-stage3.c` |

Stage 2 and Stage 3 MUST each be produced twice, as two independent process invocations from
a clean output directory, so that the digest comparison of section 6 covers both the fixed
point and run-to-run reproducibility.

### 5.2 Artifact flow

The flow is four compiler invocations and two independent run pairs:

```
selfhost/*.drg
    |  stage 0 builds stage 1 for both targets
    v
drogen-stage1.wasm   +   drogen-stage1.c  (and its strict C99 executable)
    |  stage 1 runs on selfhost/*.drg, twice, independently
    v
drogen-stage2.wasm   +   drogen-stage2.c
    |  stage 2 runs on selfhost/*.drg, twice, independently
    v
drogen-stage3.wasm   +   drogen-stage3.c
```

The concrete invocation uses one command shape at every stage, with only the driving compiler
changing:

```
mkdir -p build/selfhost
./build/drogen build selfhost/cli.drg --target wasm -o build/selfhost/drogen-stage1.wasm
./build/drogen build selfhost/cli.drg --target c -o build/selfhost/drogen-stage1.c
cc -std=c99 -Wall -Wextra -Werror -pedantic -Iinclude build/selfhost/drogen-stage1.c -o build/selfhost/drogen-stage1-c99

# the stage 1 binary drives the same subcommand against the same sources
build/selfhost/drogen-stage1-c99 build selfhost/cli.drg --target wasm -o build/selfhost/drogen-stage2.wasm
build/selfhost/drogen-stage1-c99 build selfhost/cli.drg --target c -o build/selfhost/drogen-stage2.c

# the stage 2 binary drives it again to produce stage 3
build/selfhost/drogen-stage2-c99 build selfhost/cli.drg --target wasm -o build/selfhost/drogen-stage3.wasm
build/selfhost/drogen-stage2-c99 build selfhost/cli.drg --target c -o build/selfhost/drogen-stage3.c

sha256sum build/selfhost/drogen-stage2.wasm build/selfhost/drogen-stage3.wasm
sha256sum build/selfhost/drogen-stage2.c build/selfhost/drogen-stage3.c
```

The executable spelling above is illustrative: the host commands that run a `.wasm` stage and
a `.c` stage differ, and the exact commands MUST be recorded in
`scripts/selfhost-fixed-point.sh` when the script lands. What is fixed here is the obligation:
the same command MUST be used for the Stage-2 and the Stage-3 transition, and a run whose
command differs between the two MUST NOT contribute to a gate verdict.

### 5.3 Stage-1 self compilation

`selfhost/c99.drg` is what lets Stage 1 emit C99 for its own sources, which is why the C99
artifact of section 5.2 is not an extra but the same compiler expressed for a second target.
A mismatch between the Wasm path and the C99 path therefore fails the gate before the fixed
point is evaluated, and issue #98's differential oracle is the first consumer of the new
emitter.

## 6. Deterministic CI Fixed-Point Gate

### 6.1 Gate job

The gate is a CI job named `selfhost-fixed-point`. It runs on a hosted Linux runner with
Node, GCC or Clang, and SBCL, because Stage 0 is required to build Stage 1. The job MUST fail
on the first violated condition and MUST publish the digest lines it computed.

### 6.2 Gate conditions

All of the following MUST hold in one job run:

1. `sha256(drogen-stage2.wasm) == sha256(drogen-stage3.wasm)` for run A.
2. Run B, from a clean output directory and a fresh process, produces the same two digests as
   run A, so the pair agrees with itself and across runs.
3. `sha256(drogen-stage2.c) == sha256(drogen-stage3.c)` under the same two-run rule, so the
   C99 text is a fixed point and not only the binary form.
4. The Stage-1 Wasm path and the Stage-1 C99 build, run on the same `selfhost/*.drg` sources
   with the same invocation, produce byte-identical `drogen-stage2.wasm`; any difference
   fails the gate before the fixed point is computed.
5. Every C99 artifact of items 3 and 4 compiles clean under
   `-std=c99 -Wall -Wextra -Werror -pedantic -Iinclude`.
6. The digests computed with the committed Linux distribution binary of the same commit as
   Stage 0 equal the digests computed with the in-process SBCL usage of the job, so the gate
   does not depend on how Stage 0 was invoked.

### 6.3 Reproducibility obligations

Every stage artifact MUST be a pure function of the commit and the source bytes. The following
MUST NOT reach a stage artifact, in a comment, in a symbol name, or in a literal:

- a timestamp, a build date, or any value derived from the clock (`SOURCE_DATE_EPOCH` is not
  needed, because no timestamp MAY be emitted at all);
- an absolute host path, a temporary file name, a working directory, a user name, or a host
  name;
- a locale-dependent number spelling, an implementation-defined `printf` conversion, or a
  value obtained from a time formatting call;
- a random value, a process id, a memory address, or a value derived from hash table iteration
  order;
- a counter derived from the order in which a filesystem walk returned files, or from the
  order of arguments beyond the ones the command line declares.

The counterpart obligations: module maps, symbol tables, export lists, function tables, type
tables, and temporaries MUST be emitted in an order fixed by the source (declaration order,
then a documented tie-break), never by a hash table walk. Float literals MUST be spelled so
that no libc text parser rounding enters the output. File permissions, user mask, and line
endings MUST NOT change a digest, so the gate compares file content and never file metadata.

### 6.4 Failure triage

When the fixed point fails, the triage isolates the first divergent stage:

1. **Compare the digests, and only the digests.** If two runs of Stage 0 disagree, the defect
   is in Stage 0 or in the build environment, not in the self-hosted compiler. If Stage 2
   equals Stage 1 but Stage 3 differs, the self-hosted compiler is not deterministic or not
   idempotent on its own input.
2. **Diff the C99 text first, then the Wasm.** Rebuild the divergent stages with `--target c`
   and diff the C files; the text names the module, function, and temporary that changed. A
   Wasm diff follows with `--target wat`.
3. **Minimize.** Reduce the input to the smallest `selfhost/*.drg` function or snippet that
   reproduces the divergence, and add it as a conformance fixture before the fix.
4. **Assign the defect.** A language rule divergence is fixed in the specification first and
   then in the stage that disagrees. A layout divergence is fixed in the backend that
   disagrees with `docs/ABI.md`. The Stage-0 compiler is the reference only where the
   specifications are silent, and any such silence MUST become a documented rule.
5. **Re-run the whole gate twice** from a clean build directory before accepting the fix.

### 6.5 Digest record

A green gate run MUST record, in the pull request body of the change that enables it, the
commit SHA and the digests of items 1 to 3. `docs/SELF_HOSTING.md` section 6.4 requires the
same record before the archival decision is proposed, so this digest record is the input to
that later milestone.

## 7. Verification and Test Plan

### 7.1 Planned harness files

| Harness | Pins |
| --- | --- |
| `tests/conformance/run_selfhost_coverage.mjs` | positive and negative fixtures for structs, enums, arrays, `opt`/`res`, loops, globals, closures, modules, contracts, FFI, and expanded macro forms through the stage-1 checker and the stage-1 Wasm emitter |
| `tests/conformance/run_selfhost_coverage_c99.c` | the same fixture table against the C99 build of the same modules |
| `tests/conformance/run_selfhost_c99.mjs` | emitted C99 parity: `selfhost/c99.drg` output against the Stage-0 emitter output for every fixture, byte for byte |
| `tests/conformance/run_selfhost_c99_c99.c` | the C99 build of `selfhost/c99.drg` against the same table |
| `scripts/selfhost-fixed-point.sh` | the three stage transitions, both independent runs, and the digest comparison of section 6.2 |
| `tests/conformance/run_differential.mjs` | the existing Wasm-vs-C99 execution oracle (#98), extended to the stage artifacts |

### 7.2 Coverage parity

For every fixture in `tests/conformance/fixtures/`, the following MUST agree between Stage 0
and the self-hosted path:

- acceptance and rejection, with the identical diagnostic code, line, column, and byte offset;
- the emitted WebAssembly bytes, when both stages accept the fixture;
- the emitted C99 text, byte for byte, when both stages accept the fixture;
- the execution result under the differential oracle, including the trap or panic outcome of a
  negative case.

### 7.3 Fixed-point verification

The gate of section 6 is verified by running it, not by reading it. A change that touches
`selfhost/`, the Core IR of `docs/CORE_IR.md`, either emitter, or the runtime header
`include/drogen_rt.h` MUST run the gate before merge, and its pull request MUST state whether
the gate ran and what it reported.

### 7.4 Hygiene verification

The existing hygiene job already rejects an em-dash, a tab, trailing whitespace, a personal
path, and a non-ASCII byte. This effort adds one rule to it: every C99 file produced by the
stage harness is compiled with `-pedantic`, and any warning is a failure.

## 8. Non-Goals

- Any change to the surface language, the Core IR, the ABI, or the diagnostics of
  `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/ABI.md`, and `docs/DIAGNOSTICS.md`. Where the
  self-hosting work needs such a change, the specification is amended in its own pull request
  first.
- Performance work, optimization passes, or a code-size budget for the self-hosted compiler.
- A self-hosted macro expander, a self-hosted package front end, or a self-hosted MCP server.
  Only the reader, printer, checker, diagnostics, two emitters, and the CLI of
  `docs/SELF_HOSTING.md` section 4 are in scope.
- Bundling a C compiler. The strict C99 step uses the host C compiler; no compiler is vendored.
- Cross-host digests. A digest is meaningful for one host environment, and this document does
  not promise that two different toolchains produce the same C99 bytes.
- Removing the SBCL Stage 0 from the build. That is milestone M4 of `docs/SELF_HOSTING.md` and
  needs an owner decision record.

## 9. Related Documents

- [SELF_HOSTING.md](SELF_HOSTING.md)
- [SPEC.md](SPEC.md)
- [CORE_IR.md](CORE_IR.md)
- [ABI.md](ABI.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [CAPABILITIES.md](CAPABILITIES.md)
- [TRAITS.md](TRAITS.md)
- [DYN_TRAITS.md](DYN_TRAITS.md)
- [MACROS.md](MACROS.md)
- [FFI.md](FFI.md)
- [PATTERNS.md](PATTERNS.md)
- [ROADMAP.md](ROADMAP.md)
- [CLEANROOM.md](CLEANROOM.md)
- [CONTRIBUTING.md](../CONTRIBUTING.md)
