# Drogen Native Compilation Backend Strategy v0.1

| Field | Value |
| --- | --- |
| Status | Design Proposal / Decision Doc (v0.1 draft) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #10 (Design native compilation backend strategy) |
| Implementation state | Not implemented. No native emitter, ABI header, or runtime shim exists. Every stage named here is planned or in design. |
| Depends on | `docs/CORE_IR.md` (v0.1 draft), `docs/SPEC.md` (v0.1 draft), `docs/DIAGNOSTICS.md` (v0.1 draft) |

This document is a decision proposal, not a normative specification. It evaluates three
concrete strategies for compiling the Drogen Typed Core IR to native machine code and
recommends a staged plan. Nothing in this document describes shipped behaviour. The key
words MUST, MUST NOT, SHOULD, and MAY are used with the normative meaning given in
`docs/CORE_IR.md`.

## 1. Requirements and Evaluation Criteria

The native backend is a consumer of the Core IR described in `docs/CORE_IR.md`. It runs
after the Core IR validator of that document section 6 has accepted a module. The backend
MUST NOT re-run type inference, MUST NOT repair an effect set, and MUST NOT emit a module
the validator would reject.

A candidate strategy is scored against the following criteria.

### R1: Cleanroom compatibility with GNU AGPLv3

The strategy MUST be implementable from original code only. It MUST NOT require copying a
third-party grammar table, emitter table, instruction selection table, or runtime library.
A strategy whose practical implementation consists of vendoring a large external table or
runtime is disqualified unless that dependency can stay an external tool invoked as a
subprocess, or a permissively licensed artefact the project does not modify.

### R2: Determinism and reproducible builds across Windows, Linux, and macOS (x86-64 and ARM64)

`docs/CORE_IR.md` section 1.5 requires byte-identical output for identical input. The
native backend inherits a stronger obligation: for a fixed target triple and a fixed host
toolchain version, repeated compilation MUST produce the same object code, and the
compile step MUST NOT leak timestamps, host names, process ids, absolute paths, or
hash-map iteration order into the emitted artefact. The strategy MUST cover six host and
target combinations: Windows x86-64, Linux x86-64, Linux ARM64, macOS x86-64, macOS ARM64,
and Windows on ARM64 as a lower priority.

### R3: Exact fidelity with `docs/CORE_IR.md`

Every Core IR obligation must survive lowering without reinterpretation:

- Strict left-to-right evaluation of call arguments, and no operand reordering that
  changes a trapping point.
- Explicit signed, unsigned, and floating point operations. The opcode name already
  carries the width and interpretation (section 4.4 of `docs/CORE_IR.md`), so the emitter
  MUST select a wrapping, two's complement operation for `i32.*` and `u32.*`, and a native
  comparison for `i32.lt-s` versus `i32.lt-u`. No operation may be lowered to a construct
  whose result the host language leaves undefined.
- Explicit linear memory layout: the deterministic layout algorithm of section 3.3 is
  authoritative. A host compiler MUST NOT insert its own padding, its own field
  reordering, or its own alignment choice.
- Effect and capability boundaries: `alloc`, `io`, `ffi`, and `panic` MUST have a concrete
  runtime gate, not a comment. Every `alloc` goes through the arena of section 3.5, every
  `io` import goes through an explicit boundary hook, and every trapping operation named
  in section 4.4 is guarded so the failure path is observable and deterministic.
- Structured control flow of section 4.6 (`if`, `block`, `loop`, `br`, `br-if`, `return`,
  `unreachable`) MUST lower without a control flow graph and without phi nodes.

### R4: Fast compile times for AI agent edit-compile-test loops

An AI agent editing a module and re-running a test cycle needs a sub-second compile for a
small module and a few seconds at most for a large multi-module program. Compile time
includes the host C compiler invocation when one is required. A strategy that adds a
heavyweight toolchain per edit cycle is penalised.

### R5: Minimal host dependency footprint from the Common Lisp (SBCL) compiler

The compiler is written in Common Lisp and runs under SBCL. A strategy that requires
loading a foreign library, a C extension, or a per-platform binary into the SBCL image is
penalised. The preferred shape is pure Lisp that writes a text file, then an optional
external tool invoked as a subprocess, because a missing tool can then be reported as a
diagnostic instead of failing at load time.

### R6: Agent debuggability

An AI agent must be able to inspect the intermediate output, diff two runs of the same
input, and map a backend failure to a stable diagnostic code. The relevant codes are the
`DRG-E4xxx` backend stage codes of `docs/DIAGNOSTICS.md`: `DRG-E4001`
(`unsupported-ir-node`), `DRG-E4002` (`linear-memory-error`), and `DRG-E4003`
(`determinism-verification-failure`). A strategy whose intermediate artefact is readable
text is preferred over one whose intermediate artefact is an opaque binary.

## 2. Candidate Strategies Comparison Table

The three candidates below are the complete set of options considered for v0.1.

| Criterion | A: Portable C99 Emission | B: LLVM IR Text Emission | C: WebAssembly AOT Compilation |
| --- | --- | --- | --- |
| Shape of pipeline | Core IR -> deterministic C99 -> host C compiler (`cc`, `clang`, `cl`) -> object or executable | Core IR -> deterministic `.ll` text -> `llc` or `clang` -> object or executable | Core IR -> `.wasm` binary (issue #9) -> external Wasm AOT runtime or compiler -> executable |
| R1 cleanroom | Strong. The emitter is original Lisp writing a text file. The C runtime shim of section 5 is original code. No table is vendored. | Strong for the emitter, weak for verifiability: the semantics of the emitted `.ll` depend on an enormous external implementation the project does not control. | Strong for the emitter. The AOT provider is an external tool, not a vendored table. |
| R2 determinism and reproducibility | Strong. The emitter is a deterministic function of the Core IR. The C compiler is the only nondeterminism source and is controllable with a fixed version, fixed flags, and no debug paths. | Medium. LLVM output is reproducible for a fixed version, but the IR text spelling accepted across versions shifts, so pinning is mandatory. | Medium. The `.wasm` input is fully deterministic because issue #9 owns it. The AOT provider reintroduces host toolchain variation. |
| R3 Core IR fidelity | Medium. The emitter MUST neutralise C undefined behaviour with explicit wrapping helpers and a disabled strict aliasing assumption. Extra discipline is required but is local to the emitter. | Strong. LLVM has explicit wrapping arithmetic, explicit signedness on comparisons, and no undefined padding for declared aggregates. | Strong. Wasm MVP is already the semantic reference of the Core IR control flow subset, so fidelity is nearly free. |
| R4 compile speed | Fast. A text write plus one C compiler invocation per module. No SSA, no optimisation passes needed for a debug build. | Slow to medium. `llc` startup and optimisation passes are heavier than a C compiler on small modules; fast flags recover much of it. | Fast to medium. The `.wasm` write is instant; the AOT provider cost depends on the external tool. |
| R5 SBCL dependency footprint | Minimal. Pure Lisp string emission plus `uiop:run-program`. No FFI, no library to load. | Minimal for emission, but the toolchain requirement is strict: a specific LLVM major version must be installed and located. | Minimal. Same subprocess shape as option A. |
| R6 agent debuggability | Very strong. The emitted C file is readable, greppable, and diffable, and every statement carries a stable comment naming its IR instruction and temporary. | Medium. `.ll` is readable but verbose, and a failure surface is LLVM diagnostics rather than Drogen codes. | Medium. The `.wasm` binary is not human readable. Issue #9 needs a separate text form to keep it debuggable. |
| Native OS access | Direct. A C object links against the platform C library, so `io` and `ffi` boundaries need no shim layer beyond the declared hooks. | Direct, as option A, once the host toolchain links the object. | Indirect. The Wasm sandbox grants no filesystem, clock, or environment access without explicitly imported host functions. |
| Float semantics | Medium risk. The emitter MUST pin floating point behaviour with `float_t` discipline and no fast-math. | Strong. `f32` and `f64` are exact LLVM types and IEEE behaviour is explicit. | Strong. Wasm floats are IEEE 754 and host independent by construction. |
| Coverage of six host targets | Strong. Every platform that runs Drogen has a C99 compiler. | Medium. LLVM installation on Windows and on ARM64 hosts is the weakest link. | Medium. The AOT provider's platform coverage varies and is not under project control. |
| Overall recommendation | Recommended for Stage B, first standalone native backend. | Deferred to Stage C only if profiling justifies it. | Recommended for Stage A as the canonical deterministic target. |

## 3. Detailed Tradeoff Analysis

### 3.1 Option A: Portable C99 Emission

Pipeline: Core IR text -> deterministic C99 source text -> host C compiler -> object file or
executable. The emitter is original Common Lisp under `src/`. The generated C file is the
inspectable intermediate artefact an agent can diff.

Strengths:

- The intermediate artefact is plain text. An agent can read the C file, find the
  instruction that produced a value, and correlate it with the Core IR temporary. That is
  the strongest possible answer to R6 for a native target.
- Every host Drogen runs on already has a C99 compiler, so R2 coverage is the widest of
  the three options and needs no new host dependency.
- The host C library provides the natural implementation of the declared `io` boundary
  hooks, so no shim runtime has to be vendored.
- No foreign library is loaded into SBCL. A missing compiler is reported as a backend
  diagnostic, not as a load-time failure.

Weaknesses:

- C undefined behaviour is a real hazard and must be closed deliberately, not assumed
  away. The following list is the full set of hazards the emitter is required to handle:
  - Signed integer overflow is undefined in C. The emitter MUST compile every `i32.*`,
    `i64.*`, `u32.*`, and `u64.*` operation through explicit fixed-width helpers over
    unsigned carriers, so wrapping is defined. Comparison opcodes select the signed or
    unsigned interpretation explicitly and never rely on a mixed-width conversion.
  - Signed division of the most negative value by minus one is undefined, and division by
    zero is undefined. The emitter MUST guard both, and route the failure through the
    `panic` hook, matching Core IR section 4.4.
  - Shifts by at least the operand width are undefined. The emitter MUST mask the shift
    count to the width, matching the wrapping Wasm semantics the Core IR names.
  - Aliasing: the generated translation unit MUST declare no strict aliasing assumption,
    and the emitter MUST be written so a disallowed assumption would not change results.
  - Struct padding: C compilers choose padding freely. The emitter MUST NOT rely on a host
    `struct` layout for any aggregate. Every aggregate is an explicit byte range in the
    linear memory arena, accessed by explicit offset, exactly as Core IR section 3.3
    computes it. The generated C file contains no aggregate type declared by the emitter.
  - Character signedness and bit-field order vary by platform, so the emitter MUST NOT use
    either.
  - Floating point: the generated unit MUST NOT enable fast-math, MUST NOT use
    `long double`, and MUST state the `f32` and `f64` carrier types explicitly.
- The emitter carries a fixed runtime shim in every generated unit. It is small but it is
  real, original code that must be tested (section 5).
- Diagnostics from the C compiler are C compiler diagnostics, not Drogen codes. The emitter
  MUST therefore validate its own output shape well enough that a C compiler failure is
  classified as `DRG-E4001` (`unsupported-ir-node`) or `DRG-E4003`
  (`determinism-verification-failure`) rather than surfaced as raw tool noise.

ABI and FFI notes:

- The native ABI is the platform C ABI with fixed-width scalars from `<stdint.h>`:
  `int32_t`, `uint32_t`, `int64_t`, `uint64_t`, `float`, `double`, and `int32_t` for
  `bool` carrying only `0` or `1`. `unit` has no carrier and is `void`.
- View types (`str`, `bytes`, `(slice T)`) are a two-field value of `ptr` and `len`. The
  emitter passes them as two arguments rather than a struct, so no host struct layout is
  ever depended on.
- Aggregates cross the ABI boundary as an `i32` linear memory offset, never as a C
  struct.
- `ffi` imports are declared by the module, so the generated unit emits the matching
  `extern` declaration verbatim from the import signature and leaves resolution to the
  linker.

Determinism hazards:

- The generated file MUST NOT contain a timestamp, an absolute path, a host name, or a
  random temp name. It uses `#line` free emission and no `__FILE__`.
- The host compiler invocation MUST pass flags that suppress path embedding and build-id
  variation; where a target offers no such flag, the backend documents that pinning the
  toolchain version is part of reproducibility.
- Emission order is declaration order, never a sorted order and never a hash order,
  matching Core IR section 1.5.

### 3.2 Option B: LLVM IR Text Emission

Pipeline: Core IR text -> deterministic `.ll` text -> `llc` or `clang` -> object file.
The emitter is original Lisp; LLVM is invoked as an external tool.

Strengths:

- LLVM has explicit wrapping arithmetic, explicit signedness on comparisons, and explicit
  pointer and alignment attributes, so R3 fidelity is the highest of the three options
  after Wasm.
- Floating point typing is exact and there is no struct padding ambiguity once the emitter
  uses explicit byte offsets inside a single allocation.
- Optimisation is available for free once the output is correct, which matters if a future
  performance milestone needs it.

Weaknesses:

- LLVM IR text is not a stable interface. The accepted spelling of attributes, opaque
  pointer typing, and debug metadata changes between major versions, so the emitter is
  coupled to a specific LLVM major version and that coupling is a permanent maintenance
  cost.
- The external dependency is heavy: a version-matched LLVM installation on Windows and on
  ARM64 hosts is the least reliable part of the required target matrix (R2).
- The emitted `.ll` file is verbose and its mapping back to a Core IR temporary is
  indirect, which weakens R6 relative to option A.
- Nothing in the Core IR requires SSA, phi nodes, or a control flow graph. Emitting LLVM
  forces the backend to build precisely the structures the Core IR was designed to avoid,
  so the backend would reintroduce a construction the frontend already paid to eliminate.
- Compile time is dominated by the LLVM toolchain, which penalises R4 on small modules.

Determinism hazards:

- LLVM can embed paths in debug metadata and a build identifier in the object. The emitter
  MUST NOT request debug metadata and MUST pass a fixed target triple.
- Version churn is the primary hazard: a module accepted by one LLVM major may be
  rejected or silently reinterpreted by the next. The mitigation is an explicit supported
  version window enforced by a version probe before emission.

### 3.3 Option C: WebAssembly AOT Compilation

Pipeline: Core IR text -> `.wasm` binary owned by issue #9 -> external Wasm AOT compiler
or runtime -> executable.

Strengths:

- The Core IR control flow, scalar carriers, and linear memory model were designed as a
  strict subset of WebAssembly MVP. The `.wasm` binary is therefore the canonical
  deterministic artefact, and any native output derived from it inherits that determinism
  for free.
- Wasm floats are IEEE 754 and integer operations are defined to wrap, so the semantic
  mismatches that plague option A do not exist.
- The `.wasm` artefact is byte-identical for identical input by construction, which makes
  R2 trivially verifiable at the intermediate stage.
- The sandbox makes the effect surface honest: a module with no `io` capability cannot
  reach the host by accident.

Weaknesses:

- The sandbox is also the main limitation. A native program needs filesystem, clock, and
  environment access, and Wasm grants none of that without explicitly imported host
  functions. Every `io` boundary therefore becomes a host function import that the AOT
  provider must supply, so the runtime shim problem of option A reappears in a less
  standard form.
- Native debugging is harder. A fault inside AOT-compiled Wasm often surfaces as a trap
  with a linear memory address rather than a call stack an agent can read.
- The `.wasm` binary is not human readable, so R6 requires a separate text form. Issue #9
  must therefore define a deterministic textual rendering in addition to the binary, or the
  agent loses the ability to diff the intermediate artefact.
- Native performance and platform coverage are properties of the external AOT provider,
  not of Drogen. Choosing a provider is a dependency decision that this document does not
  want to make permanent.
- Pointer representation is a 32-bit offset in Wasm linear memory. A native target with a
  64-bit address space must translate, which means the AOT provider, not Drogen, owns the
  translation and its behaviour is not specified here.

Determinism hazards:

- The `.wasm` stage is deterministic by construction. The hazard is entirely in the AOT
  provider, which is an external tool with its own version and flag surface. The mitigation
  is the same as option A: pin the provider version and pass flags that suppress embedded
  paths and build identifiers.

## 4. Recommendation (Staged Plan)

The recommended strategy is staged, so each stage ships something useful on its own and no
stage blocks another.

### Stage A: WebAssembly MVP binary emitter (issue #9) as the canonical deterministic target

Issue #9 owns the Core IR to `.wasm` binary emitter. This document recommends that the
core of `docs/CORE_IR.md` is defined as a strict subset of WebAssembly MVP, so that
binary is the canonical deterministic artefact and the reference semantics for every other
backend. Two obligations follow for issue #9:

1. The emitter MUST also write a deterministic text rendering of the same module, so that
   an agent can diff the intermediate artefact. Without the text form, R6 is not met.
2. The `.wasm` binary is the conformance oracle. Stage B is verified by executing both
   backends on the same validated module and comparing observable results and exit codes.

This stage is the contract. It is not a native backend, and no operating system access is
claimed for it.

### Stage B: cleanroom portable C99 emitter as the first standalone native backend

This is the recommended first native backend. It is chosen over LLVM and over Wasm AOT
because it satisfies R1, R4, R5, and R6 simultaneously and needs no dependency beyond a C
compiler the platform already has. The emitter is required to:

- Emit fixed-width `<stdint.h>` carriers for every scalar and never a host dependent type.
- Route every integer operation through explicit wrapping unsigned helpers, and every
  signed comparison through an explicit signed carrier, so no operation relies on C
  undefined behaviour.
- Keep every aggregate inside the explicit linear memory arena, addressed by the
  deterministic byte offsets of `docs/CORE_IR.md` section 3.3, so no host struct layout is
  ever depended on.
- Disable strict aliasing assumptions in the generated translation unit.
- Emit one comment per statement naming the Core IR instruction and the temporary it binds,
  so an agent can read the output back to the IR without a debugger.
- Report a host compiler failure as a Drogen diagnostic, never as raw tool output.

### Stage C (deferred): LLVM IR emission or direct machine code emission

Both are deferred and MUST NOT be started until profiling data justifies the work. Direct
machine code emission in particular would require the project to own instruction
selection, register allocation, and object file encoding, which is a large surface with
high cleanroom risk (R1). LLVM IR emission becomes worthwhile only if Stage B proves too
slow for a real target program. The decision gate is written data, not preference: a
measured compile-time or run-time number from Stage B output on a non-trivial module.

Rationale for the ordering:

- Stage A first because it is the smallest artefact with the strongest determinism
  guarantee, and it becomes the oracle that Stage B is tested against.
- Stage B second because it delivers native binaries with zero new dependency, and it can
  be verified against the Stage A oracle.
- Stage C last because each option adds a heavyweight external dependency or a large new
  cleanroom surface, and neither is justified by any measurement the project has today.

## 5. Proposed Native ABI and Runtime Shim

The generated C99 translation unit carries a fixed, original runtime shim. The shim is
deliberately tiny and is the only Drogen-owned code inside the emitted artefact. This
section is a design proposal; the header does not exist yet.

### 5.1 Scalar ABI

| Core IR type | C carrier | Notes |
| --- | --- | --- |
| `unit` | `void` | zero width, no argument, no return value |
| `bool` | `int32_t` | only `0` or `1` is ever materialized |
| `i32` | `int32_t` | wrapping helpers keep overflow defined |
| `u32` | `uint32_t` | |
| `i64` | `int64_t` | wrapping helpers keep overflow defined |
| `u64` | `uint64_t` | |
| `f32` | `float` | IEEE 754, no fast-math |
| `f64` | `double` | IEEE 754, no fast-math |
| `str`, `bytes`, `(slice T)` | `int32_t ptr, int32_t len` | passed as two arguments, never as a struct |
| aggregate | `int32_t` | a linear memory offset, never a C struct |

### 5.2 Linear memory and the arena

```c
#include <stdint.h>
#include <stddef.h>

typedef struct drg_arena {
  unsigned char *base;
  uint32_t cap;
  uint32_t top;
} drg_arena;

uint32_t drg_arena_alloc(drg_arena *a, uint32_t size, uint32_t align);
uint32_t drg_region_push(drg_arena *a, uint32_t size);
uint32_t drg_region_pop(drg_arena *a, uint32_t mark);
```

- `drg_arena_alloc` returns the current bump position aligned up to `align`, and advances
  `top` by the requested size aligned up to the same `align`. Allocation order is
  instruction order, so the layout is deterministic.
- A request that would exceed `cap` is a linear memory error and is reported as
  `DRG-E4002` (`linear-memory-error`). It is never a silent truncation and never undefined
  behaviour.
- `align` is constrained to a power of two no greater than the natural alignment of the
  accessed type, matching Core IR section 3.4. A violation is `DRG-E4002`.
- `drg_region_push` returns the current mark. `drg_region_pop` restores it in constant time.
  This is the whole reclamation model: there is no per-object free.

### 5.3 Effect and capability boundary hooks

These are the concrete gates for the four non-`pure` effects. Each is a named hook so the
permission surface of a module can be enumerated by scanning the generated unit.

```c
typedef struct drg_host {
  int32_t (*io_read)(int32_t port, int32_t len, int32_t buf_off);
  int32_t (*io_write)(int32_t port, int32_t buf_off, int32_t len);
  void    (*panic)(int32_t code);
  int32_t (*ffi_call)(int32_t symbol_id, int32_t argc, uint32_t argv_off);
} drg_host;
```

- `alloc`: satisfied entirely by the arena of section 5.2. No host callback. The emitter
  records no capability token because `alloc` is not a boundary-crossing effect.
- `io`: satisfied only through `drg_host.io_read` and `drg_host.io_write`. A module with
  no `io` import receives a zeroed hook table, so a stray call fails deterministically
  instead of reaching the operating system. The capability token of the Core IR export
  decides whether the hook table is populated.
- `ffi`: satisfied only through `drg_host.ffi_call`, keyed by a symbol id the emitter
  assigns in declaration order. Only a module whose export carries `(capability ffi)`
  receives a populated table.
- `panic`: every guarded failure named in Core IR section 4.4 (integer division or
  remainder by zero, the most-negative divided by minus one, a trapping conversion, and
  `unreachable`) calls `drg_host.panic` with a stable code and does not return. The emitter
  MUST NOT rely on a signal, a `longjmp`, or a C assertion, because none of those is
  deterministic across the six targets.

### 5.4 Deterministic exit codes

The generated entry point returns a fixed-width status and the process exit code is a
deterministic function of it.

| Condition | Exit code |
| --- | --- |
| Program returned normally, `unit` | 0 |
| Program returned normally, `i32` or `u32` status in the range 0..125 | the status value |
| Guarded trap through the `panic` hook | 128 plus the stable panic code, capped at 250 |
| Linear memory error (`DRG-E4002`) | 251 |
| Determinism verification failure (`DRG-E4003`) | 252 |
| Unsupported IR node reached the emitter (`DRG-E4001`) | 253 |

Panic codes are a fixed table owned by the runtime shim: `1` division by zero, `2`
remainder by zero, `3` most-negative divided by minus one, `4` trapping conversion, `5`
`unreachable`. The table is closed, so a new trap requires a document change.

### 5.5 Determinism obligations on the generated unit

- No timestamp, path, host name, process id, or random identifier in any emitted line.
- No `__FILE__`, no `__LINE__`, no `__DATE__`, no `__TIME__`.
- Declaration order preserved in every emitted list, matching Core IR section 1.5.
- Fixed target triple and fixed flags on the compiler invocation, documented as part of
  the reproducibility contract per platform.
- Two compilations of the same validated module MUST produce byte-identical generated C
  source, and the backend compares the two as a self check. A difference is
  `DRG-E4003` (`determinism-verification-failure`).

## 6. Follow-Up Implementation Issues Needed After Sign-Off

Each item below is intended as one small pull request with its own tests. None of these
exist today.

| Proposed issue | Scope | Depends on | Diagnostic codes touched |
| --- | --- | --- | --- |
| Core IR walker | A read-only traversal over a validated Core IR module that yields instructions in declaration order, with tests over the worked examples of `docs/CORE_IR.md` section 7. | Core IR validator | none |
| Runtime shim header | The C header of section 5 plus a standalone test that exercises the arena, the region mark and restore, and every exit code. | none | `DRG-E4002` |
| Scalar emission pass | Lower every scalar instruction of `docs/CORE_IR.md` sections 4.2 and 4.4 to fixed-width C with the wrapping helpers, and guard every trapping operation. | Core IR walker, runtime shim header | `DRG-E4001` |
| Memory emission pass | Lower `load`, `store`, `alloc`, `field-get`, `field-set`, `tag-get`, and the region instructions to explicit byte offsets inside the arena. | Scalar emission pass | `DRG-E4002` |
| Control flow emission pass | Lower `if`, `block`, `loop`, `br`, `br-if`, `return`, and `unreachable` to C control flow without a control flow graph. | Scalar emission pass | `DRG-E4001` |
| Effect and capability hooks | Emit the hook table of section 5.3 and populate it only when the module declarations grant the capability. | Runtime shim header | `DRG-E4003` |
| Host compiler driver | Invoke the host C compiler as a subprocess with deterministic flags, and classify a compiler failure as a Drogen diagnostic. | all emission passes | `DRG-E4001`, `DRG-E4003` |
| Differential conformance harness | Run the Stage A Wasm oracle and the Stage B native binary on the same module set and compare results and exit codes. | Stage A emitter, host compiler driver | `DRG-E4003` |
| Reproducibility test | Compile every test module twice and assert byte-identical generated source and object output per platform. | host compiler driver | `DRG-E4003` |
| Stage C decision record | A written record that either accepts or rejects LLVM IR emission based on measured numbers from Stage B, with no code. | differential conformance harness | none |

## References

- [CORE_IR.md](CORE_IR.md)
- [SPEC.md](SPEC.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [ROADMAP.md](ROADMAP.md)
- [CLEANROOM.md](CLEANROOM.md)
