# Drogen Capability and Effect Lattice

| Field | Value |
| --- | --- |
| Status | Specification and implementation (v0.3) |
| Version | 0.3 |
| License | `AGPL-3.0-or-later` |
| Issues | #74 (io hooks), #75 (fs and env host shims), #76 (ffi declarations) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |

This document is the normative reference for the effect lattice of Drogen v0.3, for the
capability tokens an export carries, and for the two host namespaces `fs` and `env` that
issue #75 adds. It complements the effect tag table of `docs/SPEC.md` section 3.3 and the
host import table of `docs/ABI.md` section 7.1.

The key words MUST, MUST NOT, SHOULD, and MAY are normative.

## 1. The effect lattice

Every `def-fn` and every `def-extern` declares its effect set in the source. An effect tag
that is not listed in the table below is `DRG-E3004`, and so is a call to a function or a
host primitive whose effect the caller does not declare.

| Tag | Rank | Meaning | Satisfied by |
| --- | --- | --- | --- |
| `pure` | 0 | No observable effect at all: no allocation, no host boundary, no panic. | Nothing. `pure` is exclusive. |
| `alloc` | 1 | May allocate from the bump arena or write the linear memory. | `alloc-bytes`, `arena-mark`, `arena-reset`, `mem-pages`, `mem-grow`, the memory primitives, `global-set`, `region-push`, `region-pop`, the view primitives, the `opt` and `res` constructors, and the buffer half of every `fs` and `env` shim. |
| `io` | 2 | May write to the host or terminate it. | `print-i32`, `print-str`, `print-i64`, `print-f64`, `proc-exit`. |
| `ffi` | 3 | May call across a foreign C ABI boundary. | every `def-extern` declaration of issue #76. |
| `fs` | 4 | May read or write a host file. | `fs-read-file`, `fs-write-file`. |
| `env` | 5 | May read the host argument vector or the host environment. | `env-argc`, `env-get-arg`, `env-get-var`. |
| `panic` | 6 | May abort through a checked failure. | `unreachable`, `trap`, the trapping `div` and `rem` opcodes, and the float to integer truncations. |

The rank column is the canonical order of the tags in a function type of the form
`(fn (T...) R (effects ...))`: the checker renders the tags of one function type in that
order, so two equal types always print identically. The order is fixed and new tags are
appended, so the canonical text of a type that names no new tag never changes.

The three rules of `docs/SPEC.md` section 3.3 hold unchanged:

1. `pure` is exclusive: if it is present it MUST be the only tag of the set.
2. The empty set `! ()` is `DRG-E3004`; write `! (pure)`.
3. The effect set of a call MUST be a subset of the declared effect set of the enclosing
   function. A function that calls a host primitive of capability `fs` MUST declare `fs`.

The lattice is therefore a flat set of independent capabilities rather than a hierarchy: a
`! (fs)` function is not thereby an `! (io)` function, and a `! (env)` function is not
thereby a `! (fs)` function. The one composite rule is the buffer rule of section 3: a
buffer shim needs both its namespace capability and `alloc`, because it reads or writes
the linear memory the caller allocated.

## 2. Capability tokens on exports

An export entry of the Core IR `(exports ...)` member is `(name)` or
`(name (capability tag))`. The token a function requires is the first capability of the
list below that its effect set contains:

| Order | Tag | Token |
| --- | --- | --- |
| 1 | `io` | `(name (capability io))` |
| 2 | `ffi` | `(name (capability ffi))` |
| 3 | `fs` | `(name (capability fs))` |
| 4 | `env` | `(name (capability env))` |

A function whose effect set holds none of those four tags exports without a token. A
missing token, a wrong token, and a token on a function that declares no such capability
are all `DRG-E3004`. The surface lowerer writes the token of a surface `(exports ...)`
entry automatically, so a surface program never spells it; a Core IR module does.

## 3. The `fs` host namespace

The two `fs` shims are the whole file system surface of v0.3. They are ordinary Core IR
built-ins: they are spellable bare, as `(fs-read-file p l out cap)`, and through the call
form, as `(call fs-read-file p l out cap)`, and both spellings check, lower, and emit
identically.

| Core IR | Parameters | Return | Effect set | Failure code |
| --- | --- | --- | --- | --- |
| `fs-read-file` | `path-ptr i32`, `path-len i32`, `out-ptr i32`, `out-cap i32` | `i32` | `fs alloc` | `-1i32` |
| `fs-write-file` | `path-ptr i32`, `path-len i32`, `data-ptr i32`, `data-len i32` | `i32` | `fs alloc` | `-1i32` |

- `fs-read-file path-ptr path-len out-ptr out-cap` reads the host file whose path is the
  `path-len` bytes at `path-ptr`, writes at most `out-cap` bytes of it at `out-ptr`, and
  returns the number of bytes it wrote. A file larger than `out-cap` is truncated to the
  capacity the caller declared, never grown behind its back.
- `fs-write-file path-ptr path-len data-ptr data-len` writes the `data-len` bytes at
  `data-ptr` to the host file whose path is the `path-len` bytes at `path-ptr`, creating or
  replacing the file, and returns the number of bytes it wrote.
- Both return `-1i32` when the path cannot be opened, when the host refuses the operation,
  or when either buffer leaves the linear memory of the module. A missing file is an
  ordinary `-1i32`, never a trap: the caller branches on it.
- The path bytes are an opaque host sequence of `path-len` bytes; v0.3 does not require the
  path to be UTF-8 and places no directory semantics on the shim.

## 4. The `env` host namespace

| Core IR | Parameters | Return | Effect set | Failure code |
| --- | --- | --- | --- | --- |
| `env-argc` | none | `i32` | `env` | never |
| `env-get-arg` | `index i32`, `out-ptr i32`, `out-cap i32` | `i32` | `env alloc` | `-1i32` |
| `env-get-var` | `name-ptr i32`, `name-len i32`, `out-ptr i32`, `out-cap i32` | `i32` | `env alloc` | `-1i32` |

- `env-argc` is the number of host arguments the embedding program handed over. It carries
  no buffer, so it needs the `env` effect alone. A C99 unit that was never given an
  argument vector reports `0`.
- `env-get-arg index out-ptr out-cap` copies the `index`-th host argument at `out-ptr` and
  returns the number of bytes it copied. An index below zero or at or above `env-argc` is
  `-1i32`.
- `env-get-var name-ptr name-len out-ptr out-cap` copies the value of the host environment
  variable whose name is the `name-len` bytes at `name-ptr` at `out-ptr` and returns the
  number of bytes it copied. A variable that is not set in the host environment is `-1i32`.
- A value longer than `out-cap` is truncated to the capacity the caller declared, and the
  returned byte count is the truncated length, never the length of the value it came from.

## 5. Byte buffer ownership

Every buffer argument of an `fs` or `env` shim is one `(offset, capacity)` pair of `i32`
word offsets into the linear memory of the module, the same flat address space the memory
primitives of `docs/ABI.md` section 3 address.

- The caller owns every buffer. A shim never allocates, never grows the memory, and never
  returns a pointer into memory the caller did not name.
- A buffer that leaves the linear memory of the module is refused with `-1i32` on the shim
  side: the host checks the range against the size of the memory before it touches a byte,
  so a bad range is an error value and never a trap or an out of bounds access.
- The return value of a shim is the byte count it actually transferred, so a caller learns
  how much of a buffer was filled without a second call.
- The ownership rule mirrors the io hooks of issue #74: the host reads or writes the buffer
  for the duration of the call only, and the caller may reuse the buffer as soon as the
  shim returns.

## 6. Backend mapping

| Core IR | WebAssembly import | C99 helper |
| --- | --- | --- |
| `fs-read-file` | `env.fs_read_file`, `(i32 i32 i32 i32) -> i32` | `drg_fs_read_file` |
| `fs-write-file` | `env.fs_write_file`, `(i32 i32 i32 i32) -> i32` | `drg_fs_write_file` |
| `env-argc` | `env.env_argc`, `() -> i32` | `drg_env_argc` |
| `env-get-arg` | `env.env_get_arg`, `(i32 i32 i32) -> i32` | `drg_env_get_arg` |
| `env-get-var` | `env.env_get_var`, `(i32 i32 i32 i32) -> i32` | `drg_env_get_var` |

### 6.1 WebAssembly

The WebAssembly backend emits one `env.<name>` function import per referenced shim, through
the same Import section mechanism as the io hooks of issue #74 and the extern declarations
of issue #76. The Import section therefore holds the referenced io hooks first, then the
referenced shims in the canonical table order `fs_read_file`, `fs_write_file`, `env_argc`,
`env_get_arg`, `env_get_var`, and then the referenced externs, so the import indices are
deterministic and a defined function index shifts past the number of imports.

The shims named in the table below hand the host a byte range of the linear memory, so a
module that uses one of them writes the Memory section and exports the memory as the name
`memory`. `env-argc` carries no pointer and needs neither.

| Shim | Needs the memory export |
| --- | --- |
| `fs-read-file` | yes |
| `fs-write-file` | yes |
| `env-argc` | no |
| `env-get-arg` | yes |
| `env-get-var` | yes |

A module that references no shim writes no Import entry, no memory export, and no shim
call, so its bytes are identical to the bytes it had before issue #75. The WebAssembly text
of the module declares the same imports with their result type, for example
`(import "env" "fs_read_file" (func $fs_read_file (param i32 i32 i32 i32) (result i32)))`.

### 6.2 C99

The C99 backend reaches the helpers of `include/drogen_rt.h` listed in the table above.
Each helper is `static inline` and carries `DRG_MAYBE_UNUSED`, so a unit that never reaches
one of them still compiles clean under `-std=c99 -Wall -Wextra -Werror`. The embedding
program hands the argument vector over with `drg_set_argv(int argc, char **argv)`; until it
does, `drg_env_argc` answers `0` and every `drg_env_get_arg` answers `-1`.

### 6.3 Determinism

Both backends answer exactly the same values for the same host state, which
`tests/conformance/run_fs_env_demo_wasm.mjs` and `tests/conformance/run_fs_env_demo_c99.c`
pin for `examples/fs_env_demo.drg`: the same write-then-read round trip, the same `-1` for a
missing file, the same argument count, and the same `-1` for an absent variable.

## 7. Related documents

- [ABI.md](ABI.md) section 7 for the host import table and the hook names.
- [SPEC.md](SPEC.md) section 3.3 for the effect tag rules of the surface language.
- [ARCHITECTURE.md](ARCHITECTURE.md) for the compiler stage that checks each effect.
- [FFI.md](FFI.md) for the `ffi` boundary and the C ABI declarations of issue #76.
- [BACKEND_WASM.md](BACKEND_WASM.md) and [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the
  emitted artifacts.

## 8. Extension: Unsafe Capability and Blocks (Stage 2, #181)

**Stage 2 of #181 is implemented.** Sections 1 to 7 describe the checks that ship today and
stay exactly as written. This section is the normative target for the follow up work: an
explicit `unsafe` capability tag, a `(unsafe ...)` block, a checker diagnostic for every
operation that leaves the checked region, and a query hook that lists them.

The stage 1 implementation lands the `unsafe` capability tag of section 8.1 at rank 7 in
the surface and Core IR effect tables, the `(unsafe ...)` block of section 8.3 as a lexical
expression form of the surface lowerer, the two declaration diagnostics of section 8.4 (a
block inside a function that does not declare `unsafe`, and a declared `unsafe` that no
block and no call to an `unsafe` function needs), and the `unsafe` member of the `drogen
query` record of section 8.5.

The stage 2 implementation gives three of the five operation kinds of section 8.2 a surface
spelling and gates them: the raw pointer cast, the unchecked index, and the unchecked
pointer arithmetic of `docs/POINTER_ARITH.md` section 2.7. The spellings are provided by
the language, the way the linear memory and typed pointer primitives are:

    (unsafe-cast T x)                 the raw pointer cast of section 8.2
    (unchecked-get ptr Name idx)      the unchecked index of section 8.2
    (unchecked-set ptr Name idx val)
    (ptr-add-unchecked p n)           the unchecked pointer arithmetic of section 8.2
    (ptr-sub-unchecked p n)

The cast reinterprets one i32 address word between an integer address and a typed pointer,
so it lowers to the one `raw-cast` instruction, which carries the `unsafe` effect and emits
the operand and nothing else on both backends. An unchecked index is the array access of
`docs/ABI.md` section 4.2 without its bounds trap: it lowers to the element address
arithmetic and the `mem-load` or `mem-store` transfer of the element type, so no backend
gains an opcode. Each of the three forms outside a `(unsafe ...)` block is `DRG-E3004`, and
a query block of section 8.5 now reports the kinds it holds. A bit punned read and an
inline intrinsic are the work of a later stage of #181, so their two kind spellings of
section 8.5 are still reported by no block.

Every rule below is written so that a future implementation can land each part from small to
large without changing a single byte of the output of a program that uses no unsafe
operation.

### 8.1 The `unsafe` capability tag

The tag `unsafe` is appended to the effect table of section 1 at rank 7, after `panic` at
rank 6, so the canonical order of the existing tags and the canonical text of every existing
function type are unchanged.

| Tag | Rank | Meaning | Satisfied by |
| --- | --- | --- | --- |
| `unsafe` | 7 | May perform an operation that the checker cannot prove safe. | the operations of section 8.2 inside a `(unsafe ...)` block of section 8.3. |

The lattice rules of section 1 hold unchanged, and the tag is independent of every other
row:

- `unsafe` is not implied by `ffi`, by `alloc`, or by `panic`. A module that calls a foreign
  function, allocates from the arena, or aborts through a checked failure still needs no
  `unsafe`, and a module that needs `unsafe` gains no `ffi`, `alloc`, or `panic` tag from it.
  The lattice stays the flat set of independent capabilities that section 1 fixes.
- `unsafe` does not imply any other tag, and it does not remove a requirement. A raw cast
  inside a block that still calls an extern MUST declare `ffi`, and one that still writes the
  linear memory MUST declare `alloc`.
- `pure` remains exclusive: a declared set that holds both `pure` and `unsafe` is
  `DRG-E3004`, by rule 1 of section 1.
- The export token table of section 2 is unchanged. `unsafe` is not one of the four tokens,
  so a function whose effect set holds only `unsafe` still exports without a token.
- Existing behavior is unchanged. A function that names no unsafe operation declares no
  `unsafe`, and its surface text, its Core IR, its diagnostics, and the bytes emitted for it
  are exactly what v0.3 produces.

### 8.2 Operations that require `unsafe`

The five operation kinds below are the whole closed set that the `unsafe` capability exists
for. Each one is a static property of the source form, never inferred from a value, and each
one MUST appear inside a `(unsafe ...)` block of section 8.3.

| Operation kind | Spelling | Why it needs `unsafe` |
| --- | --- | --- |
| raw pointer cast | a cast between an integer address and a pointer, or between `(ptr A)` and `(ptr B)` | the checker cannot relate the resulting address to the extent or the alignment of the type it names. |
| unchecked indexing | an array or slice index that the checker cannot prove inside the extent | the bounds rule of `docs/ABI.md` section 3.4 stops being enforced at the static level, so the program asserts the proof it did not give. |
| unchecked pointer arithmetic | a pointer offset that skips the range check of `docs/POINTER_ARITH.md` section 2.3 and wraps the carrier modulo 2^32 | the guard and extent check of that section is what keeps the result inside the linear memory, so the program asserts the bound it did not prove. |
| bit punned memory | reinterpreting the bytes of a region of one type as another type, for example a `f32` word read as an `i32` | the two types of `docs/ABI.md` section 2 have different validity and alignment rules, so the reinterpretation is a claim the checker cannot verify. |
| inline intrinsic | an inline C or Wasm intrinsic emitted into the body, for example a direct load, store, or byte operation of the target | the operation bypasses the effect and bounds rules of the Core IR and reaches the machine or the instruction set directly. |

Each kind names the document that fixes its semantics:

- Raw pointer casts and unchecked indexing are only fully meaningful once typed pointers
  exist. The planned pointer rule of `docs/ABI.md` section 5.1 (#169) fixes the alignment,
  extent, and null invariants such a cast claims, and the `unsafe` block is where a program
  takes responsibility for the claim it could not prove.
- Bit punned memory follows the scalar types and the alignment rules of `docs/ABI.md`
  section 2 and section 3.5. A punned read or write is still bound by the alignment and out
  of bounds rules, so `unsafe` widens what the checker accepts without widening what the
  runtime tolerates.
- Inline intrinsics are a private, target specific escape hatch. The boundary types and
  declaration rules of `docs/FFI.md` section 9 (#182, planned) govern any signature an
  intrinsic carries, and an intrinsic never becomes a way to spell an extern without the
  `ffi` tag.

An operation that the checker proves safe needs no `unsafe` and gains nothing from it: an
in bounds index, a cast that preserves alignment and extent, and a typed pointer dereference
of `docs/ABI.md` section 5.1 all check as they do today.

### 8.3 The `(unsafe ...)` block and function level declaration

An unsafe block is the surface form

    (unsafe EXPR ...)

Its body is a sequence of expressions in the same scope and with the same value and result
as a `(do ...)` block of the surface language. The block is the lexical scope of the
capability: an operation of section 8.2 is inside the unsafe region exactly when it is
written inside the body of a `(unsafe ...)` form, at any depth, including inside a nested
closure that the block encloses.

Rules:

- A `def-fn` whose body contains a `(unsafe ...)` form MUST list `unsafe` in its declared
  effect set, as in

      (def-fn raw-word ((p (ptr f32))) -> i32
        ! (alloc unsafe)
        (unsafe (bit-pun i32 p)))

  The declaration is the only way a function acquires the capability; the block never adds
  the tag on its own, and the `unsafe` tag on a function whose body holds no unsafe
  operation and no call to an `unsafe` function is `DRG-E3004`, the same way a declared `fs`
  tag without a file operation is today.
- Blocks nest. An inner `(unsafe ...)` inside an outer one is accepted and has no effect on
  the declared set, because one declaration covers the whole body.
- `unsafe` is a lease on the four checks above and nothing else. It never relaxes the effect
  rules: a call to an extern, a host shim, or a trapping opcode inside a block still needs
  its own tag. It never disables the runtime checks that section 5 of this document and
  `docs/ABI.md` section 3.4 fix, so a punned or indexed access that leaves the linear memory
  is still a deterministic trap on both backends.
- A `def-extern` needs no `unsafe` for its own declaration; the `ffi` tag of section 1
  covers the call. `unsafe` is required only where the module itself performs one of the
  five operations.
- A function that declares `unsafe` and is called from a function that does not is
  `DRG-E3004`, exactly like a call that is missing any other capability.

### 8.4 Checker diagnostics

- An operation of section 8.2 outside any unsafe block is rejected with `DRG-E3004`, and the
  diagnostic names the operation kind, the enclosing symbol, and the span of the operation.
  The code is the existing capability code of section 1, so a program never sees a new
  diagnostic class for this extension.
- A `(unsafe ...)` block inside a function that does not declare `unsafe` is `DRG-E3004` at
  the declaration, reported before any operation inside the block is checked.
- Silent propagation is forbidden. The checker MUST NOT infer `unsafe` from a body, MUST NOT
  widen the declared set of a caller to admit a callee, and MUST NOT accept an unsafe
  operation because a sibling function, a module level default, or a build setting declares
  the tag. Capability always flows through the declared set of the calling function, by rule
  3 of section 1.
- The rendered function type lists `unsafe` last, at rank 7, so two equal types still print
  identically and the canonical text of a type that names no `unsafe` is unchanged.

### 8.5 The `drogen query` auditability hook

`drogen query <file> [--format json|sexp]` of issue #78 prints the deterministic metadata
record of a module: `module`, `kind`, `module_sha256`, `exports`, and `functions`. The
extension adds exactly one member, `unsafe`, and moves nothing else.

| Member | Shape | Meaning |
| --- | --- | --- |
| `unsafe` | `{"blocks": [...], "functions": [...]}` | every unsafe block and every `unsafe` function of the module, in source order. |

- `blocks` holds one entry per `(unsafe ...)` form of section 8.3: the name of the enclosing
  function, the source span of the form, and the operation kinds of section 8.2 the block
  contains, in the canonical order `raw-pointer-cast`, `unchecked-index`,
  `unchecked-pointer-arithmetic`, `bit-pun`, `inline-intrinsic`. Kinds are spelled as the
  table of section 8.2 spells them and are
  listed once each, so a block with three raw casts reports one kind.
- `functions` holds one entry per `def-fn` whose declared effect set contains `unsafe`, with
  the function name and its effect list rendered in the rank order of section 1, so `unsafe`
  is last.
- The member is deterministic. Its entries are ordered by source span, never by a hash table
  or a file system listing, so two runs over the same source produce the same bytes in both
  `--format json` and `--format sexp`, the way `module_sha256` already does today.
- The member is omitted when the module holds no unsafe block and no `unsafe` function. A
  program that uses no unsafe operation therefore queries byte for byte as it does today, and
  its `module_sha256` is unchanged.
- The hook is read-only and reports, it never judges: it neither rewrites a file nor emits a
  diagnostic, and a program that has no unsafe operation queries clean.

The member makes the whole unsafe surface of a program answerable without reading its
bodies: an auditor calls `drogen query` and receives every place a program leaves the checked
region, which is the property the `unsafe` tag of section 8.1 exists to make visible.

### 8.6 Interactions with the other planned specifications

The extension is additive, so every planned document composes with it without a rewrite of
what it already states.

| Specification | Interaction |
| --- | --- |
| `docs/FFI.md` section 9 (#76, #182) | A cross boundary call keeps the `ffi` tag of section 1 and needs no `unsafe`; only a body that itself performs an operation of section 8.2 needs it. |
| `docs/OWNERSHIP.md` (#180) | Ownership, move, and borrow rules stay in force inside an unsafe block: a block never leaks an owner, never makes a use after move legal, and never moves a value twice. |
| `docs/CORE_IR.md` section 4.8 (#179) | A `(defer expr)` inside a block runs at the same scope exit as it does outside, in last-in-first-out order, and the block adds no scope of its own to defer. |
| `docs/ABI.md` section 5.1 (#169) | Typed pointers are the type the raw cast of section 8.2 casts from and to; a cast that the alignment and extent rule can still prove safe needs no `unsafe`. |
| `docs/COMPTIME.md` (#176) | A compile-time form is evaluated before the operation kinds of section 8.2 apply, and a `(unsafe ...)` that survives evaluation is still checked by the rules of section 8.4. |
| `docs/TRAITS.md` and `docs/DYN_TRAITS.md` (#173) | An `unsafe` capability is an ordinary effect tag in an effect bound; a trait method whose bound names `unsafe` is callable only from a function that declares it, and a dynamic dispatch checks the declared set the same way. |

- The interaction with #182 is the sharpest one. A `(def-extern ...)` declaration of section 1
  is a claim about a signature, and `ffi` is the tag that pays for the call; `unsafe` pays for
  the module performing a raw cast or a punned read. A body that both calls an extern and casts
  its argument declares `ffi unsafe`, and neither tag substitutes for the other.
- The interaction with #180 is no interaction at all, by design. An unsafe block is not an escape
  from the move checker, because the two checkers answer different questions: ownership proves
  the value is used correctly, and `unsafe` only records that the program accepted a proof it
  did not give.
- The interaction with #179 keeps the scope of a deferred expression exactly where the surface
  language puts it. A `(unsafe ...)` block is a lexical scope for the capability of section
  8.1 and not a scope for `defer`, so a defer written inside a block is registered on the
  enclosing `def-fn` scope, as it is today.
- The interaction with #176 keeps compile-time evaluation out of the escape hatch. A form
  that a `(comptime ...)` evaluates away leaves no unsafe operation behind and therefore
  needs no `unsafe` tag in the declared set.

### 8.7 Verification plan

The extension is accepted only when all four of the following hold. No Lisp build and no test
is run for this document, because the change is documentation only; the plan below is the
acceptance gate of the implementation that #181 will land.

1. Checker diagnostics. Negative fixtures pin the rejections of section 8.4: a raw cast, an
   unchecked index, a bit punned read, and an inline intrinsic each outside a block are
   `DRG-E3004` with the operation kind, the enclosing symbol, and the span in the diagnostic;
   a block inside a function that does not declare `unsafe` is `DRG-E3004` at the declaration.
   No new diagnostic code is introduced, so the table of `docs/DIAGNOSTICS.md` section 5 keeps
   its shape.
2. Query determinism. `drogen query` over a fixture that holds unsafe blocks is run twice and
   the two outputs are compared byte for byte in both `--format json` and `--format sexp`; the
   `unsafe` member of section 8.5 lists the same blocks in the same order both times, and it
   is absent from a fixture that holds no unsafe operation.
3. Safe program zero-byte-change invariance. Every example of `examples/` is built with
   `drogen build --target wasm` and `--target c` before and after the extension lands, and the
   two artifacts of each example are compared byte for byte. Every artifact, every diagnostic,
   and every query record of a program that uses no unsafe operation is unchanged, which is
   the promise section 8.1 makes.
4. Effect canonicalization. The rendered function type of a set that holds `unsafe` lists the
   tag last, at rank 7, and the rendered type of a set that does not is the same string as
   before the extension.

### 8.8 Provenance and license

This section is original work of the Drogen project under the `AGPL-3.0-or-later` license of
the front matter of this document. No third party source, table, wording, or runtime code was
consulted while writing it. The rules of section 8 are derived only from the documents this
repository already holds: the effect table and the canonical rank order of section 1, the
bounds and alignment rules of `docs/ABI.md` sections 2, 3.4, 3.5, and 5.1, and the diagnostic
table of `docs/DIAGNOSTICS.md`. The vocabulary used here, an `unsafe` capability tag and a
`(unsafe ...)` block, is generic engineering vocabulary that many languages share, and the
rules this section fixes were written for the Drogen effect lattice rather than adapted from
any other implementation.
