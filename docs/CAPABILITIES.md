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
