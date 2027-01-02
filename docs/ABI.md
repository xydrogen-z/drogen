# Drogen Deterministic Memory Layout and ABI Specification v0.1

| Field | Value |
| --- | --- |
| Status | Specification and implementation (v0.1) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #68 (Specify deterministic memory layout and ABI) |
| Implementation state | Implemented for every feature of section 0.1; section 0.2 is the exhaustive list of what is still planned. The stack-allocated aggregates of section 5.2 are implemented in both backends, so a pure function can build and pass a small struct or fixed-size array with no `alloc` effect and no arena byte. The scalar carriers, the io hooks `print-i32`, `print-str`, `print-i64`, `print-f64`, and `proc-exit`, the fs and env host shims `fs-read-file`, `fs-write-file`, `env-argc`, `env-get-arg`, and `env-get-var` of [CAPABILITIES.md](CAPABILITIES.md), the 64 KiB linear memory primitives, the deterministic arena, the C99 identifier escaping, the `drg_trap` path, the struct layout of section 4.1 with its `field-get`, `field-set`, and `struct-size` instructions, the fixed-size array layout of section 4.2 with its `array-get`, `array-set`, `array-size`, and `array-len` instructions, and the tagged union layout of section 4.3 with its `enum-set`, `enum-is`, `enum-payload`, `enum-size`, `enum-tag`, and exhaustive `match` instructions, and the fat pointer view layout of section 5 with its static data region and the `str-len`, `bytes-len`, `bytes-get`, `slice-len`, and `slice-get` primitives of issue #67 exist today. Multi-module linking is done at compile time by flattening the import graph into one Core IR module with `<module>__<name>` mangled names (`src/modules/loader.lisp`, issue #69), so no cross-module Wasm import exists. Aggregate **values** as function operands and aggregate passing (section 6.5) remain planned. |
| Depends on | `docs/CORE_IR.md`, `docs/BACKEND_WASM.md`, `docs/BACKEND_NATIVE.md` |

This document is the normative application binary interface of Drogen. It fixes how every
Core IR type is represented in linear memory and in a machine word, how a value crosses a
function boundary, how a name is spelled in emitted code, and how a trap is reported. The
layout algorithm of `docs/CORE_IR.md` section 3.3 is the single source of truth for
aggregate offsets; this document states the byte level consequences that both backends MUST
agree on.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 0. Implemented Behavior and Planned Target ABI

The distinction below is exhaustive. A construct is either implemented in the v0.1 subset
of both backends and covered by the test suite, or it is planned and refused.

### 0.1 Implemented v0.1 behavior

| Feature | WebAssembly backend | C99 backend | Reference |
| --- | --- | --- | --- |
| Scalar carriers of section 2 | Implemented (v0.1) | Implemented (v0.1) | `docs/BACKEND_WASM.md` section 2.1, `docs/BACKEND_NATIVE.md` section 0 |
| io hooks of section 7.1 | Implemented (v0.1) | Implemented (v0.1) | `docs/BACKEND_WASM.md` section 2.4, `docs/BACKEND_NATIVE.md` section 0 |
| fs and env host shims of section 7.1 (issue #75) | Implemented (v0.1) | Implemented (v0.1) | section 7.1, [CAPABILITIES.md](CAPABILITIES.md) |
| 64 KiB page, `mem-load-i32`, `mem-store-i32` | Implemented (v0.1) | Implemented (v0.1) | `docs/BACKEND_WASM.md` section 2.5, `include/drogen_rt.h` |
| `mem-pages` and `mem-grow` page growth | Implemented | Implemented | section 3.1, `docs/BACKEND_WASM.md`, `include/drogen_rt.h` |
| C99 identifier escaping of section 6.1 | Not applicable, Wasm names are exported verbatim | Implemented (v0.1) | `docs/BACKEND_NATIVE.md` section 0 |
| Trap reporting of section 6.6 | Implemented (v0.1) | Implemented (v0.1) | `docs/BACKEND_WASM.md` section 2.2, `include/drogen_rt.h` |
| `unit` return convention | Implemented (v0.1) | Implemented (v0.1) | section 6.4 |
| Struct layout of section 4.1 with `field-get`, `field-set`, and `struct-size` (issue #61) | Implemented (v0.1) | Implemented (v0.1) | section 4.1, `docs/CORE_IR.md` section 4.5.1 |
| Fixed-size array layout of section 4.2 with `array-get`, `array-set`, `array-size`, and `array-len` (issue #62) | Implemented (v0.1) | Implemented (v0.1) | section 4.2, `docs/CORE_IR.md` section 4.5.2 |
| Tagged union layout of section 4.3 with `enum-set`, `enum-is`, `enum-payload`, `enum-size`, `enum-tag`, and the exhaustive `match` (issue #63) | Implemented (v0.1) | Implemented (v0.1) | section 4.3, `docs/CORE_IR.md` section 4.5.3 |
| Fat pointer views `str`, `bytes`, `slice<T>` of section 5 with the static data region and the `str-len`, `bytes-len`, `bytes-get`, `slice-len`, and `slice-get` primitives (issue #67) | Implemented (v0.1) | Implemented (v0.1) | section 5, `docs/BACKEND_WASM.md` |
| Stack-allocated structs and fixed-size arrays of section 5.2 with the `stack-alloc`, `stack-field-get`, `stack-field-set`, `stack-array-get`, `stack-array-set`, and `stack-copy` instructions (issue #170) | Implemented | Implemented | section 5.2, `docs/CORE_IR.md` section 4.5.5 |

### 0.2 Planned target ABI

| Feature | State | Refusal today |
| --- | --- | --- |
| Aggregate values as operands, and `tuple`, `opt`, `res` (a fixed-size array, a struct, and an enum of scalar payloads are addressed only through the instructions of section 0.1) | Planned (sections 4, 5, and 5.3) | `DRG-E4001` |
| Fat pointer passing and aggregate passing rules beyond the two conventions of section 6.5 | Planned (section 6.5) | `DRG-E4001` |
| Multi-module imports are resolved at compile time, not through a Wasm import (section 6.3) | Implemented (issue #69) | n/a |
| Arena and region allocation beyond the implemented bump arena, and the `region-push` and `region-pop` instructions | Planned (sections 3.3 and 4) | `DRG-E4001` |
| Capability namespaces beyond `io`, `fs`, and `env` | Planned (section 7.2) | `DRG-E4001` |
| `i8` and `u8` byte lanes | Planned (section 2) | `DRG-E4001` |
| Typed pointers `(ptr T)` and `(mut-ptr T)`, and the `addr-of`, `ptr-read`, and `ptr-write` primitives (issue #169) | Implemented (section 5.1, MVP) | `DRG-E4001` for raw pointer arithmetic of issue #172 |

### 0.3 Normative rule

A construct listed in section 0.2 MUST NOT be described as implemented anywhere in this
repository until a lowering pass exists and is covered by tests. Both backends refuse every
planned type with `DRG-E4001` at stage `backend-wasm` or `backend-native` until the
corresponding issue lands. Where the two backends disagree about a layout, a calling
convention detail, or a trap, the backend that disagrees with this document is defective.

## 1. Design Invariants

1. **Little-endian byte order on linear memory.** Every multi-byte scalar, every aggregate
   field, and every fat pointer field is stored least significant byte first. WebAssembly
   load and store instructions are little-endian by definition. The emitted C99 never
   depends on host endianness: it transfers bytes through `memcpy` and reads them back on
   the same host, so the byte range it produces is the one described here.
2. **Deterministic padding, always zero.** Padding exists only where the layout algorithm
   of section 4 places it. A value written into linear memory MUST leave every padding byte
   of its own layout as zero, so two equal values produce identical byte ranges and a byte
   comparison of two values of the same type is a valid equality test.
3. **Explicit alignment.** Every type has exactly one natural alignment, computed from the
   type alone. Every access states its alignment, which MUST be a power of two no greater
   than the natural alignment of the accessed type. Alignment is never chosen by a host
   compiler, never inferred from a host pointer value, and never a packing attribute.
4. **No implicit coercions.** A value crosses a type boundary only through an instruction
   the Core IR names. No widening, narrowing, sign change, or aggregate reinterpretation
   happens because a carrier happened to fit. Signed and unsigned integers share a carrier
   but never share an opcode.
5. **No reliance on host struct packing.** The emitter MUST NOT depend on the layout of any
   aggregate type declared by a C compiler. Every aggregate is an explicit byte range in
   linear memory, addressed by the offsets this document fixes, and the generated C file
   declares no aggregate type of its own.
6. **No reliance on host undefined behaviour.** Signed wrapping arithmetic goes through the
   unsigned carriers of `include/drogen_rt.h`, division is guarded, unaligned access goes
   through `memcpy`, and no generated line depends on strict aliasing, character signedness,
   bit-field order, or `long double`.

## 2. Scalar Types

| Core IR type | Size (bytes) | Natural alignment | Wasm carrier | Wasm value byte | C99 carrier | Canonical values | State |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `unit` | 0 | 1 | none | empty block result | `void` | no value | Implemented (v0.1) |
| `bool` | 4 | 4 | `i32` | `#x7F` | `int32_t` | `0` or `1` only | Implemented (v0.1) |
| `i8` | 1 | 1 | `i32`, sign extended at access | `#x7F` | `int8_t` | two's complement byte | Planned (no scalar type) |
| `u8` | 1 | 1 | `i32`, zero extended at access | `#x7F` | `uint8_t` | unsigned byte | Planned (no scalar type; `mem-load-u8` and `mem-store-u8` exist) |
| `i32` | 4 | 4 | `i32` | `#x7F` | `int32_t` | `0` | Implemented (v0.1) |
| `u32` | 4 | 4 | `i32` | `#x7F` | `uint32_t` | `0` | Implemented (v0.1) |
| `i64` | 8 | 8 | `i64` | `#x7E` | `int64_t` | `0` | Implemented (v0.1) |
| `u64` | 8 | 8 | `i64` | `#x7E` | `uint64_t` | `0` | Implemented (v0.1) |
| `f32` | 4 | 4 | `f32` | `#x7D` | `float` | `+0.0` | Implemented (v0.1) |
| `f64` | 8 | 8 | `f64` | `#x7C` | `double` | `+0.0` | Implemented (v0.1) |

Rules:

- `unit` has zero width. It is never stored in linear memory, it carries no argument, and it
  has no return carrier (section 6.4).
- `bool` is materialized as `0` or `1` only. Every comparison and every `bool.not` produces
  exactly one of those two values. A byte range that is read as a `bool` and holds anything
  other than `0` or `1` is invalid; the planned checker treats it as a trap.
- `i8` and `u8` are planned byte lanes. In WebAssembly they are carried as `i32` with sign
  or zero extension applied at the access boundary, and in C99 as `int8_t` and `uint8_t`.
  Until they land, both backends refuse them. The single byte linear memory primitives
  `mem-load-u8` and `mem-store-u8` of issue #65 are implemented and carry their value as
  `u32`: a byte store keeps the low eight bits and a byte load zero extends them.
- Signed integers wrap in two's complement, matching the WebAssembly integer semantics. The
  C99 backend reaches that behaviour through the `drg_i32_*` and `drg_i64_*` helpers of
  `include/drogen_rt.h`, which compute on the matching unsigned carrier and convert the bit
  pattern back. Signedness lives in the opcode, never in the carrier.
- Division and remainder by zero, and the most negative value divided by minus one, are
  traps on both backends (section 6.6).
- `f32` and `f64` are IEEE 754 binary32 and binary64. The generated C99 MUST NOT enable
  fast-math and MUST NOT use `long double`; a float literal that cannot be decoded on the
  host is encoded as the matching infinity, deterministically.

### 2.1 IEEE-754 Floating-Point Edge Policy

`f32` and `f64` are IEEE 754 binary32 and binary64. Both backends MUST use
round-to-nearest-even arithmetic, MUST NOT enable fast-math, and MUST NOT use `long
double`. The normative language rules are those of `docs/SPEC.md` section 4.5.2; the ABI
consequences are:

- Carriers and bytes: the Wasm carrier of `f32` and `f64` is the IEEE-754 bit pattern of
  the value, and the C99 carrier is `float` or `double` with the same IEEE-754 layout on
  the host. Both backends agree on the sign bit, including `-0.0` (`#x80000000` for `f32`,
  `#x8000000000000000` for `f64`) and on the two infinities.
- NaN: a comparison with a NaN operand is unordered, so `eq`, `lt`, `le`, `gt`, and `ge`
  produce `0`, `ne` produces `1`, and the `bool` carrier stays within `0` and `1`
  (section 2). The canonical quiet NaN is the cross-backend target for NaN results, and no
  comparison or bool conversion observes payload bits.
- Signed zero: `neg` flips the sign bit, `abs` clears it so `abs(-0.0)` is `+0.0`, and
  `+0.0 == -0.0` is true. Ordered comparisons never distinguish the zeros.
- Infinities: `add`, `sub`, `mul`, and `div` follow IEEE-754 infinity rules, so `Inf - Inf`
  is NaN and `1.0 / 0.0` is `Inf`, and `Inf` compares greater than every finite value.
- Trapping float to integer truncation: `f64.to-i32-trunc-s` and the other truncating
  conversions trap on NaN or on an out-of-range value (issue #86) through the trap path of
  section 6.6, and they carry the `panic` effect.
- Planned follow-up opcodes: `sqrt`, `floor`, `ceil`, `trunc`, and `copysign` have no
  Core IR opcode, no Wasm mnemonic, and no C99 helper in v0.1. They are planned and a
  program MUST NOT assume they exist until they are specified and covered by tests.

## 3. Linear Memory Layout

### 3.1 The page sequence

Linear memory is a contiguous byte array of 64 KiB pages, the page size of the WebAssembly
specification. `include/drogen_rt.h` declares `DRG_PAGE_SIZE 65536u` and the buffer
`drg_mem`, and the WebAssembly emitter writes a Memory section with a minimum of one page,
which is the same 65536 bytes. `DRG_MEM_SIZE` keeps its original meaning of one page, so
every unit and every harness written against the single page of issue #54 keeps compiling.
A module that never touches linear memory declares no memory at all, so a pure module
stays byte identical to its earlier emission.

Issue #107 makes the page count dynamic. Two primitives, both with the `alloc` effect, act
on it:

| Core IR | Signature | Meaning |
| --- | --- | --- |
| `(mem-pages)` | `() -> i32 ! (alloc)` | the page count of the linear memory in 64 KiB units |
| `(mem-grow delta)` | `(delta i32) -> i32 ! (alloc)` | grow by `delta` pages, return the previous page count, or `-1i32` when the request would pass the maximum |

A growth that succeeds exposes new pages that are zero filled, and a growth that fails
changes nothing. The maximum is a deterministic ceiling of sixteen pages, one MiB: it is
the maximum the WebAssembly Memory section declares and the `DRG_MEM_MAX_PAGES` default of
`include/drogen_rt.h`, and `drogen build --max-mem <pages>` sets both. The `alloc-bytes`
primitive of the arena grows the memory by itself for exactly the pages an allocation
needs, so an allocation crosses the 64 KiB boundary without losing a byte and traps only
when the growth would pass the ceiling.

### 3.2 Reserved address 0 guard

Byte offset `0` is the null sentinel. It MUST NOT be the base address of any object, and a
pointer value of `0` means "no object" rather than "the first object".

The guard is a convention in v0.1, not an enforced check: the two implemented primitives
bounds check the four bytes against the page and therefore accept address `0` today.
Reserving bytes `0..7` is part of the planned region map below.

### 3.3 Region map

| Range | Region | Contents |
| --- | --- | --- |
| `0x0000` - `0x0003` | null guard | reserved, never allocated and never the target of a legal access |
| `0x0004` - `0x0007` | alignment pad | keeps the first allocatable address 8-byte aligned |
| `0x0008` - heap base - 1 | static data | the interned payload bytes and eight byte fat pointer descriptors of every string and bytes literal (issue #67) |
| heap base - `0xFFFF` | bump arena | the shared bump pointer of `alloc-bytes`, `arena-mark`, and `arena-reset` |

The static data region starts at byte 8 and holds one copy of every distinct literal in first
occurrence order, each payload followed by its fat pointer descriptor. The bump heap base is
`align-up(end of static data, 8)`, so the arena can never overwrite a literal. A module without
literals keeps the heap base at `8`, and a module that never calls an arena primitive keeps no
mutable global at all. The planned module level `(region name (size N) (align A))` arenas and
the `region-push` and `region-pop` instructions are not implemented yet.

The bump region rule is the one of `docs/CORE_IR.md` section 3.5: an `alloc` returns the
current bump position of its region aligned up to the alignment of the allocated type and
advances the position by `align-up(size-of(T), align-of(T))`. Allocation order is
instruction order, so the offsets are deterministic. `drg_arena_alloc` in
`include/drogen_rt.h` is the implemented bump primitive, alignment 8, trapping with
`arena: out of memory` when a request does not fit.

Scalars and views live as stack locals of the function and are zero-initialized unless a
`let` overwrites them. They are not part of the linear memory map; a view that escapes into
memory borrows a region, never the stack.

### 3.4 Out of bounds rule

An access is out of bounds when the bytes it needs do not lie wholly inside the page.

| Backend | Behaviour |
| --- | --- |
| WebAssembly | the load or store instruction traps, and the host receives `RuntimeError: memory access out of bounds`. Addresses are unsigned, so a negative `i32` is a large offset and also traps. |
| C99 | the helper compares `addr < 0` and `(size_t)addr + 4 > DRG_MEM_SIZE` and calls `drg_trap("mem-load-i32 OOB")` or `drg_trap("mem-store-i32 OOB")`, which writes one line to standard error and calls `abort()`. |

The C99 path never reads or writes the byte outside the page, so an out of bounds access is
always a deterministic trap and never undefined behaviour. Aggregates and arrays add one
more check of their own: the bound `0 <= idx < N` of the declared type, trapping when it
does not hold.

### 3.5 Access alignment

`mem-store-i32` and `mem-load-i32` emit `i32.store` and `i32.load` with alignment exponent
`2`, that is four bytes, and static offset `0`. In C99 the transfer goes through `memcpy`
in both directions, so the emitted unit never performs an unaligned access and never
violates strict aliasing, and an unaligned address is accepted rather than trapping. The
planned typed `load` and `store` instructions carry their alignment explicitly and MUST NOT
exceed the natural alignment of the accessed type; a violation is `DRG-E4002`.

## 4. Aggregate Layouts (Implemented)

Every aggregate of this section is a byte range inside linear memory. The algorithm is the
one of `docs/CORE_IR.md` section 3.3 and is restated here in the terms the backends need.
All aggregates round sizes and offsets with `align-up(n, a) = (n + a - 1) / a * a`, and the
alignment cap of a field is `MAX_ALIGN = 8`.

### 4.1 `struct`

Fields are laid out in declaration order. The compiler MUST NOT reorder, pack, or overlap
fields, and there is no packing attribute.

1. Start with `offset = 0` and `align = 1`.
2. For each field with type `T`: let `a = min(align-of(T), MAX_ALIGN)`, set
   `offset = align-up(offset, a)`, record that offset for the field, then set
   `offset = offset + size-of(T)` and `align = max(align, a)`.
3. The struct alignment is `align` and its total size is `align-up(offset, align)`, so the
   trailing padding is part of the type.

Worked example, `(struct (a i8) (b i32) (c f64) (d bool))`:

| Field | Type | Field alignment | Size | Offset | Padding before |
| --- | --- | --- | --- | --- | --- |
| `a` | `i8` | 1 | 1 | 0 | 0 |
| `b` | `i32` | 4 | 4 | 4 | 3 bytes at 1..3 |
| `c` | `f64` | 8 | 8 | 8 | 0 |
| `d` | `bool` | 4 | 4 | 16 | 0 |

The struct alignment is `max(1, 4, 8, 4) = 8`, the last field ends at byte `20`, the total
size is `align-up(20, 8) = 24`, and the trailing padding is the 4 bytes at offsets
`20..23`. Every one of the 10 padding bytes in the example MUST be zero when a value of this
type is written into memory.

A `tuple` is a `struct` with unnamed positional fields in the same order, so the same rules
apply. The worked layout of `docs/CORE_IR.md` section 3.3, `point` with two `i32` fields at
offsets `0` and `4`, size 8 and alignment 4, is reproduced exactly.

### 4.2 `array` `[T; N]`

An array is `N` contiguous elements of type `T` with stride
`stride = align-up(size-of(T), align-of(T))` and total size `N * stride`, alignment
`align-of(T)`. Because `size-of(T)` is itself aligned up to `align-of(T)` by the rules of
this section, the stride of a well formed type equals its size; the stride is stated
separately so that a backend cannot mistakenly use a packed size.

Element `i` is at byte offset `i * stride` from the array base. Every access checks
`0 <= i < N` and traps when it does not hold, before any address arithmetic reaches
memory. Examples: `(array i32 4)` has stride 4, size 16, alignment 4; `(array bool 3)` has
stride 4, size 12, alignment 4.

This layout is implemented for scalar element types by issue #62 (section 0.1). The two
backends agree on the bound check: WebAssembly compares the unsigned index against `N`
with `i32.ge_u`, so one instruction catches both a negative index and an index past the
end, and traps through `unreachable`; C99 reaches `drg_array_addr` in
`include/drogen_rt.h`, which traps through `drg_trap` when `idx < 0` or
`(uint32_t)idx >= len`. The transfer itself then reaches the matching `mem-load-<T>` or
`mem-store-<T>` opcode or helper, so the element bytes of section 2 are unchanged.

### 4.3 `enum` (tagged union)

An enum with variants carrying at most one payload is:

1. Byte offset `0`: an `i32` discriminant tag, little-endian, equal to the zero-based variant
   index in declaration order, so the first declared variant has tag `0`.
2. Byte offset `align-up(4, max_align)`, where `max_align` is the maximum alignment over all
   variant payload types and never less than 4: the payload area, sized like a struct of the
   payload types, that is `max` over the payload sizes rounded up to `max_align`.
3. Total size `align-up(payload_offset + payload_size, max_align)`, and the enum alignment is
   `max_align`.

Worked example, `(enum (small i32) (big f64) (none))`:

| Variant | Tag | Payload type | Payload size | Payload alignment |
| --- | --- | --- | --- | --- |
| `small` | 0 | `i32` | 4 | 4 |
| `big` | 1 | `f64` | 8 | 8 |
| `none` | 2 | none | 0 | 1 |

The tag occupies offsets `0..3`, `max_align` is 8, so the payload area starts at offset 8,
is 8 bytes long, and the total size is 16 with alignment 8. The four bytes at offsets `4..7`
are padding and MUST be zero. The `shape` example of `docs/CORE_IR.md` section 3.3, an enum
of two `i32` payloads and one empty variant, has tag `0`, payload offset 4, size 8 and
alignment 4, which the rule above reproduces.

Writing a variant writes the tag, the payload, and zeros for the remaining payload and
padding bytes of the enum, so the whole byte range of the value is deterministic. Reading a
variant whose tag is outside the declared range is a trap.

### 4.4 `opt<T>` and `res<T, E>`

Both are tagged unions laid out by the rule of section 4.3 exactly, with no special case:

| Type | Tag `0` | Tag `1` | Payload alignment | Size example |
| --- | --- | --- | --- | --- |
| `(opt T)` | `none`, no payload | `some`, payload of type `T` | `max(4, align-of(T))` | `(opt i32)` is 8 bytes, alignment 4; `(opt i64)` is 16 bytes, alignment 8 |
| `(res T E)` | `err`, payload of type `E` | `ok`, payload of type `T` | `max(4, align-of(T), align-of(E))` | `(res i32 i32)` is 8 bytes, alignment 4; `(res i32 i64)` is 16 bytes, alignment 8 |

The failing variant of either type is tag `0` and the carrying variant is tag `1`, so the
early return an explicit `(try ...)` of `docs/CORE_IR.md` section 4.5.4 emits is always one
comparison against the constant `0`. A `none` or an `err` whose payload is not the widest
payload of the union leaves the unused payload bytes zero, by the same rule as section 4.3.

The four constructors of issue #64 allocate one value out of the bump arena and write the
tag at offset `0` and, when the variant carries one, the payload at the payload offset: the
Wasm backend calls its internal `alloc-bytes` helper and then one `i32.store` per field, and
the C99 backend calls `drg_tagged_make_<T>` of `include/drogen_rt.h`, which reaches the same
`drg_arena_alloc_bytes` helper and the same `drg_mem_store_*` helpers. No new opcode and no
new runtime behaviour exists beyond them.

## 5. Fat Pointers: `str`, `bytes`, `slice<T>` (Implemented)

The three view types share one canonical carrier, the fat pointer, a pair of 32-bit words.
Its layout is the view layout of `docs/CORE_IR.md` section 3.2 and is now fixed byte by
byte:

| Offset | Field | Type | Meaning |
| --- | --- | --- | --- |
| 0 | `ptr` | `u32` | byte offset of the first element in linear memory |
| 4 | `len` | `u32` | byte count for `str` and `bytes`, element count for `slice<T>` |

Size 8, natural alignment 4, little-endian words. Invariants:

- `str` MUST point to a valid UTF-8 byte sequence of exactly `len` bytes. A producer that
  cannot guarantee UTF-8 MUST trap; a consumer MAY assume it. No terminator is implied and
  no access extends past `len` bytes, so a trailing zero byte is data and not a terminator.
- `bytes` is an uninterpreted immutable byte sequence, and `slice<T>` is an immutable
  sequence of elements of the laid out type `T`. A `slice<T>` length is an element count,
  so its byte extent is `len * stride` by the stride rule of section 4.2.
- A view is immutable by default. Writing through a view is not expressible in v0.1 Core
  IR, and a mutable buffer type is out of scope.
- When `len` is `0`, `ptr` MAY be the null sentinel `0`. When `len` is greater than `0`,
  `ptr` MUST be non-zero and the byte range `[ptr, ptr + extent)` MUST lie inside the region
  that owns the data. Both conditions are checked at the access and trap when violated.
- A view borrows memory and carries no lifetime in v0.1, so a view MUST NOT outlive the
  region it points into (`docs/CORE_IR.md` section 3.5).

Passing rules:

| Boundary | Rule |
| --- | --- |
| WebAssembly | the eight byte fat pointer lives in the static data region (for a literal) or in the bump arena (for a value a program builds with `alloc-bytes` and `mem-store-i32`), and a view value is the `i32` byte offset of that descriptor. Because the v0.1 carrier is one `i32`, a view is passed and returned like any other `i32` pointer, and multi-value returns are not needed. `str-len`, `bytes-len`, and `slice-len` load the `len` word at offset 4, and `bytes-get` and `slice-get` load the `ptr` word at offset 0 and bounds check the index against `len`. |
| C99 | a view value is the `int32_t` byte offset of the same descriptor. The helpers `drg_fat_len`, `drg_bytes_get`, and `drg_slice_addr` of `include/drogen_rt.h` read the two words through `drg_mem_load_*` and trap through `drg_trap` on an out of range index, so the addresses and bytes agree with the WebAssembly backend. The `typedef struct { uint32_t ptr; uint32_t len; } drg_fat_ptr;` layout is exactly the table above and is only ever transferred with `memcpy`. |

### 5.1 Typed Pointers: `(ptr T)` and `(mut-ptr T)` (#169)

**Implemented (issue #169, MVP).** The type rules of docs/SPEC.md section 3.4, the three
primitives `addr-of`, `ptr-read`, and `ptr-write`, and the alignment and nullability rules
below are checked, lowered, and emitted by both backends. The raw pointer arithmetic that
moves such a pointer by whole elements is still planned (issue #172) and stays `DRG-E4001`.
This section is the normative target the implementation satisfies.

Representation:

| Backend | Carrier | Meaning |
| --- | --- | --- |
| WebAssembly (MVP) | `i32` | byte offset into linear memory of a value of type `T` |
| C99 runtime | `i32` | byte offset into linear memory, or the validated typed pointer mapping the C99 runtime uses for the same address |

The carrier is one 32-bit word on both backends, so a typed pointer crosses a function
boundary exactly like an `i32` scalar of section 2 and never as an aggregate. The carrier
itself has size 4 and alignment 4. `(mut-ptr T)` has the same representation as `(ptr T)`;
mutability is a static property only and has no runtime tag or layout difference.

Alignment invariants:

- A pointer to `T` MUST hold an address aligned to the natural alignment of `T`, which is the
  `align-of(T)` fixed by the layout algorithm of section 3.3 and 4, capped at `MAX_ALIGN = 8`.
  For scalars that is `4` for `bool`, `i32`, `u32`, `f32`, and pointer carriers, `8` for
  `i64`, `u64`, and `f64`, and `1` for the planned `i8` and `u8` byte lanes of section 2. For
  aggregates it is the `struct` alignment of section 4.1 or the alignment fixed for the
  corresponding type in section 4, and for `str`, `bytes`, and `slice<T>` it is the alignment
  of the element or descriptor type they address.
- Both backends MUST trap deterministically when a `ptr-read` or `ptr-write` address is not
  aligned to `align-of(T)`, before any byte of the access is performed. WebAssembly traps
  through `unreachable` or the aligned load/store fault reported as a trap; C99 calls
  `drg_trap` before the transfer. The trap is the same on both backends for the same address.
- Both backends MUST trap deterministically when the byte extent `[addr, addr + size-of(T))`
  does not lie wholly inside the linear memory page range, following the out-of-bounds rule
  of section 3.4. The check precedes the access, and the width of the access is the
  `size-of(T)` fixed by section 3 and 4.

Null invariant and nullable representation:

- A value of `(ptr T)` or `(mut-ptr T)` MUST be non-null: its carrier MUST NOT be the null
  sentinel `0` and MUST NOT address the reserved guard bytes of section 3.2. A non-null
  pointer whose address is misaligned or out of bounds is a trap at the access, never a
  silently accepted value.
- `(opt (ptr T))` and `(opt (mut-ptr T))` use the existing `opt` ABI rules of section 4.4
  with no special case: tag `0` is `none` and carries no pointer, tag `1` is `some` and
  carries the non-null pointer in the payload slot. The payload is the 4-byte, 4-aligned
  pointer carrier; the tag occupies bytes `0..3` and the payload begins at byte `4`, giving
  size 8 and alignment 4, identical to `(opt i32)` in section 4.4. Zero-initialized storage
  reads as `none`, and the null sentinel never appears as a valid payload.

Storage rule of the MVP:

- `(addr-of place)` promotes the place it names into one eight byte aligned slot of the bump
  arena and stores the value of the place at offset 0 of that slot, so the pointer it yields
  addresses the slot. The slot is eight byte aligned and never zero, because the `alloc-bytes`
  primitive of section 3.3 always returns an eight byte aligned non-zero address, so the
  alignment and non-null invariants above hold without a separate check. The arena never
  frees, so the slot outlives the form that created it. Because the promotion allocates,
  `(addr-of place)` carries the `alloc` effect on its caller.

## 5.2 Stack-Allocated Aggregates: Structs and Fixed-Size Arrays (Implemented, #170)

**Implemented in both backends.** Six Core IR instructions of
[CORE_IR.md](CORE_IR.md) section 4.5.5 address a struct of section 4.1 or a fixed-size
array of section 4.2 through the shadow stack frame of the enclosing function:

| Core IR | Signature | Meaning |
| --- | --- | --- |
| `(stack-alloc Type)` | `() -> i32` | reserves one zero-filled frame slot of `Type` and yields its address |
| `(stack-field-get ptr Type field)` | `(i32) -> field-type` | reads one field at the offset of section 4.1 |
| `(stack-field-set ptr Type field value)` | `(i32) -> unit` | writes one field at the offset of section 4.1 |
| `(stack-array-get ptr Type idx)` | `(i32 i32) -> element-type` | bounds-checked read, trapping when `idx < 0` or `idx >= N` |
| `(stack-array-set ptr Type idx value)` | `(i32 i32) -> unit` | bounds-checked write, trapping the same way |
| `(stack-copy dst src Type)` | `(i32 i32) -> unit` | copies the whole value of `Type` from `src` to `dst` |

None of the six carries an effect, so the `alloc` effect is not needed anywhere: a
function that only builds, reads, writes, copies, and passes stack aggregates stays
`pure`. The layout of the aggregate itself is unchanged, so a stack aggregate and an arena
aggregate of the same type have the same size, the same alignment, and the same field
offsets.

The shadow stack:

- The shadow stack is the region at the top of the first 64 KiB page and it grows down.
  The byte address `DRG_STACK_TOP` of 65536 is the initial value of the stack pointer of the
  module; the frame pointer is eight byte aligned after every reservation, and every frame
  byte lies inside the page the Memory section of section 3.1 declares.
- A function frame holds every `(stack-alloc Type)` site of its body, in source order, each
  one aligned up to the natural alignment of its type, and its size is the total rounded up
  to eight. The frame address of a site is the frame base plus that fixed offset, so the
  offsets of one function are a pure function of its body text.
- The frame is reserved once on entry and released on every exit, so a return always leaves
  the stack pointer where the caller left it. A trap ends the whole computation of section
  6.6 and therefore needs no release.
- The shadow stack shares the first page with the arena of section 3.3: the arena grows up
  from the heap base and the stack grows down from the top of the page. A module that uses
  both MUST keep the sum of its arena use and its deepest frame inside the page; the region
  map of section 3.3 is where the separated regions of a later version are planned.

Value semantics:

- A `stack-copy` transfers the layout of the type, one transfer per struct field or per
  array element, so a copied value keeps the padding of its source. Padding is always zero
  by invariant 2, so two equal values have identical byte ranges.
- Passing an aggregate by value is passing the `i32` address of a frame slot that holds the
  value, exactly like section 6.5. A caller that wants the callee to own its own copy
  reserves a second slot and fills it with `stack-copy` first.
- Returning an aggregate by value uses the sret rule of section 6.5: the caller reserves the
  destination slot, passes its address as the leading `i32` parameter, and the callee writes
  the value into it with `stack-copy`. The call returns `unit` and the caller reads its own
  slot. No aggregate is ever returned in a register, so there is no single-scalar packing
  case to document.
- A frame address MUST NOT escape the call that created it. The v0.1 subset does not check
  the rule statically, so a program that stores a frame address where a later call can read
  it is invalid.

| | WebAssembly backend | C99 backend |
| --- | --- | --- |
| Frame storage | a mutable `i32` global holding the stack pointer, initialized to `DRG_STACK_TOP`; the prologue subtracts the frame size and rounds down to eight, the epilogue adds it back | the `drg_stack_pointer` of `include/drogen_rt.h`, reserved with `drg_stack_enter`, released with `drg_stack_leave`, and addressed with `drg_stack_addr` |
| Field and element transfer | the same `*ir-memory-ops*` load and store opcodes the arena instructions use, at the same offsets | the same `drg_mem_load_<suffix>` and `drg_mem_store_<suffix>` helpers the arena instructions use, at the same offsets |
| Value copy | one load and one store per field or element, in index order | one load and one store per field or element, in index order |
| Host aggregate types | none | none: invariant 5 holds, so the generated unit declares no C struct and no C array type |

The two backends therefore agree on every byte of a shadow stack frame, and neither of them
reaches an arena helper for a stack aggregate. The C99 emission is strict C99 under
`-std=c99 -Wall -Wextra -Werror`, and no aliasing or undefined-behaviour assumption is made
anywhere in it.

## 5.3 Planned Aggregate Operands

Aggregate **values** as operands, and the `tuple`, `opt`, and `res` types as operands,
remain planned: a fixed-size array, a struct, and an enum of scalar payloads are addressed
only through the instructions of section 0.1 and, for the shadow stack, of section 5.2.
Aggregate passing rules beyond the two conventions of section 6.5 are planned as well.

## 6. Function Calling Convention and Name Mangling

### 6.1 C99 identifier escaping (implemented)

A Core IR name is mapped to a C identifier by a fixed table. The mapping is a pure function
of the bytes of the name, so two compilations of the same module produce the same symbol.

| Source character | Emitted characters |
| --- | --- |
| `a`-`z`, `A`-`Z` | the character in lower case |
| `0`-`9` | the digit |
| any other character (hyphen, dot, slash, percent, question mark, exclamation mark, and every other non alphanumeric byte) | `_x` followed by the four hexadecimal digits of the character code point |

Every identifier is prefixed by its declaration kind, so no escaped name can spell a C
keyword or collide with a runtime helper:

| Declaration | Prefix | Example |
| --- | --- | --- |
| Function | `drg_fn_` | `hi!` becomes `drg_fn_hi_x0021` |
| Parameter | `drg_v_` | `x!` becomes `drg_v_x_x0021` |
| Local and loop variable | `drg_v_` | a loop variable `var1` becomes `drg_v_var1` |
| Global constant | `drg_v_` | `Limit` becomes `drg_v_limit` |
| Per-`recur` temporary | `_drg_next_` plus the argument index | `_drg_next_0`, block scoped to the `recur` site |

### 6.2 C99 runtime helpers (`include/drogen_rt.h`)

Every helper is `static inline` and carries `DRG_MAYBE_UNUSED`, so several generated units
can be compiled in one link step without duplicate symbols and `-Wall -Wextra -Werror`
never fails on an unused helper.

| Helper | Signature | Purpose |
| --- | --- | --- |
| `drg_trap` | `void drg_trap(const char *msg)` | write one line to standard error, then `abort()` |
| `drg_mem_store_i32` | `void drg_mem_store_i32(int32_t addr, int32_t val)` | bounds checked 4-byte store through `memcpy` |
| `drg_mem_load_i32` | `int32_t drg_mem_load_i32(int32_t addr)` | bounds checked 4-byte load through `memcpy` |
| `drg_io_print_i32` | `void drg_io_print_i32(int32_t v)` | the `io` hook of section 7.1 |
| `drg_i32_add`, `drg_i32_sub`, `drg_i32_mul` | `int32_t(int32_t, int32_t)` | wrapping two's complement arithmetic |
| `drg_i32_div_s`, `drg_i32_div_u` | `int32_t(int32_t, int32_t)` | guarded division through the unsigned carrier |
| `drg_i64_add`, `drg_i64_sub`, `drg_i64_mul`, `drg_i64_div_s`, `drg_i64_div_u` | `int64_t(int64_t, int64_t)` | the `i64` equivalents |
| `drg_arena_alloc` | `void *drg_arena_alloc(drg_arena *arena, size_t size)` | bump allocation at `DRG_ARENA_ALIGNMENT` 8 |
| `drg_array_addr` | `int32_t drg_array_addr(int32_t ptr, int32_t idx, uint32_t len, uint32_t stride)` | bounds checked element address `ptr + idx * stride`, trapping through `drg_trap` when `idx < 0` or `(uint32_t)idx >= len` |

The header also defines `DRG_MEM_SIZE` (`65536u`), the buffer `drg_mem`, the type
`drg_arena` with the fields `buf`, `cap`, and `off`, and `DRG_ARENA_ALIGNMENT` (`8u`).

### 6.3 WebAssembly export and import naming

- An exported function keeps its declared Core IR name verbatim, in the declaration order of
  the `(exports ...)` member, and takes the index computed by `docs/BACKEND_WASM.md`
  section 3. Exports are never escaped or lower-cased.
- The one import of v0.1 is module `env`, field `print_i32`, signature `(i32) -> ()`.
- Host capability imports keep the module `env` and use the field spelling
  `<capability>_<name>`, which is already satisfied by `print_i32` under the `io` capability;
  the `fs` and `env` shims of issue #75 follow the same spelling.
- Cross module calls are **not** Wasm imports. The loader of issue #69 (`src/modules/loader.lisp`)
  flattens the whole import graph into one Core IR module before either backend runs, and
  mangles every imported declaration to `<module>__<fn>`, so two imports from different
  modules can never collide and both backends see one ordinary flat module.

### 6.4 Parameter order and the `unit` return

Parameters are passed strictly in declaration order, left to right, and no backend reorders
or packs them. `unit` carries no value: in WebAssembly the block result is empty, in C99
the function returns `void`, and a `unit` value is never pushed on the operand stack or
materialized in memory. A comparison is carried at its operand width and produces the `i32`
value `0` or `1`, which is how `bool` travels.

### 6.5 Passing and returning aggregates (planned)

The two implemented primitives of section 3 exchange nothing but `i32` words. Everything in
this subsection is planned and follows `docs/BACKEND_NATIVE.md` section 3.1 and 5.1:

- A scalar value crosses a boundary in the carrier type of section 2.
- A fat pointer crosses as the two words `ptr`, `len` of section 5.
- An aggregate crosses as an `i32` linear memory offset, never as a C struct. The callee
  reads its fields at the offsets of section 4.
- Aggregate and view **returns** use the sret rule: the caller supplies the destination
  address as the first `i32` parameter, the callee writes the value into that byte range,
  and the call returns `unit`. A backend that later gains a multi-value or struct-return
  form MUST produce the same bytes at the same offsets, so the two conventions are
  interchangeable on the wire.

### 6.6 Trap semantics

A trap is fatal, deterministic, and observable. It never unwinds, never returns, and never
leaves a partial value behind.

| Backend | Mechanism |
| --- | --- |
| WebAssembly | the `unreachable` instruction for `unreachable`, `trap`, and every guarded failure. The host observes a trap, for example `RuntimeError: unreachable`. |
| C99 | `drg_trap(msg)` writes `drogen trap: <msg>` to standard error and calls `abort()`. |

The message text of a C99 trap is diagnostic output and is not a stable interface. The
guarded failures of this version are division or remainder by zero, the most negative value
divided by minus one, a linear memory access outside the page, an array index outside
`0 <= idx < N`, an invalid enum tag, and arena exhaustion. Exit codes of a native host are
proposed in `docs/BACKEND_NATIVE.md` section 5.4 and are not part of this ABI.

### 6.7 Closure environment records (implemented)

A closure of issue #88 is one record in linear memory, and a closure value is the `i32`
byte offset of that record. The carrier is a fat pointer shaped exactly like a view of
section 5, with the function slot in place of a length:

| Offset | Field | Carrier type | Meaning |
| --- | --- | --- | --- |
| `0` | `fn-slot` | `i32` | the function reference table slot of the lifted trampoline of the closure |
| `4` | first capture | carrier of the declared capture type | the first binding of the `(captures ...)` list |
| ... | ... | ... | one field per capture in declaration order |
| `align-up(offset, align)` | total | `i32` | the byte size of the whole record |

The record is a struct whose first field is the function slot and whose remaining fields are
the captured bindings in declaration order, so the layout of section 4.1 applies to it
unchanged: every `align-up`, every offset, and the trailing pad are the ones that rule fixes,
and the two backends read them from the single shared `ir-struct-layout` helper. The record
of a closure that captures one `i32` binding is therefore eight bytes, with the slot at `0`
and the capture at `4`; the record of a closure that captures an `i32` and an `i64` binding is
sixteen bytes with an alignment of eight, with the slot at `0`, the `i32` at `4`, and the
`i64` at `8`.

The lifted trampoline keeps the calling convention of section 6.4 with one extra leading
parameter: it is a top level function of the module with the Core IR signature
`(i32 <declared parameters>) -> <declared return type>`, where the leading `i32` is the byte
offset of the record. It reads each capture from its own offset before running the declared
body. A call of a closure pushes the record offset, then the declared arguments, then the
slot read back from offset `0` of the record, and dispatches through the function table of
`docs/BACKEND_WASM.md` section 3 with that trampoline signature.

Constructing a closure allocates the record out of the bump arena of `docs/CORE_IR.md`
section 3.5, so it always requires the `alloc` effect on the enclosing function and is never
an implicit heap allocation:

| Backend | What a construction emits |
| --- | --- |
| WebAssembly | `i32.const <size>`, a call to the internal `alloc-bytes` helper, then one `i32.store` for the slot at offset `0` and one store of the matching width per capture, leaving the record address on the stack |
| C99 | one emitted `drg_closure_<env>` constructor per environment record type of the module, which calls `drg_arena_alloc_bytes` and `drg_mem_store_*` and returns the `int32_t` address |

An environment record is immutable once it is built: no instruction of the v0.1 Core IR can
write a closure record field, so the captures and the slot a call reads are exactly the ones
the construction site wrote.

## 7. Host Capability Import/Export ABI

### 7.1 The v0.1 host hooks

The v0.1 host boundary is two tables: the io hooks of issue #74 and the fs and env host
shims of issue #75. Both of them are enumerated here, and
[CAPABILITIES.md](CAPABILITIES.md) states the complete capability lattice they belong to,
the byte buffer ownership rules, and the failure codes.

#### 7.1.1 The io hooks

| Core IR | Signature | WebAssembly import | C99 helper |
| --- | --- | --- | --- |
| `(print-i32 v)` | one `i32`, returns `unit` | `env.print_i32`, `(i32) -> ()` | `drg_io_print_i32(int32_t)` |
| `(print-str s)` | one `str`, returns `unit` | `env.print_str`, `(i32 i32) -> ()` | `drg_print_str(int32_t ptr, int32_t len)` |
| `(print-i64 v)` | one `i64`, returns `unit` | `env.print_i64`, `(i64) -> ()` | `drg_print_i64(int64_t)` |
| `(print-f64 v)` | one `f64`, returns `unit` | `env.print_f64`, `(f64) -> ()` | `drg_print_f64(double)` |
| `(proc-exit c)` | one `i32`, returns `unit` | `env.proc_exit`, `(i32) -> ()` | `drg_proc_exit(int32_t)` |

Every hook has the capability `io`, accepts its bare and `call` spelling
(`(print-i64 v)` and `(call print-i64 v)` check identically), and fails the same way: the
checker reports `DRG-E3004` for a `pure` caller, `DRG-E3002` for a wrong argument count,
and `DRG-E3003` for an argument of the wrong type. `print-str` takes the i32 address of the
eight byte fat pointer descriptor of section 5, so the WebAssembly import receives the
payload byte offset and the byte length as the two `i32` words `(ptr, len)`.

The output convention is identical on both backends: `print-i32`, `print-i64`, and
`print-str` write their value, or the exact UTF-8 bytes, followed by one newline;
`print-f64` writes exactly six digits after the decimal point followed by one newline; and
`proc-exit` terminates the host process with the exact code it was passed.

A hook is emitted only when the module actually references it, so the Import section of a
`.wasm` carries exactly the used subset (in the canonical order `print-i32`, `print-str`,
`print-i64`, `print-f64`, `proc-exit`) and the generated C names only the helpers of the
used hooks. A module that uses no hook writes no Import section and no io call, so its
bytes are unchanged.

#### 7.1.2 The fs and env host shims

| Core IR | Signature | Capability | WebAssembly import | C99 helper |
| --- | --- | --- | --- | --- |
| `(fs-read-file p l out cap)` | four `i32`, returns `i32` | `fs` | `env.fs_read_file`, `(i32 i32 i32 i32) -> i32` | `drg_fs_read_file(int32_t, int32_t, int32_t, int32_t)` |
| `(fs-write-file p l d n)` | four `i32`, returns `i32` | `fs` | `env.fs_write_file`, `(i32 i32 i32 i32) -> i32` | `drg_fs_write_file(int32_t, int32_t, int32_t, int32_t)` |
| `(env-argc)` | no argument, returns `i32` | `env` | `env.env_argc`, `() -> i32` | `drg_env_argc(void)` |
| `(env-get-arg i out cap)` | three `i32`, returns `i32` | `env` | `env.env_get_arg`, `(i32 i32 i32) -> i32` | `drg_env_get_arg(int32_t, int32_t, int32_t)` |
| `(env-get-var p l out cap)` | four `i32`, returns `i32` | `env` | `env.env_get_var`, `(i32 i32 i32 i32) -> i32` | `drg_env_get_var(int32_t, int32_t, int32_t, int32_t)` |

Every shim returns the number of bytes it transferred, or `-1i32` when the host operation
failed or the resource does not exist: a missing file, an argument index out of range, and
an environment variable that is not set are all `-1i32`, and none of them traps. A buffer
argument is one `(offset, length)` or `(offset, capacity)` pair of `i32` word offsets into
the linear memory of the module, so no shim allocates and no shim grows the memory. The
shims are emitted in the canonical order `fs-read-file`, `fs-write-file`, `env-argc`,
`env-get-arg`, `env-get-var`, they follow the io hooks in the Import section, and only the
referenced ones are emitted. A module that uses a buffer shim exports its memory as
`memory`, because the host reads and writes the bytes there; a module that uses no fs and
no env shim writes no Import entry, no memory export, and keeps its bytes unchanged. The
C99 side takes its argument vector from the embedding program through
`drg_set_argv(int argc, char **argv)`.

### 7.2 Planned capability namespaces

| Namespace | Planned names | Notes |
| --- | --- | --- |
| `io` | `print_i32`, `print_str`, `print_i64`, `print_f64`, `proc_exit` (implemented), `io_read`, `io_write` | the general form is the `drg_host` callback table of `docs/BACKEND_NATIVE.md` section 5.3 |
| `fs` | `fs_read_file`, `fs_write_file` (implemented), `fs_open`, `fs_read`, `fs_write`, `fs_close` | file access, each hook named and separately grantable |
| `env` | `env_argc`, `env_get_arg`, `env_get_var` (implemented), `env_args_count`, `env_args_get` | process arguments and environment reads |
| `alloc` | none | `alloc` is not a boundary crossing effect: it is satisfied by the arena of section 3.3 and reaches no host callback |

Every planned hook names its buffers as `(ptr: i32, len: i32)` pairs matching the fat pointer
layout of section 5, so a host and a guest never disagree about the words they exchange.

### 7.3 Versioned ABI stability rules

1. The module and field name of a shipped import is stable. It is never reused for a
different signature.
2. An incompatible signature change ships as a new field name with a version suffix
   (`print_i32_v2`) rather than as a silent edit of the shipped name.
3. Removing a shipped hook bumps the version of this document.
4. Every hook is explicitly listed in section 7, so a permission surface can be enumerated
   from the document alone, and from the generated output by scanning.
5. A capability namespace that is not granted receives no hook, and a stray call to a hook
   that was not granted fails deterministically instead of reaching the operating system.

## 8. ABI Conformance Checklist

These are concrete verification items for future issues. Each one is satisfied when a test
asserts it on both backends, or on the single backend the item names.

| Id | Verification item | How it is checked | Suggested issue |
| --- | --- | --- | --- |
| ABI-1 | The struct layout of section 4.1 reproduces the worked example byte for byte: offsets `0`, `4`, `8`, `16`, size `24`, alignment `8`. | compare the computed layout against a byte probe written and read back through linear memory | #61 |
| ABI-2 | An array uses stride `align-up(size-of(T), align-of(T))` and traps when `idx` is negative or `>= N`. | one in-range element access succeeds and both out-of-range cases trap | #62 |
| ABI-3 | An enum writes its tag as a little-endian `i32` in declaration order from `0`, with the payload at `align-up(4, max_align)` and an invalid tag trapping on read. | byte probe of the tag and payload offsets plus one out-of-range tag case | #63 |
| ABI-4 | `opt<T>` encodes `0 = none` and `1 = some(T)`, and `res<T, E>` encodes `0 = ok(T)` and `1 = err(E)`, with the sizes listed in section 4.4. | byte probe of both tags and the total size for `(opt i32)`, `(opt i64)`, and `(res i32 i32)` | #64 |
| ABI-5 | A fat pointer is the pair `(ptr: u32, len: u32)` at offsets `0` and `4`, size `8`, alignment `4`, matching `drg_fat_ptr`, and `len == 0` with `ptr == 0` is accepted while `len > 0` with `ptr == 0` traps. | construct and read back the pair, then exercise both null cases | #65 |
| ABI-6 | Every padding byte of a written aggregate reads back as zero, so two equal values have identical byte ranges. | fill the arena with a non-zero pattern, write a value, and assert that all padding bytes are zero | #66 |
| ABI-7 | The C99 escaping table of section 6.1 is a total function that never emits a C keyword, applies the `drg_fn_` and `drg_v_` prefixes, and is stable across runs. | table driven test over a name corpus including hyphens, dots, slashes, question marks, exclamation marks, and digits | #67 |
| ABI-8 | Export names are emitted verbatim in declaration order on both backends, the sole v0.1 import is `env.print_i32 : (i32) -> ()`, and the C99 symbol for the same function is `drg_fn_` plus its escaped name. | compare the Export section, the Import section, and the generated C symbol for one module | #69 |
| ABI-9 | The arena bump sequence is deterministic: the same allocation sequence yields the same offsets in the same order, aligned to `DRG_ARENA_ALIGNMENT` 8, and exhaustion traps. | allocate a fixed sequence twice and compare the returned offsets | #74 |
| ABI-10 | Trap parity: the same guarded failure, fed the same input, traps on both backends, and the failure never continues past the trapping instruction. | run the operand and interpreter pair over the trap table of section 6.6 | #75 |
| ABI-11 | Every scalar of section 2 has the stated size and alignment and the stated canonical zero value, including `bool` limited to `0` and `1`. | compile time assertions on the C99 carriers and value probes on both backends | #76 |
| ABI-12 | The set of capability hooks present in a generated artefact equals the set the module declares, so scanning the output enumerates the permission surface. | scan the Import section and the generated C hook names for a module with and without the `io` capability | #98 |

Until every item that depends on a planned feature is satisfied, section 0.2 remains the
refusal contract: the feature is refused with `DRG-E4001` and is never described as
implemented.

## 9. Related Documents

- [CORE_IR.md](CORE_IR.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [CLEANROOM.md](CLEANROOM.md)
