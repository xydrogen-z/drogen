# Drogen WebAssembly MVP Backend Emitter v0.1

| Field | Value |
| --- | --- |
| Status | Implemented (v0.1 MVP subset) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #9 (Implement cleanroom WebAssembly MVP backend emitter) |
| Implementation state | Implemented in `src/backend/wasm/wasm-emitter.lisp` and covered by `tests/wasm-backend-tests.lisp`. Only the MVP subset listed below is implemented. |
| Depends on | `docs/CORE_IR.md` (v0.1 draft), `docs/DIAGNOSTICS.md` (v0.1 draft) |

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

The remaining compound types (`ptr`, `array`, `struct`, `enum`, `opt`, `res`, `tuple`) are
refused with `DRG-E4001`.

### 2.2 Instructions

| Core IR form | WebAssembly opcodes emitted |
| --- | --- |
| Integer and bool literals | `i32.const`, `i64.const` |
| Float literals | `f32.const`, `f64.const` |
| Parameter, local, and temporary reads | `local.get` |
| `let` and `const` bindings | value code followed by `local.set` |
| `call` | arguments, then `call` |
| `return` | value code, then `return` |
| `unreachable`, `trap` | `unreachable` |
| `if` with `then` and `else` | `if`, `else`, `end` |
| `block`, `loop` with a label | `block`, `loop`, `end` |
| `loop` with a `(var T init)` header | the initializers, then a void `loop`, the body, and `end` |
| `recur` | the new values, then `local.set` for every loop variable, then `br` |
| `br`, `br-if` | `br`, `br_if` |
| `global-get` | the literal initializer of the global |
| `print-i32`, `call print-i32` | the argument, then `call 0` of the `env.print_i32` import |
| every `mem-store-*` of `*ir-memory-ops*`, bare or through `call` | the address, the value, then the store opcode with the alignment exponent of the table and offset 0 |
| every `mem-load-*` of `*ir-memory-ops*`, bare or through `call` | the address, then the load opcode with the alignment exponent of the table and offset 0 |
| `binop`, `unop`, and bare opcode forms | the matching numeric opcode |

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

- Import declarations written by the module. The only import the emitter ever writes is
  the capability gated `env.print_i32` shim of section 2.4, so a module with
  `(imports ...)` entries is still refused.
- `alloc`, `region-push`, `region-pop`, `load`, `store`, `field-get`, `field-set`, and
  `tag-get`. These need the linear memory model of `docs/CORE_IR.md` section 3.5, which
  the MVP subset does not cover yet.
- Every compound type other than `(slice T)`.
- A value producing `if` whose result type the backend cannot determine, which means an
  `if` that is the value of an untyped binding.

Every refusal is a `DRG-E4001` diagnostic at stage `backend-wasm` carrying the span of the
offending node, an `expected` field, a `found` field, a message, and a repair hint.

### 2.4 Capability gated io shim

`print-i32` is the one built-in of v0.1 Core IR. It takes exactly one `i32` argument,
returns `unit`, and requires the `io` effect on the calling function: the checker reports
`DRG-E3004` for a `pure` caller, `DRG-E3002` for a wrong argument count, and `DRG-E3003`
for an argument that is not an `i32`. Both spellings, `(print-i32 v)` and
`(call print-i32 v)`, lower the same way.

When a validated module uses the shim the emitter writes:

- Type section entry 0 as the signature `(i32) -> ()`.
- Import section 2 with one function import: module `env`, field `print_i32`, function
  kind `#x00`, type index 0.
- Function indices shifted by one, because the import is function index 0 and the defined
  functions of `(fns ...)` start at index 1. The shift applies to the Export section and
  to every `call` instruction.
- WAT text that declares
  `(import "env" "print_i32" (func $print_i32 (param i32)))` and calls `$print_i32`.

When a module does not use the shim, no Import section is written, the first defined
function keeps index 0, and every emitted byte is unchanged, so a pure or alloc module
from before this hook stays byte identical.

A host that instantiates such a module provides the matching import, for example a host
function that writes the `i32` to a port or to standard output. The import is the only
boundary crossing the MVP binary can name, and it exists only when the module declared the
`io` effect and exported the function with `(capability io)`.

### 2.5 Linear memory primitives

Issue #54 added the first two linear memory primitives to the v0.1 built-in surface, and
issue #65 generalized the pair to every scalar width. Every primitive addresses linear
memory with an `i32` byte offset and requires the `alloc` effect on the calling function:
the checker reports `DRG-E3004` for a `pure` caller, `DRG-E3002` for a wrong argument
count, and `DRG-E3003` for an argument of the wrong type. The fourteen primitives are the
single table `*ir-memory-ops*` of `src/checker/ir-checker.lisp`, which this backend reads:

| Core IR form | Result | WebAssembly | Opcode bytes |
| --- | --- | --- | --- |
| `(mem-store-i32 addr value)` | `unit` | address, value, `i32.store` | `#x36 #x02 #x00` |
| `(mem-load-i32 addr)` | `i32` | address, `i32.load` | `#x28 #x02 #x00` |
| `(mem-store-u32 addr value)` | `unit` | address, value, `i32.store` | `#x36 #x02 #x00` |
| `(mem-load-u32 addr)` | `u32` | address, `i32.load` | `#x28 #x02 #x00` |
| `(mem-store-i64 addr value)` | `unit` | address, value, `i64.store` | `#x37 #x03 #x00` |
| `(mem-load-i64 addr)` | `i64` | address, `i64.load` | `#x29 #x03 #x00` |
| `(mem-store-u64 addr value)` | `unit` | address, value, `i64.store` | `#x37 #x03 #x00` |
| `(mem-load-u64 addr)` | `u64` | address, `i64.load` | `#x29 #x03 #x00` |
| `(mem-store-f32 addr value)` | `unit` | address, value, `f32.store` | `#x38 #x02 #x00` |
| `(mem-load-f32 addr)` | `f32` | address, `f32.load` | `#x2A #x02 #x00` |
| `(mem-store-f64 addr value)` | `unit` | address, value, `f64.store` | `#x39 #x03 #x00` |
| `(mem-load-f64 addr)` | `f64` | address, `f64.load` | `#x2B #x03 #x00` |
| `(mem-store-u8 addr value)` | `unit` | address, value, `i32.store8` | `#x3A #x00 #x00` |
| `(mem-load-u8 addr)` | `u32` | address, `i32.load8_u` | `#x2D #x00 #x00` |

The two trailing bytes of each instruction are the alignment exponent of the table, that
is the base two logarithm of the access width (`0` for one byte, `2` for four bytes, `3`
for eight bytes), and the static offset `0`. Every primitive lowers the same way through
the bare form and through `(call mem-load-u64 addr)`. The single byte pair carries `u32`
at the v0.1 surface, because `u8` is not yet a standalone surface scalar type: the store
writes the low eight bits and the load zero extends into `0..255`.

When a validated module uses any of the fourteen primitives the emitter writes section 5
with one memory whose minimum is one page of 64 KiB, and the WAT text declares
`(memory 1)`. A module that never touches linear memory writes no Memory section at all
and declares no memory, so every pure, io, and loop module emitted before issue #54 stays
byte identical.

### 2.6 Deterministic arena primitives

Issue #66 added the deterministic arena bump allocator on top of that page. Per
`docs/ABI.md`, addresses `0..7` are the null sentinel, so the bump pointer starts at
`DRG_HEAP_BASE` `8` and every allocation is eight byte aligned inside the 64 KiB page. All
three primitives require the `alloc` effect on the calling function, so the checker reports
`DRG-E3004` for a `pure` caller, `DRG-E3002` for a wrong argument count, and `DRG-E3003`
for an argument of the wrong type:

| Core IR form | Result | WebAssembly |
| --- | --- | --- |
| `(alloc-bytes size)` | `i32` | the size, then `call $__drg_alloc_bytes` |
| `(arena-mark)` | `i32` | `global.get 0` |
| `(arena-reset mark)` | `unit` | the mark, then `call $__drg_arena_reset` |

The bump pointer is the single mutable `i32` global at index 0, initialized by
`i32.const 8`. `alloc-bytes` and `arena-reset` need scratch space that is not a caller
local, so each is lowered to one internal helper function appended after the user
functions: `$__drg_alloc_bytes (param i32) (result i32)` with one `i32` local for the
aligned mark, and `$__drg_arena_reset (param i32)`. `arena-mark` needs no scratch space
and is a bare `global.get`. The helpers use `global.get` (`#x23`) and `global.set`
(`#x24`), and both trap through `unreachable`: `alloc-bytes` on a negative size, on an
aligned mark above the page, and on a size that does not fit in the page, and
`arena-reset` on a mark below `8` or above the current bump pointer.

A module that calls any arena primitive writes section 5 with the same single page of 64
KiB and section 6 with the one mutable global, so its section order stays Type, Function,
Memory, Global, Export, Code. A module that never calls one writes neither section 6 nor
any helper, so every module emitted before issue #66 stays byte identical and a memory
only module still writes only section 5.

### 2.7 Static data region and view primitives (issue #67)

Every distinct string literal (encoded as UTF-8) and bytes literal is interned once in the
static data region of docs/ABI.md section 5. The region starts at byte offset 8 and holds,
for each literal in first occurrence order, its payload bytes followed by the eight byte
fat pointer descriptor (ptr: u32, len: u32). The bump heap base is align-up(end of the
region, 8), so an arena allocation can never overwrite a literal. A module with literals
writes Data section 11 with one active segment, flags 0, placing the whole blob at byte
offset 8, and the Global section of the bump pointer is initialized to the same heap base.

The literal expression yields the i32 address of its descriptor. The view primitives of
issue #67 load it:

| Core IR form | WebAssembly opcodes emitted |
| --- | --- |
| `(str-len s)`, `(bytes-len b)`, `(slice-len s)` | the address, `i32.const 4`, `i32.add`, `i32.load` align 2 |
| `(bytes-get b i)` | `i`, the length load, `i32.ge_u`, a void `if` with `unreachable`, then the payload offset, `i32.add`, `i32.load8_u` align 0 |
| `(slice-get s i)` | the same unsigned bounds check against the length, then the payload offset plus `i * stride`, then the element `i32.load` of its type |

The unsigned `i32.ge_u` catches both a negative index and an index at or past the length,
and the guarded branch traps through `unreachable` before any address arithmetic reaches
memory.

## 3. Binary Layout

The emitter writes the eight byte header first: the magic bytes `#x00 #x61 #x73 #x6D`
followed by the version `#x01 #x00 #x00 #x00`. Sections follow in ascending id order:

| Section | Id | Emitted when |
| --- | --- | --- |
| Type | 1 | the module declares at least one function, or uses `print-i32` |
| Import | 2 | the module uses the capability gated `print-i32` shim |
| Function | 3 | the module declares at least one function |
| Memory | 5 | the caller passes `:memory t` to `emit-wasm-module`, the module uses any load or store of `*ir-memory-ops*`, uses a view primitive or literal of section 2.7, or calls any arena primitive of section 2.6 |
| Global | 6 | the module calls any arena primitive of section 2.6, which declares the one mutable bump pointer global initialized to the heap base |
| Export | 7 | the module exports at least one function |
| Code | 10 | the module declares at least one function |
| Data | 11 | the module carries at least one string or bytes literal of section 2.7, which writes one active segment at byte offset 8 |

Each section is the id byte, the unsigned LEB128 length of the payload, and the payload.
The Import section is id 2, so it sits between the Type and the Function section.
Function signatures in the Type section are deduplicated in first appearance order, so two
functions with the same parameter and return types share one type entry. The Export
section lists exported functions in the declaration order of the `(exports ...)` member.
Every function body ends with `#x0B`.

## 4. Determinism Guarantee

The emitter is a pure function of the input AST node.

- No hash tables, timestamps, host names, process ids, absolute paths, or file system order
  influence the output. Every collection is a list processed in declaration order.
- Type indices are assigned in first appearance order, and function indices follow the
  `(fns ...)` declaration order. The io import, when it exists, always takes function
  index 0 and the `(i32) -> ()` type index 0, and nothing else shifts.
- Floats are encoded by a portable IEEE-754 encoder that does not print and re-read text.
- Two calls to `emit-wasm-module` on the same module return byte identical vectors, and
  two calls to `emit-wat-module` return identical text. Both properties are covered by
  `tests/wasm-backend-tests.lisp`.

## 5. Limitations of the MVP Subset

- No module written imports and no data segments. The only import the emitter writes is
  the capability gated `env.print_i32` shim of section 2.4.
- Linear memory is reachable only through the two primitives of section 2.5. The typed
  `load`, `store`, `alloc`, and aggregate instructions of `docs/CORE_IR.md` section 3.5
  are still refused.
- No GC, no reference types, no SIMD, no threads, no atomics, no exceptions.
- No `call_indirect`, no tables, no multiple return values.
- Aggregates are refused until the layout and region model of `docs/CORE_IR.md` section 3.5
  is lowered to memory instructions.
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
| unsupported type | `DRG-E4001` at stage `backend-wasm`, no bytes emitted |
| encoders | unsigned and signed LEB128 boundary values, names, IEEE-754 bytes |

## 8. Related Documents

- [CORE_IR.md](CORE_IR.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [CLEANROOM.md](CLEANROOM.md)
