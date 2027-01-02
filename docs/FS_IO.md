# Drogen File Descriptor and Directory I/O Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented (#184)** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #184 (this document), #75 (whole-file `fs` shims, implemented), #181 (`unsafe` capability and blocks), #179 (`defer` scope cleanup), #186 (async file I/O follow-up) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CAPABILITIES.md](CAPABILITIES.md), [ABI.md](ABI.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [BACKEND_WASM.md](BACKEND_WASM.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [SPEC.md](SPEC.md), [CORE_IR.md](CORE_IR.md) |
| Implementation state | Implemented on the compiler frontend, Core IR checker, surface lowerer, C99 runtime header (`include/drogen_rt.h`, POSIX and Win32), and WebAssembly backend (`env.fs_*` imports). The 11 streaming built-ins (`fs-open`, `fs-read`, `fs-write`, `fs-seek`, `fs-flush`, `fs-close`, `fs-stat`, `fs-mkdir`, `fs-readdir`, `fs-rename`, `fs-remove`) reuse the `fs` capability tag and `DRG-E3004`/`DRG-E4001` diagnostics, and keep the shipped #75 shims (`fs-read-file`, `fs-write-file`) unchanged. WASI Preview 1 and Preview 2 adapters remain host-embedding mappings specified in sections 6.3 and 6.4. |

This document specifies the design and implementation of issue #184: expanding the whole-file
`fs` surface of issue #75 into a full, capability gated, streaming file descriptor and
directory I/O surface across the C99 backend (POSIX and Win32) and the WebAssembly `env.*`
import boundary (with WASI Preview 1 and Preview 2 host mappings).

[CAPABILITIES.md](CAPABILITIES.md) stays the normative record of the shipped #75 `fs` and `env`
shims (`fs-read-file`, `fs-write-file`, `env-argc`, `env-get-arg`, `env-get-var`). A form that
is not spelled here or in [CAPABILITIES.md](CAPABILITIES.md) is not part of the surface and is
rejected with `DRG-E4001`.

## 1. Purpose and Scope

Issue #75 stopped at the smallest useful file surface: one call reads a whole host file into
a caller buffer and one call writes a caller buffer to a whole host file. That contract
cannot stream a file larger than the buffer, cannot append, cannot list a directory, cannot
delete or rename anything, and cannot distinguish "the file is missing" from "the host
refused the operation", because both are the single value `-1i32`.

Issue #184 lifts that surface to streaming descriptors and directories while keeping the
property that makes the #75 shims usable: the host boundary is explicit in the source, the
buffer is owned by the caller, an ordinary host failure is an ordinary value, and the same
program produces the same answer on every backend.

| Item | In scope for #184 |
| --- | --- |
| Streaming file access | open, read, write, seek, flush, close, append mode, standard streams |
| Directory access | open a directory, list its entries, create a directory, remove a file or directory |
| Metadata and naming | stat, rename, remove, minimal mode flags |
| Error model | one portable `io-error` enum mapped deterministically from POSIX `errno`, Win32 `GetLastError`, and WASI `errno` |
| Capability rule | every new shim is gated by the existing `fs` capability and the existing `DRG-E3004` diagnostic |
| Backends | C99 (POSIX and Win32) through `include/drogen_rt.h`, and WASI Preview 1 and Preview 2 host imports |

The two shims of issue #75 are not redefined and not renumbered. `fs-read-file` and
`fs-write-file` keep their parameters, their `fs alloc` effect set, their `-1i32` failure
value, and their emitted imports (`env.fs_read_file`, `env.fs_write_file`) exactly as
[CAPABILITIES.md](CAPABILITIES.md) section 3 fixes them. A module that uses neither the old
nor the new surface emits the same bytes it emits on `main` today.

## 2. Capability Gating and Checker Rules

### 2.1 The `fs` capability and the new shims

Every form of section 4 is a Core IR built-in of the existing `fs` host namespace, so it
requires the existing `fs` tag of [CAPABILITIES.md](CAPABILITIES.md) section 1 and no new
tag. The effect rank order of that section is unchanged: `pure`, `alloc`, `io`, `ffi`,
`fs`, `env`, `panic`, `unsafe`. No row is added to the table.

| Shim | Effect set | Why |
| --- | --- | --- |
| `fs-open`, `fs-read`, `fs-write`, `fs-seek`, `fs-stat`, `fs-readdir`, `fs-mkdir`, `fs-rename`, `fs-remove` | `fs alloc` | the shim reads or writes linear memory the caller owns |
| `fs-flush`, `fs-close` | `fs` | no buffer crosses the boundary, so `alloc` is not implied |

The buffer rule of [CAPABILITIES.md](CAPABILITIES.md) section 1 holds unchanged: reading or
writing the linear memory is the `alloc` effect, and entering the host file system is the
`fs` effect, and neither substitutes for the other. A function that calls `fs-close` from a
body declaring only `fs` checks clean, and one that calls `fs-close` from a `pure` body does
not.

The two spellings of section 3 of that document hold unchanged as well: a new shim is
spellable bare, as `(fs-read h out cap res)`, and through the call form, as
`(call fs-read h out cap res)`, and both check, lower, and emit identically.

### 2.2 The `DRG-E3004` rejection

A call to any form of section 4 from a function whose declared effect set does not contain
`fs` (and, for the buffered forms, `alloc`) is rejected with `DRG-E3004` and the
`undeclared-effect` text of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3. The rules of
[CAPABILITIES.md](CAPABILITIES.md) section 1 apply without exception:

- A `pure` caller is `DRG-E3004`, because `pure` is exclusive and is satisfied by nothing.
- An `! ()` effect set is `DRG-E3004`; the program writes `! (pure)` or the set it needs.
- The required effect set of a caller MUST be a subset of its declared set. Silent
  propagation is forbidden: the checker MUST NOT widen a caller to admit a callee, MUST NOT
  infer `fs` from a body, and MUST NOT accept a file operation because a sibling function,
  a module level default, or a build flag declares `fs`.
- A declared `fs` tag on a function whose body holds no file operation is not an error, by
  the rule that already governs `fs` today.
- No new diagnostic code is introduced. The registry of [DIAGNOSTICS.md](DIAGNOSTICS.md)
  section 4 and the coverage matrix of section 4.8 keep their shape, and the record carries
  the same prose repair hint that `drogen fix` already turns into the one edit that adds the
  missing tag.

### 2.3 Interaction with `pure`, `unsafe` (#181), and `defer` (#179)

**Interaction with `pure`.** Unchanged: `pure` stays exclusive and never satisfies `fs`.
A `pure` function that reaches a file shim is `DRG-E3004`, and a function whose set holds
`pure` and `fs` together is `DRG-E3004` at the declaration, by rule 1 of
[CAPABILITIES.md](CAPABILITIES.md) section 1.

**Interaction with `unsafe` (#181).** The planned `unsafe` tag of
[CAPABILITIES.md](CAPABILITIES.md) section 8 is independent of `fs`, exactly as section 8.1
requires:

- An unsafe block never grants `fs`. A `(unsafe ...)` body that opens a file still needs
  `fs` in the enclosing declaration, or the call is `DRG-E3004`.
- An `fs` call never needs `unsafe`. The shim bounds checks its own range and reports
  `io-oob` instead of trapping, so no file operation of this document is one of the four
  operation kinds of section 8.2.
- A handle value is an ordinary `i32`. Constructing one, storing it in a buffer, and
  passing it to `fs-read` needs no cast and no `unsafe`. A program that bit puns the handle
  word or indexes a handle array out of bounds needs `unsafe` for that operation, and that
  block does not otherwise change what the runtime tolerates: the shim still answers
  `io-badf` for a handle word that names no live slot.

**Interaction with `defer` (#179).** The planned lexical `defer` of
[CORE_IR.md](CORE_IR.md) section 4.8 is the recommended way to reach deterministic handle
closing, and the two features compose without a special rule:

    (def-fn copy-report ((src i32)) -> i32
      ! (fs alloc)
      (let h (fs-open ...))
      (defer (fs-close h))
      (fs-read h ...))

- `fs-close` has the effect set `fs`, so the deferred expression contributes `fs` to the
  required set of the enclosing function by section 4.8 of that document. The declaration
  therefore MUST list `fs`, or the program is `DRG-E3004`.
- The expanded defer runs on every exit edge, including every early `return` and every
  failing `try` propagation, so the handle is closed on the error path a program forgets.
- A `(defer (fs-close h))` inside an `(unsafe ...)` block of issue #181 is still registered
  on the enclosing `def-fn` scope, because an unsafe block is a lexical scope for a
  capability and not a scope for `defer`.
- Until #179 lands, a program closes handles with an explicit `fs-close` on each path, and
  the rules of section 3.4 still apply.

## 3. Handle Types and Standard Streams

### 3.1 The handle word

A file descriptor and a directory handle share one opaque representation: a non-negative
`i32` word that names a slot of the module's handle table. The handle table is host side
state and is never addressed by the program, so no offset, no file position, and no host
descriptor number is ever visible in portable code.

| Property | Rule |
| --- | --- |
| Invalid handle | `0`, every negative word, and any word past the end of the table is `io-badf`. |
| Identity | A handle is an index plus a generation counter, so a handle word never names a different resource after the slot is reused. |
| Reuse | A word that was closed and whose slot was reused answers `io-badf`, never a fresh descriptor. |
| Capacity | The table holds a fixed, deterministic number of slots (`DRG_FS_MAX_HANDLES`, 64). An open past the capacity answers `io-toomany`. |
| Lifetime | The table is per module instance. Two instances of the same module do not share a handle. |
| Kind | A directory handle is a handle opened with the directory flag of section 4.2, and it is closed by the same `fs-close`. |

A handle word is a plain value. Storing it, passing it, and comparing it need no effect
beyond the operation the caller already declared; using a stale word is an `io-badf` answer
and not a trap.

### 3.2 Standard streams

Three slots are reserved so the standard streams are usable without an open call:

| Constant | Name | Handle | Notes |
| --- | --- | --- | --- |
| `fs-stdin` | standard input | `1` | opened read-only; a seek on it answers `io-range` |
| `fs-stdout` | standard output | `2` | opened write-only; a read on it answers `io-badf` |
| `fs-stderr` | standard error | `3` | opened write-only; a read on it answers `io-badf` |

- `fs-write` on `fs-stdout` and `fs-stderr` and `fs-read` on `fs-stdin` work on every
  backend. On WASI Preview 1 and Preview 2 they are the inherited descriptors `0`, `1`, and
  `2`; on C99 they are the C `stdin`, `stdout`, and `stderr` streams converted to host
  descriptors by the runtime header.
- `fs-close` on a standard stream answers `io-badf` on every backend, so a `(defer (fs-close
  h))` that fires on a path where `h` still names `fs-stdout` is a value, not a shutdown of
  the host standard output.
- `fs-flush` on a standard stream is honoured and answers `io-ok`.
- Handles `1`, `2`, and `3` are never handed out by `fs-open`, and the first handle
  `fs-open` returns is `4`.

### 3.3 Closed and invalid handles

Every shim of section 4 answers `io-badf` for a handle word that names no live slot, and the
answer is the same on both backends. The deterministic table below is total:

| Word | Answer of every handle shim |
| --- | --- |
| a live file handle | the operation runs |
| a live directory handle | `io-badf` for `fs-read`, `fs-write`, `fs-seek`, `fs-flush`, `fs-stat`; `io-ok` for `fs-readdir` and `fs-close` |
| a closed handle or an out of range word | `io-badf` |
| a standard stream word | the rules of section 3.2 |
| `0`, negative | `io-badf` |

### 3.4 Deterministic resource cleanup

1. **Explicit close.** `fs-close` releases the slot and answers `io-ok` on the first call
   and `io-badf` on a second call for the same word. A program that closes a handle twice is
   reporting a bug with a value, never corrupting the host.
2. **Deferred close.** A `(defer (fs-close h))` of issue #179 is the recommended pattern, and
   the defer rules of section 2.3 make the declaration carry `fs`.
3. **Host order at exit.** The host closes every handle still live when `proc-exit` runs, in
   ascending handle order, after flushing every writable handle. The order is specified so a
   test can observe it, and it never replaces an explicit close: a handle the program
   closed itself is not closed twice.
4. **No hidden owner.** No shim of this document allocates a handle on behalf of the program
   and returns nothing: `fs-open` either returns `io-ok` and writes a live word, or returns
   an error variant and writes `0` into the result cell, so a program can never leak a
   handle it does not hold.
5. **No host reclamation knob.** The surface offers no way to hand the handle table to the
   host, no `atexit`, and no finalizer. The two points where a close happens, an explicit
   `fs-close` and the ascending order of point 3, are the whole set.

## 4. API Surface

Every shim below is a Core IR built-in of the `fs` namespace, spelled bare or through the
call form, with the effect set of section 2.1. The return value is an `i32` portable
`io-error` code of section 5: `0` is `io-ok` and every other value is one variant of the
enum. A shim that produces a value writes it as one or more little-endian `i32` words at the
caller's `res-ptr`, and `res-ptr` is a byte range of the linear memory the caller owns.

| Core IR | Parameters | Return |
| --- | --- | --- |
| `fs-open` | `path-ptr i32`, `path-len i32`, `flags i32`, `res-ptr i32` | `i32` |
| `fs-read` | `handle i32`, `out-ptr i32`, `out-cap i32`, `res-ptr i32` | `i32` |
| `fs-write` | `handle i32`, `data-ptr i32`, `data-len i32`, `res-ptr i32` | `i32` |
| `fs-seek` | `handle i32`, `offset i32`, `whence i32`, `res-ptr i32` | `i32` |
| `fs-flush` | `handle i32` | `i32` |
| `fs-close` | `handle i32` | `i32` |
| `fs-stat` | `path-ptr i32`, `path-len i32`, `res-ptr i32` | `i32` |
| `fs-mkdir` | `path-ptr i32`, `path-len i32`, `mode i32` | `i32` |
| `fs-readdir` | `dir-handle i32`, `out-ptr i32`, `out-cap i32`, `res-ptr i32` | `i32` |
| `fs-rename` | `old-ptr i32`, `old-len i32`, `new-ptr i32`, `new-len i32` | `i32` |
| `fs-remove` | `path-ptr i32`, `path-len i32`, `flags i32` | `i32` |

### 4.1 Streaming open, read, write, seek, flush, and close

- `fs-open path-ptr path-len flags res-ptr` opens or creates the host path named by the
  `path-len` bytes at `path-ptr` with the flag bits of section 4.2, writes the handle word
  at `res-ptr`, and answers `io-ok`. The file position starts at `0`, unless the append flag
  is set, in which case every `fs-write` goes to the end of the file.
- `fs-read handle out-ptr out-cap res-ptr` reads at most `out-cap` bytes at the current
  position into `out-ptr`, advances the position by the count, writes the byte count at
  `res-ptr`, and answers `io-ok`. A count of `0` with `io-ok` is end of file and is never an
  error; `io-again` means the caller should retry the very same call with the same buffer.
- `fs-write handle data-ptr data-len res-ptr` writes the `data-len` bytes at `data-ptr` at
  the current position, advances the position by the count actually written, writes that
  count at `res-ptr`, and answers `io-ok`. A short count is not an error: the caller learns
  how much of the buffer was consumed from the result cell and continues from there.
- `fs-seek handle offset whence res-ptr` sets the position from `offset`, interpreted by
  the `whence` word of section 4.2, writes the resulting absolute position at `res-ptr`,
  and answers `io-ok`. A position before the start of the file is `io-range`, never a silent
  clamp. An `offset` past the end with `whence` set to the start is accepted on a read only
  handle, and the next `fs-read` answers `io-ok` with a count of `0`.
- `fs-flush handle` hands every byte the host still buffers for the handle to the underlying
  system and answers `io-ok`. A flush on a read only handle is `io-ok` and does nothing.
- `fs-close handle` releases the slot as section 3.4 fixes, and answers `io-ok`.

### 4.2 Flags and constants

Open flags are one `i32` bit set, and a bit outside the table is `io-inval`. The constants
are named once so a program writes `fs-o-read` and never a bare number:

| Bit | Name | Meaning |
| --- | --- | --- |
| `1` | `fs-o-read` | open for reading |
| `2` | `fs-o-write` | open for writing |
| `4` | `fs-o-append` | every write goes to the end of the file |
| `8` | `fs-o-create` | create the file when it does not exist |
| `16` | `fs-o-truncate` | truncate the file to length `0` on open |
| `32` | `fs-o-exclusive` | fail with `io-exists` when the file exists; requires `fs-o-create` |
| `64` | `fs-o-directory` | open a directory instead of a file, for `fs-readdir` |

- A flags word that names neither `fs-o-read` nor `fs-o-write` is `io-inval`.
- `fs-o-truncate` on a handle opened without `fs-o-write` is `io-inval`.
- `fs-seek` whence values are `fs-seek-set` (`0`, from the start), `fs-seek-cur` (`1`, from
  the position), and `fs-seek-end` (`2`, from the end of the file); any other word is
  `io-inval`.
- `fs-remove` flags are `fs-rm-file` (`0`, remove a file or an empty directory) and
  `fs-rm-recursive` (`1`, remove a directory and everything below it). Any other value is
  `io-inval`.

### 4.3 Append mode

`fs-o-append` makes every `fs-write` land at the end of the file, whatever the current
position is, and a `fs-seek` on an append handle moves the position that `fs-read` and the
reported position follow without moving where the writes land. This is the one rule the
three hosts disagree about, so it is fixed here for all of them: an append write is
positioned at the end of the file at the moment of the write, and the position after the
write is the end of the file plus the count written.

### 4.4 Directories

- `fs-open` with `fs-o-directory` opens a directory as a `dir` handle of section 3.1. A
  `dir` handle refuses `fs-read`, `fs-write`, `fs-seek`, and `fs-flush` with `io-badf`.
- `fs-readdir dir-handle out-ptr out-cap res-ptr` copies the next entry name into the buffer
  as `path-len` opaque bytes, writes that byte count at `res-ptr`, and answers `io-ok`. A
  count of `0` with `io-ok` means the listing is exhausted. A name longer than `out-cap` is
  reported with `io-range` and the entry is not consumed, so a caller that retries with a
  larger buffer sees the same name again.
- The listing holds the real entries only: `.` and `..` are never reported, and a host that
  reports them filters them in the shim, so every backend answers the same entry set.
- The order of entries is the host order, which the specification does not require to be
  sorted and does not require to be stable between runs. A program that needs an order sorts
  the names itself; the conformance test of section 7 sorts before it compares.
- A walk is expressed by the program: open the directory, read the entries, and recurse on
  the entries it chooses, then close. The host never traverses a tree on the program's
  behalf, so every path a walk touches is a path the program named and holds the `fs`
  capability for.
- `fs-mkdir path-ptr path-len mode` creates one directory and answers `io-ok`. A missing
  parent is `io-notfound`, and an existing name is `io-exists`. `mode` is the minimal flag
  word of section 4.5.

### 4.5 Stat, rename, remove, and the minimal mode word

- `fs-stat path-ptr path-len res-ptr` writes a 24 byte record at `res-ptr` and answers
  `io-ok`. The record is little-endian `i32` words, and every unused byte is zero so two
  equal records have identical byte ranges:

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `kind` | `0` file, `1` directory, `2` anything else |
| `4` | `size-low` | size in bytes, low word |
| `8` | `size-high` | size in bytes, high word |
| `12` | `mode` | the minimal mode word below |
| `16` | `mtime-low` | modification time in seconds since the UNIX epoch, low word |
| `20` | `mtime-high` | modification time in seconds since the UNIX epoch, high word |

- The mode word is the only permission surface of this document. It is three bits: `1`
  readable, `2` writable, `4` executable, with the constants `fs-mode-read`,
  `fs-mode-write`, and `fs-mode-exec`. Every other bit is ignored on write and reported as
  `0` on read. A host that keeps a fuller permission model keeps it to itself: the shim
  never exposes an owner, a group, a set-id bit, or an access control list, and there is no
  shim that edits one.
- `fs-rename old-ptr old-len new-ptr new-len` renames the old path to the new path and
  answers `io-ok`. A missing source is `io-notfound`, an existing destination is replaced on
  a file and is `io-exists` on a directory, and a rename across two host devices is
  `io-xdev`.
- `fs-remove path-ptr path-len flags` removes the path according to the flags of section
  4.2 and answers `io-ok`. A non-empty directory removed without `fs-rm-recursive` is
  `io-notempty`, and a recursive removal reports the first host failure it meets rather than
  continuing past it.

### 4.6 Path handling rules

A path is one `(ptr, len)` pair of the linear memory, exactly like the `fs` shims of issue
#75, and the following rules hold on every backend:

1. **Bytes, not a C string.** The path is the `path-len` bytes at `path-ptr`. No NUL
   terminator is read and no NUL terminator is required.
2. **Embedded NUL is invalid.** A path whose bytes contain a `0x00` byte is `io-inval`. The
   shim never truncates a path at its first NUL, because that would silently address a
   different file.
3. **No implicit normalization.** The shim never rewrites a path. It does not resolve `..`,
   does not collapse a separator run, does not add or drop a trailing separator, does not
   translate a separator between hosts, and does not rewrite a drive letter or a UNC prefix.
   The bytes the program wrote are the bytes the host receives.
4. **No host dialect leak.** The program never sees a host path syntax in a value it did not
   write. `fs-readdir` reports entry names as the host spelled them, byte for byte and
   without a separator appended, so a program that concatenates a separator it writes itself
   owns the spelling.
5. **Bounded length.** A path of `0` bytes is `io-inval`, and a path longer than
   `DRG_HOST_PATH_MAX` (4096) bytes is `io-nametoolong`, on every backend, so the C99 host
   buffer of `include/drogen_rt.h` and the WASI path argument agree about the boundary.
6. **UTF-8 on Win32, opaque elsewhere.** The Win32 host converts the byte path from UTF-8 to
   its wide form with a deterministic conversion and answers `io-inval` when the conversion
   fails, so no locale is consulted. On POSIX and on WASI the bytes are passed through as
   they are.
7. **No implicit working directory.** A relative path resolves against the host working
   directory, and the surface offers no shim that changes it: there is no `fs-chdir`. A
   program that needs a different root opens the directory it means and names the paths
   relative to it, or spells an absolute path.
8. **Buffer ranges are checked first.** Every `(ptr, len)` and `(ptr, cap)` pair is checked
   against the size of the linear memory before a byte is read or written. A range that
   leaves the memory is `io-oob`, never a trap and never an out of bounds access.

## 5. Portable `io-error` Enum and the Structured `res` Contract

### 5.1 The enum

One portable enumeration is the whole error vocabulary of this document. Its values are the
`i32` codes a shim returns, and they are stable: a value is never reused for a different
meaning, and a new variant is appended at the end. The names below are the constants a
program writes.

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `io-ok` | the operation completed; the result cell holds the value it produced |
| `1` | `io-notfound` | the path, or the entry it names, does not exist |
| `2` | `io-exists` | the path already exists where the call required it not to |
| `3` | `io-denied` | the host refused the operation for a permission reason |
| `4` | `io-again` | the call would block; the caller retries the same call unchanged |
| `5` | `io-badf` | the handle word names no live slot, or the wrong kind of handle |
| `6` | `io-inval` | an invalid argument: a bad flag, a whence, a NUL byte in a path |
| `7` | `io-nospc` | the host is out of space or out of quota |
| `8` | `io-range` | a position before the start of the file, or a name longer than the buffer |
| `9` | `io-notdir` | a path component that must be a directory is not one |
| `10` | `io-isdir` | the path names a directory where a file was required |
| `11` | `io-notempty` | a directory that must be empty is not empty |
| `12` | `io-nametoolong` | the path is longer than the host boundary of section 4.6 |
| `13` | `io-toomany` | the handle table of section 3.1 holds no free slot |
| `14` | `io-io` | a host I/O failure that names no more specific variant |
| `15` | `io-unsupported` | the host cannot perform the operation at all |
| `16` | `io-busy` | the resource is in use by another holder |
| `17` | `io-xdev` | a rename or a remove that would cross two host devices |
| `18` | `io-oob` | a buffer range left the linear memory of the module |
| `19` | `io-utf8` | the byte path is not valid UTF-8 on a host that must decode it |

### 5.2 The structured `res` return contract

Every shim of section 4 answers one `i32` portable `io-error` code, so a caller always reads
the same word first and never inspects a host number:

- **Code on return.** The return value is a variant of section 5.1. `io-ok` is success and
  every other variant is a failure the caller can branch on without a second call.
- **Value in the result cell.** A shim that produces a value writes it as little-endian
  `i32` words at its `res-ptr` argument: one word holding the handle, the byte count, or the
  entry length, and the 24 byte record of section 4.5 for `fs-stat`. The cell is a byte range
  of the caller's linear memory, checked by rule 8 of section 4.6 before a byte is written.
- **Zero on failure.** When a shim fails and has a result cell, it writes `0` into that
  cell, so a caller that ignores the code still reads a safe value and never a stale handle.
- **No raw host number.** No shim returns a POSIX `errno`, a Win32 `GetLastError`, a WASI
  `errno`, or a host descriptor number. A program that printed the return value of a shim
  would print a variant of section 5.1 and nothing else.
- **Byte counts are counts.** `0` bytes read with `io-ok` is end of file, and a short count
  is not an error. `io-again` is the only variant that asks for a retry of the identical
  call.
- **The #75 shims are unchanged.** `fs-read-file` and `fs-write-file` keep their `-1i32`
  failure value and their byte count return, because the tests of `main` pin them and
  [CAPABILITIES.md](CAPABILITIES.md) section 3 is normative for them. A new program uses the
  streaming surface, and a port of an old program is a mechanical edit of one call site.

### 5.3 Deterministic mapping from the three hosts

The host mapping is total, and every table below is normative as a correspondence by name:
the shim maps the host value it reads through the named row and never, in portable code,
compares a raw platform number. A host value with no row is `io-io`, so an unknown host
failure can never become `io-ok` and can never escape as a number.

**POSIX `errno`**

| Variant | `errno` names |
| --- | --- |
| `io-notfound` | `ENOENT`, `ENXIO` |
| `io-exists` | `EEXIST` |
| `io-denied` | `EACCES`, `EPERM` |
| `io-again` | `EAGAIN`, `EWOULDBLOCK` |
| `io-badf` | `EBADF` |
| `io-inval` | `EINVAL`, `EISNAM` |
| `io-nospc` | `ENOSPC`, `EDQUOT` |
| `io-range` | `EOVERFLOW`, `ESPIPE` |
| `io-notdir` | `ENOTDIR` |
| `io-isdir` | `EISDIR` |
| `io-notempty` | `ENOTEMPTY` |
| `io-nametoolong` | `ENAMETOOLONG` |
| `io-toomany` | `EMFILE`, `ENFILE` |
| `io-io` | `EIO`, `ENODEV`, `ELOOP`, `EMLINK`, `EFBIG`, `EROFS`, `ESTALE` |
| `io-unsupported` | `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP` |
| `io-busy` | `EBUSY`, `ETXTBSY` |
| `io-xdev` | `EXDEV` |

The shim reads the `errno` value of the call that failed and clears it before the next
call, so a stale value can never be attributed to a later failure.

**Win32 `GetLastError`**

| Variant | `GetLastError` names |
| --- | --- |
| `io-notfound` | `ERROR_FILE_NOT_FOUND`, `ERROR_PATH_NOT_FOUND` |
| `io-exists` | `ERROR_FILE_EXISTS`, `ERROR_ALREADY_EXISTS` |
| `io-denied` | `ERROR_ACCESS_DENIED`, `ERROR_SHARING_VIOLATION`, `ERROR_PRIVILEGE_NOT_HELD` |
| `io-badf` | `ERROR_INVALID_HANDLE` |
| `io-inval` | `ERROR_INVALID_PARAMETER`, `ERROR_INVALID_NAME` |
| `io-nospc` | `ERROR_DISK_FULL`, `ERROR_HANDLE_DISK_FULL` |
| `io-range` | `ERROR_SEEK`, `ERROR_NEGATIVE_SEEK` |
| `io-notdir` | `ERROR_DIRECTORY` |
| `io-notempty` | `ERROR_DIR_NOT_EMPTY` |
| `io-nametoolong` | `ERROR_FILENAME_EXCED_RANGE` |
| `io-toomany` | `ERROR_TOO_MANY_OPEN_FILES` |
| `io-io` | `ERROR_WRITE_FAULT`, `ERROR_READ_FAULT`, `ERROR_GEN_FAILURE`, `ERROR_IO_DEVICE` |
| `io-unsupported` | `ERROR_NOT_SUPPORTED`, `ERROR_INVALID_FUNCTION`, `ERROR_CALL_NOT_IMPLEMENTED` |
| `io-busy` | `ERROR_BUSY`, `ERROR_LOCK_VIOLATION` |
| `io-utf8` | `ERROR_NO_UNICODE_TRANSLATION` |
| `io-oob` | the shim's own range check, which reads no host value |

The Win32 host has no `EXDEV` failure for a rename inside one volume and reports
`ERROR_NOT_SAME_DEVICE` for one across volumes, which is the `io-xdev` row. The `io-again`
variant is reachable on Win32 only through a named pipe or a locked range and is otherwise
unused there.

**WASI `errno`**

| Variant | WASI errno names |
| --- | --- |
| `io-notfound` | `NOENT`, `NXIO` |
| `io-exists` | `EXIST` |
| `io-denied` | `ACCES`, `PERM`, `NOTCAPABLE` |
| `io-again` | `AGAIN`, `INPROGRESS` |
| `io-badf` | `BADF` |
| `io-inval` | `INVAL`, `ILSEQ` |
| `io-nospc` | `NOSPC`, `DQUOT`, `FBIG` |
| `io-range` | `RANGE`, `OVERFLOW`, `SPIPE` |
| `io-notdir` | `NOTDIR` |
| `io-isdir` | `ISDIR` |
| `io-notempty` | `NOTEMPTY` |
| `io-nametoolong` | `NAMETOOLONG` |
| `io-toomany` | `MFILE`, `NFILE` |
| `io-io` | `IO`, `NODEV`, `LOOP`, `MLINK`, `ROFS`, `STALE`, `FAULT` |
| `io-unsupported` | `NOSYS`, `NOTSUP`, `NOTSOCK`, `NOTCAPABLE` for a missing preopen |
| `io-busy` | `BUSY`, `TXTBSY` |
| `io-xdev` | `XDEV` |
| `io-oob` | the shim's own range check, which reads no host value |

The WASI host also reports `INTR` and `CANCELED`, which have no variant because a shim of
this document never returns a partially done call: the shim restarts the host call on an
interrupt and answers with the result of the restarted call.

### 5.4 Parity rule

For the same host state and the same inputs, the three mappings above MUST produce the same
variant. A conformance case therefore asserts on the variant and never on the host value,
which is what makes the Wasm and C99 answers comparable byte for byte.

## 6. Backend Mapping Matrix

### 6.1 Core IR to backend table

| Core IR | WebAssembly import | Signature | C99 helper |
| --- | --- | --- | --- |
| `fs-open` | `env.fs_open` | `(i32 i32 i32 i32) -> i32` | `drg_fs_open` |
| `fs-read` | `env.fs_read` | `(i32 i32 i32 i32) -> i32` | `drg_fs_read` |
| `fs-write` | `env.fs_write` | `(i32 i32 i32 i32) -> i32` | `drg_fs_write` |
| `fs-seek` | `env.fs_seek` | `(i32 i32 i32 i32) -> i32` | `drg_fs_seek` |
| `fs-flush` | `env.fs_flush` | `(i32) -> i32` | `drg_fs_flush` |
| `fs-close` | `env.fs_close` | `(i32) -> i32` | `drg_fs_close` |
| `fs-stat` | `env.fs_stat` | `(i32 i32 i32) -> i32` | `drg_fs_stat` |
| `fs-mkdir` | `env.fs_mkdir` | `(i32 i32 i32) -> i32` | `drg_fs_mkdir` |
| `fs-readdir` | `env.fs_readdir` | `(i32 i32 i32 i32) -> i32` | `drg_fs_readdir` |
| `fs-rename` | `env.fs_rename` | `(i32 i32 i32 i32) -> i32` | `drg_fs_rename` |
| `fs-remove` | `env.fs_remove` | `(i32 i32 i32) -> i32` | `drg_fs_remove` |

The eleven names above are appended to the planned `fs` namespace of
[ABI.md](ABI.md) section 7.2 in the order of the table, after the shipped
`fs_read_file` and `fs_write_file`, and the Import section lists the referenced shims in
that canonical order so the import indices stay deterministic. Each name is stable and is
never reused for a different signature, by the versioned ABI rules of that document section
7.3. A module that references no new shim writes no new Import entry and no new import
index, so it emits exactly the bytes it emits today.

### 6.2 C99 shim obligations in `include/drogen_rt.h`

Each helper is `static inline` with `DRG_MAYBE_UNUSED`, exactly like the five #75 shims, so
a unit that never reaches one compiles clean under `-std=c99 -Wall -Wextra -Werror` and a
link step of several generated units has no duplicate symbol.

1. **Range checks first.** Every `(ptr, len)` and `(ptr, cap)` and `(ptr, 24)` pair is
   checked against `drg_mem_bytes()` before a byte is read or written, through the existing
   `drg_host_out_buffer` helper, and a range that leaves the memory answers `io-oob` with no
   host call at all.
2. **One handle table.** A fixed table of `DRG_FS_MAX_HANDLES` slots holds the host handle
   and a generation counter, and a program word is a slot index plus the generation that was
   current when the word was issued, so a stale word is `io-badf`. Slots `0` to `3` are the
   reserved standard streams of section 3.2.
3. **POSIX side.** The helpers reach `open`, `read`, `write`, `lseek`, `fsync`, `close`,
   `fstat`, `stat`, `opendir`, `readdir`, `closedir`, `mkdir`, `rename`, `unlink`, and
   `rmdir` where those declarations are visible, and they answer through the `errno` table of
   section 5.3. A `readdir` name is copied as the host spelled it, with no separator added.
4. **Win32 side.** The helpers reach `CreateFileW`, `ReadFile`, `WriteFile`,
   `SetFilePointerEx`, `FlushFileBuffers`, `CloseHandle`, `CreateDirectoryW`,
   `FindFirstFileW`, `FindNextFileW`, `FindClose`, `MoveFileExW`, `DeleteFileW`,
   `RemoveDirectoryW`, and `GetFileAttributesExW`, and they answer through the `GetLastError`
   table of section 5.3. A byte path is converted from UTF-8 to its wide form with a
   algorithm that consults no locale, and a conversion failure answers `io-utf8`.
5. **Buffered streams.** The `stdin`, `stdout`, and `stderr` C streams are bridged to the
   host descriptors once at first use, `fs-flush` flushes the matching C stream before it
   flushes the host descriptor, and `fs-close` on a standard stream word answers `io-badf`
   without touching the C stream.
6. **No new trap.** The file family introduces no trap of its own. A failure of any kind is
   a variant of section 5.1, and the trap table of [ABI.md](ABI.md) section 6.6 is
   unchanged.

### 6.3 WASI Preview 1 mapping

The WebAssembly backend emits the `env.*` imports of section 6.1, and the WASI build routes
each one onto the `wasi_snapshot_preview1` host interface. Because the `env.*` shim and the
WASI call both live in the host embedding, a portable module never spells a WASI import
itself:

| Shim | WASI Preview 1 calls |
| --- | --- |
| `fs-open` | `path_open`, and `fd_prestat_get` and `fd_prestat_dir_name` to find the preopen the path falls under |
| `fs-read` | `fd_read` |
| `fs-write` | `fd_write`, and `fd_fdstat_set_flags` for the append rule of section 4.3 |
| `fs-seek` | `fd_seek`, `fd_tell` |
| `fs-flush` | `fd_sync`, `fd_datasync` |
| `fs-close` | `fd_close` |
| `fs-stat` | `path_filestat_get`, `fd_filestat_get` |
| `fs-mkdir` | `path_create_directory` |
| `fs-readdir` | `fd_readdir` |
| `fs-rename` | `path_rename` |
| `fs-remove` | `path_unlink_file`, `path_remove_directory` |

- A path is resolved against the preopened directories the embedding handed the module. A
  path that no preopen covers is `io-denied`, which is the `NOTCAPABLE` row of section 5.3,
  because the WASI host refuses an unlisted path by design.
- The WASI host returns a table of `iovec` pairs, so the shim builds the pair on the stack
  from the caller's `(ptr, len)` and copies the byte count into the result cell.
- WASI Preview 1 has no descriptor table of its own for a directory entry, so the shim keeps
  the `fd_readdir` cookie in the slot of section 6.2 point 2 and answers `io-range` for the
  name that does not fit, as section 4.4 fixes.

### 6.4 WASI Preview 2 mapping

A Preview 2 build targets the component model, where the file system is the
`wasi:filesystem/types` interface and a descriptor is a resource handle rather than a
number:

| Shim | Preview 2 call |
| --- | --- |
| `fs-open` | `open-at` on the preopen directory descriptor |
| `fs-read` | `read-via-stream` with the position the shim tracks |
| `fs-write` | `write-via-stream`, and `append-via-stream` for the append flag |
| `fs-seek` | the position argument of the stream read and write calls |
| `fs-flush` | `flush` on the output stream |
| `fs-close` | dropping the descriptor resource |
| `fs-stat` | `stat-at` on the parent directory descriptor |
| `fs-mkdir` | `create-directory-at` |
| `fs-readdir` | `read-directory` over a directory entry stream |
| `fs-rename` | `rename-at` |
| `fs-remove` | `unlink-file-at`, `remove-directory-at` |

- A Preview 2 error is the `error-code` variant, and its case name maps through the table of
  section 5.3 to the same portable variant a Preview 1 build answers, so a portable module
  cannot tell the two WASI revisions apart.
- Preview 2 carries no integer descriptor, so the shim's slot table of section 6.2 point 2 is
  the only handle mapping, and the program word of section 3.1 is identical on both
  revisions and on both C99 hosts.
- The Preview 1 and Preview 2 builds of one module produce the same conformance answers, by
  the parity test of section 7; the difference between them is the emitted artifact, never a
  value the program reads.

### 6.5 Bounds checks and deterministic traps

- A buffer range that leaves the linear memory is `io-oob`, never a trap, on every backend,
  matching the defensive boundary rule of [CAPABILITIES.md](CAPABILITIES.md) section 5.
- A path, a name, or a mode word that the shim cannot accept is the variant the table of
  section 5.1 names, never a crash of the embedding host.
- An out of range handle word is `io-badf`, never an index of a host table out of bounds; the
  slot table is checked before it is read.
- No shim of this document traps, aborts, or unwinds. The only host side effect of a failed
  call is the error value, so a program that checks its return codes never dies on a file.

## 7. Verification and Conformance Test Plan

The implementation that #184 lands is accepted only when each item below passes on the C99
backend and on the Wasm backend. No test and no Lisp build is run for this document, because
the change is documentation only; the plan is the acceptance gate of that implementation.

| Id | Case | Shape |
| --- | --- | --- |
| FS-1 | streaming write and read | write a buffer in two `fs-write` calls, seek to `0`, read it back in one `fs-read` and in two, and assert the concatenation, the counts, and the end of file count `0` with `io-ok` |
| FS-2 | seek and append | seek with each of the three whence values, assert the returned absolute position, assert `io-range` for a position before the start, and assert that an append write lands at the end whatever the position is |
| FS-3 | directory walk | create a tree, `fs-readdir` the entries, sort the names in the program, assert the exact sorted list without `.` and `..`, assert a fresh `fs-open` handle is `4`, and assert `io-range` for a name that does not fit the buffer |
| FS-4 | stat, rename, and remove | assert the record fields of section 4.5, rename a file over an existing one, assert `io-exists` for a directory destination, assert `io-notempty` for a non-empty directory removed without the recursive flag, and assert the recursive removal |
| FS-5 | handle lifecycle | assert `io-badf` for a closed handle, for a double close, for a read of a directory handle, for the word `0`, and for a negative word, and assert `io-toomany` past `DRG_FS_MAX_HANDLES` |
| FS-6 | standard streams | write to `fs-stdout` and `fs-stderr`, flush, and assert that `fs-close` on a standard stream word is `io-badf` and that the process standard output still works after it |
| FS-7 | negative `DRG-E3004` | a fixture that calls `fs-open` from an `! (pure)` function and one that calls it from a function declaring only `! (io)` are each rejected with `DRG-E3004` and the `undeclared-effect` record, with a fixture expected file under `tests/conformance/fixtures/` in the style of the existing `neg-pure-io.expected` |
| FS-8 | Wasm and C99 parity | one example is run through a Wasm harness and a C99 harness that print the same checksum of every variant and count they observe, and the two outputs are compared byte for byte, in the style of the existing `run_fs_env_demo_wasm.mjs` and `run_fs_env_demo_c99.c` pair |
| FS-9 | error mapping parity | for each variant that both hosts can reach, the same triggering call answers the same variant on POSIX, on Win32, and on WASI, so the tables of section 5.3 are pinned by a case and not only by prose |
| FS-10 | zero byte change | every example of `examples/` is built for both targets before and after the implementation lands, and the two artifacts of each example are compared byte for byte, because a program that uses none of the new shims MUST emit exactly what it emits on `main` |

Two determinism notes govern the whole table. First, an entry order is host order and is
never asserted directly: a case sorts the names it received before it compares, so the test
is deterministic without the specification claiming a sort it cannot promise. Second, a
case prints variants and counts, never a host number, a host path, or a temporary file name,
so the two harnesses agree on every byte they compare.

## 8. Non-Goals

1. **No asynchronous file I/O.** This document specifies blocking calls only. There is no
   completion token, no readiness poll, no callback, and no event loop in #184: a call
   returns when the host answered it. An asynchronous surface needs its own design and its
   own capability story, and it is tracked by #186, with the general concurrency surface of
   [CONCURRENCY.md](CONCURRENCY.md) and the network capability work of #185 beside it.
2. **No host event mechanism.** `epoll`, `kqueue`, `IOCP`, and `io_uring` are not named,
   not imported, and not reachable from portable code. A backend that uses one internally
   would leak a scheduling policy into the answer of a call, so the shims stay synchronous.
3. **No memory-mapped files.** There is no `fs-mmap`, no shared mapping, and no way to hand
   the linear memory to the host as a file backing. A file is read into a caller buffer and
   written out of one, so the bounds and ownership rules of [CAPABILITIES.md](CAPABILITIES.md)
   section 5 keep holding.
4. **No permission or access control editor.** The mode word of section 4.5 is the whole
   permission surface: three bits, reported at best effort and accepted at best effort. There
   is no shim that reads or writes an owner, a group, a set-id bit, a Windows ACL, or a
   capability set, and no shim that changes the mode of an existing path.
5. **No implicit working directory mutation.** The surface has no `fs-chdir`, so a shim never
   changes the host working directory on the program's behalf, and a path resolves against
   the directory the program was started in, as rule 7 of section 4.6 fixes.
6. **No symbolic link surface.** A link is followed where the host follows it, and no shim
   creates, reads, or resolves one explicitly.
7. **No host dialect paths.** No shim accepts or produces a URL, a UNC device name, a drive
   relative form, or a host specific separator as a distinct type, by rules 3 and 4 of
   section 4.6.
8. **No change to the shipped #75 shims.** `fs-read-file` and `fs-write-file` keep their
   names, their signatures, their `fs alloc` effect set, and their `-1i32` failure value.
9. **No new diagnostic code.** Every rejection of this document is the existing `DRG-E3004`
   or the existing `DRG-E4001` for an unimplemented form, so the registry of
   [DIAGNOSTICS.md](DIAGNOSTICS.md) keeps its shape.
10. **No change to a program that uses none of this.** The bytes of every existing example,
    every existing diagnostic, and every existing query record are unchanged, which FS-10 of
    section 7 pins.

## 9. Related Documents

- [CAPABILITIES.md](CAPABILITIES.md) for the effect lattice, the `fs` namespace, and the
  planned `unsafe` capability of section 8.
- [ABI.md](ABI.md) for the linear memory rules, the `res` layout, and the planned capability
  namespaces of section 7.2.
- [BACKEND_WASM.md](BACKEND_WASM.md) for the Import section ordering and the host import
  table.
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the C99 runtime shim and the capability
  boundary hooks.
- [CORE_IR.md](CORE_IR.md) section 4.8 for the `defer` cleanup that closes a handle.
- [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 for the `DRG-E3004` record shape.
- [CLEANROOM.md](CLEANROOM.md) for the cleanroom policy this document follows.
