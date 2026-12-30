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
