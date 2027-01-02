# Drogen Direct Native Machine-Code Backend Specification v0.1

| Field | Value |
| --- | --- |
| Status | **x86-64 ELF64 direct backend implemented (#191); COFF, Mach-O, ARM64 planned** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #191 (Direct native machine-code backend) |
| Implementation state | Shipped for System V AMD64 (`x86_64-unknown-linux-gnu`) ELF64 relocatable objects via `src/backend/native/machine-ir.lisp`, `src/backend/native/x86-64.lisp`, and `src/backend/native/elf64.lisp` (`--target elf64` / `--target native`). Win64 COFF, Mach-O, ARM64, and debug records (#192) remain planned. The WebAssembly emitter of `docs/BACKEND_WASM.md` and the strict C99 emitter of `docs/BACKEND_NATIVE.md` section 0 remain unchanged. |
| Depends on | `docs/CORE_IR.md`, `docs/ABI.md`, `docs/BACKEND_NATIVE.md`, `docs/BACKEND_WASM.md`, `docs/DIAGNOSTICS.md`, `docs/CLEANROOM.md` |

This document specifies the direct native machine-code backend scoped by issue #191. The
System V AMD64 x86-64 ELF64 direct emitter is implemented and tested; COFF/PE, Mach-O,
ARM64, and debug records (#192) remain planned. `docs/BACKEND_NATIVE.md` section 0 stays
the normative record of the strict C99 portable reference backend.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 0. Scope and Status Rule

| Item | State |
| --- | --- |
| Machine IR construction from a validated Core IR module | Implemented (`src/backend/native/machine-ir.lisp`, #191) |
| x86-64 instruction selection and encoding (System V AMD64) | Implemented (`src/backend/native/x86-64.lisp`, #191) |
| ARM64 instruction selection and encoding | Planned (future stage M6) |
| Deterministic linear-scan register allocation and frame layout | Implemented (`src/backend/native/machine-ir.lisp`, #191) |
| Object file: ELF64 relocatable (`ET_REL`, `EM_X86_64`) + self-reader | Implemented (`src/backend/native/elf64.lisp`, #191) |
| Object files: COFF/PE (Win64), Mach-O (macOS) | Planned (future stage M5; no cross-OS execution claimed) |
| Debug information records | Planned (#192), referenced from section 5.4 |
| Strict C99 emitter | Implemented (v0.1), portable reference, unchanged |
| WebAssembly MVP emitter | Implemented (v0.1), differential oracle, unchanged |

The rule of `docs/ABI.md` section 0.3 applies: no sentence of this document MAY be read as a
claim that a feature exists. A construct described here reaches a user only when a lowering
pass and its tests exist, and until then both implemented backends keep refusing the planned
surface with a structured diagnostic.

## 1. Goal

### 1.1 What the backend is for

The direct native backend compiles the Drogen Typed Core IR to machine code without an
external assembler, linker front end, or compiler intermediate language. It owns three
things a text-emitting backend does not own: the instruction selection table, the register
assignment, and the object container encoding. The payoff is a native artefact whose bytes
are a pure function of the validated module, with no host toolchain in the loop that could
reintroduce a timestamp, a path, or a version-dependent spelling.

The backend consumes exactly what the other two backends consume. It runs after
`check-ir-module` has accepted the module, it MUST NOT re-run type inference, it MUST NOT
repair an effect set, and it MUST NOT emit a module the validator would reject.

### 1.2 Zero-dependency cleanroom principle

A zero-dependency cleanroom emitter MUST NOT load a foreign library into the SBCL image,
MUST NOT shell out to an assembler or a linker to obtain the object bytes, and MUST NOT
vendor a table of another project's encodings. Every opcode number, every operand form, and
every encoding rule it uses is written from the published instruction set documentation of
the architecture and expressed in the project's own identifiers.

Where a published document states an encoding, this document does not restate it. The
implementation cites the architecture manual in the pull request body and writes its own
table, per `docs/CLEANROOM.md`. A derived mechanism is described in the pull request, never
copied text.

The dependency shape stays the one `docs/BACKEND_NATIVE.md` section 1 requires under R5: the
backend is pure Lisp that writes bytes to a file. An optional external step (a linker that
turns an object into an executable) is a subprocess, reported as a diagnostic when absent,
never a load-time failure.

### 1.3 Comparison with QBE IL lowering

The rejected alternative is a machine-independent intermediate text, in the shape QBE IL
takes, that an external C program turns into assembly. The comparison below is the written
decision record for choosing the direct emitter.

| Criterion | A: QBE IL text lowering | B: Direct x86-64 / ARM64 machine-code emitter |
| --- | --- | --- |
| Dependency shape | Adds a second compiler to the project's dependency list and pins it by version. | None. Pure Lisp writing bytes. |
| Cleanroom risk | The backend is thin, but the artefact the project owns is interpreted by a tool it does not write, so the semantics it depends on include that tool's register allocation and lowering choices. | High surface, all of it owned: selection, allocation, encoding. Nothing outside the project decides the emitted bytes. |
| Determinism | Output is deterministic for a fixed external version and not across versions, so reproducibility needs a version pin on every platform. | Byte-identical by construction for a fixed target triple, matching `docs/CORE_IR.md` section 1.5. |
| Coverage of the arch matrix | The external tool must exist on six host and target combinations. | The backend decides which triples it supports and refuses the rest with a diagnostic. |
| Compile time | One text write plus one subprocess per module. | One in-process pass. No subprocess at all for the object. |
| Agent debuggability | The IL text is readable, but the mapping from a Core IR temporary to a machine instruction runs through the external tool. | The backend can dump its own machine IR and its own allocation decisions as text, so a single internal artefact explains any byte. |
| Debug information | Depends on which debug format the external tool emits. | The object the backend owns carries the records of issue #192 in the formats of section 5.4. |
| Fidelity to explicit width and signedness | Preserved. | Preserved, and visible: the chosen opcode is per-width and per-signedness. |
| Size of the cleanroom surface | Small. | Large, and staged so each stage is testable alone. |

The decision is B, in stages, and the reason is that option A does not actually remove the
machine-code surface from the semantic chain, it only moves it out of the project's ability
to verify. The staged plan of section 2.6 makes each stage independently verifiable against
the two implemented backends, so the surface is paid for in small, individually diffable
pieces.

The strict C99 backend is not replaced by any stage of this plan. It stays the portable
reference implementation: every host that runs Drogen today has a C99 compiler, so
`drogen run --target c` keeps working on a target the direct emitter has not reached. A new
target is reached by the direct emitter when its stage exists, and the C99 path stays the
fallback for the rest.

## 2. Lowering Pipeline

### 2.1 Stages

The backend is a fixed sequence of pure passes. Each pass maps one data structure to the
next and each is separately dumpable.

| Stage | Input | Output | Determinism obligation |
| --- | --- | --- | --- |
| S0 Validate | Core IR module | the same module | `check-ir-module` ran and accepted; a rejection means zero partial emission |
| S1 Machine IR build | validated module | one machine function per Core IR function, in declaration order | temporaries numbered in instruction order |
| S2 Instruction selection | machine IR | target opcode per machine instruction | one fixed selection rule per IR node and type |
| S3 Register allocation | selected code | physical registers and spill slots | fixed tie-break order, section 2.4 |
| S4 Frame layout | allocated code | offsets, prologue, epilogue | offsets follow alignment rules in allocation order |
| S5 Encoding | allocated code | bytes per section | one encoding rule per opcode, no padding bytes left unwritten |
| S6 Object assembly | sections, symbols, relocations | ELF64, COFF, or Mach-O file | section, symbol, and relocation order fixed by declaration order |

Every stage is a function whose output depends only on its input. No stage MAY consult the
clock, an environment variable, a random source, a hash table iteration order, or a path. A
pass that iterates a hash table MUST sort or index the result by a value it fixed earlier in
the pipeline.

### 2.2 Machine IR shape

The machine IR is the project's own record type, expressed in Lisp and structurally
independent of either instruction set:

- A machine function holds an ordered list of machine blocks, and a machine block holds an
  ordered list of machine instructions. Block order is Core IR block order, which is
  instruction order, because the Core IR has no control flow graph to reconstruct
  (`docs/CORE_IR.md` section 4.6).
- A machine instruction names an opcode, the width of its operation, its signedness where
  the opcode is interpretation sensitive, its operand list, and the Core IR span it came
  from. The span is what `#192` later uses for debug records and what the determinism self
  check uses to point at a difference.
- Operands are virtual registers, immediate integers and floats held as exact values, block
  labels, and linear memory byte offsets. A linear memory offset is carried unchanged from
  the Core IR, because `docs/ABI.md` section 3 fixes the layout and the backend MUST NOT
  recompute it.
- The opcode vocabulary is closed and small, one entry per operation the Core IR can
  express after selection, so an unmapped Core IR node is a table lookup that fails and
  becomes `DRG-E4001` rather than a guess.
- Every machine instruction states its effects on the fuel global of section 3.5 and on the
  linear memory page, so stage S5 can order a fuel decrement against a trapping access
  deterministically.

### 2.3 Instruction selection

Selection is a per-ISA table keyed by the machine IR opcode, the operand width, and the
signedness. The table is original data of this project.

- Wrapping integer arithmetic selects the native two's complement add, subtract, and
  multiply at the operand width. The Core IR already names the width and the
  interpretation, so no width or signedness is inferred.
- Comparison opcodes select the signed instruction for the `-s` and unsigned spelling and
  the unsigned instruction for the `-u` spelling, and the result is materialized as the
  `0` or `1` value `docs/ABI.md` section 2 requires for `bool`.
- Division and remainder lower to a guarded sequence, not to a bare divide: the zero divisor
  test and the most-negative by minus one test of `docs/ABI.md` section 6.6 run before the
  divide and route to the trap stub of section 3.5. The remainder rules of the C99 backend
  section 0.2 (zero divisor traps, most-negative remainder by minus one yields zero) hold
  identically.
- Shift counts are masked to the operand width minus one before the shift instruction,
  matching the wrapping Wasm semantics the Core IR names.
- Floating point selects scalar IEEE 754 instructions only. `f32` and `f64` never share an
  opcode, conversions are explicit instructions, and the backend MUST NOT emit an
  instruction that fuses a multiply and an add, because a fused result differs from the
  two-rounding result the C99 and Wasm backends produce.
- Linear memory accesses select a load or store at the accessed width with the alignment
  `docs/ABI.md` section 3.5 allows. An access wider than a machine word is split into the
  word sized pieces the layout permits, in ascending address order.
- Structured control flow selects a compare and a conditional branch, plus an unconditional
  branch for a block terminator. A `(loop ...)` and `(recur ...)` pair becomes one label and
  one backward branch, with the simultaneous update rendered as section 0 of
  `docs/BACKEND_NATIVE.md` describes, so a `(recur b (i32.add a b))` never aliases.
- A call to a module function is a direct call relocation to that function's symbol. A
  `(call-indirect ...)` is an indirect call through the function reference table slot. The
  closure record of `docs/ABI.md` section 6.7 is read at offset `0` for the slot and the
  record offset is passed as the leading argument, exactly as the two implemented backends do.
- `(fuel-tick)` selects a decrement of the fuel global of section 3.5 and a branch to the
  trap stub when the new value is negative.
- Any Core IR node or type with no selection entry produces `DRG-E4001`
  (`unsupported-ir-node`) at stage `backend-native`, the diagnostic the two implemented
  backends already use for the same node.

Selection MUST NOT reorder call arguments, MUST NOT move a trapping operation across
another, and MUST NOT delete a fuel decrement.

### 2.4 Deterministic register allocation

Allocation is a single linear scan over the machine function in virtual register order. The
algorithm is chosen for determinism first, so every tie is broken by a value the pipeline
already fixed.

1. Virtual registers are numbered in instruction order, so the numbering is a function of
   the Core IR and not of the implementation language's data structures.
2. Each virtual register gets a live interval from its definition to its last use in the
   same block, plus the merge of intervals the branch structure of the function requires.
3. Intervals are ordered by start point, then by width, then by virtual register number. The
   three keys are read in that order, and no other key is consulted.
4. A free physical register is taken from the target's allocatable set in ascending register
   number. Where several registers are free, the lowest numbered wins, always.
5. Where no register is free, the interval whose live end is farthest is spilled, and the
   tie between two intervals with the same live end is broken by the higher virtual register
   number. A spilled value goes to a frame slot allocated in spill order.
6. Callee saved registers are used only after the caller saved set is exhausted, and the set
   the function actually writes is what the prologue saves, in ascending register number, and
   what the epilogue restores, in descending register number.

The allocator MUST NOT consult the host's hash iteration order, the host's pointer values,
or the machine's address space layout. Two runs over the same module MUST produce the same
assignment, and the determinism self check of section 5.1 compares the assignment as well
as the encoded bytes.

### 2.5 Frame layout and prologue

The frame is laid out in a fixed order: the incoming arguments that the convention passes on
the stack, then the slots the sret rule of section 3.3 needs, then spill slots in allocation
order, then outgoing argument space for the largest call in the function. Every offset is
aligned up to the natural alignment of what it holds, using the same alignment function the
Core IR layout rule uses. Frame size is a function of the function alone and never of the
machine's stack pointer value.

The prologue saves exactly the callee saved registers the allocation touched, sets up the
frame pointer when the target's convention uses one for the chosen build, and reserves the
outgoing argument space a call needs, including the shadow space of section 3.2 on Win64
x64. The epilogue restores the same registers in the reverse order and returns. Every
generated function has exactly one entry and one return instruction, and both are emitted in
the same position relative to the body for every function.

### 2.6 Staged delivery

| Stage | Deliverable | Verification |
| --- | --- | --- |
| M1 | Machine IR build (S1) plus a text dump of it for a module with no memory and no calls | the dump of every worked example of `docs/CORE_IR.md` section 7 is diffed against a checked-in expectation |
| M2 | x86-64 selection, allocation, and encoding for the scalar subset | the determinism check of section 5.1 and oracle parity of section 5.2 on the scalar fixtures |
| M3 | Linear memory, aggregate, and view opcodes on x86-64 | parity with the C99 backend on the layout fixtures of `docs/ABI.md` sections 4 and 5 |
| M4 | ELF64 object writer | the object is read back by the backend's own reader and its sections are compared field by field |
| M5 | COFF and Mach-O writers | the same round trip plus a link step on each platform that has a linker |
| M6 | ARM64 selection, allocation, and encoding | the same parity suite as M2 and M3 on an ARM64 host |
| M7 | Debug records of #192 | the reader of section 5.4 maps a machine offset back to its Core IR span |

Each stage is one pull request with its own tests. A stage MUST NOT widen the accepted Core
IR subset of the implemented backends.

## 3. Calling Conventions

### 3.1 Conformance to `docs/ABI.md`

`docs/ABI.md` is normative for what crosses a boundary. This section fixes only the physical
registers and stack slots each of the three supported conventions uses for that traffic.

Common obligations, for every target:

- Parameters travel in declaration order, left to right, never reordered and never packed.
- `unit` carries no value and occupies no register and no slot.
- `bool` travels as a 32-bit word holding `0` or `1` only.
- A fat pointer of `docs/ABI.md` section 5 travels as two words, the pointer word first and
  the length word second, and it is never passed as an aggregate.
- An aggregate crosses as an `i32` linear memory offset, never as a machine struct.
- A value narrower than a machine word is passed widened to the word and is read back at its
  own width, so no padding bit ever carries meaning.
- The stack pointer is aligned to the convention's requirement at every call site.

### 3.2 Argument and return registers

| Convention | Integer argument order | Floating argument order | Return | Stack alignment at a call | Caller visible scratch | Callee saved |
| --- | --- | --- | --- | --- | --- | --- |
| System V AMD64 | `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9` | `xmm0` to `xmm7` | `rax`, then `rdx` | 16 bytes | all but the callee saved set | `rbx`, `rbp`, `r12` to `r15` |
| Win64 x64 | `rcx`, `rdx`, `r8`, `r9` | `xmm0` to `xmm3` | `rax` | 16 bytes, plus 32 bytes of shadow space the callee may use | all volatile registers | `rbx`, `rbp`, `rdi`, `rsi`, `r12` to `r15`, `xmm6` to `xmm15` |
| AAPCS64 | `x0` to `x7` | `v0` to `v7` | `x0`, then `x1` | 16 bytes | `x0` to `x18` | `x19` to `x28` |

A parameter that does not fit the remaining registers of its class goes on the stack, and the
backend MUST NOT split one parameter across a register and a stack slot unless the
convention says the parameter occupies both halves itself. Where the register lists of a
convention differ between a call and its callee (as Win64 does with the shadow space), the
backend MUST reserve the space on the caller side at every call site, including for a direct
call to a module function.

### 3.3 The sret rule

Aggregate and view returns follow `docs/ABI.md` section 6.5. The caller supplies a
destination address as a leading `i32` parameter, the callee writes the value into that byte
range, and the call returns `unit`.

| Convention | sret destination | Effect on the remaining arguments |
| --- | --- | --- |
| System V AMD64 | `rdi`, first integer parameter | every other integer parameter shifts one register later |
| Win64 x64 | `rcx`, first parameter position | every other parameter shifts one position later |
| AAPCS64 | `x0`, first parameter | every other parameter shifts one register later |

A function whose declared return type is an aggregate or a view MUST be entered with the sret
pointer in that position and MUST NOT also place a value in the return register. A backend
that later gains a register-return form for small aggregates MUST produce the same bytes at
the same offsets, so the two forms stay interchangeable on the wire, which is the obligation
`docs/ABI.md` section 6.5 already states.

### 3.4 Fat pointer and closure parameters

A fat pointer argument occupies two consecutive word positions of its convention's argument
sequence, pointer word first. A view that arrives as an `i32` descriptor offset, which is the
v0.1 carrier of `docs/ABI.md` section 5, occupies one position like any other `i32` and the
callee loads the pointer word at byte `0` and the length word at byte `4` of the descriptor.

A closure value is the `i32` byte offset of its environment record of `docs/ABI.md` section
6.7. A call of a closure passes the record offset as the leading parameter, then the declared
arguments, and dispatches on the slot loaded from byte `0` of the record. The lifted
trampoline has the Core IR signature `(i32 <declared parameters>) -> <declared return type>`,
so its physical layout is one more leading parameter and nothing else.

### 3.5 Shared runtime words and the trap stub

The backend needs three module level runtime objects. All three are emitted once per module,
in a fixed order, and each is a symbol with the same name in every object format of
section 5.

| Object | Shape | Rule |
| --- | --- | --- |
| Linear memory base | one pointer word, zero initialized | points at the deterministic memory of `docs/ABI.md` section 3; the arena bump pointer starts at the heap base of that section and never below it |
| Fuel global | one 64-bit word, named by the fuel pass of issue #96 | a `(fuel-tick)` decrements it and branches to the trap stub when the new value is negative, the same rule the Wasm and C99 backends apply |
| Trap stub | one function, no return | writes the diagnostic line to standard error and terminates with the deterministic exit code of `docs/BACKEND_NATIVE.md` section 5.4 |

The trap stub is the only place in the emitted code that terminates the process. Every
guarded failure of `docs/ABI.md` section 6.6 branches to it: zero divisor, most-negative
divided by minus one, an out of range linear memory access, an out of range array index, an
invalid enum tag, arena exhaustion, and an exhausted fuel budget. The stub MUST NOT unwind,
MUST NOT return, and MUST NOT leave a partially written aggregate behind; the message text
it prints is diagnostic output and is not a stable interface, per `docs/ABI.md` section 6.6.

A module that declares no fuel global emits no fuel decrement, and a module whose Core IR
subset contains no trapping operation still emits the stub, because a call to an indirect
slot that holds no function of the signature must trap rather than call through an invalid
pointer, exactly as the C99 dispatch default arm of `docs/BACKEND_NATIVE.md` section 0.1 does.

### 3.6 Host hooks

The io, fs, and env hooks of `docs/ABI.md` section 7.1 remain the boundary between a module
and the operating system. In the direct backend a hook call is a call relocation to a symbol
the module imported, resolved by whatever links the object. The backend MUST NOT emit a
system call directly, because a direct system call would bypass the capability gate the
Core IR effect set provides. A module whose export carries no capability for a hook MUST
receive no reference to that hook's symbol, so the reference surface of an object can be
enumerated by listing its relocations.

## 4. Slot Assignment in Machine Words

| Core IR type | Machine carrier | Width of the register write |
| --- | --- | --- |
| `unit` | none | no write |
| `bool` | integer word | 32 bits, value `0` or `1` only |
| `i32`, `u32` | integer word | 32 bits, the upper half of a 64-bit register cleared or ignored by the convention of the consuming instruction |
| `i64`, `u64` | integer word | 64 bits |
| `f32` | floating register, single | 32 bits |
| `f64` | floating register, double | 64 bits |
| `str`, `bytes`, `(slice T)` | integer word holding a descriptor offset, or two words when passed as a view value | 32 bits per word |
| aggregate | integer word holding a linear memory offset | 32 bits |
| function, closure type | integer word holding a function table slot or a record offset | 32 bits |

A write to a 32-bit integer register MUST leave the value in the low half in a form the next
instruction reads correctly under the target's own rules for partial register writes. The
backend MUST NOT depend on a host compiler's promotion, because there is no host compiler.

## 5. Deterministic Object Emission

### 5.1 Formats and shared rules

| Target triple family | Container | Notes |
| --- | --- | --- |
| Linux x86-64, Linux ARM64 | ELF64 | relocatable object, one text section, one read only data section, one zero filled data section |
| Windows x86-64, Windows ARM64 | COFF, and PE when a linker step is driven | COFF object is written by the backend; the PE image is the linker's product |
| macOS x86-64, macOS ARM64 | Mach-O | one segment with text and data sections, plus a symbol table and a string table |

Shared rules, all of them obligations on every writer:

- Sections are written in a fixed order: text, read only data, zero initialized data, then
  the symbol table, then the string table, then relocations per section in section order.
- Symbols are written in module declaration order, function symbols in `(fns ...)` order and
  data symbols in declaration order, never sorted and never in hash order. A symbol index is
  therefore a function of the module alone.
- Relocations are emitted in instruction order within their section, and the relocation type
  is the one the target's published rules require for that instruction form. The order of two
  relocations is fixed by the address they patch.
- Instructions are written in the selection order of stage S2. No fill bytes are inserted
  between functions, and a function's start is aligned only when the target's own rules
  require it, with a documented rule per target.
- No padding byte MAY be left uninitialized. Where the container has a field the backend has
  no value for, the field is zero.
- The write is a pure function of the section, symbol, and relocation lists. The backend MUST
  NOT read a clock, a process id, a host name, a user name, a path, or an environment
  variable, and MUST NOT write a build identifier, a hash seed, or a version string chosen at
  run time.

### 5.2 Fields that MUST be fixed

The following fields of the three containers are the ones a naive writer fills from its
environment. Each MUST be a constant the backend owns:

| Field | Required value |
| --- | --- |
| Any timestamp of a COFF or PE header | zero |
| Any timestamp, identifier, or checksum of an ELF header or section | zero, or omitted where the format allows the field to be absent |
| Any build identifier, UUID, or load command identifier of a Mach-O file | zero, and no load command that would carry one |
| Symbol table link order and string offsets | computed from declaration order, section 5.1 |
| Section and segment alignment padding | zeros, with the per target rule stated in the writer's own comment |

A file written twice from the same validated module MUST compare byte identical, on the same
target and across two targets, and the self check of section 6.1 compares them. A difference
is `DRG-E4003` (`determinism-verification-failure`).

### 5.3 What the backend does not write

The backend does not produce an executable image, does not perform linking, does not write a
symbol name that carries a path, and does not emit a comment in the object. Turning the
object into an executable, and resolving the host hooks of section 3.6, is the linker's job
and is driven by an explicit subprocess the user's build requires.

### 5.4 Cross reference to debug information (#192)

Debug records are specified by issue #192 and are not part of this document. The obligations
this document fixes are the seams #192 needs:

- Every machine instruction keeps the Core IR span it was selected from through stages S2 to
  S5, so a machine offset can be mapped back to a Core IR span without re-deriving it.
- Every function symbol keeps the Core IR function name it came from, so a debug record can
  name the function without a mangling scheme of its own beyond `docs/ABI.md` section 6.1.
- The backend MUST be able to dump its machine IR, its allocation decisions, and its frame
  layout as deterministic text on request, so a debug record and a dump can be cross checked
  against each other.
- A debug section is added to the object only when #192 asks for it. Its absence MUST NOT
  change a single byte of the sections this document describes, so a build with debug
  information and a build without it stay byte identical outside the debug sections.

## 6. Verification Plan

### 6.1 Byte identical emission

The backend compiles the same validated module twice and compares:

- the machine IR dump,
- the register assignment and frame layout,
- every byte of the object file.

A difference at any of the three points is `DRG-E4003` at stage `backend-native`, the code
`docs/DIAGNOSTICS.md` reserves for a determinism failure. The comparison runs in the test
suite over every fixture module, and in CI as the check issue #99 already uses for the
reproducible builds it covers, extended to the direct backend's objects once a writer exists.

A second, stronger check compares the object written on one host with an object written on
another for the same target triple. The two MUST be byte identical, which is the property
the timestamp and identifier rules of section 5.2 exist to protect.

### 6.2 Differential oracle parity

The WebAssembly backend is the semantic oracle of `docs/BACKEND_NATIVE.md` section 4 stage A
and the strict C99 backend is the portable reference. Every fixture module is therefore run
three ways and the observable results are compared:

| Observation | Wasm oracle | C99 reference | Direct backend |
| --- | --- | --- | --- |
| Program output bytes | the harness transcript | the compiled unit's stdout | the linked object's stdout |
| Exit status | the trap or the returned status | the exit code of `docs/BACKEND_NATIVE.md` section 5.4 | the same exit code |
| Trap site | the trap kind the host reports | the `drogen trap: ...` line | the same line, since the stub of section 3.5 prints it |
| Fuel exhaustion | a trap under the same budget | a trap under the same budget | a trap under the same budget |
| Host hook call sequence | the import trace | the hook call order | the order of hook relocations taken |

The fixture set is the one the existing differential harness of `tests/conformance` already
runs (`run_differential.mjs` and `run_differential_c99.c` and the per feature
`run_<feature>_c99.c` and `run_<feature>_wasm.mjs` pairs), so a new fixture is added once
and picked up by all three backends. A disagreement between the direct backend and the Wasm
oracle is a defect of the direct backend, per `docs/ABI.md` section 0.3, unless the two
implemented backends are themselves shown to disagree, in which case the ABI document
decides.

Three classes of fixture are mandatory before a stage of section 2.6 is considered done:

1. Every worked example of `docs/CORE_IR.md` section 7, compared as a full transcript.
2. Every layout case of `docs/ABI.md` sections 4 and 5, compared as a byte range dump, so a
   padding byte or a field offset difference is caught even when the printed value matches.
3. Every trap case of `docs/ABI.md` section 6.6, compared as an exit code plus the absence of
   any partial aggregate write.

### 6.3 Refusal parity

The direct backend MUST refuse exactly the Core IR nodes the implemented backends refuse
today, with the same code, and MUST NOT accept a module the checker rejected. A fixture that
the checker rejects is fed to all three backends and each MUST return zero emitted bytes and
at least one `DRG-E4001` diagnostic. A module that mentions a planned type of
`docs/ABI.md` section 0.2 stays refused by all three backends until the corresponding issue
lands.

### 6.4 Structural checks on the object

Before a linker is involved, each writer reads its own output back and compares the section,
symbol, and relocation lists with the lists it meant to write. The check catches an
encoding error that would otherwise surface as a link failure or, worse, as a silently wrong
address. The reader is original code in the same cleanroom, and it exists only for this
check.

### 6.5 Current implementation boundary

The shipped direct native backend targets System V AMD64 (`x86_64-unknown-linux-gnu`)
ELF64 relocatable objects (`.o`) via `--target elf64` and `--target native`. It lowers
scalar integer/float operations, guarded `div`/`rem`, masked shifts, explicit widening and
narrowing integer/float conversions, `if`/`else`, `loop`/`recur`, globals, deterministic
`fuel-tick`, bounds-checked linear memory (`*ir-memory-ops*`), struct fields, bounds-checked
arrays, direct calls, and typed indirect-call dispatch stubs (`call-indirect`). Every
unmapped Core IR node or unsupported type (including host `io`/`fs`/`env`/`net`/`os`/`threads`/
`actors` hooks, closures, and trapping float-to-int truncations) is refused with `DRG-E4001`
and zero partial bytes.

Cross-OS containers (Windows x64 COFF/PE and macOS Mach-O), ARM64 code generation, and
DWARF/CodeView debug records (#192) remain unimplemented future work; no unrun cross-OS
execution or performance claim is made here.

## 7. References

- [CORE_IR.md](CORE_IR.md)
- [ABI.md](ABI.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [CLEANROOM.md](CLEANROOM.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
