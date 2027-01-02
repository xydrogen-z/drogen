# Deterministic FFI Declarations and C ABI Binding (v0.1)

This document specifies the explicit, effect-gated foreign function interface of Drogen
v0.1, implemented by issue #76. A program reaches a foreign or host function only through a
`def-extern` declaration, and every call site is checked statically for the `ffi` effect.

## 1. Surface declaration

The single canonical spelling is:

    (def-extern name ((p1 T1) (p2 T2) ...) -> R ! (ffi))
    (def-extern name ((p1 T1) (p2 T2) ...) -> R ! (ffi) "c_symbol_name")

- `name` is the Drogen name used by calls inside the module.
- The parameter list is a parenthesized list of `(name type)` pairs, exactly like `def-fn`.
- `R` is the return type.
- The effect set MUST contain `ffi`. The checker rejects a `def-extern` without `ffi` with
  `DRG-E3004`.
- The optional trailing string is the explicit C symbol name. When it is omitted the C
  symbol is `drg_ext_<sanitized name>`, where every character that is not an ASCII letter,
  digit, or underscore becomes an underscore. For example, the default symbol of `ext-add`
  is `drg_ext_ext_add`.
- An explicit C symbol is emitted verbatim, so it can name an existing C function such as
  `drogen_c_mix` without a prefix.
- Two externs with the same name, or an extern whose name collides with another declaration
  in the module, are rejected with `DRG-E3003`.

Example:

    (def-extern ext-mix ((a i32) (b i32)) -> i32 ! (ffi) "drogen_c_mix")

## 2. Allowed C ABI types

The parameter and return types of a `def-extern` are restricted to the C ABI types below.
Any other type, including `str`, `bytes`, `(slice T)`, `(opt T)`, `(res T E)`, `(fn ...)`,
structs, arrays, and enums, is rejected with `DRG-E3003`.

| Core IR type | C99 type | WebAssembly type |
| --- | --- | --- |
| `i32` | `int32_t` | `i32` |
| `i64` | `int64_t` | `i64` |
| `u32` | `uint32_t` | `i32` |
| `u64` | `uint64_t` | `i64` |
| `f32` | `float` | `f32` |
| `f64` | `double` | `f64` |
| `bool` | `int32_t` | `i32` |
| `unit` | `void` | no result |

Pointers, fat pointers, ownership transfer, and borrow annotations are planned. They are
not part of the v0.1 subset and are rejected rather than silently mapped to an integer. The
planned spelling is an explicit pointer type applied to one ABI type, with an explicit
ownership marker; until that type exists no surface source can spell a pointer across the
FFI boundary.

## 3. Ownership rules

The v0.1 ABI passes only plain scalar values by value. A call copies its arguments and
returns a copy of its result, so neither side hands the other an owning handle:

- The caller retains ownership of every argument value.
- The callee returns an unowned value; no destructor or `free` is implied.
- No allocation crosses the boundary and no linear memory address is passed.
- A module never stores a foreign value in a global or returns it indirectly through a
  pointer; pointers are planned and not part of v0.1.

Because every value is a copy of a scalar with no hidden allocation, an extern call cannot
leak or double free, and deterministic output is preserved.

## 4. Effect requirement

The `ffi` effect is mandatory in two places:

1. The `def-extern` declaration itself MUST carry `ffi` (`DRG-E3004` when it does not).
2. Every function that calls an extern MUST declare `ffi` in its own effect set.
   Calling an extern from a `pure`, `alloc`, `io`, or `panic` function is rejected with
   `DRG-E3004`, the same rule every effect tag follows.

An exported function that declares `ffi` carries the matching capability token in its
Core IR export entry, exactly like an exported `io` function.

## 5. Core IR lowering

A `def-extern` lowers to one entry of the module `(externs ...)` member:

    (externs
      (extern ext-mix
        (params (a i32) (b i32))
        (ret i32)
        (effects ffi)
        (symbol "drogen_c_mix")))

The extern name is registered as a callable signature in the module, so a call lowers to
the ordinary `(call ext-mix a b)` instruction with the declared return type. A module with
no `def-extern` member emits no `externs` member, so every non-FFI module lowers to the
same Core IR bytes it did before issue #76.

## 6. Backends

### 6.1 C99 backend

When a module declares at least one extern, the C99 backend emits one deterministic
prototype immediately after `#include "drogen_rt.h"`:

    extern <c-return-type> <c-symbol>(<c-parameter-list>);

A call to an extern lowers directly to `<c-symbol>(<arguments>)`. A module with no externs
emits no prototype and is byte identical to its pre-FFI output.

### 6.2 WebAssembly backend

An extern that is referenced by at least one function emits one function import from module
`env` whose field name is the extern C symbol:

    (import "env" "drogen_c_mix" (func $drogen_c_mix (param i32 i32) (result i32)))

Only referenced externs are imported, in declaration order. An extern that is declared but
never called emits no import, so an unreferenced declaration does not change the module
bytes. A module with no externs emits no Import section and stays byte identical to its
previous output.

## 7. Diagnostics

| Code | Condition |
| --- | --- |
| `DRG-E3002` | A `def-extern` has extra trailing elements or a call passes the wrong number of arguments. |
| `DRG-E3003` | Non-ABI parameter or return type, malformed declaration, or duplicate extern name. |
| `DRG-E3004` | Missing `ffi` on the `def-extern`, or a caller that does not declare `ffi`. |

## 8. Conformance

`tests/conformance/ffi/ffi_demo.drg` declares an extern bound to `drogen_c_mix`, and both
`run_ffi_demo_wasm.mjs` (supplying `env.drogen_c_mix`) and `run_ffi_demo_c99.c` (linked
with the C implementation in `ffi_helper.c`) assert the same results on both backends.

## 9. Extended FFI: Structs, Views, and Callbacks (Implemented, #182)

**Implemented (#182).** Sections 1 to 8 describe the scalar-only behavior of v0.1, which
remains byte-identical for every scalar-only `def-extern` module and every non-FFI module.
This section documents the implemented extensions for C-compatible structs by value, typed
and nullable pointers, slice and string view descriptors, explicit NUL-terminated copy
helpers, and C callback function pointers. Section 9.5 (header binding generator/exporter)
is tracked separately under #183.

Every rule below preserves byte-identical output for existing v0.1 scalar-only modules.

### 9.1 Structs by value and typed pointers (#169, #170, #182)

A C-compatible `struct` is one whose fields are all scalar ABI types of section 2, view
descriptors of section 9.2, typed or nullable pointers, or another C-compatible struct,
recursively (with cycle checking). Its layout is the struct layout of `docs/ABI.md` section
4.1 with `MAX_ALIGN = 8`: fields in declaration order, no packing and no reordering, every
padding byte zero, and the trailing padding part of the type. Structs containing enums,
arrays, `(res T E)`, non-pointer `(opt T)`, `(fn ...)`, or `(closure ...)` are rejected
with `DRG-E3003`.

Two spellings cross the boundary:

| Spelling | Meaning | Carrier |
| --- | --- | --- |
| `T` where `T` is a C-compatible `struct` | the value is passed or returned by value | the aggregate/sret rule of `docs/ABI.md` section 6.5 |
| `(ptr T)` and `(mut-ptr T)` | a typed pointer to one value of `T` (`u8` and `i8` byte lanes allowed) | one 32-bit word (`i32` / `int32_t`), never an aggregate |
| `(opt (ptr T))` and `(opt (mut-ptr T))` | a nullable typed pointer (`opt` layout of `docs/ABI.md` section 4.4) | one 32-bit word (`i32` / `int32_t`) offset of the tagged union |

By value, the aggregate rule of `docs/ABI.md` section 6.5 applies unchanged: a struct
parameter crosses as an `i32` linear memory offset (accepting either the struct type or an
`i32` address from `stack-alloc` / `alloc-bytes`), never a raw C struct, and a struct
return uses the sret rule: the caller supplies the destination address as the first `i32`
parameter, the callee returns `unit` (`void`), and the compiler checks the resulting arity
with `DRG-E3002`.

By pointer, the alignment and bounds rules of `docs/ABI.md` section 5.1 apply. The runtime
helpers `drg_opt_ptr_is_some` and `drg_opt_ptr_unwrap` in `include/drogen_rt.h` enforce
valid tag (`0` or `1`), non-null payload, linear memory bounds, and natural alignment,
trapping deterministically before any byte moves. Non-pointer option types such as `(opt i32)`
and result types `(res T E)` are rejected with `DRG-E3003`.

### 9.2 Slice and string view descriptors

`str`, `bytes`, and `(slice T)` cross the boundary only as the explicit descriptor struct
of `docs/ABI.md` section 5, which is the `{ ptr, len }` ABI struct:

| Offset | Field | Type | Meaning |
| --- | --- | --- | --- |
| 0 | `ptr` | `u32` | byte offset of the first element in linear memory |
| 4 | `len` | `u32` | byte count for `str` and `bytes`, element count for `(slice T)` |

Size 8, alignment 4, little-endian words. The C99 side spells the same two fields as a
struct of two `uint32_t` members, matching `drg_fat_ptr` in `include/drogen_rt.h`. The
descriptor is a value of the boundary and never a pair of registers, so both backends agree
byte for byte.

Rules:

- `len` is authoritative. No transfer reads or writes byte `len`, and a zero byte inside
  the range is data, not a terminator. The ABI NEVER assumes, appends, or requires a NUL
  terminator, and it never derives a length from one.
- For `str`, `len` is a byte count of UTF-8, and a descriptor that does not hold valid UTF-8
  traps before the callee sees it. For `bytes`, `len` is a byte count of uninterpreted data.
  For `(slice T)`, `len` is an element count and the byte extent is `len * stride` by the
  stride rule of `docs/ABI.md` section 4.2.
- When `len` is `0`, `ptr` MAY be `0`. When `len` is greater than `0`, `ptr` MUST be
  non-zero and the extent MUST lie inside the region that owns the data.
- A write through a view is not expressible through the descriptor. A mutable buffer crosses
  the boundary as `(mut-ptr T)` of section 9.1 or as an explicit `(mut-slice T)` once that
  type exists, never by silently widening the descriptor.
- A descriptor is a borrow. It MUST NOT outlive the region it points into, following
  `docs/CORE_IR.md` section 3.5 and the ownership rules of section 9.4.

Explicit copy helper rule. Some C functions require a NUL-terminated `const char*`. For
these, the caller MUST copy the bytes into a fresh buffer and append the terminating zero
byte itself; the ABI never appends one on the caller's behalf, and a caller that passes the
descriptor's `ptr` as a `const char*` is a bug, not a shortcut. The planned helper has the
shape

    (def-extern drg-cstr-copy ((s str)) -> (mut-ptr u8) ! (ffi) "drg_cstr_from_str")

It copies exactly `len` bytes, writes one zero byte after them, and returns a buffer owned by
the caller under section 9.4, so the caller releases it with the matching explicit free
helper. A zero-length string yields a one-byte buffer holding only the terminator. The
helper name and symbol are indicative; the normative rule is the explicit copy plus explicit
release, never an implicit terminator.

### 9.3 C callback function pointers

A callback passed to C is declared with an explicit signature, so its trampoline is known
without inference:

    (def-callback compare ((a i32) (b i32)) -> i32 ! (ffi))
    (def-extern sort-ptrs ((xs (ptr i32)) (n u32) (cmp (callback compare))) -> unit ! (ffi))

- The optional trailing string on `def-callback` is the explicit C symbol name, with the same
  defaulting rule as section 1.
- Every `def-callback` MUST carry `ffi`; a declaration without it is rejected with
  `DRG-E3004`, exactly like a `def-extern`. The callback may run at any time while C holds
  the pointer, so the effect is a static property of the signature and never inferred from
  the body.
- The compiler emits one static trampoline per callback symbol. The trampoline has the C
  calling convention of `docs/ABI.md` section 6, unpacks the C arguments into the argument
  carriers of section 2, calls the named Drogen function, and returns the result unchanged.
  Because the trampoline is generated and not source, the C side sees an ordinary function
  pointer of the matching C signature.
- No implicit closure capture across the C boundary. The callback names a top-level function
  and captures nothing. A `(fn ...)` value, an environment record of `docs/ABI.md` section
  6.7, or any value that reads a local of the caller is rejected with `DRG-E3003`, because no
  environment is transferred with the function pointer. State the callback needs is passed
  explicitly as an argument, for example as a `(mut-ptr T)` to a context struct.
- A callback parameter or return type is limited to the scalar ABI types of section 2, the
  descriptors of section 9.2, and the typed pointers of section 9.1. An aggregate return
  uses the sret rule.
- Lifetime. A function pointer handed to C is valid for the duration of the calling extern
  unless the declaration says the callee retains it. A callee that stores the pointer and
  calls it after the extern returns is outside the contract, and a program that relies on it
  is not conforming.
- The trampoline only relates to the C ABI type check: a callback that cannot be given a C
  signature is a `DRG-E3003` at the declaration, not at the call site.

### 9.4 Ownership and borrowing at the boundary (#180)

Ownership across the boundary is specified by `docs/OWNERSHIP.md` (#180, planned). Until that
document lands, this section fixes the boundary rules a conforming implementation MUST
satisfy, and it never contradicts the copy semantics of section 3:

- A scalar or aggregate passed by value is copied. The caller keeps its argument and the
  callee returns an unowned value; no destructor is implied for a by-value transfer.
- A typed pointer, a view descriptor, and a callback pointer are borrows. A borrow lasts for
  the duration of the call unless the declaration carries an explicit ownership marker, and a
  borrow that outlives the region that owns the data is a program error, not something the
  runtime repairs.
- Mutation across the boundary happens only through `(mut-ptr T)`. A read-only pointer, a
  `str`, a `bytes`, or a `(slice T)` is never written through the boundary.
- Memory the Drogen side allocates and hands to C, such as the explicit copy of section 9.2,
  stays owned by the Drogen side until it is released with an explicit free extern. Memory a
  C extern returns as an owning handle MUST be named by an ownership marker in the
  declaration, and the releasing call MUST be an explicit extern in the same module.
- Deterministic output is preserved by keeping every release explicit in source. A leak or
  a double free is reported, never silently repaired, and no reference counting or garbage
  collector is introduced by this extension.
- A module never stores a foreign pointer in a global across a call boundary unless the
  declaration says the callee retains it.

### 9.5 C header binding generator and exporter (#183)

The two directions of header binding are planned under #183:

- Import: generate Drogen `def-extern` declarations from a C `.h` header, using only the
  types of section 2 and this section. A declaration whose parameter or return type cannot
  be expressed in the boundary types is reported as a diagnostic and skipped, never guessed.
- Export: emit a C `.h` header for the `def-extern` declarations of a module, with one
  prototype per extern and the descriptor and callback typedefs of sections 9.2 and 9.3, in a
  deterministic order.

The generator and the exporter read the same type mapping, so a header and the declared
bindings cannot drift apart.

### 9.6 Conformance (implemented, #182)

`tests/ffi-ext-tests.lisp` covers C-compatible structs by value and sret returns, typed
pointers `(ptr T)` / `(mut-ptr T)` (including `u8` / `i8` byte lanes), nullable pointers
`(opt (ptr T))`, view descriptors `str` / `bytes` / `(slice T)` (including embedded zero
bytes), explicit NUL copy/free helpers in `include/drogen_rt.h`, `def-callback` trampolines
on both C99 and WebAssembly (including `__indirect_function_table` invocation), negative
diagnostics (`DRG-E3002`, `DRG-E3003`, `DRG-E3004`), emission determinism, and
byte-identity preservation for scalar-only and non-FFI modules.
