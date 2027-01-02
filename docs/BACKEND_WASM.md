# Drogen WebAssembly MVP Backend Emitter v0.1

| Field | Value |
| --- | --- |
| Status | Implemented |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #9 (Implement cleanroom WebAssembly MVP backend emitter) |
| Implementation state | Implemented in `src/backend/wasm/wasm-emitter.lisp` and covered by `tests/wasm-backend-tests.lisp` plus the Wasm half of every `tests/conformance/run_*_wasm.mjs` harness. Section 2 is the normative record of what the emitter renders today. |
| Depends on | `docs/CORE_IR.md`, `docs/DIAGNOSTICS.md` |

This document describes the WebAssembly MVP backend emitter that issue #9 adds. It states
exactly which Core IR constructs the emitter accepts, which binary sections it writes, and
which parts of the Core IR are still refused. Anything not listed as supported is refused
with a structured diagnostic; the emitter never guesses.

## 1. Entry Points

| Function | Purpose |
| --- | --- |
| `(emit-wasm-module node &key memory)` | Emit the `.wasm` bytes of one validated `ir-module` AST node. Returns `(values bytes diagnostics)`. |
| `(emit-wasm-source source &key file)` | Read text with `read-source`, validate with `check-ir-module`, then emit bytes. Returns `(values bytes diagnostics)`. |
| `(emit-wat-module node)` | Emit deterministic WebAssembly text for the same validated module. Returns `(values text diagnostics)`. |
| `(write-wasm-file bytes path)` | Write the emitted byte vector to `path` in binary mode. |

Every one of these entry points validates the module with `check-ir-module` first. When
validation records any diagnostic, the emitter returns `nil` bytes together with the
checker diagnostics, so a rejected module never produces a partial `.wasm` file.

## 2. Supported Core IR Subset

### 2.1 Types

| Core IR type | WebAssembly carrier | Value type byte |
| --- | --- | --- |
| `unit` | none | empty block result |
| `bool` | `i32` (`0` or `1`) | `#x7F` |
| `i32` | `i32` | `#x7F` |
| `u32` | `i32` | `#x7F` |
| `i64` | `i64` | `#x7E` |
| `u64` | `i64` | `#x7E` |
| `f32` | `f32` | `#x7D` |
| `f64` | `f64` | `#x7C` |
| `str`, `bytes` | `i32` address of the fat pointer descriptor | `#x7F` |
| `(slice T)` | `i32` address of the fat pointer descriptor | `#x7F` |
| `(fn (T...) R (effects ...))` | `i32` funcref table slot | `#x7F` |

A declared `struct`, `array`, or `enum` name, and the `(opt T)` and `(res T E)` types, are
addressed through `i32` pointers into linear memory and are carried as `i32`, following the
layouts of `docs/ABI.md` section 4. The remaining compound types (`ptr` and `tuple`) are
refused with `DRG-E4001`.

### 2.2 Instructions

| Core IR form | WebAssembly opcodes emitted |
| --- | --- |
| Integer and bool literals | `i32.const`, `i64.const` |
| Float literals | `f32.const`, `f64.const` |
| Parameter, local, and temporary reads | `local.get` |
| `let` and `const` bindings | value code followed by `local.set` |
| `call` | arguments, then `call` |
| `fn-ref` | `i32.const <slot>` of the referenced function (issue #70) |
| `call-indirect` | arguments, the callee slot, then `call_indirect <type-index> #x00` (issue #70); a callee of closure type of issue #88 pushes the environment record pointer first, then the arguments, then the slot read from offset `0` of the record |
| `closure-make` | `i32.const <size>`, a call to the internal `alloc-bytes` helper, one `i32.store` of the trampoline slot at offset `0`, one store per capture at its layout offset, then the record pointer (issue #88) |
| `return` | value code, then `return` |
| `unreachable`, `trap` | `unreachable` |
| `if` with `then` and `else` | `if`, `else`, `end` |
| `block`, `loop` with a label | `block`, `loop`, `end` |
| `loop` with a `(var T init)` header | the initializers, then a void `loop`, the body, and `end` |
| `recur` | the new values, then `local.set` for every loop variable, then `br` |
| `br`, `br-if` | `br`, `br_if` |
| `global-get` | `global.get` of the index the Global section gives the global |
| `global-set` | the value, then `global.set` of the index of the mutable global |
| `mem-pages`, `call mem-pages` | `memory.size` with memory index `0`, which pushes the page count of the linear memory |
| `mem-grow`, `call mem-grow` | the delta argument, then `memory.grow` with memory index `0`, which pushes the previous page count or `-1` |
| `print-i32`, `call print-i32` | the argument, then `call` of the `env.print_i32` import |
| `print-str`, `call print-str` | the fat pointer into a scratch i32 local, then the payload offset at byte 0 and the length at byte 4, then `call` of the `env.print_str` import |
| `print-i64`, `call print-i64` | the argument, then `call` of the `env.print_i64` import |
| `print-f64`, `call print-f64` | the argument, then `call` of the `env.print_f64` import |
| `proc-exit`, `call proc-exit` | the code argument, then `call` of the `env.proc_exit` import |
| every `mem-store-*` of `*ir-memory-ops*`, bare or through `call` | the address, the value, then the store opcode with the alignment exponent of the table and offset 0 |
| every `mem-load-*` of `*ir-memory-ops*`, bare or through `call` | the address, then the load opcode with the alignment exponent of the table and offset 0 |
| `binop`, `unop`, and bare opcode forms | the matching numeric opcode |
| `stack-alloc Type` | `global.get` of the stack pointer, the frame offset of the site, and `i32.add` (issue #170) |
| `stack-field-get`, `stack-field-set` | the pointer operand and the field offset, then the load or store opcode of the field type (issue #170) |
| `stack-array-get`, `stack-array-set` | the unsigned bound check, then the element address, then the load or store opcode of the element type (issue #170) |
| `stack-copy dst src Type` | one load of the region of `src` and one store of it into `dst` per struct field or per array element, in declaration order (issue #170) |

A function whose body reserves a shadow stack frame of issue #170 gets two extra sequences,
where no new opcode is involved either: the prologue subtracts the frame size from the
stack pointer global and rounds the result down to eight with `i32.and`, and every `return`
of the function, plus the fallthrough of a body that returns `unit`, adds the frame size
back before it leaves. A trap ends the whole computation, so it needs no release.

Supported integer and bool operations, for the `i32`, `u32`, `i64`, `u64`, and `bool`
prefixes: `add`, `sub`, `mul`, `div`, `div-s`, `div-u`, `rem`, `rem-s`, `rem-u`, `and`,
`or`, `xor`, `shl`, `shr`, `shr-s`, `shr-u`, `eq`, `ne`, `lt`, `lt-s`, `lt-u`, `gt`,
`gt-s`, `gt-u`, `le`, `le-s`, `le-u`, `ge`, `ge-s`, `ge-u`, `eqz`, `clz`, `ctz`, and
`bool.not`. Supported float operations, for the `f32` and `f64` prefixes: `add`, `sub`,
`mul`, `div`, `eq`, `ne`, `lt`, `gt`, `le`, `ge`, `abs`, and `neg`.

An unsuffixed `div`, `rem`, `shr`, `lt`, `gt`, `le`, or `ge` on an integer carrier maps to
the signed WebAssembly opcode (`div_s`, `rem_s`, `shr_s`, `lt_s`, and so on), because the
Core IR spelling carries no signedness of its own.

A comparison never changes the carrier width: `i32.lt` becomes `i32.lt_s` and its result is
the `i32` value `0` or `1`, which is how `bool` is carried.

### 2.2.1 `loop` and `recur`

The header form `(loop [(var T init) ...] body ...)` of issue #46 becomes a real
WebAssembly structured loop. Every loop variable is initialized with its `init` code
followed by `local.set` before the loop is entered, the loop itself is emitted with the
void block type `#x40`, and the body sits between `loop` and `end`.

A `(recur atom ...)` inside the body first pushes the code of every new value on the
operand stack, then stores the loop variables in reverse order with `local.set`, and
finally branches back to the loop header with `br`. Because every new value is on the
stack before the first store, a simultaneous update such as `(recur b (i32.add a b))`
can never clobber a value that a later store still needs.

The branch depth is computed from a real label stack rather than hard coded. Every
control frame the emitter opens (`block`, `loop`, `if`) pushes one entry, so a `recur`
nested inside an `if` inside a `loop` emits `br 1` while a `recur` directly in the loop
body emits `br 0`, and a `recur` inside a `block` inside a `loop` emits the exact depth
of its loop.

A non `unit` function whose body ends in a `loop` is closed with the usual unreachable
guard of `wasm-guard-fallthrough`, because the loop only leaves through the returns of
its own arms.

### 2.3 Constructs refused with `DRG-E4001`

- Import declarations written by the module. The only imports the emitter ever writes are
  the capability gated io hooks of section 2.4, so a module with `(imports ...)` entries is
  still refused.
- `region-push`, `region-pop`, `load`, `store`, and `tag-get`. The implemented memory
  model is `alloc-bytes`, `arena-mark`, `arena-reset`, `mem-pages`, `mem-grow`, the
  fourteen `*ir-memory-ops*` primitives, and the aggregate instructions of `field-get`,
  `field-set`, `struct-size`, `array-get`, `array-set`, `array-size`, `array-len`,
  `enum-set`, `enum-is`, `enum-payload`, `enum-size`, `enum-tag`, the `opt` and `res`
  constructors, and exhaustive `match`. The `region` forms of `docs/CORE_IR.md` section 3.5
  have no Core IR lowering anywhere in the tree.
- `ptr` and `tuple` types.
- A value producing `if` whose result type the backend cannot determine, which means an
  `if` that is the value of an untyped binding.

Every refusal is a `DRG-E4001` diagnostic at stage `backend-wasm` carrying the span of the
offending node, an `expected` field, a `found` field, a message, and a repair hint.

### 2.4 Capability gated io hooks

The io capability of issue #74 is the shared table of five built-in primitives. Every one
of them returns `unit`, requires the `io` effect on the calling function, and takes exactly
one argument, so the checker reports `DRG-E3004` for a `pure` caller, `DRG-E3002` for a
wrong argument count, and `DRG-E3003` for an argument of the wrong type. Both spellings,
`(print-str s)` and `(call print-str s)`, lower the same way.

| Core IR | Argument | WebAssembly import | Signature |
| --- | --- | --- | --- |
| `print-i32` | `i32` | `env.print_i32` | `(i32) -> ()` |
| `print-str` | `str` fat pointer | `env.print_str` | `(i32 i32) -> ()` |
| `print-i64` | `i64` | `env.print_i64` | `(i64) -> ()` |
| `print-f64` | `f64` | `env.print_f64` | `(f64) -> ()` |
| `proc-exit` | `i32` | `env.proc_exit` | `(i32) -> ()` |

The emitter writes an import only when the module actually references that primitive, so
the Import section holds exactly the used subset, always in the canonical table order
above, and every unused primitive contributes no byte at all:

- The Type section lists the signature of each used import first, in table order, and the
  signature of each defined function after them, deduplicated in first appearance order.
- Import section 2 holds one function import per used primitive: module `env`, the import
  field of the table row, function kind `#x00`, and the type index the signature took.
- Imported functions take indices `0` and up in table order, so every defined function
  index shifts by the number of used imports. The shift applies to the Export section and
  to every `call` instruction.
- The WAT text declares one `(import "env" "<field>" (func $<field> ...))` per used
  primitive and calls `$<field>`.

`print-str` takes a `str` value, which is the i32 address of the eight byte fat pointer
descriptor of `docs/ABI.md` section 5. The lowered code stores that address in a scratch
i32 local once, loads the payload offset at byte 0 with `i32.load align=2`, loads the byte
length at byte 4 the same way, and calls `env.print_str(ptr, len)`. The import therefore
receives the raw byte offset and byte count of the UTF-8 payload in linear memory, and the
convention matches `print-i32`: the hook writes those exact bytes and then one newline
(`0x0A`) to standard output. Because the host has to read the bytes of linear memory, a
module that uses `print-str` also exports its memory under the name `memory`; a module that
does not use `print-str` exports no memory, so every other module keeps its bytes unchanged.

`print-i64` passes the value as a WebAssembly `i64` and the host writes its decimal digits
followed by one newline. `print-f64` passes the value as a WebAssembly `f64` and the host
writes it with exactly six digits after the decimal point followed by one newline (the
JavaScript `toFixed(6)` rendering), which is the same deterministic rendering the C99
backend writes with `printf("%.6f
")`.

`proc-exit` passes the `i32` code to `env.proc_exit`. The import never returns control to
the module: the host terminates its process with that exact code, which is how a harness
observes the requested exit status. Both backends document the same convention.

When a module uses none of these primitives, no Import section is written, the first
defined function keeps index 0, and every emitted byte is unchanged, so a pure or alloc
module from before this hook, and every module that only uses `print-i32`, stays byte
identical.

A host that instantiates such a module provides the matching imports, for example
functions that write the value or the bytes to a port or to standard output. An import is
the only boundary crossing the MVP binary can name, and it exists only when the module
declared the `io` effect and exported the function with `(capability io)`.

### 2.4.1 Capability gated fs and env host shims

The `fs` and `env` host shims of issue #75 are the second host table of the backend, and
[CAPABILITIES.md](CAPABILITIES.md) is their normative specification. Every one of them is
an `env.<field>` function import, is emitted only when the module actually references it,
and returns an i32 byte count, or `-1i32` when the host operation failed:

| Core IR | WebAssembly import | Signature | Effect on the caller |
| --- | --- | --- | --- |
| `fs-read-file` | `env.fs_read_file` | `(i32 i32 i32 i32) -> i32` | `fs alloc` |
| `fs-write-file` | `env.fs_write_file` | `(i32 i32 i32 i32) -> i32` | `fs alloc` |
| `env-argc` | `env.env_argc` | `() -> i32` | `env` |
| `env-get-arg` | `env.env_get_arg` | `(i32 i32 i32) -> i32` | `env alloc` |
| `env-get-var` | `env.env_get_var` | `(i32 i32 i32 i32) -> i32` | `env alloc` |

The Import section lists the referenced io hooks first and the referenced shims after
them in the canonical table order above, and the referenced externs of issue #76 last, so
the import indices stay deterministic. In value position the lowered shim call leaves the
i32 byte count on the stack; in a statement position the emitter appends `drop`.

A module that uses `fs-read-file`, `fs-write-file`, `env-get-arg`, or `env-get-var` also
writes the Memory section and exports the memory as the name `memory`, because the host
reads or writes the byte range those shims name. `env-argc` carries no pointer, so a module
that uses it alone exports no memory. A module that references no shim writes no Import
entry, no memory export, and no shim call, so its bytes are unchanged.

## 3. Binary Layout

The emitter writes the eight byte header first: the magic bytes `#x00 #x61 #x73 #x6D`
followed by the version `#x01 #x00 #x00 #x00`. Sections follow in ascending id order:

| Section | Id | Emitted when |
| --- | --- | --- |
| Type | 1 | the module declares at least one function, or uses any io primitive of section 2.4 |
| Import | 2 | the module uses any capability gated io primitive of section 2.4 |
| Function | 3 | the module declares at least one function |
| Table | 4 | the module mentions `fn-ref` or `call-indirect` (issue #70) |
| Memory | 5 | the caller passes `:memory t` to `emit-wasm-module`, the module uses any load or store of `*ir-memory-ops*`, uses a view primitive or literal of section 2.7, calls any arena primitive of section 2.6, or calls `mem-pages` or `mem-grow` |
| Global | 6 | the module declares at least one global in `(globals ...)`, calls any arena primitive of section 2.6, or uses any stack aggregate instruction of issue #170 |
| Export | 7 | the module exports at least one function, or the module uses `print-str` and therefore exports its memory under the name `memory` |
| Element | 9 | the module mentions `fn-ref` or `call-indirect` (issue #70) |
| Code | 10 | the module declares at least one function |
| Data | 11 | the module carries at least one string or bytes literal of section 2.7, which writes one active segment at byte offset 8 |

Each section is the id byte, the unsigned LEB128 length of the payload, and the payload.
The Import section is id 2, so it sits between the Type and the Function section.

The Memory section payload is one memory entry: the count `1`, the limits flag `#x01`, the
minimum `1` page, and the maximum `16` pages of `*wasm-max-mem-pages*`. The payload is
therefore the four bytes `01 01 01 10`. The maximum is the deterministic ceiling of issue
#107: `memory.grow` refuses a request past it and leaves `-1` on the stack instead of
consuming all the memory the host has, and the same sixteen pages are the `DRG_MEM_MAX_PAGES`
default of `include/drogen_rt.h`. A build may lower or raise the ceiling with
`--max-mem <pages>`, which writes the requested page count as the maximum instead.

The Global section of issue #89 holds the arena bump pointer of issue #66 first, when the
module needs it, so that global keeps index 0 and every arena instruction of the emitter
keeps naming it. The mutable `i32` shadow stack pointer of issue #170 follows it, when the
module uses a stack aggregate, and it is initialized to 65536, the first byte past the first
page, so a frame reservation subtracts from it and every frame byte stays inside the page
the Memory section declares. The module level globals follow in declaration order, which gives each
one the index its `global.get` and `global.set` instructions carry. One entry is the value
type byte, the mutability byte (`#x01` for a mutable `def-global`, `#x00` for an immutable
`def-const`), the const instruction of the initializer literal, and `#x0B`. A module that
declares no global and never touches the arena writes no Global section and keeps its
bytes unchanged.
Function signatures in the Type section are deduplicated in first appearance order, so two
functions with the same parameter and return types share one type entry. The Export
section lists exported functions in the declaration order of the `(exports ...)` member.
Every function body ends with `#x0B`.

### 3.1 Function references and `call_indirect` (issue #70)

A module that never mentions `fn-ref` or `call-indirect` writes no Table section and no
Element section and keeps its bytes unchanged. When a module does use them, the emitter
assigns one funcref table slot to every function that some `(fn-ref name)` node names,
numbered from zero in `(fns ...)` declaration order, so the table of a module is a
deterministic function of its source. A `fn-ref` lowers to the `i32.const` of that slot.

The Table section payload (id 4) is one entry: the count `1`, the element type `#x70`
(`funcref`), the limits flag `#x00`, and the minimum slot count. The Element section
payload (id 9) is one active segment: the count `1`, the flags byte `#x00`, the offset
expression `i32.const 0` and `end`, the slot count, and the function index of each slot in
slot order, so slot `n` always reaches the function the module gave index `n`.

A `call_indirect` carries the Type section index of the callee signature, which is the
same index `wasm-assemble-module` gives that signature, followed by the reserved zero
byte of the single table. The WebAssembly validator therefore checks the callee signature
at runtime and traps on a slot that holds a function of another signature, which is the
same trap the C99 dispatch of `docs/BACKEND_NATIVE.md` performs.

## 4. Determinism Guarantee

The emitter is a pure function of the input AST node.

- No hash tables, timestamps, host names, process ids, absolute paths, or file system order
  influence the output. Every collection is a list processed in declaration order.
- Type indices are assigned in first appearance order, and function indices follow the
  `(fns ...)` declaration order. The used io imports take indices 0 and up in the canonical
  table order of section 2.4, and their signatures come first in the Type section, so the
  same set of io primitives always yields the same indices.
- Floats are encoded by a portable IEEE-754 encoder that does not print and re-read text.
- Two calls to `emit-wasm-module` on the same module return byte identical vectors, and
  two calls to `emit-wat-module` return identical text. Both properties are covered by
  `tests/wasm-backend-tests.lisp`.

## 5. Limitations of the MVP Subset

- No module written imports and no data segments. The only imports the emitter writes are
  the capability gated io hooks of section 2.4.
- Linear memory is reachable only through the two primitives of section 2.5. The typed
  `load`, `store`, `alloc`, and aggregate instructions of `docs/CORE_IR.md` section 3.5
  are still refused.
- No GC, no reference types, no SIMD, no threads, no atomics, no exceptions.
- No multiple return values. The only table is the single funcref table of section 3.1,
  written only for a module that uses `fn-ref` or `call-indirect`.
- Aggregates are addressed only through the instructions of section 2.2: the arena
  allocated struct, array, and enum instructions, and the stack allocated ones of issue
  #170. An aggregate is never a value on the operand stack, which is why the memory
  instructions of `docs/CORE_IR.md` section 3.5 are still refused.
- The shadow stack of issue #170 shares the first page with the arena, so a module that
  uses both keeps the sum of its arena use and its deepest frame inside the 64 KiB page.
- Floating point literals that cannot be decoded on the host are encoded as the matching
  infinity, and subnormal values are truncated toward zero. Both cases are deterministic.
- The WAT emitter is a readable rendering of the same lowered program. Its identifiers are
  sanitised for text output and its float literals are decimal approximations; the binary
  module is the normative output.

## 6. Inspecting an Emitted Module

Bytes can be inspected with the standard WebAssembly tools once they are installed:

```
wasm-objdump -h module.wasm
wasm-validate module.wasm
wasm2wat module.wasm
```

Without any external tool, the emitted binary can be checked with the small section walker
in `tests/wasm-backend-tests.lisp`: it decodes the header, walks every section, and asserts
that the section lengths sum exactly to the length of the module.

## 7. Tests

`tests/wasm-backend-tests.lisp` covers:

| Test | What it checks |
| --- | --- |
| pure `add` module | header, section framing, canonical section order, determinism |
| branch and call module | `if` with two arms, `i32.lt`, `call`, `global-get`, framing |
| memory section | `:memory t` places section 5 between the function and export sections |
| io print shim | an `io` module using `print-i32` emits section 2 with `env.print_i32`, shifts the export index past the import, calls import index 0, and stays deterministic |
| io primitives | `print-str`, `print-i64`, `print-f64`, and `proc-exit` emit their exact import fields and signatures, declare the imports only when used, export memory only for `print-str`, and stay deterministic |
| pure module without the shim | no section 2, section order `1 3 7 10`, and the exported function keeps index 0 |
| WAT emitter | non-empty `(module ...)` text, identical across runs |
| source entry point | `emit-wasm-source` reads, validates, and emits |
| invalid IR | no bytes for a type mismatch and for a `pure` function calling an `io` import |
| loop and recur | a void `loop` frame, the stores of the loop variables, and a branch to the header |
| memory primitives | `mem-store-i32` and `mem-load-i32` emit section 5 between the function and export sections, encode `i32.store` and `i32.load` with align 2 and offset 0, render `(memory 1)` in the WAT text, and stay deterministic |
| memory widths | every load and store of `*ir-memory-ops*` encodes its exact opcode, alignment exponent (`0`, `2`, or `3`), and offset 0, places section 5 between the function and export sections, and stays deterministic |
| pure module without memory | no section 5 and no `(memory ...)` declaration, so the section order stays `1 3 7 10` |
| view primitives and static data | section 11 Data section with one active segment at byte offset 8, the descriptor bytes of the interned literals, determinism, and the WAT data line |
| arena primitives | `alloc-bytes`, `arena-mark`, and `arena-reset` place sections 5 and 6 between the function and export sections, encode one mutable `i32` global initialized to `8`, append the `$__drg_alloc_bytes` and `$__drg_arena_reset` helpers, render `(global $__drg_heap_ptr (mut i32) (i32.const 8))` in the WAT text, and stay deterministic |
| pure module without the arena | no section 6 and no internal helper, so a pure module and a memory only module keep their bytes unchanged |
| dynamic memory growth of issue #107 | `memory.size` and `memory.grow` are in `*wasm-opcodes*` with their bytes `#x3F` and `#x40`, `mem-pages` and `mem-grow` encode them with memory index `0`, the Memory section declares one page and a ceiling of sixteen, `--max-mem 4` declares a ceiling of four, the internal `$__drg_alloc_bytes` helper carries `memory.size`, `memory.grow`, and the `-1` comparison whose body traps, and the WAT text renders `(memory 1 16)`, `memory.size`, and `memory.grow` |
| module globals of issue #89 | the Global section lists the arena bump pointer at index 0 followed by every module global in declaration order, an immutable `def-const` as `mut=0` and a mutable `def-global` as `mut=1`, the WAT text names each one, and a module without globals keeps its bytes unchanged |
| unsupported type | `DRG-E4001` at stage `backend-wasm`, no bytes emitted |
| encoders | unsigned and signed LEB128 boundary values, names, IEEE-754 bytes |

## 8. Related Documents

- [CORE_IR.md](CORE_IR.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [CLEANROOM.md](CLEANROOM.md)
