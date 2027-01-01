# Drogen Explicit Pointer Arithmetic and Slice Sub-Ranging Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented in part (#172): sections 2.7, 2.8, and 4.2 landed; `ptr-align-ok`, `(mut-slice T)`, and `slice-set` are still planned** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, table, or runtime code. |
| Issue | #172 (Add explicit pointer arithmetic and slice sub-ranging primitives) |
| Implementation state | `ptr-add`, `ptr-offset`, `ptr-sub`, `ptr-diff`, `slice-sub`, `ptr-add-unchecked`, and `ptr-sub-unchecked` are implemented in the checker, the lowering, the WebAssembly backend, the C99 backend, and `include/drogen_rt.h`. Still planned: `ptr-align-ok`, the `(mut-slice T)` descriptor, and `slice-set`. The view primitives of issue #67 (`str-len`, `bytes-len`, `bytes-get`, `slice-len`, `slice-get`) are unchanged. |
| Depends on | [SPEC.md](SPEC.md), [ABI.md](ABI.md), [CORE_IR.md](CORE_IR.md), [CAPABILITIES.md](CAPABILITIES.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [OWNERSHIP.md](OWNERSHIP.md), [ALLOCATORS.md](ALLOCATORS.md), [CLEANROOM.md](CLEANROOM.md) |
| Blocked by | #169 (typed pointers), #170 (stack aggregates), #181 (`unsafe`) |

> **Status: implemented in part (#172).**
>
> Every form, type, effect row, trap message, and runtime helper named below is a target
> that an implementation MUST satisfy. The checked arithmetic of sections 2.3 to 2.5, the
> unchecked forms of section 2.7, and the `slice-sub` of section 4.2 are implemented on
> `main` today. A program that spells `(ptr-align-ok ...)`, `(slice-set ...)`, or that
> names the `(mut-slice T)` descriptor of section 4.4 is still rejected, because those
> three heads are not known primitives yet.

## Status at a glance

| Section | Status | Implementation on `main` |
| --- | --- | --- |
| 1. Motivation and dependencies | Planned (#172) | Fat pointer views of issue #67 only |
| 2. Pointer arithmetic primitives | Implemented (#172), except `ptr-align-ok` | `ptr-add`, `ptr-offset`, `ptr-sub`, `ptr-diff`, and the unchecked forms of section 2.7 |
| 3. Alignment, overflow, and trap rules | Implemented (#172) | The alignment rule of [ABI.md](ABI.md) section 3.5 exists for the memory primitives, and every trap message of section 3.2 is emitted by both backends |
| 4. Slice descriptors and sub-ranging | Implemented in part (#172) | `slice-len`, `slice-get` (issue #67), and `slice-sub` exist; `(mut-slice T)` and `slice-set` do not |
| 5. Unsafe gating | Implemented (#172, #181) | The `unsafe` tag is `DRG-E3004`, the unchecked arithmetic forms need an `(unsafe ...)` block, and `drogen query` reports them as the fifth operation kind |
| 6. Diagnostics | Planned (#172) | Reused codes: `DRG-E3003`, `DRG-E3004`, `DRG-E4001`, `DRG-E4002` |
| 7. Determinism and provenance rules | Planned (#172) | Partial: the byte offset model of [ABI.md](ABI.md) section 3 exists |
| 8. Conformance and verification plan | Partial (#172) | `pos-pointer-arith.drg`, `neg-pointer-arith-effect.drg`, `examples/pointer_arith_demo.drg`, and the two parity runners of that example; the `ptr-align-ok` and `slice-set` cases of 8.1 and 8.2 wait on those primitives |
| 9. Provenance | Planned (#172) | Not applicable |

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
[CORE_IR.md](CORE_IR.md). The rule of [ABI.md](ABI.md) section 0.3 applies: no sentence of
this document MAY be read as a claim that a feature exists.

## 1. Motivation and Dependencies (Planned, #172)

### 1.1 What exists today

Drogen addresses linear memory by byte offset. The implemented view primitives of issue #67
name a region by an eight byte fat pointer descriptor and read one element from it:

| Primitive | Implemented signature | Effect today |
| --- | --- | --- |
| `slice-len` | `(slice-len s)` with `s (slice T)` to `i32` | `alloc` |
| `slice-get` | `(slice-get s idx)` with `idx i32` to `T` | `alloc`, traps on an out of range index |
| `bytes-len`, `bytes-get` | the same shape over `bytes` | `alloc` |
| `str-len` | `(str-len s)` to `i32` | `alloc` |

Two limits follow from that surface. First, an element can only be read by index from the
start of a view, so a loop that walks a view one element at a time recomputes its index and
cannot express a cursor. Second, a view cannot be narrowed: a program that wants the tail of
a `(slice T)` after its first element cannot name it without copying the elements into a new
buffer.

Both limits are cheap to lift, but only if the lifted primitives keep three properties that
the rest of the language depends on: the element stride is fixed by the layout algorithm and
never by a host compiler, every check is deterministic and identical on both backends, and
nothing becomes expressible that the capability lattice of
[CAPABILITIES.md](CAPABILITIES.md) does not already authorize.

### 1.2 Goals

1. **Explicit stride arithmetic.** A program names the element count and the compiler
   multiplies by `size-of(T)`. No primitive takes a raw byte count for a typed pointer and no
   primitive takes a stride as an argument, so a scaling mistake is unrepresentable rather
   than merely unidiomatic.
2. **A cursor without an index recomputation.** `(ptr-add p n)` and `(ptr-sub p n)` produce a
   pointer of the same element type, so a loop can carry a cursor through `recur`.
3. **Checked by default, unchecked behind `unsafe`.** The default form traps
   deterministically the moment the result leaves the linear memory page range. A program
   that has already proven the bound may reach for the unchecked form, which costs an
   `unsafe` declaration of issue #181 and wraps by a fixed rule instead of trapping.
4. **Zero-copy sub-ranging.** `(slice-sub s start end)` produces a second descriptor over the
   same bytes with a narrower length and a shifted payload offset. No element is copied, no
   allocation occurs, and the alias is immutable.
5. **One behaviour on both backends.** Every primitive of this document produces the same
   value and the same trap on the WebAssembly backend and on the strict C99 backend
   (`-std=c99 -Wall -Wextra -Werror`) for the same program state.
6. **No undefined behaviour in the C99 output.** The emitted unit keeps the integer address
   model of [ABI.md](ABI.md): pointers are 32 bit byte offsets forwarded as integers, and
   memory is transferred through the helpers of `include/drogen_rt.h`. No arithmetic of this
   document ever produces an out of range host pointer, so the C99 backend never relies on
   host pointer provenance, pointer comparison, or strict aliasing.

### 1.3 Non-goals

- **No untyped or byte-granular pointer arithmetic.** There is no `(ptr-add-bytes p n)` in
  this specification. A byte level operation is spelled with the memory primitives of
  [ABI.md](ABI.md) section 3 or an inline intrinsic of [CAPABILITIES.md](CAPABILITIES.md)
  section 8.2, both of which are already accounted for.
- **No pointer-to-pointer cast or integer-to-pointer cast.** Int conversions belong to the raw
  pointer cast rule of [CAPABILITIES.md](CAPABILITIES.md) section 8.2 and to the typed pointer
  rules of [ABI.md](ABI.md) section 5.1 (issue #169).
- **No pointer subtraction across unrelated objects as a defined operation.** `ptr-diff`
  performs the arithmetic the carrier fixes, but a program that subtracts two pointers that
  do not address the same object or a region of the same object gets a deterministic number
  with no meaning, not an error. This document does not add object identity to the carrier.
- **No mutable views in the default surface.** `slice-set` of section 4.5 acts on the planned
  mutable descriptor of section 4.4; the implemented `(slice T)` of [ABI.md](ABI.md) section 5
  stays immutable, and nothing in this document makes a `(slice T)` writable.
- **No lifetimes, no borrow checker, no alias tracking through pointers.** A view still
  borrows no lifetime in v0.1, as [ABI.md](ABI.md) section 5 states. Whether a view outlives
  the region it points into is governed by [OWNERSHIP.md](OWNERSHIP.md) (issue #180) and
  stays a program obligation.
- **No new effect tag and no new capability.** This document reuses `alloc`, `panic`, and
  the planned `unsafe` of issue #181 exactly as those documents define them.
- **No new backend.** No WebAssembly opcode beyond the existing load, store, and arithmetic
  instructions is needed, and no C99 helper beyond the family of `include/drogen_rt.h` is
  introduced.

### 1.4 Relation to the neighbouring issues

| Issue | What it fixes | What this document adds on top |
| --- | --- | --- |
| #169 typed pointers | `(ptr T)` and `(mut-ptr T)`, the `i32` carrier, `addr-of`, `ptr-read`, `ptr-write`, the non-null invariant, and the alignment and extent traps of [ABI.md](ABI.md) section 5.1 | the arithmetic that moves such a pointer by whole elements, and the alignment query that inspects an optional pointer |
| #170 stack aggregates | zero-heap `struct` and fixed-size array values, `size-of`, and `align-of` for them | nothing new: `size-of(T)` and `align-of(T)` are the values #170 and [ABI.md](ABI.md) section 4 fix, and every primitive here reads them unchanged |
| #181 `unsafe` | the `unsafe` capability tag at rank 7, the `(unsafe ...)` block, and the closed set of four operation kinds that need it | the unchecked arithmetic form, which is the fifth unchecked operation a program can spell, gated by the same block |
| #67 fat pointer views | the eight byte `{ptr, len}` descriptor, the static data region, `slice-len`, `slice-get` | `slice-sub` over the same descriptor layout, and the mutable descriptor that `slice-set` needs |
| #171 allocators | `alloc`, `realloc`, `free`, and the pool and slab allocators of [ALLOCATORS.md](ALLOCATORS.md) | nothing: every primitive here is allocation-free, and a view over an allocator buffer is exactly the composition both documents assume |

`slice-sub` and the pointer arithmetic of section 2 are independent of `alloc`: they produce
a value, not a new region. The `alloc` effect they carry is inherited from the descriptor
load the implemented view primitives already declare, as section 2.6 records.

## 2. Pointer Arithmetic Primitives (Planned, #172)

### 2.1 Surface grammar

The five primitive heads of this section are added to the expression grammar of
[SPEC.md](SPEC.md):

    expr = ... | "(" "ptr-add" expr expr ")"
             | "(" "ptr-offset" expr expr ")"
             | "(" "ptr-sub" expr expr ")"
             | "(" "ptr-diff" expr expr ")"
             | "(" "ptr-align-ok" expr ")"

`ptr-add` is the canonical spelling and `ptr-offset` is the exact spelling used by issue
#172. Both MUST be accepted, they MUST check to the same Core IR node, and they MUST lower
to identical bytes on both backends. A compiler MUST NOT accept any other synonym. In the
Core IR the node is spelled `ptr-offset`, so the two surface spellings are indistinguishable
after checking, which is the property that keeps the emitted bytes of a program that only
renames a form unchanged.

### 2.2 The element stride is `size-of(T)`

Every primitive of this section scales by the size of the element type and by nothing else.
The layout rules of [ABI.md](ABI.md) section 4 make `size-of(T)` itself a multiple of
`align-of(T)` for every type `T`, so the array stride `align-up(size-of(T), align-of(T))` of
[ABI.md](ABI.md) section 4.2 and `size-of(T)` are the same number. This document therefore
states the scaling once, as

    step(T) = size-of(T)

and a conforming implementation MUST derive `step(T)` from the shared layout helper that
[ABI.md](ABI.md) section 4 fixes, never from a host `sizeof` and never from a table local to
a backend.

| `T` | `step(T)` | Source |
| --- | --- | --- |
| `bool`, `i32`, `u32`, `f32`, `(ptr X)`, `(mut-ptr X)` | 4 | [ABI.md](ABI.md) section 2 and section 5.1 |
| `i64`, `u64`, `f64` | 8 | [ABI.md](ABI.md) section 2 |
| `(array i32 4)` | 16 | [ABI.md](ABI.md) section 4.2 |
| `(opt i32)` | 8 | [ABI.md](ABI.md) section 4.4 |
| a two field `(struct (a i32) (b i64))` | 16 | [ABI.md](ABI.md) section 4.1 |

### 2.3 `ptr-add` and `ptr-offset`

    (ptr-add p n)

| Position | Type | Meaning |
| --- | --- | --- |
| `p` | `(ptr T)` or `(mut-ptr T)` | the base pointer |
| `n` | `i32` | a signed element count |
| result | the same pointer type as `p` | the pointer `n` elements after `p` |

Rules:

- The mutability of the result is the mutability of `p`. Adding to an immutable pointer
  produces an immutable pointer; there is no way to acquire mutability through arithmetic.
- `n` is a signed element count, so a negative `n` moves backwards. `(ptr-add p -1)` on a
  pointer to the second element of a region is the first element.
- The address is computed exactly once, in 64 bit signed arithmetic:

      delta    = (int64) n * (int64) step(T)
      addr     = (int64) addr(p) + delta
      addr'    = addr

- Checked contract, run before the result is produced, in this order:
  1. Trap when `addr < (int64) DRG_MEM_GUARD`, where `DRG_MEM_GUARD` is `0x0008`, the first
     allocatable address of the region map in [ABI.md](ABI.md) section 3.3. A result that
     lands in the null guard or the alignment pad of that map is not a usable pointer.
  2. Trap when `addr > (int64) DRG_MEM_SIZE`, the byte size of the linear memory. A result
     equal to `DRG_MEM_SIZE` is the one past the end pointer: it is a legal result of the
     arithmetic, and it MUST trap at the access, as [ABI.md](ABI.md) section 5.1 states,
     never at the arithmetic.
  3. Trap when the trap conditions above do not hold but the 64 bit result does not fit the
     32 bit carrier. Rule 2 already excludes that case, because `DRG_MEM_SIZE` fits in a
     signed 32 bit integer, so rule 3 is redundant by construction and an implementation MUST
     NOT invent a different result for it.
- Alignment holds by construction and is not re-checked: `addr(p)` is a multiple of
  `align-of(T)` by the pointer invariant of [ABI.md](ABI.md) section 5.1, and `step(T)` is a
  multiple of `align-of(T)`, so `addr'` is a multiple of `align-of(T)`. A `ptr-add` can
  never produce a misaligned pointer from an aligned one, which is the reason the scaling is
  by the element size and not by a byte count.
- The result is not dereferenced by this primitive. No byte of the linear memory is read or
  written, and the effect set is `panic` alone as section 2.7 records.
- Trap message: `ptr-add: out of bounds`.

The `ptr-offset` spelling accepts exactly the same argument types and has exactly the same
contract, with the trap message `ptr-offset: out of bounds` so a diagnostic names the form
the program actually wrote.

### 2.4 `ptr-sub`

    (ptr-sub p n)

`ptr-sub` has the same types as `ptr-add` and the address

    delta = (int64) n * (int64) step(T)
    addr  = (int64) addr(p) - delta

`n` is sign extended to 64 bits before the negation, so `n = -2147483648i32` produces a
positive delta of exactly `2147483648 * step(T)` and no overflow exists in the intermediate.
The checked contract and the ordering of the checks are those of section 2.3. `ptr-sub` is a
distinct primitive rather than a rewrite of `ptr-add` with a negated argument, because a
diagnostic MUST name the form the program wrote and the trap message MUST be
`ptr-sub: out of bounds`.

### 2.5 `ptr-diff`

    (ptr-diff a b)

| Position | Type | Meaning |
| --- | --- | --- |
| `a` | `(ptr T)` or `(mut-ptr T)` | the minuend |
| `b` | `(ptr T)` or `(mut-ptr T)` | the subtrahend, with the same `T` as `a` |
| result | `i64` | `addr(a) - addr(b)` in whole elements |

- The result is signed and is expressed in elements, not bytes: `(ptr-diff a b)` is `k` when
  `a` is `k` elements after `b`.
- Both operands MUST carry the same element type `T`. A call whose operands differ in `T` is
  `DRG-E3003`.
- The byte delta `addr(a) - addr(b)` is computed in 64 bit signed arithmetic. When that delta
  is not an exact multiple of `step(T)`, the primitive traps with `ptr-diff: not a whole
  number of elements`. The trap is deterministic and depends on nothing but the two carriers.
  This case is reachable legitimately, because a typed pointer to a `struct` of size 24 and
  alignment 8 is aligned to 8 rather than to 24, so two such pointers into the same region
  can differ by 8 bytes.
- The primitive never traps for being out of the memory range: it reads no memory, and two
  in-range addresses always produce an in-range delta.
- `ptr-diff` does not check that `a` and `b` address the same object, because the v0.1
  carrier of [ABI.md](ABI.md) section 5.1 carries no region identity. Subtracting two
  pointers into unrelated objects yields the arithmetic value of the two carriers, which is
  deterministic and meaningless. This is a stated non-goal of section 1.3, not an oversight.
- Trap message: `ptr-diff: not a whole number of elements`.

### 2.6 `ptr-align-ok`

    (ptr-align-ok p)

| Position | Type | Meaning |
| --- | --- | --- |
| `p` | `(opt (ptr T))`, `(opt (mut-ptr T))`, `(ptr T)`, or `(mut-ptr T)` | the pointer to inspect |
| result | `bool` | `#t` when `p` is non-null, in range, and aligned for `T` |

- `(ptr-align-ok p)` answers `#f` when the optional pointer is `opt/none`, and `#f` when the
  address is the null sentinel `0`, addresses the reserved guard bytes below `0x0008`, or
  lies outside `[0x0008, DRG_MEM_SIZE]`.
- It answers `#f` when `addr(p)` is not a multiple of `align-of(T)`, and `#t` otherwise.
- It never traps, reads no memory, and carries `pure` alone. This is the one primitive of the
  document whose purpose is to let a program test an invariant instead of asserting it, so it
  is the only one that reports a failed alignment as a value.
- A pointer of a non-nullable type is aligned by its own invariant. The primitive is
  therefore most useful on the result of a raw pointer cast of
  [CAPABILITIES.md](CAPABILITIES.md) section 8.2, on a pointer that crossed a foreign boundary
  through `docs/FFI.md`, or on a pointer read back out of linear memory.

### 2.7 The unchecked form and its effect

The checked forms above trap. A program that has already established the bound at the static
level MAY instead request the unchecked form:

| Checked | Unchecked spelling | Effect set | Result |
| --- | --- | --- | --- |
| `(ptr-add p n)` | `(ptr-add-unchecked p n)` | `unsafe` | `addr(p) + n * step(T)` truncated to 32 bits |
| `(ptr-sub p n)` | `(ptr-sub-unchecked p n)` | `unsafe` | `addr(p) - n * step(T)` truncated to 32 bits |

Rules:

- An unchecked form SHOULD be written inside a `(unsafe ...)` block of
  [CAPABILITIES.md](CAPABILITIES.md) section 8.3, and it MUST be: the enclosing `def-fn` MUST
  declare the `unsafe` tag, and an unchecked form outside a block or inside a function that
  does not declare the tag is `DRG-E3004`. The tag is not implied by `panic` and does not
  imply it.
- `unsafe` removes the bounds check of section 2.3 and nothing else. The result is the low 32
  bits of the 64 bit computation, unsigned wrap modulo `2^32`, identical on both backends.
  The subsequent `ptr-read`, `ptr-write`, or view access still enforces the alignment, null,
  and extent rules of [ABI.md](ABI.md) sections 3.4 and 5.1, so `unsafe` widens what the
  checker accepts without widening what the runtime tolerates. That is the same reading of
  `unsafe` that [CAPABILITIES.md](CAPABILITIES.md) section 8.3 gives.
- The unchecked form carries `unsafe` and not `panic`, because it cannot trap.

### 2.8 Effect table

| Primitive | Effect set | Traps |
| --- | --- | --- |
| `ptr-add`, `ptr-offset` | `! (panic)` | result below the guard or past the memory size |
| `ptr-sub` | `! (panic)` | result below the guard or past the memory size |
| `ptr-diff` | `! (panic)` | byte delta is not a whole number of elements |
| `ptr-align-ok` | `! (pure)` | never |
| `ptr-add-unchecked`, `ptr-sub-unchecked` | `! (unsafe)` | never |
| `slice-sub` (section 4) | `! (alloc panic)` | range outside `[0, len]` |
| `slice-set` (section 4) | `! (alloc panic)` | index outside `[0, len)` |
| `slice-len` (implemented, issue #67) | `! (alloc)` | never |
| `slice-get` (implemented, issue #67) | `! (alloc)` | index outside `[0, len)` |

A `pure` function MUST NOT call any primitive of this document except `ptr-align-ok`. No
primitive here carries `io`, `fs`, `env`, or `ffi`.

## 3. Alignment, Overflow, and Trap Rules (Planned, #172)

### 3.1 Trap ordering

For every trapping primitive of this document the order is fixed and a backend MUST NOT
reorder it:

1. Type and effect checks, at compile time.
2. The range check, in 64 bit signed arithmetic.
3. The alignment check, where the primitive has one.
4. The access, where the primitive has one.

Nothing is read or written before the checks of its primitive have passed, so a refused
operation never touches a byte of the linear memory.

### 3.2 Trap messages

Every trap of this document is reported through the single trap path of
[ABI.md](ABI.md) section 6.6, `drg_trap(msg)` on the C99 backend and `unreachable` on the
WebAssembly backend, and the message is part of the specification so both backends agree:

| Condition | Message |
| --- | --- |
| `ptr-add` or `ptr-offset` result outside `[0x0008, DRG_MEM_SIZE]` | `ptr-add: out of bounds` |
| `ptr-sub` result outside `[0x0008, DRG_MEM_SIZE]` | `ptr-sub: out of bounds` |
| `ptr-diff` byte delta not a multiple of `step(T)` | `ptr-diff: not a whole number of elements` |
| `slice-sub` range outside `[0, len]` | `slice-sub: range out of bounds` |
| `slice-set` index outside `[0, len)` | `slice-set: index out of bounds` |

The implemented `slice-get` traps through `drg_array_addr` of `include/drogen_rt.h` with
`array index out of bounds` today. Issue #172 MUST NOT change that message, because a text
change to an implemented trap would change the observable output of a program that already
exists.

### 3.3 Overflow

- All address arithmetic of this document is computed in 64 bit signed integers and is only
  narrowed to the 32 bit carrier after the checks of section 2.3 have passed. Neither backend
  MAY compute an address in a 32 bit signed type, where `addr + n * step(T)` could overflow
  and the C99 result would be undefined behaviour.
- The C99 backend MUST use the unsigned carrier helpers of `include/drogen_rt.h` for the
  narrowing step, so the emitted unit contains no signed overflow at all. The WebAssembly
  backend MUST use the 64 bit `i64` instructions and a single `i32.wrap_i64` after the range
  check, so the emitted code contains no wrapping path before the check.
- The unchecked forms of section 2.7 are the stated exception: they wrap modulo `2^32` on both
  backends by the unsigned rule above, which is defined behaviour in WebAssembly and, in
  C99, the defined behaviour of unsigned conversion to `uint32_t` and back.

### 3.4 What alignment means for a cursor

Because `ptr-add` and `ptr-sub` scale by `step(T)`, a cursor over a region of `T` stays
aligned for `T` at every step, and a `ptr-read` of that cursor never trips the alignment trap
of [ABI.md](ABI.md) section 5.1 unless the program started from a misaligned pointer, which
the non-null typed pointer invariant forbids. This is the property that makes a cursor loop
over a `(slice T)` expressible without re-checking alignment on every iteration:

    (def-fn sum-slice ((s (slice i32))) -> i32
      ! (alloc panic)
      (let base (slice-ptr s))
      (let n (slice-len s))
      (loop ((i i32 0i32) (acc i32 0i32))
        (if (< i n)
            (recur (+ i 1i32)
                   (+ acc (ptr-read (ptr-add (ptr-add base i) 0i32))))
            acc)))

`slice-ptr` in that sketch is the descriptor payload word of [ABI.md](ABI.md) section 5
read as a typed pointer; whether it is spelled that way or as a direct slice cursor is a
surface question that issue #172 leaves to the implementation, and the emitted arithmetic is
the one of this section either way.

## 4. Slice Descriptors and Sub-Ranging (Planned, #172)

### 4.1 The descriptor

Nothing in this section changes the descriptor layout. A view of `T` is the eight byte fat
pointer of [ABI.md](ABI.md) section 5, restated here because every check below reads it:

| Offset | Field | Type | Meaning |
| --- | --- | --- | --- |
| 0 | `ptr` | `u32` | byte offset of the first element in linear memory |
| 4 | `len` | `u32` | element count for a slice, byte count for `str` and `bytes` |

Size 8, natural alignment 4, little-endian words. The two invariants of that section govern
every primitive below:

- When `len` is `0`, `ptr` MAY be the null sentinel `0`. When `len` is greater than `0`,
  `ptr` MUST be non-zero and `[ptr, ptr + len * step(T))` MUST lie inside the memory.
- The byte extent of a slice of `len` elements is `len * step(T)`, with `step(T) = size-of(T)`
as section 2.2 fixes.

### 4.2 `slice-sub`

    (slice-sub s start end)

| Position | Type | Meaning |
| --- | --- | --- |
| `s` | `(slice T)` | the source view |
| `start` | `i32` | the first element of the result, in elements from the start of `s` |
| `end` | `i32` | one past the last element of the result |
| result | `(slice T)` | a view over `s` narrowed to `[start, end)` |

Rules:

- The checked contract is the half open interval rule of every other index in the language:
  the call traps with `slice-sub: range out of bounds` when `start < 0`, when `end < 0`, when
  `start > end`, or when `end > len`, where `len` is the element count the source descriptor
  holds.
- An empty result is legal: `(slice-sub s k k)` produces a view of length `0` whose `ptr` is
  `ptr + k * step(T)` when that value is addressable, and the null sentinel `0` when it is
  not. A zero length view never traps at an access, by [ABI.md](ABI.md) section 5.
- The result descriptor is a new eight byte descriptor. The payload bytes are never copied,
  the source descriptor is never modified, and no allocation occurs. A conforming
  implementation MUST write the two words of the result with the ordinary memory store of
  the target, in the order `ptr` then `len`, so `arena-mark` and `arena-reset` of
  [ALLOCATORS.md](ALLOCATORS.md) restore the region deterministically.
- The result payload offset is `ptr + start * step(T)`, computed with the 64 bit rule of
  section 2.3 and the range check of that section, so a sub-range of an in-range slice can
  never produce an out of range offset.
- The result keeps the element type `T` and the immutability of the source. A sub-range of a
  `(slice T)` is a `(slice T)`.
- Trap message: `slice-sub: range out of bounds`.

### 4.3 `slice-len` and `slice-get` (implemented, restated)

Both heads already exist on `main` from issue #67 and this document MUST NOT change them.
They are restated here so the family is read as one contract:

| Call | Result | Contract today |
| --- | --- | --- |
| `(slice-len s)` | `i32` | the `len` word of the descriptor at offset 4, no trap |
| `(slice-get s idx)` | `T` | traps with `array index out of bounds` when `idx < 0` or `(uint32_t) idx >= len` |

Both carry `alloc`. `(slice-get s idx)` is defined as `(ptr-read (ptr-add (slice-ptr s) idx))`
once issue #169 lands, and the implementation MAY rewrite it that way only if the rewrite
produces the same value, the same effect set, and the same trap message.

### 4.4 The mutable descriptor `(mut-slice T)` (planned, #172)

`(slice T)` is immutable and [ABI.md](ABI.md) section 5 states that writing through a view is
not expressible in v0.1. A `slice-set` needs a view that permits writing, so this document
adds one descriptor type with the same layout and one more right:

| Form | Carrier | Rights | Layout |
| --- | --- | --- | --- |
| `(mut-slice T)` | the same eight byte descriptor | read and write the elements `0 .. len - 1` | identical to `(slice T)` |

Rules:

- The carrier, layout, size 8, and alignment 4 are the ones of [ABI.md](ABI.md) section 5. No
  byte of a `(mut-slice T)` differs from a `(slice T)` descriptor.
- `(mut-slice T)` is not assignable to `(slice T)` and `(slice T)` is not assignable to
  `(mut-slice T)` without an explicit conversion, mirroring the pointer rule of
  [ABI.md](ABI.md) section 5.1. The surface spelling of the conversion is left to the
  implementation of #172; a conforming compiler MUST refuse an implicit one with
  `DRG-E3003`.
- A `(mut-slice T)` borrows the region it points into exactly as a `(slice T)` does, carries
  no lifetime in v0.1, and MUST NOT outlive its region. It is not an ownership constructor
  and does not replace `(own T)` of [OWNERSHIP.md](OWNERSHIP.md).
- `slice-sub` accepts a `(mut-slice T)` source and returns a `(mut-slice T)` of the narrowed
  range. The narrowing rules, the empty result rule, and the trap message of section 4.2
  apply unchanged.

### 4.5 `slice-set`

    (slice-set s idx val)

| Position | Type | Meaning |
| --- | --- | --- |
| `s` | `(mut-slice T)` | the writable view |
| `idx` | `i32` | the element index |
| `val` | `T` | the value to store |
| result | `unit` | the write has no value |

Rules:

- The bounds rule is the one of `slice-get`: the call traps with
  `slice-set: index out of bounds` when `idx < 0` or `(uint32_t) idx >= len`.
- The store is the ordinary typed store of [ABI.md](ABI.md) section 5.1 at the address
  `ptr + idx * step(T)`: it traps on a misaligned address and on an extent that leaves the
  page, exactly as a `ptr-write` of `T` does, before any byte is written.
- `slice-set` accepts a `(mut-slice T)` only. Writing through `(slice T)` is `DRG-E3003`, the
  same code [SPEC.md](SPEC.md) section 3.4 uses for writing through `(ptr T)`.
- Effect set `alloc panic`. Trap messages `slice-set: index out of bounds` for the index hole
  and the `ptr-write` messages of [ABI.md](ABI.md) section 5.1 for alignment and extent.

### 4.6 One bounds rule across the two backends

Every check of this section reduces to the same comparison, and both backends MUST implement
it with the same operands so that the same program traps in the same place:

| Check | Formulation | Source |
| --- | --- | --- |
| index | `idx < 0` or `(uint32_t) idx >= len` | `drg_array_addr` of `include/drogen_rt.h` |
| half open range | `start < 0` or `end < 0` or `start > end` or `(uint32_t) end > len` | this section |
| extent | `ptr + len * step(T) <= DRG_MEM_SIZE` | [ABI.md](ABI.md) section 3.4 |

The C99 backend reaches the first two through helpers of the family of `drg_slice_addr` and
`drg_array_addr`, which are `static inline` and `DRG_MAYBE_UNUSED` so a unit that never
reaches one still compiles clean. The WebAssembly backend emits the same comparisons inline
before the arithmetic, because a WebAssembly trap carries no message and the position of the
`unreachable` is the only observable part of it.

## 5. Unsafe Gating (Planned, #172 and #181)

| Operation | Needs `unsafe` today | Needs `unsafe` once #181 lands |
| --- | --- | --- |
| `ptr-add`, `ptr-offset`, `ptr-sub` | no (they are refused as unknown heads) | no |
| `ptr-diff` | no | no |
| `ptr-align-ok` | no | no |
| `ptr-add-unchecked`, `ptr-sub-unchecked` | refused as unknown heads | yes, inside a `(unsafe ...)` block |
| `slice-sub`, `slice-set` | refused as unknown heads | no |

The rules of [CAPABILITIES.md](CAPABILITIES.md) section 8 hold unchanged and this document
adds one row to the closed set of its section 8.2: unchecked pointer arithmetic is the fifth
operation kind that requires `unsafe`, alongside the raw pointer cast, unchecked indexing,
bit punned memory, and the inline intrinsic. It is placed there for the same reason the
table gives for unchecked indexing: the check of the checked form is what stands between the
program and memory outside the extent it names, and the block is where the program asserts
the proof it did not give.

Consequences that a conforming implementation MUST respect:

- An unchecked form outside a `(unsafe ...)` block, or inside a `def-fn` whose declared
  effect set does not hold `unsafe`, is `DRG-E3004`, with a diagnostic that names the
  primitive, the enclosing symbol, and the span.
- `unsafe` on a function whose body holds no unsafe operation and no call to an `unsafe`
  function is `DRG-E3004`, the same way a declared `fs` tag without a file operation is.
- The checked forms never require `unsafe`. A program that only uses checked arithmetic
  declares no `unsafe` tag and its emitted bytes are exactly what a build without issue #172
  would produce for the same source.
- Capability never flows implicitly: a function that needs `unsafe` must declare it, and a
  caller must declare it too, by rule 3 of [CAPABILITIES.md](CAPABILITIES.md) section 1.

## 6. Diagnostics (Planned, #172)

No new diagnostic code is introduced. The diagnostics this document needs are the four codes
the repository already registers in [DIAGNOSTICS.md](DIAGNOSTICS.md), used as follows:

| Code | Name | Use in this document | State |
| --- | --- | --- | --- |
| `DRG-E3003` | `type-mismatch` | a `ptr-add` or `ptr-sub` count that is not `i32`; a `ptr-diff` whose operands carry different element types; a `ptr-align-ok` argument that is neither a pointer nor an optional pointer; a `slice-sub` bound that is not `i32`; a `slice-set` whose view is `(slice T)` rather than `(mut-slice T)` | Implemented code, new use |
| `DRG-E3004` | `undeclared-effect` | a call whose caller does not declare `panic`, `alloc`, or `unsafe` as required by the table of section 2.8; an unchecked form outside a `(unsafe ...)` block | Implemented code, new use |
| `DRG-E4001` | `unsupported-ir-node` | every head of this document until the lowerings land | Implemented code, unchanged use |
| `DRG-E4002` | `linear-memory-error` | a statically visible alignment violation in a constant fold, for example a `ptr-add` of a constant pointer by a constant whose result is not aligned for `T` | Reserved code of [DIAGNOSTICS.md](DIAGNOSTICS.md), reused |

Rules:

- A backend that receives a `ptr-offset`, `ptr-diff`, or `slice-sub` node and has no lowering
  for it MUST refuse it with `DRG-E4001` at stage `backend-wasm` or `backend-native`, the
  same way a planned type is refused today.
- Every diagnostic of this document names the primitive as the program spelled it, so
  `(ptr-offset p 1)` reports `ptr-offset` and `(ptr-add p 1)` reports `ptr-add`.
- A trap is never a diagnostic. Everything in section 3.2 is a runtime trap reported through
  the single path of [ABI.md](ABI.md) section 6.6, and no code of section 6 is raised for it.

## 7. Determinism and Provenance Rules (Planned, #172)

### 7.1 Determinism

- The value of every primitive of this document is a function of its operands and of the
  `size` and `align` of its element type, both fixed by the layout algorithm of
  [ABI.md](ABI.md) section 4. Nothing depends on an address the host chose, on the allocation
  history, on the order of a hash table, or on the machine word size.
- No primitive here allocates, grows the memory, or imports a host function, so none of them
  changes the region map of [ABI.md](ABI.md) section 3.3 or the page count of the module.
- A program that spells a primitive of this document compiles to the same bytes on repeated
  runs, and a program that spells none compiles to the same bytes it does today.

### 7.2 WebAssembly

- A typed pointer is the `i32` byte offset of [ABI.md](ABI.md) section 5.1. `ptr-add` lowers
  to `i64.extend_i32_s`, `i64.const step(T)`, `i64.mul`, `i64.add`, one `i64` range compare
  against `0x0008` and `DRG_MEM_SIZE`, then `i32.wrap_i64`. The wrap is the only narrowing
  and it runs after the check, so no wrapping path is reachable.
- `ptr-diff` lowers to the same 64 bit subtraction and a division by the constant `step(T)`,
  with `unreachable` on a non-zero remainder.
- No new WebAssembly instruction, import, or memory is required, so a module that adds one
  of these primitives keeps its section order and its export list.
- A trap through `unreachable` is observable as a `RuntimeError` and carries no message. The
  position of the `unreachable` is therefore the only observable part of a trap on this
  backend, which is why section 3.1 fixes the check order.

### 7.3 C99 and the absence of undefined behaviour

The C99 backend keeps the integer address model of [ABI.md](ABI.md) sections 3 and 5: a
pointer value is an `int32_t` byte offset, and every memory transfer goes through the
helpers of `include/drogen_rt.h` that use `memcpy`. The consequences for this document are:

- **No host pointer is ever formed from an offset.** `ptr-add` produces an `int32_t`
  arithmetic result, not a dereferenceable host pointer, so the C99 output never forms an
  out of range host pointer and the undefined behaviour of C99 pointer arithmetic outside an
  array object cannot arise.
- **No provenance requirement.** Because the arithmetic is integer arithmetic on the
  carrier, no statement of this document depends on which host object an offset came from.
  That is exactly what makes the two operands of `ptr-diff` and the stepped result of
  `ptr-add` well defined in C99 even when a host compiler would reject them as pointer
  arithmetic.
- **Strict aliasing is never tested.** Every read and write goes through `memcpy` in
  `drg_mem_load_*` and `drg_mem_store_*` of `include/drogen_rt.h`, so the emitted unit
  performs no aliasing access of its own and `-fstrict-aliasing` cannot change its meaning.
  `slice-sub` and `slice-set` add no aliasing access; they compose the same helpers.
- **Only unsigned narrowing.** The 64 bit to 32 bit narrowing of section 3.3 goes through
  the unsigned carrier helpers, so the unit contains no signed overflow, and `-std=c99 -Wall
  -Wextra -Werror` accepts it without a suppression.
- **`drg_trap` is the only abort path.** Every refusal of section 3.2 reaches `drg_trap`
  before the access, which writes one line to standard error and calls `abort()`.

### 7.4 Parity obligation

For every program in the conformance set of section 8, the WebAssembly build and the strict
C99 build MUST agree on the returned value of a successful run, on the absence of a trap for
a successful run, and on the presence of a trap at the same source operation for a failing
run. They need not agree on the trap text, because the WebAssembly backend has none, but the
C99 text MUST be the message of section 3.2.

## 8. Conformance and Verification Plan (Planned, #172)

The plan is three groups, run against both backends unless a group says otherwise. The
fixtures that exist today are `tests/conformance/fixtures/pos-pointer-arith.drg`, the
negative fixture `neg-pointer-arith-effect.drg`, and the runtime pair
`examples/pointer_arith_demo.drg` with its
`tests/conformance/run_pointer_arith_demo_wasm.mjs` and `run_pointer_arith_demo_c99.c`
runners, which pin the `walk-array`, `negative-index`, `ptr-diff`, `unchecked-wrap`,
`slice/sub-range`, `sub-empty`, `oob-high`, `oob-guard`, `sub-range-reversed`, and
`sub-range-high` cases below. The `align-ok` and `sub-mut-set` cases wait on `ptr-align-ok`,
`(mut-slice T)`, and `slice-set`, as do the `set-immutable` and `set-index-high` negatives.

### 8.1 Positive cases

| Case | Program shape | Expected value |
| --- | --- | --- |
| `ptr-arith/walk-array` | an `(array i32 4)` in the arena, walked by `ptr-add` from the first element | the sum of the four elements |
| `ptr-arith/walk-struct` | a `(struct (a i32) (b i64))` array walked by `ptr-add` | proves `step(T)` is 16 and not the size of one field |
| `ptr-arith/negative-index` | `(ptr-add p -1i32)` from the second element | the first element |
| `ptr-arith/one-past-end` | `(ptr-add p 4i32)` on a four element array, compared and never dereferenced | no trap |
| `ptr-arith/ptr-diff` | two cursors of the same slice, `(ptr-diff a b)` | exact signed element distance, both signs |
| `ptr-arith/align-ok` | `(ptr-align-ok p)` on an aligned pointer, a null optional pointer, and a raw cast of a misaligned address inside an `unsafe` block | `#t`, `#f`, `#f` |
| `ptr-arith/unchecked-wrap` | `(ptr-add-unchecked p n)` inside a `(unsafe ...)` block | the low 32 bits of the 64 bit result on both backends |
| `slice/sub-range` | `(slice-sub s 1i32 3i32)` over a four element slice | `slice-len` returns 2 and `slice-get 0` returns element 1 |
| `slice/sub-empty` | `(slice-sub s 2i32 2i32)` | length 0 and no trap on any access |
| `slice/sub-mut-set` | `(slice-set (slice-sub m 1i32 3i32) 0i32 7i32)` | the write lands at element 1 of the source region |

### 8.2 Negative cases

Each negative case has a fixture and an expected diagnostic or trap record, in the style of
the existing `tests/conformance/fixtures/neg-*.expected` files:

| Case | Shape | Expected |
| --- | --- | --- |
| `ptr-arith/oob-high` | `(ptr-add p 1000i32)` past the memory size | trap `ptr-add: out of bounds` |
| `ptr-arith/oob-guard` | `(ptr-add p -1000i32)` below the guard | trap `ptr-add: out of bounds` |
| `ptr-arith/diff-remainder` | two struct pointers 8 bytes apart for a 24 byte struct | trap `ptr-diff: not a whole number of elements` |
| `ptr-arith/unchecked-no-unsafe` | `(ptr-add-unchecked p 1i32)` outside a block | `DRG-E3004` |
| `ptr-arith/unchecked-no-tag` | an unchecked form inside a block of a function that does not declare `unsafe` | `DRG-E3004` at the declaration |
| `ptr-arith/panic-missing` | a checked `ptr-add` in a function declaring only `alloc` | `DRG-E3004` |
| `ptr-arith/count-type` | `(ptr-add p 1i64)` | `DRG-E3003` |
| `slice/sub-range-reversed` | `(slice-sub s 3i32 1i32)` | trap `slice-sub: range out of bounds` |
| `slice/sub-range-high` | `(slice-sub s 0i32 5i32)` over a four element slice | trap `slice-sub: range out of bounds` |
| `slice/sub-range-negative` | `(slice-sub s -1i32 2i32)` | trap `slice-sub: range out of bounds` |
| `slice/set-immutable` | `(slice-set s 0i32 1i32)` on `(slice i32)` | `DRG-E3003` |
| `slice/set-index-high` | `(slice-set m 4i32 1i32)` over a four element view | trap `slice-set: index out of bounds` |

### 8.3 Parity and property cases

1. **Backend parity.** Every positive fixture of section 8.1 runs under the WebAssembly
   runner and the C99 runner and both report the same value. Every trapping fixture reports a
   trap on both, at the same source operation.
2. **Determinism.** Two compilations of one fixture produce byte identical WebAssembly and
   byte identical C99 output, checked the way the reproducible build job of issue #99 checks
   it.
3. **Alignment invariant as a property.** For every element type `T` the conformance set
   covers, a loop that walks a region of `T` with `ptr-add` never trips the alignment trap.
   This is the machine checkable form of section 3.4.
4. **No change to existing bytes.** The existing `slice-len` and `slice-get` fixtures produce
   the same bytes before and after the implementation of #172, and the trap message of
   `slice-get` is unchanged.
5. **Unsafe is additive.** A fixture that uses only checked primitives compiles to the same
   bytes with and without the `unsafe` capability of issue #181 enabled, which is the
   additive requirement [CAPABILITIES.md](CAPABILITIES.md) section 8.5 states.

## 9. Provenance (Planned, #172)

This specification is original cleanroom work released under `AGPL-3.0-or-later`, and it
follows the policy of [CLEANROOM.md](CLEANROOM.md). The element stride rule is the layout
algorithm the repository already fixes in [ABI.md](ABI.md) section 4; the range trap rule is
the out of bounds rule it already fixes in section 3.4; the descriptor is the fat pointer of
its section 5; and the capability gating is the `unsafe` extension of
[CAPABILITIES.md](CAPABILITIES.md) section 8. No third-party source, compiler table, emitter
table, or runtime code was read or copied for any of them, and every sentence of this
document was written for it.

No personal path, no secret, and no credential appears in this document, and it contains no
em-dash.

## 10. Open Questions for the Implementation of #172

These are recorded so the implementation does not have to guess, and none of them blocks the
target specified above.

1. **Whether `slice-sub` carries `panic`.** The implemented `slice-get` traps at runtime while
   declaring `alloc` alone, whereas [ABI.md](ABI.md) section 5.1 gives the planned typed
   pointer operations `alloc panic`. This document specifies `alloc panic` for the new
   primitives so that a trapping primitive always declares `panic`, and leaves the existing
   `slice-get` untouched. A later change that makes the whole view family uniform is a
   separate issue.
2. **The spelling of the slice to pointer conversion.** Section 3.4 uses `slice-ptr` as a
   placeholder for reading the payload word of a descriptor as a typed pointer. Whether the
   surface names that conversion, or offers a dedicated `slice-cursor` form, is left to the
   implementation.
3. **Whether `ptr-diff` needs a same-region check.** Section 2.5 specifies no check, because
   the v0.1 carrier has no region identity. If [ALLOCATORS.md](ALLOCATORS.md) issue #171 later
   gives a region a nameable identity, a checked `ptr-diff` variant could be added without
   changing this specification.
4. **The exact numeric comparison order in the WebAssembly emitter.** Section 3.1 fixes the
   order; the choice of `i64.gt_s` against a constant versus a subtract and an unsigned
   compare is an implementation detail and does not change any value or any trap position.

