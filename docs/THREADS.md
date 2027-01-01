# Drogen Capability-Gated OS Threads, Atomics, and Synchronization Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Planned (#188), not yet implemented on `main`** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #188 (this document), #187 (actors and channels, planned sibling), #186 (`OS_RUNTIME.md`, planned sibling), #184 (`FS_IO.md`, planned sibling), #185 (`NET_IO.md`, planned sibling), #181 (`unsafe` capability and blocks), #180 (`OWNERSHIP.md`), #179 (`defer` scope cleanup) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CAPABILITIES.md](CAPABILITIES.md), [ABI.md](ABI.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [BACKEND_WASM.md](BACKEND_WASM.md), [CONCURRENCY.md](CONCURRENCY.md), [CORE_IR.md](CORE_IR.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [FS_IO.md](FS_IO.md), [NET_IO.md](NET_IO.md), [OS_RUNTIME.md](OS_RUNTIME.md), [OWNERSHIP.md](OWNERSHIP.md), [SPEC.md](SPEC.md) |
| Implementation state | Planned. `main` ships no `threads` effect tag, no `thread-err` enum, no atomic cell, no mutex, no condvar, no thread handle, and no thread entry table. |

This document specifies the work of issue #188: one capability gated `threads` namespace that
gives a Drogen program explicit operating system threads, atomic words with an explicit
memory ordering, a mutex, a condition variable, and the two lifecycle primitives that own
them, with a static safety rule that decides what may cross a thread boundary. It is the
native compute scaling counterpart of the deterministic actor model of
[CONCURRENCY.md](CONCURRENCY.md) and never replaces it.

Nothing here describes shipped behaviour. [CAPABILITIES.md](CAPABILITIES.md) stays the
normative record of the effect lattice and of the `fs` and `env` shims of `main`, and every
name, code, flag, and argument list below is normative only for the planned scope this
document defines. A form that is not spelled here is not part of the surface, and a program
that uses one is `DRG-E4001` until the tracking issues land.

## 1. Purpose, Scope, and Non-Goals

A program that needs two cores today can only reach one through `ffi` (issue #76): it
declares a host thread entry ABI by hand, and it inherits whatever that host does: a thread
that touches the shared arena with no ordering, a word that is read torn on one word size and
untorn on another, a mutex that is not unlocked when a `try` propagates an error out of the
critical section, a condition variable that a host wakes for a reason the program never
learned. None of those is a boundary a Drogen program can be audited against.

Issue #188 gives the language one explicit threading surface with the properties the rest of
the host boundary already holds: the capability is named in the source, the shared words live
in slots the shim owns rather than in the linear memory the program may address, the memory
ordering of every access is written at the call site, an ordinary host failure is an ordinary
value the program branches on, and the interpreter of the program is the only code that
decides what a thread can reach.

| Item | In scope for #188 |
| --- | --- |
| Capability | one new effect tag, `threads`, gated by the existing `DRG-E3004` diagnostic |
| Atomics | `atomic-i32` and `atomic-i64` cells with load, store, add, and compare and swap, each with an explicit memory ordering |
| Mutual exclusion | a non-recursive mutex with blocking lock, non-blocking try-lock, unlock, and close |
| Waiting | a condition variable with a blocking wait, a bounded wait, signal, broadcast, and close, under an explicit spurious-wakeup rule |
| Threads | spawn a module thread entry, join it for its `i32` result word, and yield the processor |
| Static safety | a sendable and shareable classification, a refusal rule for the `thread-spawn` boundary, and a guarded mutable global rule |
| Errors | one portable `thread-err` enum, mapped deterministically from POSIX thread return values and from Win32 `GetLastError` |
| Backends | C99 (POSIX and Win32) through `include/drogen_rt.h`; deterministic fail-closed refusal on Wasm without thread host support |

The whole-file `fs` and `env` shims of issue #75, the streaming surface of
[FS_IO.md](FS_IO.md), the socket surface of [NET_IO.md](NET_IO.md), and the clock and process
surface of [OS_RUNTIME.md](OS_RUNTIME.md) are not redefined and not renumbered. A module that
uses no `threads` primitive emits the same bytes it emits on `main` today, which TH-9 of
section 9 pins.

### 1.1 Non-Goals

Each of the following is out of scope for #188 by construction, and each one is fixed by a
rule later in this document rather than left to an implementation:

1. **No implicit thread creation.** No primitive of this document starts a worker pool, a
   background replier, or a runtime helper thread on behalf of the program, and no other
   primitive of the language is executed off the calling thread. The one creation point is
   `thread-spawn`, and a module that never calls it runs on exactly one host thread.
2. **No lock-free dynamic runtime and no collector.** No primitive of this document allocates
   from a heap that needs a lock of its own, and this document adds no garbage collector, no
   reference count, and no hazard pointer. Every table of section 3.3 is a fixed array sized
   at compile time, so the simultaneous use of two cores can never race inside the runtime.
3. **No detached daemon thread.** There is no `thread-detach`, no fire and forget spawn, and
   no thread that outlives the module instance. Every thread is joined by the program or by
   the host order of section 3.6, in ascending handle order, before the module instance ends.
4. **No thread-local mutable global smuggling.** There is no `thread-local` storage class
   and no per-thread copy of a mutable module global. A mutable global reached from a
   thread-reachable function is either a guarded global of section 4.4 or a static error.
5. **No Wasm threads requirement.** The WebAssembly threads proposal, shared linear memory,
   and the Wasm atomics instruction set are not required, not emitted, and not emulated in
   the first milestone. A Wasm build that references a `threads` primitive fails closed as
   section 7 fixes, and a Wasm build that references none is byte-identical to today.
6. **No data parallel loop, no work stealing, no async runtime.** There is no parallel `for`,
   no task graph, no future, no completion token, and no callback that the runtime invokes.
   The scheduling of two threads is the host's, and this document promises nothing about the
   order in which their instructions interleave.

### 1.2 Coexistence with the actor model of `docs/CONCURRENCY.md`

[CONCURRENCY.md](CONCURRENCY.md) states in section 1.1 that two tasks MUST NOT be able to
reach the same mutable byte of linear memory, and section 1.5 that a program in deterministic
scheduling mode produces the same schedule and the same output on every machine. Issue #188
does not weaken either invariant, and this section is normative for how the two surfaces
compose.

1. **Two separate surfaces, two separate tags.** A task of [CONCURRENCY.md](CONCURRENCY.md)
   is not an OS thread, and an OS thread is not a task. `conc` and `threads` are two
   independent rows of the effect table of [CAPABILITIES.md](CAPABILITIES.md) section 1, and
   neither implies the other.
2. **Actors keep zero shared mutable memory.** A task of that document still owns a private
   arena, still communicates by moving values over a bounded channel, and still has no
   construct that could express a data race. Nothing in this document adds a shared cell to a
   task, and no primitive of this document is reachable from a task body unless that body
   declares `threads` itself, which is an explicit source level decision and never a default.
3. **A task body that declares no `threads` is untouched.** Its effect set, its canonical
   text, its lowered instructions, and its emitted bytes are exactly what the concurrency
   work alone would produce.
4. **Why the shared memory is not in the linear memory.** The mutable words two threads of
   this document may share are not bytes a program can address. An atomic cell of section 3.4
   lives in a host side slot that the shim owns, and the only instructions that read or write
   it are the five atomic primitives of section 5.1, each of which names its memory ordering.
   A program therefore has no instruction that performs a non-atomic access to a shared word,
   which is the property that keeps the actor invariant of that document intact for every
   program that uses both surfaces.
5. **`threads` is opt-in and never inferred.** A module that declares no `threads` tag and
   calls no primitive of this document is deterministic in the strong sense that document
   fixes, on every backend, with no exception. A module that declares `threads` trades that
   determinism, deliberately and visibly, for the interleaving of the host scheduler, and
   section 8 fixes exactly how far that trade reaches.
6. **A task and a thread cooperate through a handle, not through a pointer.** A program that
   wants a task of that document to hand work to an OS thread of this one passes the handle
   word of a mutex, a condvar, or an atomic cell as a value, because a handle word is a
   copyable `i32` that names a table slot and never an address. The task still owns its own
   arena and still never touches a shared byte.

## 2. The `threads` Capability and the Effect Lattice

### 2.1 The tag and its rank

`threads` is one new effect tag. It is appended to the table of
[CAPABILITIES.md](CAPABILITIES.md) section 1 at rank 11, continuing the canonical order:
`panic` is rank 6, the planned `unsafe` of section 8 of that document is rank 7, the planned
`net` of [NET_IO.md](NET_IO.md) section 2.1 is rank 8, `clock` and `proc` of
[OS_RUNTIME.md](OS_RUNTIME.md) section 2.1 are rank 9 and rank 10. No existing row moves, so
the canonical order and the canonical text of every existing function type are unchanged.

| Tag | Rank | Meaning | Satisfied by |
| --- | --- | --- | --- |
| `threads` | 11 | May create or join an operating system thread, access a shared atomic word, or take a lock or a condition wait. | every primitive of section 5 that is named in the effect table of section 2.2. |

The lattice stays the flat set of independent capabilities of that section:

- `threads` is not implied by `conc`, by `ffi`, by `proc`, by `io`, or by `alloc`. A module
  that spawns a Drogen task gains nothing and needs nothing from `threads`, and a module that
  spawns an OS thread still needs `io` to print a result and `alloc` to write the linear
  memory.
- `threads` implies nothing. It grants no `alloc`, no `io`, no `fs`, no `net`, no `clock`, no
  `proc`, and no `unsafe`.
- `pure` remains exclusive: a declared set that holds `pure` and `threads` together is
  `DRG-E3004` at the declaration, by rule 1 of that section.
- The buffer rule of that section holds unchanged: reading or writing the linear memory is
  the `alloc` effect, and entering the thread table, the mutex table, the condition table, or
  the atomic table is the `threads` effect, and neither substitutes for the other.
- The export token table of section 2 of that document is unchanged by this document.
  `threads` is not one of the four tokens there, so a function whose effect set holds only
  `threads` exports without a token; the tokens of that table stay the shipping v0.3 set
  until an implementation registers a fifth row.
- Both spellings of section 3 of that document hold: a new primitive is spellable bare, as
  `(mutex-lock m)`, and through the call form, as `(call mutex-lock m)`, and both check,
  lower, and emit identically.

**Composition with the sibling tags.** One function that spawns a thread and prints its
result declares `! (threads io)` and renders its tags in rank order, so `io` is written
before `threads`. A program that reads a clock reading inside a thread and keeps the deadline
in a mutex guarded global declares `threads clock alloc`; one that closes a mutex on an error
path declares `threads` and nothing else. The composition rule is the ordinary one of the flat
lattice: every tag a body reaches is declared, and no tag is ever inferred from another.

### 2.2 Effect sets per primitive

| Primitive | Effect set | Why |
| --- | --- | --- |
| `atomic-i32-new`, `atomic-i64-new` | `threads alloc` | the handle is written into a result cell of the linear memory |
| `atomic-i32-load`, `atomic-i64-load` | `threads alloc` | the loaded word is written into a result cell |
| `atomic-i32-store`, `atomic-i64-store` | `threads` | the value and the ordering are operands, so no caller buffer crosses the boundary |
| `atomic-i32-add`, `atomic-i64-add` | `threads alloc` | the previous word is written into a result cell |
| `atomic-i32-cas`, `atomic-i64-cas` | `threads alloc` | the observed word is written into a result cell |
| `mutex-new` | `threads alloc` | the handle is written into a result cell |
| `mutex-lock`, `mutex-unlock`, `mutex-close` | `threads` | one handle word in, one code out |
| `mutex-try-lock` | `threads alloc` | the outcome word is written into a result cell |
| `condvar-new` | `threads alloc` | the handle is written into a result cell |
| `condvar-wait`, `condvar-wait-timeout-ns` | `threads alloc` | the outcome word is written into a result cell |
| `condvar-signal`, `condvar-broadcast`, `condvar-close` | `threads` | one handle word in, one code out |
| `thread-spawn` | `threads alloc` | the handle is written into a result cell |
| `thread-join` | `threads alloc` | the entry's result word is written into a result cell |
| `thread-yield` | `threads` | no operand and no buffer |

The two exception shapes of that table are the same shape [FS_IO.md](FS_IO.md) section 2.1
and [OS_RUNTIME.md](OS_RUNTIME.md) section 2.2 fix: a shim that carries no buffer of the
caller needs its namespace tag alone, and a shim that touches a caller buffer needs the
namespace tag and `alloc`. A function that calls `mutex-lock` from a body declaring only
`! (threads)` checks clean, and one that calls `mutex-new` from that body does not.

### 2.3 The `DRG-E3004` rejection

A call to any primitive of section 5 from a function whose declared effect set does not
contain `threads` (and, for the buffered forms, `alloc`) is rejected with `DRG-E3004` and the
`undeclared-effect` text of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3. The rules of
[CAPABILITIES.md](CAPABILITIES.md) section 1 apply without exception:

- A `pure` caller is `DRG-E3004`, because `pure` is exclusive and is satisfied by nothing.
  A read of an atomic cell is observable shared state and a lock is an observable wait, so no
  `pure` function may reach either.
- An empty `! ()` effect set is `DRG-E3004`; the program writes `! (pure)` or the set it needs.
- The required effect set of a caller MUST be a subset of its declared set. Silent propagation
  is forbidden: the checker MUST NOT widen a caller to admit a callee, MUST NOT infer
  `threads` from a body, and MUST NOT accept a spawn, a lock, or an atomic access because a
  sibling function, a module level default, a thread entry declaration, or a build flag
  declares the tag.
- Capability flows through every frame it passes: a helper that wraps `mutex-lock` MUST
  declare `threads`, and a caller of that helper MUST declare `threads` too, so the permission
  is readable at every level of the call graph and no wrapper launders it. A closure body that
  calls a primitive of section 5 MUST declare the tag its own type carries, by the rule that
  already governs every closure type.
- A declared `threads` tag on a function whose body holds no matching operation is not an
  error, by the rule that already governs `fs` today.
- No new diagnostic code is introduced by this section. The registry of
  [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4 and the coverage matrix of section 4.8 keep
  their shape, and the record carries the same prose repair hint that `drogen fix` already
  turns into the one edit that adds the missing tag. The `required_effects` list of the record
  names `threads`, rendered in the rank order of [CAPABILITIES.md](CAPABILITIES.md) section 1,
  so `alloc` is written before `threads` when both are required.

### 2.4 Interaction with `pure`, `unsafe` (#181), `defer` (#179), `own`/`borrow` (#180), and `conc`

**Interaction with `pure`.** Unchanged: `pure` stays exclusive and never satisfies `threads`.
A `pure` function that reaches `mutex-lock` is `DRG-E3004`, because taking a lock reads shared
host state and may wait on another thread.

**Interaction with `unsafe` (#181).** The planned `unsafe` tag is independent of `threads`,
exactly as section 8.1 of [CAPABILITIES.md](CAPABILITIES.md) requires:

- An unsafe block never grants `threads`. A `(unsafe ...)` body that calls `thread-spawn`
  still needs `threads alloc` in the enclosing declaration, or the call is `DRG-E3004`.
- A `threads` call never needs `unsafe`. Every primitive of section 5 bounds checks its own
  ranges and its own handle words and reports `th-oob`, `th-bad-handle`, or `th-invalid-arg`
  instead of trapping, so no atomic access, lock, wait, spawn, join, or yield is one of the
  four operation kinds of section 8.2 of that document.
- One thread safety rule of this document is deliberately expressed as an `unsafe`
  requirement rather than as a refusal: rule S5 of section 4.3. Dereferencing an address word
  that a thread loaded from a shared slot demands both `threads` and `unsafe`, because the
  checker can prove neither the ownership nor the exclusivity of such a region. The unsafe
  block asserts the program's claim; it changes nothing about what the shim tolerates.
- A handle word is an ordinary `i32`. Constructing one, storing it in a buffer, and passing it
  to `mutex-lock` needs no cast and no `unsafe`. A program that bit puns a handle word or
  indexes a handle array out of bounds needs `unsafe` for that operation, and that block does
  not change what the runtime tolerates: the shim still answers `th-bad-handle` for a handle
  word that names no live slot.

**Interaction with `defer` (#179).** The planned lexical `defer` of [CORE_IR.md](CORE_IR.md)
section 4.8 is the recommended way to reach deterministic cleanup of a mutex, a condition
variable, and a thread, and the two features compose without a special rule:

    (def-fn run-once ((m i32)) -> i32
      ! (threads alloc)
      (let h (mutex-new m))
      (defer (mutex-close h))
      (mutex-lock h)
      (defer (mutex-unlock h))
      ...)

- `mutex-close` and `mutex-unlock` each have the effect set `threads`, so a deferred
  expression contributes `threads` to the required set of the enclosing function by section
  4.8 of that document. The declaration therefore MUST list `threads`, or the program is
  `DRG-E3004`.
- The expanded defer runs on every exit edge, including every early `return` and every failing
  `try` propagation, so a lock taken on a path that returns early is released on the edge a
  program forgets, and the unlock is registered after the lock by the last in first out order
  of that section.
- A `(defer (mutex-unlock h))` inside an `(unsafe ...)` block of issue #181 is still
  registered on the enclosing `def-fn` scope, because an unsafe block is a lexical scope for a
  capability and not a scope for `defer`.
- Until #179 lands, a program releases a lock and closes a slot with an explicit call on each
  path, and the rules of section 3.6 still apply.

**Interaction with `own` and `borrow` ([OWNERSHIP.md](OWNERSHIP.md)).** A handle word of this
document is a `copy` scalar and not an owned value: copying it needs no move, and no borrow is
implied. Ownership of the *bytes* stays where that document puts it, so no shim of this
document takes ownership of a caller buffer, of a guarded global, or of an arena allocation,
and none keeps a pointer past the call. An `(own T)` that names a Thread-created value is not
sendable across the boundary of section 4 in any case where `T` is not sendable, and the
ownership rules of that document decide which binding holds the resource, not which thread
may touch it.

**Interaction with `conc` ([CONCURRENCY.md](CONCURRENCY.md)).** Section 1.2 fixes the
coexistence; these are the mechanical consequences:

- `mutex-lock`, `condvar-wait`, `condvar-wait-timeout-ns`, `thread-join`, and `thread-yield`
  are the five primitives of this document that may wait. They wait in the shim on a host
  thread and call no scheduler hook, so they need no `conc` tag and no `conc:block` token; a
  program that uses them and no concurrency form declares no `conc`.
- A `spawn` of that document that passes a handle word to a child task carries `threads`
  through the child's own declaration, by the rule of section 2.3: the child declaration MUST
  list `threads`, and the parent declaring `threads` never grants it.
- The four handle tables of section 3.3 belong to the module instance, not to a task and not
  to a thread. Two threads of this document that use the same handle use the same host slot.
  No primitive of this document guarantees an ordering between them beyond the ordering its
  own memory argument names.

**Interaction with `ffi` (#76).** A program may still declare its own extern and reach the
host thread API directly; `ffi` pays for that call and this document changes nothing about
it. What this document fixes is the portable surface: a program that uses it needs no `ffi`,
names no platform function, spells no host thread type, and compares no platform error
number.

## 3. Data Model, Memory Ordering, and Handle Tables

### 3.1 No shared word in the linear memory

The central rule of this document is that a word two threads may both reach is never a byte
of the linear memory the program addresses. Every shared word is a host side slot reached
through a handle, and the only instructions that touch it are the atomic primitives of
section 5.1, each of which takes an explicit memory ordering.

| Consequence | Rule |
| --- | --- |
| Atomicity is not movable | there is no `atomic` node in the Core IR and no `atomic` type in [TYPE semantics](SPEC.md); atomicity is a property of the five primitives and of the slot they address, never of a value |
| No torn word | the shim stores a 32 bit cell in one host word and a 64 bit cell in one host 64 bit word, so no program can observe half of a value on any word size |
| No non-atomic alias | a program holds a handle word, and the double it names is host memory the program cannot index, so there is no instruction that performs a non-atomic read of a shared cell |
| No address escapes by construction | a cell handle is an index into a fixed table, so a program that stores a handle into a buffer stores a small integer and never a pointer |
| Alignment is a shim property | the shim owns the storage of a cell, so no caller alignment rule can make an atomic access undefined |

### 3.2 The memory ordering enum

One enumeration names the memory ordering of every atomic primitive. Its values are the
`i32` words an `order`, `ok-order`, or `fail-order` argument carries, and they are stable: a
value is never reused for a different meaning and a new variant is appended at the end.

| Code | Constant | Name | Meaning |
| --- | --- | --- | --- |
| `0` | `DRG_MEM_RELAXED` | `relaxed` | no ordering beyond the atomicity of this one access |
| `1` | `DRG_MEM_ACQUIRE` | `acquire` | this access is the point after which every later access of this thread is ordered |
| `2` | `DRG_MEM_RELEASE` | `release` | every earlier access of this thread is ordered before this one becomes observable |
| `3` | `DRG_MEM_ACQ_REL` | `acq-rel` | acquire and release at the same access |
| `4` | `DRG_MEM_SEQ_CST` | `seq-cst` | a single total order over every sequentially consistent access of the program |

A word that is not one of the five codes is `th-invalid-arg` with no host call made. The
validity of an ordering is per operation, and an invalid pairing is `th-invalid-arg` with no
host call made:

| Operation | `relaxed` | `acquire` | `release` | `acq-rel` | `seq-cst` |
| --- | --- | --- | --- | --- | --- |
| load | yes | yes | no | no | yes |
| store | yes | no | yes | no | yes |
| add | yes | yes | yes | yes | yes |
| compare and swap, success ordering | yes | yes | yes | yes | yes |
| compare and swap, failure ordering | yes | yes | no | no | yes |

Three further rules bound the compare and swap arguments:

1. **A failure ordering is a read ordering.** The failure arm of a compare and swap reads the
   observed word and never writes, so it may not be a release ordering, by the table above.
2. **Failure is never stronger than success.** When the `fail-order` is a stronger ordering
   than the `ok-order` under the linear order `relaxed` below `acquire` below `acq-rel` below
   `seq-cst`, the call is `th-invalid-arg`, the cell is not accessed, and the result cell
   receives `0` by section 3.5.1. The index of `release` in that order is the same as the index of `acquire`, so a
   pair such as `acquire` with `release` is refused by rule 1 first.
3. **A strong compare and swap.** A compare and swap never fails spuriously: it succeeds when
   the observed word equals the expected word, and the observed word at the moment of the
   check is written into the result cell on both arms. A program therefore learns what the
   cell held without a second load, which is the property that lets a retry loop stay correct.

### 3.3 The four handle tables

Each kind of shared object is one opaque handle: a non-negative `i32` word that names a slot of
a fixed table the module instance owns. The tables are host side state and are never addressed
by the program, so no host pointer, no host mutex identity, and no host thread identity is
ever visible in portable code.

| Table | Constant | Slots | Handle range | Close primitive |
| --- | --- | --- | --- | --- |
| atomic cell | `DRG_ATOMIC_MAX_CELLS` | `64` | `1` to `64` | none |
| mutex | `DRG_MUTEX_MAX_HANDLES` | `32` | `1` to `32` | `mutex-close` |
| condition variable | `DRG_CONDVAR_MAX_HANDLES` | `32` | `1` to `32` | `condvar-close` |
| thread | `DRG_THREAD_MAX_HANDLES` | `16` | `1` to `16` | none |

The four properties of [OS_RUNTIME.md](OS_RUNTIME.md) section 3.2 hold for every one of them:

| Property | Rule |
| --- | --- |
| Invalid handle | `0`, every negative word, and any word past the end of its table is `th-bad-handle`. |
| Identity | A handle is an index plus a generation counter, so a handle word never names a different object after the slot is reused. |
| Reuse | A word that was closed and whose slot was reused answers `th-bad-handle`, never a fresh object. |
| Capacity | A creating primitive when its table holds no free slot answers `th-resource-limit` before any host call is made, so the answer never depends on a host limit of the machine. |
| Lifetime | Each table is per module instance. Two instances of the same module do not share a handle. |
| First word | The first handle a table issues is `1`; the word `0` is never issued and always answers `th-bad-handle`. |
| Plain value | Storing, passing, and comparing a handle word is a copy of an `i32` and needs no effect beyond the operation the caller already declared. |

Each slot holds the host object, the owner word of section 3.6 for a mutex and a condition
variable, the cached result word for a joined thread, and the generation counter. The mapping
from slot state to answer is total:

| Slot state | `mutex-lock` | `mutex-try-lock` | `mutex-unlock` | `mutex-close` |
| --- | --- | --- | --- | --- |
| free, held by nobody | acquires and blocks while another thread holds it | writes `1` and acquires | `th-not-owner` | releases the slot |
| held by the calling thread | `th-deadlock` | `th-deadlock`, and the result cell receives `0` | releases the hold | `th-busy` |
| held by another thread | blocks until the holder releases it | writes `0` | `th-not-owner` | `th-busy` |
| closed, reused, or out of range, or `0` or negative | `th-bad-handle` | `th-bad-handle` | `th-bad-handle` | `th-bad-handle` |

| Slot state | `condvar-wait` | `condvar-wait-timeout-ns` | `condvar-signal` | `condvar-broadcast` | `condvar-close` |
| --- | --- | --- | --- | --- | --- |
| live, no waiter | `th-not-owner` when the mutex is not held by the caller, otherwise waits | same, after the timeout check of section 5.3 | `th-ok`, wakes nobody | `th-ok`, wakes nobody | releases the slot |
| live, one or more waiters | as the row above | as the row above | `th-ok`, wakes at least one waiter | `th-ok`, wakes every waiter | `th-busy` |
| closed, reused, or out of range, or `0` or negative | `th-bad-handle` | `th-bad-handle` | `th-bad-handle` | `th-bad-handle` | `th-bad-handle` |

| Slot state | `thread-join` |
| --- | --- |
| running, not the calling thread | waits for the entry to return and writes its `i32` result word |
| running, the calling thread | `th-deadlock` |
| joined | writes the cached result word again, byte for byte, with no host call |
| closed, reused, or out of range, or `0` or negative | `th-bad-handle` |

An atomic cell has two states only. A live cell answers every one of the five primitives of
section 5.1, and a word the table does not hold answers `th-bad-handle`.

### 3.4 The atomic cell

An atomic cell is a host side word of 32 or 64 bits, created by `atomic-i32-new` or
`atomic-i64-new` with the initial value the caller names. It has no close primitive, on
purpose:

- A cell that is released while another thread may still load it would be a use after free
  whose detection is a race in itself. A cell therefore lives for the lifetime of the module
  instance, and the table of section 3.3 bounds how many a program can create.
- The initial value is written before the handle word is returned, so the first load of any
  other thread already observes either the initial value or a later store.
- The five primitives are the whole set. There is no `atomic-i32-exchange`, no
  `atomic-i32-or`, no `atomic-i32-fence`, and no atomic float, and a program that needs an
  operation the five do not give builds it from a compare and swap retry loop.
- A 64 bit cell is a single host word and never two 32 bit words, so `atomic-i64-load` never
  observes a torn value on any host, by the fallback rule of section 6.4.

### 3.5 The `thread-err` enum

One portable enumeration is the whole error vocabulary of this document. Its values are the
`i32` codes a primitive returns, and they are stable: a value is never reused for a different
meaning, and a new variant is appended at the end. The enum is separate from the `os-err` enum
of [OS_RUNTIME.md](OS_RUNTIME.md) section 3.5, from the `io-error` enum of [FS_IO.md](FS_IO.md)
section 5.1, and from the `net-err` enum of [NET_IO.md](NET_IO.md) section 5.1, on purpose, so
a thread failure can never be mistaken for a file, socket, or process failure by a program
that handles several of them. Where a variant has the same meaning as a row of the `os-err`
enum, the two codes are different numbers in two different enums and are never interchangeable;
the correspondence is by name only.

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `th-ok` | the operation completed; the result cell, when there is one, holds the value it produced |
| `1` | `th-bad-handle` | the handle word names no live slot of its table of section 3.3 |
| `2` | `th-invalid-arg` | a malformed argument: an ordering outside section 3.2, a failure ordering stronger than its success ordering, a negative or over large timeout, an entry word outside the thread entry table, or a wait on a mutex the caller does not hold |
| `3` | `th-oob` | a caller range left the linear memory of the module |
| `4` | `th-resource-limit` | the table of section 3.3 holds no free slot, or the host refused the creation and reports that it cannot create another thread |
| `5` | `th-not-supported` | the host has no thread capability at all, as section 6.2 and section 7 fix |
| `6` | `th-permission-denied` | the host or the embedder refused the operation for a permission reason |
| `7` | `th-not-owner` | the calling thread does not hold the mutex the call names |
| `8` | `th-deadlock` | the call would have the calling thread wait for itself, which section 3.7 refuses |
| `9` | `th-busy` | the call would destroy an object another thread is still using: a held mutex, or a condition variable with a waiter |
| `10` | `th-interrupted` | a host call was interrupted; a primitive of this document restarts the call internally and never returns this value |
| `11` | `th-would-block` | the host reports that the operation cannot complete now; a primitive of this document never returns this value |
| `12` | `th-io-error` | a host failure that names no more specific variant |
| `13` | `th-unknown` | the host value is outside every table row and cannot be classified further |

`th-interrupted` and `th-would-block` exist in the enum because the host mapping of section
3.8 is total and needs a row for the corresponding host values. A primitive of this document
never returns either one: a lock or a wait that a host call interrupts is restarted inside the
shim with the remaining time of its own deadline, and the surface has no non-blocking
primitive that could answer `th-would-block`.

#### 3.5.1 The structured result contract

Every primitive of section 5 answers one `i32` `thread-err` code, so a caller always reads the
same word first and never inspects a host number. The contract is the one
[OS_RUNTIME.md](OS_RUNTIME.md) section 3.5.1 fixes for the runtime boundary:

- **Code on return.** The return value is a variant of section 3.5. `th-ok` is success and
  every other variant is a failure the caller can branch on without a second call.
- **Value in the result cell.** A primitive that produces a value writes it as little-endian
  `i32` words at its `res-ptr` argument: the handle word, the loaded word, the previous word of
  an add, the observed word of a compare and swap, the outcome word of a try-lock or a
  condition wait, or the result word of a joined thread. A 64 bit value is written as two
  words, low word at offset `0` and high word at offset `4`.
- **Zero on failure.** When a primitive fails and has a result cell, it writes `0` into that
  cell, so a caller that ignores the code still reads a safe value and never a stale handle, a
  stale loaded word, or a stale outcome.
- **No raw host number.** No primitive returns a POSIX thread return value, a Win32
  `GetLastError` value, a host thread identity, a host mutex address, or a host condition
  address. A program that printed the return value of a primitive would print a variant of
  section 3.5 and nothing else.
- **One code per call.** A primitive answers one variant and never a bit set of them.
- **Outcomes that are values.** A `mutex-try-lock` that finds the mutex held answers `th-ok`
  with an outcome word of `0`, and a `condvar-wait-timeout-ns` that reaches its deadline
  answers `th-ok` with an outcome word of `0`. A bounded or a non-blocking attempt is never a
  failure a program has to unwrap from an error code.

#### 3.5.2 The outcome word of a try-lock and a condition wait

| Primitive | Result cell | Meaning of the value |
| --- | --- | --- |
| `mutex-try-lock` | one `i32` word | `1` the caller now holds the mutex; `0` another thread holds it and the caller holds nothing |
| `condvar-wait` | one `i32` word | always `1`: the wait returned after a wake |
| `condvar-wait-timeout-ns` | one `i32` word | `1` the wait returned after a wake; `0` the deadline passed |

A `mutex-try-lock` that writes `1` has acquired the mutex exactly as a successful `mutex-lock`
does, so the caller MUST reach a matching `mutex-unlock` on that path. A `condvar-wait` that
writes `1` may have been woken by a signal, a broadcast, or a host reason of its own, which is
the spurious wakeup rule of section 5.3.

### 3.6 The owner word and the current thread

The shim records, for a mutex, the identity of the thread that holds it, and derives the
calling thread's identity when a primitive that needs it runs. The identity is a host side
token that no Drogen value ever names:

| Rule | Statement |
| --- | --- |
| Main thread | the thread that began the module instance is a thread with an identity, even though it holds no thread handle; it may lock, wait, signal, and yield |
| Worker thread | a thread created by `thread-spawn` receives the identity the host assigned it, and the identity stays valid until that thread's entry returns |
| No portable identity | no primitive of this document returns an identity, takes one as an argument, or compares two of them; a program that needs to know which thread it is passes its own `i32` word as the entry argument |
| Stale identity | a slot that holds an identity of a thread that has ended is released by the rule of point 1 below, so an identity is never compared against a recycled one |

The owner word is what makes three answers deterministic:

1. **Self-relock is a refusal, not a hang.** A `mutex-lock` or a `mutex-try-lock` of a mutex
   the calling thread already holds answers `th-deadlock`; the surface has no recursive
   mutex, so the program that wants one builds it from a separate word.
2. **An unlock by a stranger is a refusal.** A `mutex-unlock` from a thread that does not hold
   the mutex answers `th-not-owner`, and the holder keeps the lock.
3. **A wait without the lock is a refusal.** `condvar-wait` and `condvar-wait-timeout-ns`
   require the calling thread to hold the mutex they name, and answer `th-not-owner` when it
   does not, exactly as the wait protocol requires. The two primitives are the only waiters
   that release the mutex while they sleep and reacquire it before they return.

### 3.7 Deadlock avoidance and the limits of the promise

| Situation | Answer |
| --- | --- |
| the calling thread locks a mutex it already holds | `th-deadlock`, no wait |
| the calling thread joins its own thread handle | `th-deadlock`, no wait |
| a thread unlocks a mutex it does not hold | `th-not-owner`, no wait |
| a thread waits on a condition variable without holding its mutex | `th-not-owner`, no wait |
| a thread closes a mutex another thread holds | `th-busy`, no wait |
| a thread closes a condition variable that has a waiter | `th-busy`, no wait |
| a thread joins a handle that already joined | the cached result word again, no host call |
| two threads take the same two mutexes in opposite order | the program's own responsibility; section 8 point 6 states the limit plainly |
| a thread holds a mutex and never releases it | the program's own responsibility |

The surface therefore makes every self referential wait a value and never a hang, and it
makes no promise at all about a lock ordering the program chooses. A program that needs an
order expresses it with one mutex and one guarded region, or with a channel of
[CONCURRENCY.md](CONCURRENCY.md).

### 3.8 Deterministic mapping from the two hosts

The host mapping is total, and every table below is normative as a correspondence by name:
the shim maps the host value it reads through the named row and never, in portable code,
compares a raw platform number. A host value with no row is `th-unknown`, so an unknown host
failure can never become `th-ok` and can never escape as a number.

**POSIX thread return values.** The POSIX thread calls of section 6.3 answer with the error
number they return rather than through `errno`, and the shim reads that returned value.

| Variant | POSIX names |
| --- | --- |
| `th-invalid-arg` | `EINVAL` |
| `th-permission-denied` | `EPERM`, `EACCES` |
| `th-deadlock` | `EDEADLK` |
| `th-busy` | `EBUSY` |
| `th-resource-limit` | `EAGAIN`, `ENOMEM` |
| `th-bad-handle` | `ESRCH` on a join call, and the shim's own table check, which reads no host value |
| `th-interrupted` | `EINTR` |
| `th-would-block` | `ETIMEDOUT`, `EWOULDBLOCK` |
| `th-not-supported` | `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP` |
| `th-io-error` | every host value the rows above do not name |
| `th-oob` | the shim's own range check, which reads no host value |

**Win32 `GetLastError`**

| Variant | `GetLastError` names |
| --- | --- |
| `th-invalid-arg` | `ERROR_INVALID_PARAMETER`, `ERROR_INVALID_NAME` |
| `th-permission-denied` | `ERROR_ACCESS_DENIED`, `ERROR_PRIVILEGE_NOT_HELD` |
| `th-resource-limit` | `ERROR_NOT_ENOUGH_MEMORY`, `ERROR_OUTOFMEMORY`, `ERROR_NOT_ENOUGH_QUOTA` |
| `th-busy` | `ERROR_BUSY`, `ERROR_SHARING_VIOLATION` |
| `th-bad-handle` | `ERROR_INVALID_HANDLE` on a join call, and the shim's own table check, which reads no host value |
| `th-would-block` | `ERROR_TIMEOUT`, `ERROR_SEM_TIMEOUT` |
| `th-not-supported` | `ERROR_NOT_SUPPORTED`, `ERROR_CALL_NOT_IMPLEMENTED` |
| `th-io-error` | `ERROR_GEN_FAILURE`, and every host value the rows above do not name |
| `th-oob` | the shim's own range check, which reads no host value |

`th-deadlock`, `th-not-owner`, and `th-busy` are produced by the shim's own owner word check
of section 3.6 on both hosts, so the two hosts answer them identically. `th-deadlock` has no
Win32 row because the shim never lets a self referential wait reach a host call.

**Parity rule.** For the same host state and the same inputs, the two mappings above MUST
produce the same variant, and the Wasm answer MUST be `th-not-supported` where section 7
fixes it. A conformance case therefore asserts on the variant and never on a host value, which
is what makes the two harnesses comparable byte for byte.

### 3.9 Deterministic resource cleanup

1. **Explicit close.** `mutex-close` and `condvar-close` release their slot and answer `th-ok`
   on the first call, `th-bad-handle` on a second call for the same word, and `th-busy` while
   another thread still uses the object. A closed slot destroys the host object, so a program
   that closes a mutex it holds loses it: the close on a held mutex is `th-busy` for that
   reason.
2. **Deferred close.** A `(defer (mutex-close h))` and a `(defer (thread-join h out))` of
   issue #179 are the recommended patterns, and section 2.4 makes the declaration carry
   `threads`.
3. **Host order at module exit.** When the module instance ends, the host joins every thread
   handle that was spawned and never joined, in ascending handle order, then closes every
   live mutex and condition variable slot in ascending handle order, then destroys the atomic
   cells in ascending slot order. The order is specified so a test can observe it, and it
   never replaces an explicit close: an object the program closed itself is not closed twice.
4. **Host order at thread exit.** When a thread entry returns, the host records its result
   word in its slot and leaves the slot live, so a later `thread-join` reads the cached word
   without a host call. A thread that returns while it still holds a mutex does not release
   that mutex; the holder word stays set, and every other thread that locks it blocks, which
   is why the `defer` pattern of point 2 is the recommended one.
5. **No hidden owner.** No primitive of this document allocates a handle on behalf of the
   program and returns nothing: each creating primitive either answers `th-ok` and writes a
   live word, or answers an error variant and writes `0` into the result cell, so a program
   can never leak a handle it does not hold.
6. **No host reclamation knob.** The surface offers no way to hand a table to the host, no
   `atexit`, no finalizer, and no destructor. The points where a slot is released are an
   explicit close, an explicit join, and the ascending order of point 3.

## 4. Static Send and Sync-Style Safety Rules

A thread boundary is a hole in every effect and ownership argument the program made on the
calling thread, and the rules of this section are what closes it. They are static, checked
before code generation, and they are stated over types and provenance rather than over values,
by the same discipline [OWNERSHIP.md](OWNERSHIP.md) section 3.4 uses.

### 4.1 The three classes of a type

Every type of a thread using module falls into one of three classes. The class is a property of
the type and never of a value, so two occurrences of the same type are always classified the
same way.

| Class | Meaning | May cross `thread-spawn` | May sit in a shared slot |
| --- | --- | --- | --- |
| sendable | a value whose whole reach is copied or moved with it and names no other thread's storage | yes | no |
| shareable | a handle word or scalar that names or holds a word two threads may reach at once | no, it is copied as a word | yes |
| neither | everything else: a borrow, a pointer, an aggregate with a non sendable component | no | no |

| Type | Class | Reason |
| --- | --- | --- |
| `i32`, `i64`, `f32`, `f64`, `unit`, the `bool` word of the surface | sendable and shareable | no address, copied by value |
| a copyable struct, array, enum, tuple, `opt`, or `res` whose every component is sendable | sendable | the copy carries every component |
| `(own T)` | sendable when `T` is sendable | ownership moves and leaves no second owner |
| `(borrow T)` | neither | it names an owner that stays on the calling thread |
| `(borrow-mut T)` | neither | as above, and it is exclusive besides |
| `(ptr T)`, `(mut-ptr T)` | neither | an address with no ownership and no guard |
| an atomic cell handle, a mutex handle, a condition variable handle, a thread handle | shareable | it names a slot of the table of section 3.3, which the shim owns |
| a linear-memory address word of section 4.3 | neither | the provenance is an address into the arena |
| any aggregate, `opt`, `res`, or `(own ...)` that contains a component of class neither | neither | one unsafe component makes the whole value unsafe |
| a closure value | neither | its captured environment is storage of the thread that built it |

The four handle kinds are shareable in the narrow sense that both a sendable copy and a shared
slot may hold one: the word is a small integer, and the storage it names is a slot that only
the shim indexes. That is the whole mechanism, and section 3.1 is why it is sound.

### 4.2 The thread entry table and the entry word

`thread-spawn` does not name a function by pointer or by closure. It names an entry by its
index in a fixed table the module declares, in the style of the `(exports ...)` member of
[CORE_IR.md](CORE_IR.md) section 2:

    (ir-module drogen-example/work
      (version "0.1")
      (thread-entries (worker))
      ...)

| Rule | Statement |
| --- | --- |
| Shape | `(thread-entries (Name ...))` is a module member, and its names are assigned indices `0` to `n - 1` in the order they are written. |
| Members | Every name MUST be a `def-fn` of the same module. A name that is an `import`, an `extern`, or a name the module does not define is `DRG-E3003`. |
| Signature | Every entry MUST have the exact type `(fn (i32) (i32) E)` for some effect set `E` of the entry's own declaration. The one parameter is the argument word, and the one result is the result word a join returns. |
| Effects | The entry's effect set is checked exactly like any other function's. It MUST declare `threads` itself to touch a shared object, and it gains nothing from the spawning caller's declaration. |
| Index | The entry word passed to `thread-spawn` MUST be a literal `i32` inside the range of the table. A non-literal, a negative literal, and a literal at or past the end are `DRG-E3024`. |
| Absent member | A module with no `(thread-entries ...)` member has an empty table, and every `thread-spawn` in it is `DRG-E3024`. |
| Canonical order | The member is serialized in source order after the `exports` member, so the index of an entry is stable across runs and across backends. |
| No dynamic dispatch | Two spawns of the same entry are two independent threads with separate arguments. There is no way to compute an entry word, and no way to spawn a function the table does not list. |

Because the entry is fixed at compile time and its signature is one `i32` in and one `i32` out,
the boundary carries exactly one word, and the rules below decide what that word may be.

### 4.3 The `thread-spawn` boundary rules

The `arg` operand of `thread-spawn` is the only value that crosses from the calling thread to
the new one, and the following rules are the whole set that constrains it.

| Id | Rule | Result |
| --- | --- | --- |
| S1 | The `arg` operand MUST have a sendable type of section 4.1, or a shareable handle word. | `DRG-E3020` |
| S2 | A value whose provenance is a linear-memory address, namely the result of `alloc-bytes`, `arena-mark`, `region-push`, a `(ptr T)`, a `(mut-ptr T)`, or a borrow, MUST NOT be the `arg` operand. | `DRG-E3021` |
| S3 | A borrow, an exclusive borrow, and a raw pointer are never sendable, even when they are wrapped in an `(own ...)`, a struct, an array, an `opt`, or a `res`. | `DRG-E3020` |
| S4 | A value the checker classifies as class neither MUST NOT be captured by a closure a thread entry can reach, because the capture would move the same storage behind the boundary that S1 and S2 refuse. | `DRG-E3020` |
| S5 | A memory access whose base address word was loaded from an atomic cell or from a guarded global MUST be inside an `(unsafe ...)` block of issue #181, and the enclosing function MUST declare `unsafe` as well as `threads`. | `DRG-E3004` when `unsafe` is not declared, by section 2.4 |
| S6 | A guarded global of section 4.5 MUST have a shareable payload type; an `(own ...)`, a borrow, a pointer, or an aggregate containing one is refused at the declaration. | `DRG-E3023` |
| S7 | The entry's own declaration MUST be checked in full. A thread entry that calls a function whose effects it does not declare is `DRG-E3004` at that declaration, and the calling thread's declaration neither covers it nor excuses it. | `DRG-E3004` |

Three properties of the set are worth stating plainly.

1. **A handle word is the sanctioned carrier.** A parent that wants a worker to touch a shared
   object passes the handle word of an atomic cell, a mutex, or a condition variable as the
   `arg` operand, which S1 allows and S2 does not touch, because a handle is a table index and
   never an address. In the other direction a parent that wants to hand over exclusive
   ownership passes an `(own T)` whose payload is sendable, and the ownership rules of
   [OWNERSHIP.md](OWNERSHIP.md) kill the parent's binding at the transfer.
2. **No pointer laundering.** Casting an address to an `i32` needs `unsafe` by
   [CAPABILITIES.md](CAPABILITIES.md) section 8.2, and the checker keeps the address provenance
   of that word, so S2 still refuses it at the boundary. `unsafe` never converts a non sendable
   provenance into a sendable one.
3. **A refusal is at the spawn site.** The record names the operand, the class it was given, and
   the entry word, and no lowering of the offending function is emitted.

### 4.4 Thread-reachable functions and mutable module globals

A function is **thread-reachable** when it is a thread entry of section 4.2, or is called
directly or indirectly from a thread entry of the same module. The set is computed from the
call graph the checker already builds for the effect rule of [CAPABILITIES.md](CAPABILITIES.md)
section 1, so it is a static and finite set.

| Global kind | Access from a function that is not thread-reachable | Access from a thread-reachable function |
| --- | --- | --- |
| immutable `(global Name T (init ...))` | allowed, reports no effect | allowed, reports no effect |
| mutable `(global Name T (init ...) (mut))` with no guard | allowed, and the access is a data race as soon as two threads run | `DRG-E3022` |
| mutable guarded global of section 4.5 | allowed | allowed only inside the lock region that holds its guard, else `DRG-E3022` |

The rule is a refusal rather than a warning because a mutable global without a guard is exactly
the shared mutable state that [CONCURRENCY.md](CONCURRENCY.md) section 1.1 forbids, and the
whole point of the `threads` tag is to make the sanctioned way of sharing explicit. A program
that wants the old behaviour for a global it knows only the main thread touches keeps that
global out of the thread-reachable set, and nothing changes for it.

An immutable global stays fully reachable: it is initialized at module construction time, it is
never written again, so two threads that read it read the same bytes forever, and the access
reports no effect by [CORE_IR.md](CORE_IR.md) section 2.2.

### 4.5 Guarded globals and the `(with-lock ...)` region

The planned home of shared mutable state is one global plus one mutex plus one lexical region. A
mutable global carries an optional trailing guard marker, in the same position the existing
`(mut)` marker occupies:

```
(global encounters i32 (init i32 0i32) (mut) (guard counter-mutex))
```

| Rule | Statement |
| --- | --- |
| Guard operand | The marker names another module global whose value is a mutex handle word. |
| Guard kind | A guard that names a global holding anything other than a mutex handle word, and a guard on a global without the `(mut)` marker, are `DRG-E3003`. |
| Payload | The payload type MUST be sendable or shareable by section 4.1, or `DRG-E3023`. |
| Effect | Reading a guarded global reports no effect, exactly as any global read does. Writing one reports `alloc`, exactly as any global write does, plus `threads` through the surrounding region. |
| Reach | A guarded global is a module level object, so the mutex it names is created once at module start and destroyed at module end by the order of section 3.9. |

The lock region is one surface form, and it is the only place the checker obtains the fact that
a mutex is held:

```
(with-lock M EXPR ...)
```

| Rule | Statement |
| --- | --- |
| Locking | `M` is an `i32` expression holding a mutex handle. The form locks `M` before the first body expression and unlocks it after the last. |
| Every exit edge | The unlock is expanded on every exit edge of the region by the same mechanism [CORE_IR.md](CORE_IR.md) section 4.8 fixes for `defer`: fallthrough, every `return`, and every early return edge produced by `try` propagation. The returned value is evaluated first and saved, so the unlock cannot change it. |
| Effect | The effect set of the form is `threads` plus the union of the effects of its body. A function that contains the form MUST declare `threads`. |
| Value | The value of the form is the value of its last body expression, or `unit` when the body holds none. |
| Guard fact | Inside the body, and only inside it, the checker records that `M` is held, which is what lifts the refusal of section 4.4 for the globals guarded by `M`. |
| Nested guards | Two regions over two different mutexes nest and grant both guards. A region over a mutex already held by the enclosing region is `DRG-E3022`, because the surface has no recursive mutex and the inner lock would answer `th-deadlock`. |
| Condition wait inside | A `condvar-wait` or `condvar-wait-timeout-ns` on the same mutex inside the region is allowed: the wait releases and reacquires the mutex, and the region still holds it after the wait returns. |
| Raw lock is not a guard | A lock taken with the raw `mutex-lock` primitive grants no guard. A guarded global reached between a raw `mutex-lock` and its `mutex-unlock` is still `DRG-E3022`, which keeps the check purely lexical and decidable. |

A program that must not block on the lock uses the raw primitives and an atomic cell instead:
`mutex-try-lock` writes its outcome word, and the region form is not involved. That is the one
place the surface deliberately trades a static guard for a runtime answer, and the trade is
visible in the source.

### 4.6 Interaction with `own`, `borrow`, atomics, and a mutex

| Value | May be stored in an atomic cell | May sit behind a mutex guard | May be the spawn argument |
| --- | --- | --- | --- |
| `i32`, `i64`, an `f32` word, `unit` | yes, as one word of the cell | yes | yes |
| a handle word of section 3.3 | yes, as one word of the cell | yes | yes |
| a copyable aggregate of scalars | no, a cell holds one word | yes, within the payload rule of S6 | yes |
| `(own T)` with sendable `T` | no | no, by S6 | yes, ownership moves |
| `(borrow T)`, `(borrow-mut T)` | no | no | no |
| `(ptr T)`, `(mut-ptr T)` | no | no | no |
| a linear-memory address word | yes, the word is a scalar, but S5 requires `unsafe` to dereference it afterwards | as above | no, by S2 |

- **An atomic cell is the only shared word.** A program that needs a shared counter uses an
  `atomic-i32` cell and `atomic-i32-add`; a program that needs a shared structure uses a mutex
  and a guarded global, or an atomic cell that publishes a handle of another object.
- **A mutex guards a region, not a value.** The surface has no generic locked pointer and no
  typed mutex. The guard is the lexical region of section 4.5, and the value behind it is a
  guarded global, so a program never holds a "pointer to the locked data" that could outlive
  the lock.
- **A borrow never becomes shareable by being wrapped.** Wrapping a borrow in an owned
  aggregate, in an `opt`, or in a `res` leaves the class at neither, by section 4.1, so no
  combination of the ownership constructors can launder a borrow across a thread boundary.
- **An owned value crosses once.** Moving an `(own T)` into a thread entry transfers the single
  owner to the new thread, and the calling thread's binding is dead from that point by the move
  rule of [OWNERSHIP.md](OWNERSHIP.md) section 3.1. There is no second owner and no shared
  access, so no lock is needed for it.

### 4.7 Proposed diagnostics

Five codes are proposed for the rules of this section. They are **planned and are not yet
registered in [DIAGNOSTICS.md](DIAGNOSTICS.md)**. The `DRG-E3xxx` band of that document holds
`DRG-E3001` to `DRG-E3006` today, so the five codes below are reserved for this work and MUST
be registered as rows of that section before an implementation reports them. Until they are
registered, an implementation of a rule of this section reports the existing `DRG-E3003` type
mismatch record with the same prose, and the diagnostic stream keeps the structure it has.

| Code | Name | Condition | Rule |
| --- | --- | --- | --- |
| `DRG-E3020` | `non-send-capture` | a value of class neither crosses the `thread-spawn` boundary, or is captured by a closure a thread entry can reach | S1, S3, S4 |
| `DRG-E3021` | `non-send-address` | a value whose provenance is a linear-memory address is the `arg` operand of `thread-spawn` | S2 |
| `DRG-E3022` | `unguarded-shared-global` | a thread-reachable function reads or writes a mutable global without holding its guard, or a lock region nests a mutex it already holds | section 4.4, section 4.5 |
| `DRG-E3023` | `non-shareable-guard` | a guarded global carries a payload that is neither sendable nor shareable, or a guard names something other than a mutex handle word | S6, section 4.5 |
| `DRG-E3024` | `bad-thread-entry` | the entry word of `thread-spawn` is not a literal index inside the module's thread entry table | section 4.2 |

Three notes bind those codes:

1. **Deterministic order.** The checker reports the first offending site in the order:
   declaration order, then source position, then operand position. Two runs over the same
   source therefore produce the same list.
2. **No `DRG-E4001` for these.** A thread using module is well formed once the feature lands,
   so a violation of this section is a static rejection and never an unsupported node.
3. **The record carries the operand.** Each record names the offending operand, the class the
   checker gave it, and the entry word of the spawn site, by the shape
   [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 fixes for the effect record.

## 5. Surface Primitives, Signatures, and Limits

Every primitive below is a Core IR built-in of the `threads` namespace, spelled bare or through
the call form of section 2.1, with the effect set of section 2.2. The return value is an `i32`
`thread-err` code of section 3.5: `0` is `th-ok` and every other value is one variant of that
enum. A primitive that produces a value writes it as little-endian `i32` words at the caller's
result cell, and every caller-supplied range is checked against the size of the linear memory
before a byte is read or written, by the rule of section 6.6.

| Core IR | Parameters | Effect set | Return |
| --- | --- | --- | --- |
| `atomic-i32-new` | `init i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i32-load` | `cell i32`, `order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i32-store` | `cell i32`, `value i32`, `order i32` | `threads` | `i32` |
| `atomic-i32-add` | `cell i32`, `delta i32`, `order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i32-cas` | `cell i32`, `expected i32`, `desired i32`, `ok-order i32`, `fail-order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i64-new` | `init i64`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i64-load` | `cell i32`, `order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i64-store` | `cell i32`, `value i64`, `order i32` | `threads` | `i32` |
| `atomic-i64-add` | `cell i32`, `delta i64`, `order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `atomic-i64-cas` | `cell i32`, `expected i64`, `desired i64`, `ok-order i32`, `fail-order i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `mutex-new` | `res-ptr i32` | `threads alloc` | `i32` |
| `mutex-lock` | `mutex i32` | `threads` | `i32` |
| `mutex-try-lock` | `mutex i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `mutex-unlock` | `mutex i32` | `threads` | `i32` |
| `mutex-close` | `mutex i32` | `threads` | `i32` |
| `condvar-new` | `res-ptr i32` | `threads alloc` | `i32` |
| `condvar-wait` | `condvar i32`, `mutex i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `condvar-wait-timeout-ns` | `condvar i32`, `mutex i32`, `timeout-ns i64`, `res-ptr i32` | `threads alloc` | `i32` |
| `condvar-signal` | `condvar i32` | `threads` | `i32` |
| `condvar-broadcast` | `condvar i32` | `threads` | `i32` |
| `condvar-close` | `condvar i32` | `threads` | `i32` |
| `thread-spawn` | `entry i32`, `arg i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `thread-join` | `thread i32`, `res-ptr i32` | `threads alloc` | `i32` |
| `thread-yield` | none | `threads` | `i32` |

The twenty-four rows above are the whole surface. A form that is not in the table is not a
primitive of this document, so there is no `thread-detach`, no `thread-sleep` (a sleep is
`sleep-ns` of [OS_RUNTIME.md](OS_RUNTIME.md) and needs `clock`), no `mutex-timed-lock`, no
`atomic-fence`, no read-write lock, and no select over atomics. Every result cell is written
before the call returns `th-ok`, and `0` is written on failure by section 3.5.1.

### 5.1 Atomics: the five operations

- `atomic-i32-new init res-ptr` creates a cell holding `init`, writes its handle word at
  `res-ptr`, and answers `th-ok`. A table with no free slot answers `th-resource-limit` and
  writes `0`. The same form is `atomic-i64-new init res-ptr` for a 64 bit cell.
- `atomic-i32-load cell order res-ptr` reads the cell with the ordering of `order`, writes the
  word at `res-ptr`, and answers `th-ok`. `atomic-i64-load` writes 8 bytes, low word at offset
  `0`, and the pair comes from a single host read of one 64 bit word.
- `atomic-i32-store cell value order` writes `value` into the cell with the ordering of
  `order` and answers `th-ok`. It writes no result cell, which is why its effect set is
  `threads` alone.
- `atomic-i32-add cell delta order res-ptr` adds `delta` to the cell atomically, writes the
  value the cell held before the addition at `res-ptr`, and answers `th-ok`. The addition wraps
  modulo two to the thirty-second on an `i32` cell and modulo two to the sixty-fourth on an
  `i64` cell, on every host, because wrapping is what the operation means and not a host
  artefact.
- `atomic-i32-cas cell expected desired ok-order fail-order res-ptr` compares the cell with
  `expected`. When they are equal the cell becomes `desired` with the `ok-order` ordering, and
  when they differ the cell is left alone with the `fail-order` ordering. On both arms the word
  the cell held at the comparison is written at `res-ptr`, so a caller reads `expected` back on
  success and the current value on failure, and the answer is `th-ok` either way.
- **One code, no failure arm.** A compare and swap that does not swap is not an error: the
  answer is `th-ok` and the observed word tells the caller what happened. A caller that wants a
  boolean compares the observed word with its own `expected`.
- **Orderings are checked before the access.** An ordering outside section 3.2, and a failure
  ordering stronger than its success ordering, answer `th-invalid-arg` with no host call made
  with the cell not accessed.
- **No retry loop inside the shim.** The shim performs one strong compare and swap per call and
  never retries. A retry loop is the caller's, so the number of host attempts is a property of
  the program and not of the runtime.

### 5.2 Mutex: new, lock, try-lock, unlock, close

| Primitive | Behavior |
| --- | --- |
| `mutex-new res-ptr` | creates an unlocked non-recursive mutex in a free slot, writes its handle word at `res-ptr`, and answers `th-ok`. A full table answers `th-resource-limit` and writes `0`. |
| `mutex-lock mutex` | acquires the mutex, blocking while another thread holds it, and answers `th-ok`. A self relock answers `th-deadlock` by section 3.6 without blocking. |
| `mutex-try-lock mutex res-ptr` | makes one attempt. It writes `1` at `res-ptr` and answers `th-ok` when the caller now holds the mutex, and writes `0` with `th-ok` when another thread holds it. It never blocks. |
| `mutex-unlock mutex` | releases a mutex the calling thread holds and answers `th-ok`. A call from a thread that does not hold it answers `th-not-owner` and leaves the lock where it was. |
| `mutex-close mutex` | releases the slot and destroys the host object, answering `th-ok` on the first call and `th-bad-handle` on a second call for the same word. A mutex another thread holds answers `th-busy`. |

- **Non-recursive by definition.** One hold at a time, by one thread. A program that needs a
  recursion count builds it from an `atomic-i32` cell and a mutex.
- **No fairness promise.** Nothing in this document promises which waiting thread the host
  wakes next, in which order two waiters proceed, or how long a lock takes to acquire. The
  only ordering a program may rely on is the ordering its own atomic memory arguments name.
- **A lock orders its region.** Acquiring and releasing a mutex carries the ordering a host
  lock carries on both hosts, so a write a thread performs while it holds a mutex is observable
  to the thread that acquires the mutex afterwards. This is the one synchronization guarantee
  the mutex makes, and it is the guarantee the `(with-lock ...)` region of section 4.5 is
  written for.

### 5.3 Condition variable: wait, bounded wait, signal, broadcast, close

| Primitive | Behavior |
| --- | --- |
| `condvar-new res-ptr` | creates a condition variable in a free slot, writes its handle word at `res-ptr`, and answers `th-ok`. A full table answers `th-resource-limit` and writes `0`. |
| `condvar-wait condvar mutex res-ptr` | releases the mutex, waits until another thread signals or broadcasts this condition variable, reacquires the mutex, writes `1` at `res-ptr`, and answers `th-ok`. A caller that does not hold the mutex answers `th-not-owner`. |
| `condvar-wait-timeout-ns condvar mutex timeout-ns res-ptr` | the same, bounded by `timeout-ns`. It writes `1` and answers `th-ok` when it was woken, and writes `0` with `th-ok` when the deadline passed. |
| `condvar-signal condvar` | wakes at least one thread waiting on this condition variable and answers `th-ok`. It wakes nobody when no thread waits. |
| `condvar-broadcast condvar` | wakes every thread waiting on this condition variable and answers `th-ok`. |
| `condvar-close condvar` | releases the slot and destroys the host object, answering `th-ok` on the first call and `th-bad-handle` on a second. A condition variable with a waiter answers `th-busy`. |

The spurious wakeup rule is the whole reason a condition variable is not a queue:

1. **A wait may return without a signal.** A host may wake a waiter for a reason of its own, so
   `condvar-wait` answers `th-ok` with an outcome word of `1` in cases where no thread of the
   program called `condvar-signal` or `condvar-broadcast`. This is not an error and never
   becomes an error code.
2. **A program MUST re-check its predicate.** Because of point 1, a correct program wraps the
   wait in a loop that reads the shared state it is waiting for inside the same lock region, and
   waits again while the predicate is false. The specification requires the pattern and never
   the loop: `condvar-wait` is one wait and one wake, and the checker neither counts the waits
   nor proves that the loop terminates.
3. **A signal is a hint, not a count.** A `condvar-signal` that arrives with no waiter is lost,
   and two signals with one waiter produce one wake. The surface counts nothing, exactly as the
   signal subscription of [OS_RUNTIME.md](OS_RUNTIME.md) section 4.4 counts nothing.
4. **The lock is held on return.** Both wait primitives reacquire the mutex before they return,
   so a `(with-lock ...)` region that contains a wait still holds its mutex afterwards, and the
   guarded global rule of section 4.4 keeps holding.
5. **Bounds.** A `timeout-ns` of `0` is a poll: the primitive checks the host once and answers
   `th-ok` with `0` at the result cell when no wake is pending. A negative value, and a value
   above `DRG_CONDVAR_WAIT_MAX_NS`, is `th-invalid-arg` and the shim waits for no time at all. A
   deadline is measured on the monotonic clock of [OS_RUNTIME.md](OS_RUNTIME.md) section 3.1 and
   never on the wall clock, so a machine whose clock moves backwards cannot turn a bounded wait
   into an unbounded one.
6. **Restart.** A host wait that returns because it was interrupted is restarted with the time
   that is left of the caller's own deadline, so the primitive never answers `th-interrupted`
   and never returns before the deadline it reported.

### 5.4 Threads: spawn, join, and yield

| Primitive | Behavior |
| --- | --- |
| `thread-spawn entry arg res-ptr` | starts one host thread that calls the thread entry of section 4.2 whose index is `entry`, with `arg` as its one parameter word, writes the handle word at `res-ptr`, and answers `th-ok`. |
| `thread-join thread res-ptr` | waits for the thread the handle names to return, writes its `i32` result word at `res-ptr`, and answers `th-ok`. A joined handle answers the cached word again with no host call. |
| `thread-yield` | offers the processor to another ready thread of the host and answers `th-ok`. |

- **`thread-spawn` returns as soon as the thread exists.** It never waits for the entry to
  reach a particular instruction, to lock anything, or to return, so a program that spawns a
  thread that immediately blocks still gets its handle back.
- **A failed spawn creates no handle.** A spawn that answers anything other than `th-ok`
  consumes no slot of the thread table, writes `0` into the result cell, and leaves no thread
  running behind it.
- **Deterministic capacity.** A spawn when the thread table holds no free slot is
  `th-resource-limit` before any host call is made, so the answer does not depend on the host
  thread limit of the machine.
- **Exactly one host thread per handle.** The shim never uses a pool and never reuses a host
  thread, so the count of host threads a program can create is exactly the count of slots the
  table has, and a program that asks for sixteen threads and no more never races a pool limit.
- **`thread-join` is the only way to learn a result.** The entry returns one `i32`, the handle
  carries it to the joiner, and no shared slot is involved, so a program that wants a computed
  answer back needs no atomic cell for it.
- **`thread-yield` promises nothing.** It is a hint that the host may reschedule at that point.
  The host may return immediately, may switch to another thread, or may switch and come back, so
  a program MUST NOT use a yield as a synchronization point. A program that needs one uses an
  atomic cell or a mutex.
- **No detach.** A program that spawns a thread and never joins it is still correct, because
  the host joins it at module exit by the ascending order of section 3.9 point 3, but the
  program then learns nothing about when the thread finished and nothing about its result.

### 5.5 Constants and limits

| Constant | Value | Meaning |
| --- | --- | --- |
| `DRG_ATOMIC_MAX_CELLS` | `64` | the slot count of the atomic cell table of section 3.3 |
| `DRG_MUTEX_MAX_HANDLES` | `32` | the slot count of the mutex table of section 3.3 |
| `DRG_CONDVAR_MAX_HANDLES` | `32` | the slot count of the condition variable table of section 3.3 |
| `DRG_THREAD_MAX_HANDLES` | `16` | the slot count of the thread table of section 3.3 |
| `DRG_MEM_RELAXED` | `0` | the `relaxed` ordering of section 3.2 |
| `DRG_MEM_ACQUIRE` | `1` | the `acquire` ordering of section 3.2 |
| `DRG_MEM_RELEASE` | `2` | the `release` ordering of section 3.2 |
| `DRG_MEM_ACQ_REL` | `3` | the `acq-rel` ordering of section 3.2 |
| `DRG_MEM_SEQ_CST` | `4` | the `seq-cst` ordering of section 3.2 |
| `DRG_CONDVAR_WAIT_MAX_NS` | `3600000000000` | the largest bounded wait one `condvar-wait-timeout-ns` call accepts, one hour |
| `DRG_THREAD_STACK_BYTES` | `262144` | the fixed host stack size the shim requests for one thread |

Every constant is a plain `i32` or `i64` literal of the program, is fixed by this document, and
is never read from the host. The stack size is a request the shim makes of the host and never a
promise: a host that refuses it answers `th-resource-limit` from `thread-spawn`, and a host
that rounds it up to its own granularity still runs the same program, because no Drogen value
exposes the stack and a thread's stack cannot be addressed through a handle.

## 6. C99 Runtime Shim ABI (`include/drogen_rt.h`)

### 6.1 Signature table

Every primitive of section 5 is emitted as a call to one helper, and every helper carries the
prefix of its own family:

| Core IR | WebAssembly import | Signature | C99 helper |
| --- | --- | --- | --- |
| `atomic-i32-new` | `env.atomic_i32_new` | `(i32 i32) -> i32` | `drg_atomic_i32_new` |
| `atomic-i32-load` | `env.atomic_i32_load` | `(i32 i32 i32) -> i32` | `drg_atomic_i32_load` |
| `atomic-i32-store` | `env.atomic_i32_store` | `(i32 i32 i32) -> i32` | `drg_atomic_i32_store` |
| `atomic-i32-add` | `env.atomic_i32_add` | `(i32 i32 i32 i32) -> i32` | `drg_atomic_i32_add` |
| `atomic-i32-cas` | `env.atomic_i32_cas` | `(i32 i32 i32 i32 i32 i32) -> i32` | `drg_atomic_i32_cas` |
| `atomic-i64-new` | `env.atomic_i64_new` | `(i64 i32) -> i32` | `drg_atomic_i64_new` |
| `atomic-i64-load` | `env.atomic_i64_load` | `(i32 i32 i32) -> i32` | `drg_atomic_i64_load` |
| `atomic-i64-store` | `env.atomic_i64_store` | `(i32 i64 i32) -> i32` | `drg_atomic_i64_store` |
| `atomic-i64-add` | `env.atomic_i64_add` | `(i32 i64 i32 i32) -> i32` | `drg_atomic_i64_add` |
| `atomic-i64-cas` | `env.atomic_i64_cas` | `(i32 i64 i64 i32 i32 i32) -> i32` | `drg_atomic_i64_cas` |
| `mutex-new` | `env.mutex_new` | `(i32) -> i32` | `drg_mutex_new` |
| `mutex-lock` | `env.mutex_lock` | `(i32) -> i32` | `drg_mutex_lock` |
| `mutex-try-lock` | `env.mutex_try_lock` | `(i32 i32) -> i32` | `drg_mutex_try_lock` |
| `mutex-unlock` | `env.mutex_unlock` | `(i32) -> i32` | `drg_mutex_unlock` |
| `mutex-close` | `env.mutex_close` | `(i32) -> i32` | `drg_mutex_close` |
| `condvar-new` | `env.condvar_new` | `(i32) -> i32` | `drg_condvar_new` |
| `condvar-wait` | `env.condvar_wait` | `(i32 i32 i32) -> i32` | `drg_condvar_wait` |
| `condvar-wait-timeout-ns` | `env.condvar_wait_timeout_ns` | `(i32 i32 i64 i32) -> i32` | `drg_condvar_wait_timeout_ns` |
| `condvar-signal` | `env.condvar_signal` | `(i32) -> i32` | `drg_condvar_signal` |
| `condvar-broadcast` | `env.condvar_broadcast` | `(i32) -> i32` | `drg_condvar_broadcast` |
| `condvar-close` | `env.condvar_close` | `(i32) -> i32` | `drg_condvar_close` |
| `thread-spawn` | `env.thread_spawn` | `(i32 i32 i32) -> i32` | `drg_thread_spawn` |
| `thread-join` | `env.thread_join` | `(i32 i32) -> i32` | `drg_thread_join` |
| `thread-yield` | `env.thread_yield` | `() -> i32` | `drg_thread_yield` |

The twenty-four names above are appended to the planned `threads` namespace of
[ABI.md](ABI.md) section 7.2 in the order of the table, and the Import section lists the
referenced primitives in that canonical order so the import indices stay deterministic. Each
name is stable and is never reused for a different signature, by the versioned ABI rules of
that document section 7.3. A module that references no primitive of this document writes no
Import entry and no import index, so it emits exactly the bytes it emits today.

Every C99 helper has the signature `int32_t drg_<name>(int32_t ...)`, or the one with an
`int64_t` parameter the table names, is `static inline`, and carries `DRG_MAYBE_UNUSED`,
exactly like the #75 shims, so a unit that never reaches one compiles clean under
`-std=c99 -Wall -Wextra -Werror` and a link step of several generated units has no duplicate
symbol. The generated C names only the helpers the module references.

### 6.2 The feature gate

The surface is behind one compile time gate, `DRG_ENABLE_THREADS`, because a freestanding build
has no thread library to reach and a Wasm build has no thread host at all:

| Build | Behavior |
| --- | --- |
| `-DDRG_ENABLE_THREADS` on POSIX | the helpers reach `pthread.h`, `sched.h`, and `time.h`, and the runtime links with the platform thread library |
| `-DDRG_ENABLE_THREADS` on Win32 | the helpers reach `windows.h` and use the synchronized primitives of section 6.5 |
| `DRG_ENABLE_THREADS` not defined | no thread header is included, the helpers compile as one-line stubs that answer `th-not-supported`, and a program that calls a primitive still links and still answers a value |
| `DRG_ENABLE_THREADS` defined on a host that advertises no thread support | the build fails with a compile time error that names the gate and the host, rather than emitting a stub that looks like a working mutex |

The gate is a build property and never a source property: the same `.drg` source compiles with
the gate on and with the gate off, and the only difference is the value the primitive answers.
A program that declares `threads` in its effect set but never calls a primitive is unaffected by
the gate either way. The gate also states the one thing the stub MUST NOT do: it MUST NOT
answer `th-ok` from a primitive that would have blocked, because a stub that pretends a lock
was taken would let a program that never runs two threads pass a test that a real host fails.

### 6.3 POSIX side

1. **Threads.** `drg_thread_spawn` validates its ranges and its entry word, reserves a slot of
   the thread table of section 3.3, and calls `pthread_create` with the default attributes and
   the stack size `DRG_THREAD_STACK_BYTES` requested through `pthread_attr_setstacksize` when
   the platform accepts it. The shim keeps the `pthread_t` inside the slot and never exposes it.
   `drg_thread_join` calls `pthread_join` once per handle and caches the entry's `i32` result
   word in the slot. `drg_thread_yield` calls `sched_yield`.
2. **Mutexes.** `drg_mutex_new` initializes a `pthread_mutex_t` with the default attributes, so
   the mutex is non-recursive and has no priority inheritance, and the slot starts with no
   owner, so a fresh mutex is unheld. `drg_mutex_lock` calls
   `pthread_mutex_lock`, `drg_mutex_try_lock` calls `pthread_mutex_trylock`,
   `drg_mutex_unlock` calls `pthread_mutex_unlock`, and `drg_mutex_close` calls
   `pthread_mutex_destroy`. The owner word check of section 3.6 runs before the host call, so a
   self relock never reaches `pthread_mutex_lock`.
3. **Condition variables.** `drg_condvar_new` initializes a `pthread_cond_t`.
   `drg_condvar_wait` calls `pthread_cond_wait`. `drg_condvar_wait_timeout_ns` converts the
   remaining deadline to a `timespec` on the monotonic clock the shim selects for the condition
   variable and calls `pthread_cond_timedwait`, restarting the call with the remaining time when
   the host returns an interrupted status, so the primitive never surfaces an interruption.
   `drg_condvar_signal` calls `pthread_cond_signal`, `drg_condvar_broadcast` calls
   `pthread_cond_broadcast`, and `drg_condvar_close` calls `pthread_cond_destroy`, which the
   shim only reaches after the owner word check of section 3.3 has refused a waiting object.
4. **Thread identity.** The shim derives the calling thread's identity from `pthread_self` and
   compares it with the identity it stored in the slot. It stores no identity in a Drogen value
   and never compares two identities in portable code.
5. **Error mapping.** Every POSIX thread call answers with the error number it returns, and the
   shim maps that value through the table of section 3.8. `errno` is read for the calls that
   report through it and cleared before the next call, so a stale value can never be attributed
   to a later failure.
6. **No lost wakeup by construction.** The wait primitives release the mutex and reacquire it in
   one host call, so no signal of the program can be lost between the release and the sleep.
   The shim never builds a wait out of an unlock, a poll, and a lock.
7. **No thread cancellation.** The shim never calls a cancellation primitive and never enables
   cancellation on a thread it created, so a thread ends only when its entry returns.

### 6.4 Atomics: the C11 path and the two fallbacks

The atomic primitives of section 5.1 must be genuinely atomic on every host the C99 backend
supports, and the runtime header may not require a standard newer than C99. The shim therefore
selects one of three implementations, in this fixed order, and the selection is a compile time
decision that never changes the portable answer:

| Order | Condition | Implementation |
| --- | --- | --- |
| 1 | `__STDC_VERSION__ >= 201112L && !defined(__STDC_NO_ATOMICS__)` | the C11 `<stdatomic.h>` types and the explicit ordering operations |
| 2 | C11 atomics unavailable, compiler atomic builtins present | the compiler's own atomic builtins with the ordering each documents |
| 3 | neither available | the mutex serialized fallback below |

**Path 1: C11 `<stdatomic.h>`.** A 32 bit cell is an `atomic_int` and a 64 bit cell is an
`atomic_llong`, so the storage is exactly one host word of the matching width. The five
operations map onto `atomic_load_explicit`, `atomic_store_explicit`,
`atomic_fetch_add_explicit`, and `atomic_compare_exchange_strong_explicit`, and each
`DRG_MEM_*` code of section 3.2 maps onto the `memory_order_*` constant of the same name. A
compare and swap passes its two orderings straight through. The shim reads and writes the cell
through these operations only, so the compiler cannot reorder a program's accesses across them.

**Path 2: compiler builtins.** Where the standard header is absent but the compiler provides
its own atomic builtins, the shim uses them with the explicit ordering argument each takes, and
it never uses a builtin that cannot name an ordering. A builtin that performs a sequential
consistency fence on a host whose ordering argument is ignored is acceptable there, because a
stronger ordering is always a valid refinement of a weaker one.

**Path 3: the mutex serialized fallback.** This is the fallback section 3.4 and section 5.1
refer to, and it is a first class implementation rather than an emergency:

1. **One host lock per cell.** The fallback gives every atomic cell a host mutex from
   section 6.3 or section 6.5, held for the duration of the one operation the primitive
   performs, and released before the primitive returns.
2. **Every ordering becomes sequentially consistent.** A host lock acquire and release is a
   full fence on both hosts, so every `DRG_MEM_*` ordering of section 3.2 is executed as
   sequentially consistent. The fallback therefore answers a valid refinement of the requested
   ordering and never a weaker one, and no portable program can tell the two paths apart from
   the outside.
3. **No torn word.** A 64 bit load and a 64 bit store under the fallback copy two 32 bit halves
   while holding the cell's host lock, so a 64 bit cell still never yields half of one value,
   which is the property section 3.4 states.
4. **No allocation.** The fallback mutex lives in the cell slot of the fixed table of
   section 3.3, so the fallback path allocates nothing and can never fail for a memory reason
   after module start.
5. **The same answers.** A compare and swap under the fallback is a compare, a conditional
   store, and the observed word, all inside one critical section, so the third rule of
   section 3.2 holds on every path.
6. **The fallback is visible in the build.** The runtime header documents which path it chose
   in a comment the build can inspect, so a test that pins atomic behaviour can record the path
   it ran on without the program changing.

The fallback MUST NOT use a plain read and a plain write of a word without a lock, on any host,
for any width. A program that finds a host whose only implementation is a plain access has a
host the shim refuses with `th-not-supported` instead of one that lies.

### 6.5 Win32 side

1. **Threads.** `drg_thread_spawn` reserves a slot and calls `CreateThread` with a stack size of
   `DRG_THREAD_STACK_BYTES`, keeping the returned handle in the slot and never exposing it.
   `drg_thread_join` calls `WaitForSingleObject` on the handle and then reads the entry's result
   word, which the shim's thread stub has already stored; the slot keeps the word so a later
   join answers it with no host call. `drg_thread_yield` calls `SwitchToThread`.
2. **Mutexes.** A mutex is a `SRWLOCK` initialized by `InitializeSRWLock`, or a
   `CRITICAL_SECTION` where the platform offers the slim form only in the newer headers, and the
   shim uses the exclusive operations `AcquireSRWLockExclusive`, `TryAcquireSRWLockExclusive`,
   and `ReleaseSRWLockExclusive`. A slim lock has no destroy call, so `mutex-close` only
   releases the slot; the state of the lock is dropped with the slot.
3. **Condition variables.** A condition variable is a `CONDITION_VARIABLE` initialized by
   `InitializeConditionVariable`. A wait is `SleepConditionVariableSRW` on the same slim lock
   with the exclusive flag, so the lock is released and reacquired around the sleep exactly as
   section 5.3 requires. A bounded wait uses the millisecond timeout form the host offers,
   rounded up to the next millisecond from the remaining monotonic nanoseconds, and the shim
   never subtracts more time than the caller's deadline allows. A wake is
   `WakeConditionVariable` or `WakeAllConditionVariable`. A condition variable also has no
   destroy call, so `condvar-close` only releases the slot.
4. **Thread identity.** The shim reads the calling thread identity from `GetCurrentThreadId` and
   compares it with the identity stored in the slot, by the rule of section 3.6. No identity
   escapes into a Drogen value.
5. **Error mapping.** Every failing call reads `GetLastError` immediately and maps it through the
   table of section 3.8. A value no row names is `th-unknown`.
6. **No interruption.** The Windows calls of this section report no interrupted status, which is
   why `th-interrupted` has no Win32 row in section 3.8.
7. **Atomics on Win32.** Where path 1 of section 6.4 is unavailable and the compiler offers
   path 2, the shim uses the interlocked builtins of the platform, whose longest load and
   compare form is 64 bit wide, so a 64 bit cell never exceeds the platform word width. Where
   neither path is available the mutex serialized fallback of section 6.4 applies unchanged.

### 6.6 Bounds checks, the range rule, and deterministic traps

- **The range rule.** Every result cell of section 5 is checked against `drg_mem_bytes()` before
  a byte is read or written, through the existing host buffer helpers of the runtime header. A
  range that leaves the linear memory, or a byte length that overflows an `i32` once it is added
  to its pointer, answers `th-oob` with no host call at all.
- **An 8 byte cell.** An `atomic-i64-load`, an `atomic-i64-add`, and an `atomic-i64-cas` write
  two `i32` words at the result cell, so a cell whose second word leaves the linear memory is
  `th-oob` and the whole call is refused before the cell is touched.
- **Handle words are checked first.** Every handle word is resolved against its table of
  section 3.3 before any host call is made, so a word of `0`, a negative word, a word past the
  end of the table, and a word whose slot was closed answer `th-bad-handle` and never become an
  index of a host array.
- **Orderings are checked before the access**, by section 3.2, so an invalid ordering answers
  `th-invalid-arg` with the cell not accessed.
- **A trap-free surface.** No primitive of this document traps, aborts, unwinds, or raises a
  host signal of its own. A failure of any kind is a variant of section 3.5, and the trap table
  of [ABI.md](ABI.md) section 6.6 is unchanged. Two host conditions that would be a program
  error in a hand written C program, namely unlocking a mutex the caller does not hold and
  waiting without holding the mutex, are values here by section 3.6.
- **No new host error escapes.** No helper returns a POSIX thread return value, a
  `GetLastError` value, a host thread identity, a host lock address, or a raw signal number, by
  the rule of section 3.5.1.

## 7. WebAssembly Target Semantics

The WebAssembly backend of `main` has no thread host, has no shared linear memory, and no
shared memory atomics instruction is emitted by it by [BACKEND_WASM.md](BACKEND_WASM.md). A
thread, a lock, or an atomic word must therefore fail closed rather than silently degrade.

| Target | Behavior of a module that references a `threads` primitive |
| --- | --- |
| Wasm MVP, no `threads` host import registered | refused at build time with `DRG-E4001`, `unsupported-ir-node` of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.4, naming the primitive and the missing host namespace |
| Wasm MVP, the `env.atomic_*`, `env.mutex_*`, `env.condvar_*`, or `env.thread_*` import registered by the embedding | the import is emitted exactly as section 6.1 names it, and an embedding that registers the namespace as a stub answers `th-not-supported` from every primitive of it |
| Wasm with a WASI Preview 1 or Preview 2 embedding | the primitives answer `th-not-supported`, because neither revision defines a thread surface this document could map onto |
| The WebAssembly threads proposal with shared memory | out of scope for this milestone: the module is refused by the first row, because no version of that proposal is emitted by the backend today |
| Any Wasm target with no primitive of this document referenced | unchanged bytes: no Import entry, no memory export, no call |

1. **Default deny.** The default for a Wasm build is the refusal of the first row. A program
   that wants threads on Wasm names a host that provides them, and the refusal is a compiler
   diagnostic and never a runtime surprise.
2. **One variant, not a trap.** A stub embedding answers `th-not-supported`, so a portable
   program that branches on the variant does the same thing on a Wasm host, on a C99 host built
   without `DRG_ENABLE_THREADS`, and on a host with no thread library, which is why that variant
   exists in section 3.5.
3. **No fake thread.** The backend MUST NOT lower `thread-spawn` to a call that runs the entry
   on the calling thread, and MUST NOT lower `thread-join` to a no-op. A single threaded
   emulation would make a program's observable behaviour a property of the compiler, and it
   would hide precisely the bugs the `threads` tag exists to make visible.
4. **No fake lock.** The backend MUST NOT lower `mutex-lock` to a spin that never yields and
   MUST NOT lower `mutex-try-lock` to an unconditional success. A stub that reports a lock it
   did not take, or a wait that a single threaded host can never wake, is a deadlock the
   compiler wrote.
5. **No ambient import.** The compiler MUST NOT synthesize a thread import the module did not
   reference, and MUST NOT lower a primitive of this document to an extern the program
   declared, so a `threads` capability can never be satisfied by an unrelated `ffi` declaration.
6. **Deterministic failure order.** When a module holds several primitives of this document, the
   refusal names the first one in source order, so two runs over the same source produce the
   same diagnostic list.
7. **No simulated atomic.** The backend MUST NOT substitute a plain memory load for an atomic
   load with an ordering, because a single threaded host would hide the difference while a
   second host would not. A module that needs a deterministic step bound uses the runtime fuel
   accounting and not an atomic cell.

## 8. Security, Determinism, and Data-Race Guarantees

1. **Nondeterminism is tagged, not ambient.** A module that declares no `threads` tag and calls
   no primitive of this document runs on one host thread, interleaves nothing, and produces the
   same output on every run, on every host, and on every backend, with no exception. A module
   that declares `threads` says so in its source, in its Core IR, and in every function type of
   its call graph, so a reader of the program can see exactly which frames gave up the
   determinism of [CONCURRENCY.md](CONCURRENCY.md) section 1.5 and why. The nondeterminism of
   issue #188 is therefore a property of a declared region of the program and never a property
   of the build.
2. **Race-free by construction for the sanctioned channel.** Every word two threads may share is
   a host side slot the shim owns, reached only through the five atomic primitives of
   section 5.1 or under a mutex. There is no instruction of the language that performs a
   non-atomic access to such a word, so a program that stays inside the rules of section 4 has no
   data race to lose.
3. **Every unchecked access is a declared one.** The one place where the checker cannot prove
   exclusivity, namely dereferencing an address word that came out of a shared slot, is rule S5
   of section 4.3 and demands both `threads` and `unsafe`. An auditor can therefore find every
   potential data race of a module by looking at the two tags together, without reading a single
   body.
4. **No ambient thread.** No primitive of this document starts a thread on the program's behalf,
   no runtime helper runs on a host callback thread, and the runtime itself never takes a lock
   of its own. A host that denies thread creation answers `th-resource-limit` or
   `th-permission-denied`, which is a value of the enum and never a trap.
5. **Bounded resources.** The four tables of section 3.3 are fixed at `64`, `32`, `32`, and `16`
   entries, so a program can hold no unbounded number of cells, locks, condition variables, or
   threads, and creation past a limit is a deterministic answer that names the limit.
6. **Deadlock avoidance has a stated limit.** Section 3.7 makes every self referential wait
   immediate: a self relock, a self join, an unlock by a stranger, a wait without the lock, and
   a close of an object in use all answer at once. Two threads that take two mutexes in opposite
   order can still deadlock, and this document does not claim otherwise. What it guarantees is
   that the deadlock is a property of the program's own lock discipline and not of a runtime
   helper, a pool, or a hidden lock of the shim.
7. **Total mapping and no host leakage.** Every host failure maps to a variant of section 3.5
   and an unknown host value maps to `th-unknown`, so a thread failure is never a raw platform
   number. No primitive returns a host thread identity, a host lock address, or a host condition
   address, so a program cannot compare two host objects or smuggle one past an audit.
8. **Fail closed on Wasm.** A Wasm build either refuses the module at build time or answers
   `th-not-supported` from every primitive, by section 7. It never runs a single threaded
   pretence of a thread, a lock, or an atomic word.
9. **Zero byte change for everyone else.** A program that uses no primitive of this document
   emits the same module bytes, the same diagnostics, and the same query record as it does on
   `main` today. The `thread-entries` member is not emitted at all for a module that declares
   none, so not even a table header moves.
10. **No hidden allocation on the atomic path.** The atomic cells, the mutex table, the condition
    table, and the thread table are static arrays of the runtime header, so a lock or an atomic
    operation can never allocate, can never fail for a memory reason after module start, and
    can never race an allocator.

## 9. Conformance and Acceptance Test Plan

The implementation that #188 lands is accepted only when each item below passes. No test and no
Lisp build is run for this document, because the change is documentation only; the plan is the
acceptance gate of that implementation.

| Id | Case | Shape |
| --- | --- | --- |
| TH-1 | capability rejection | a fixture that calls `mutex-lock` from an `! (pure)` function, one that calls `atomic-i32-new` from a function declaring only `! (threads)` and missing `alloc`, and one that calls `thread-spawn` from a function declaring no `threads` each fail with `DRG-E3004` and the `undeclared-effect` record, in the style of the existing `neg-pure-io.expected` fixture; a function that declares `threads` and calls nothing of this document is accepted |
| TH-2 | atomic ordering and compare and swap | every valid pairing of section 3.2 answers `th-ok`, an ordering outside the enum and a failure ordering stronger than its success ordering each answer `th-invalid-arg` with the cell untouched, `atomic-i32-add` returns the value the cell held before the addition, a compare and swap returns the observed word on both arms, a failed compare and swap leaves the cell alone, an `atomic-i64` cell holds a value whose two halves differ, and a two thread retry loop over an `i32` cell produces the exact expected total on both hosts |
| TH-3 | mutex mutual exclusion | two threads increment a guarded global a fixed number of times inside their own `(with-lock ...)` region each, and the final value equals the exact sum on every run; a `mutex-try-lock` while the main thread holds the mutex writes `0` and a `mutex-try-lock` on a free mutex writes `1`; a self relock answers `th-deadlock`, an unlock by a non holder answers `th-not-owner`, and a `mutex-close` of a held mutex answers `th-busy` |
| TH-4 | condition variable wake and timeout | a worker waits on a condition variable while the predicate is false, the main thread sets the predicate under the mutex and signals, and the worker observes the new value after its wait returns; a `condvar-wait-timeout-ns` with a positive deadline and no signal answers `th-ok` with a `0` outcome word and never hangs; a `condvar-wait` without the mutex answers `th-not-owner`; a `condvar-close` with a waiter answers `th-busy`; the loop pattern of section 5.3 point 2 passes with a deliberately injected spurious wake, because the predicate is re-read after every wake |
| TH-5 | thread lifecycle and cleanup | a spawned thread returns a computed `i32` word and `thread-join` reports exactly that word; a second `thread-join` on the same handle reports the same word with no host call; a spawn past `DRG_THREAD_MAX_HANDLES` answers `th-resource-limit` and writes `0` into its result cell; a `thread-join` of the calling thread answers `th-deadlock`; a thread the program never joins is joined at module exit in ascending handle order, and the harness observes that order from the two threads' side effects; `mutex-close` and `condvar-close` answer `th-ok` once and `th-bad-handle` afterwards |
| TH-6 | send and sync rejection | a fixture that passes a `(borrow i32)` as the `thread-spawn` argument, one that passes a `(mut-ptr i32)` inside an `(own ...)`, one that passes an address word from `alloc-bytes`, and one that reads a mutable global from a thread-reachable function each fail with the record of section 4.7; a fixture that passes a mutex handle word is accepted; a fixture whose thread requires `unsafe` under rule S5 and does not declare it fails with `DRG-E3004` |
| TH-7 | Wasm fail-closed refusal | the same source built for the Wasm target with no `threads` host registered fails with `DRG-E4001` naming the first primitive in source order, the refusal is byte-identical on two runs, and a stub embedding that registers the imports answers `th-not-supported` from every primitive of section 5 |
| TH-8 | C99 stress run under both hosts | a generated module of one atomic counter, one mutex, one condition variable, and four threads is built under `-std=c99 -Wall -Wextra -Werror` on Linux and on Windows with `-DDRG_ENABLE_THREADS`, run one hundred times, and asserts the same final counter and the same returned words on every run; the same module is built with the gate off and answers `th-not-supported` from every primitive; the atomic path each build selected is recorded by the harness |
| TH-9 | zero impact parity | every example of `examples/` is built for both targets before and after the implementation lands and the two artifacts of each example are compared byte for byte, because a program that uses no primitive of this document MUST emit exactly what it emits on `main`; the generated unit of a thread using example compiles clean on the three builds of section 6.2 |

Two determinism notes govern the whole table. First, a case prints the values it asserts, the
variants it observes, and the counts its own program computes, and never a host thread identity,
a host address, a host lock address, or a wall clock reading, so the two harnesses agree on
every byte they compare. Second, every case is self-contained: a case that needs two threads
spawns both, bounds every wait with a deadline, bounds every loop with a count, and depends on
no host state the suite does not own. A case that could hang is bounded by an outer harness
timeout, and the timeout is a failure of that case and never a success of a `th-ok`.

## 10. Phased Implementation Plan

| Stage | Scope | Exit condition |
| --- | --- | --- |
| 1. Checker, tag, and entry table | the `threads` tag at rank 11 of section 2.1, the effect sets of section 2.2, the `DRG-E3004` rejection of section 2.3, the `(thread-entries ...)` member of section 4.2, and the five codes of section 4.7 registered in [DIAGNOSTICS.md](DIAGNOSTICS.md) | a fixture that calls a primitive without its tag is `DRG-E3004` with `threads` last in `required_effects`, the entry table serializes deterministically, and existing diagnostics are unchanged byte for byte |
| 2. Static safety rules | the type classes of section 4.1, rules S1 to S7 of section 4.3, the thread-reachable set of section 4.4, and the guarded global and `(with-lock ...)` region of section 4.5 | TH-6 passes, and an example that uses no thread construct has the same Core IR and the same emitted bytes as before |
| 3. Atomics | the ten atomics of section 5.1, the memory ordering enum of section 3.2, the atomic cell table of section 3.3, and the three atomic paths of section 6.4 | TH-2 and the atomic half of TH-8 pass on the POSIX host and the Win32 host, on each of the three atomic paths the build can select |
| 4. Lock and wait | `mutex-*` of section 5.2, `condvar-*` of section 5.3, the owner word of section 3.6, the `(with-lock ...)` lowering of section 4.5, and the `thread-err` mapping of section 3.8 | TH-3 and TH-4 pass on both hosts, and the deferred unlock of section 4.5 releases a lock on a failing `try` edge |
| 5. Threads | `thread-spawn`, `thread-join`, and `thread-yield` of section 5.4, the thread table of section 3.3, and the ascending host exit order of section 3.9 | TH-5 and the full TH-8 stress run pass on both hosts and on every run of the hundred |
| 6. Wasm refusal and conformance | the build time refusal of section 7, the stub embedding that answers `th-not-supported`, the nine cases of section 9, and a CI job that runs the C99 matrix of section 6.2 | every case of section 9 passes on the POSIX C99 host, the Win32 C99 host, and the Wasm refusal target |

Each stage is additive and lands on its own: stage 1 changes no emitted bytes, stages 2 to 5
change no artifact of a program that uses none of this, and stage 6 adds tests and a CI job only.
A stage that cannot meet its exit condition without weakening a rule of section 4 is a
specification change and not an implementation detail.

## 11. Cleanroom, Provenance, and Related Documents

### 11.1 Cleanroom and provenance

1. **Original work.** Every table, code, name, and rule of this document was written for Drogen
   from the public specification of the issues it names and from the general description of the
   host interfaces each platform documents: the POSIX thread, mutex, condition variable, and
   memory ordering interfaces, the Win32 thread, slim lock, condition variable, and interlocked
   interfaces, and the C11 atomic type and ordering names. No source file, header, table, or
   test of another project, another standard library, another language, or another runtime was
   copied, transcribed, or paraphrased.
2. **Value names, not value tables.** The host rows of section 3.8 name host constants by their
   public identifier and never by their numeric value, so the document carries no table derived
   from a platform header and a reader resolves the identifier against the host's own
   documentation. The same rule governs section 6: the shim names the C11 and compiler
   operations by identifier and never by encoding.
3. **No third party specification is restated.** The `thread-err` enum, the memory ordering
   codes, the sendable and shareable classification, the guarded global rule, and the acceptance
   gate are Drogen's own vocabulary and were not taken from any other tool's error model, type
   system annotation, or test suite.
4. **Sibling documents are the only internal source.** The shape of the handle table, the result
   cell, the parity rule, the ascending host exit order, the fail-closed Wasm row, and the
   acceptance gate was carried over from [FS_IO.md](FS_IO.md), [NET_IO.md](NET_IO.md), and
   [OS_RUNTIME.md](OS_RUNTIME.md) of this repository, which are themselves cleanroom documents
   of the same project.
5. **No dependency is added.** This document specifies no third party runtime, no library, no
   profiler, and no host interface beyond the C standard library and the two platform
   interfaces the runtime header already reaches. No collector, no allocator, and no scheduler
   of another project is named or required.
6. **License.** The specification text is contributed under `AGPL-3.0-or-later`, matching the
   repository.

### 11.2 Related documents

- [CAPABILITIES.md](CAPABILITIES.md) for the effect lattice, the rank order that puts `threads`
  at rank 11, the export token table, and the planned `unsafe` capability of section 8.
- [CONCURRENCY.md](CONCURRENCY.md) for the actor and channel model whose zero shared mutable
  memory invariant section 1.2 keeps intact, and for the deterministic scheduling mode this
  document deliberately opts out of.
- [OS_RUNTIME.md](OS_RUNTIME.md) for the `os-err` enum, the monotonic clock a bounded condition
  wait is measured on, and the handle table model this document follows.
- [OWNERSHIP.md](OWNERSHIP.md) for the move and borrow rules that decide what may cross the
  `thread-spawn` boundary, and for the diagnostic style of section 4.7.
- [FS_IO.md](FS_IO.md) for the structured result contract and the slot table pattern this
  document mirrors.
- [NET_IO.md](NET_IO.md) for the sibling handle and parity rules.
- [ABI.md](ABI.md) for the linear memory rules, the result cell layout, the trap table of
  section 6.6, and the planned capability namespaces of section 7.2.
- [BACKEND_WASM.md](BACKEND_WASM.md) for the Import section ordering, the host import table, and
  the statement that the Wasm backend emits no thread instruction and no atomic instruction.
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the C99 runtime shim and the capability boundary
  hooks.
- [CORE_IR.md](CORE_IR.md) section 2 for the `(globals ...)` and `(exports ...)` members the
  thread entry table is modelled on, and section 4.8 for the `defer` cleanup that closes a
  lock and joins a thread.
- [SPEC.md](SPEC.md) section 3.3 for the effect tag rules of the surface language.
- [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 for the `DRG-E3004` record shape and section 4.4
  for the `DRG-E4001` record shape.
- [FFI.md](FFI.md) for the foreign boundary a program still uses for a host thread function this
  surface does not offer.
- [CLEANROOM.md](CLEANROOM.md) for the cleanroom policy this document follows.
