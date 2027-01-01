# Drogen Clock, Process, and Signal Runtime Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Planned (#186), not yet implemented on `main`** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #186 (this document), #184 (streaming `fs` descriptors, planned sibling), #185 (sockets and readiness poll, planned sibling), #181 (`unsafe` capability and blocks), #179 (`defer` scope cleanup), #180 (ownership and move checking), #75 (whole-file `fs` and `env` shims, implemented) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CAPABILITIES.md](CAPABILITIES.md), [ABI.md](ABI.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [BACKEND_WASM.md](BACKEND_WASM.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [FS_IO.md](FS_IO.md), [NET_IO.md](NET_IO.md), [OWNERSHIP.md](OWNERSHIP.md), [CORE_IR.md](CORE_IR.md), [SPEC.md](SPEC.md) |
| Implementation state | Planned. `main` ships no clock primitive, no `proc` namespace, no process handle, no signal subscription, no `os-err` enum, and no `clock` or `proc` effect tag. |

This document specifies the work of issue #186: two capability gated namespaces, `clock` and
`proc`, that give a Drogen program a monotonic clock, a wall clock, one deterministic sleep,
child process spawning with explicitly declared standard stream dispositions, a portable
signal subscription that never runs Drogen code inside a host signal handler, and one
portable `os-err` enum that absorbs the difference between a POSIX `errno` and a Win32
`GetLastError` value.

Nothing here describes shipped behaviour. [CAPABILITIES.md](CAPABILITIES.md) stays the
normative record of the effect lattice and of the `fs` and `env` shims of `main`, and every
name, code, flag, and argument list below is normative only for the planned scope this
document defines. A form that is not spelled here is not part of the surface, and a program
that uses one is `DRG-E4001` until the tracking issues land.

## 1. Purpose, Scope, and Non-Goals

A program that needs the time of day, a sleep, a child process, or a signal disposition
today can only reach one through `ffi` (issue #76): it declares a host C ABI signature by
hand, and it inherits whatever that host does: a `time` call that returns a wall clock the
user can move backwards, a `system` call that hands a string to a shell, a `fork` that
duplicates a process with no capability record, an `errno` number that means something else
on the next platform. None of those is a boundary a Drogen program can be audited against.

Issue #186 gives the language one explicit runtime surface with the properties the rest of
the host boundary already holds: the capability is named in the source, the buffer and the
argument vector are owned by the caller, an ordinary host failure is an ordinary value the
program branches on, and the same program produces the same answer on every backend that has
the capability.

| Item | In scope for #186 |
| --- | --- |
| Capabilities | two new effect tags, `clock` and `proc`, gated by the existing `DRG-E3004` diagnostic |
| Clocks | one monotonic nanosecond counter and one wall clock reading, both as integer words |
| Sleep | one deterministic `sleep-ns` bounded by an explicit caller supplied duration |
| Processes | spawn with an explicit argument vector, explicit environment, and explicit standard stream dispositions; wait with a monotonic deadline; kill; close |
| Standard streams | a pipe handle per stream, exposed as an ordinary [FS_IO.md](FS_IO.md) file descriptor |
| Signals | a subscription that records one flag per signal, polled by the program, never a callback |
| Errors | one portable `os-err` enum mapped deterministically from POSIX `errno` and Win32 `GetLastError` |
| Backends | C99 (POSIX and Win32) through `include/drogen_rt.h`; deterministic fail-closed refusal on Wasm without clock or process host imports |

The two whole-file `fs` shims of issue #75, the streaming surface of [FS_IO.md](FS_IO.md),
and the socket surface of [NET_IO.md](NET_IO.md) are not redefined and not renumbered. A
module that uses no `clock` and no `proc` primitive emits the same bytes it emits on `main`
today, which OS-9 of section 8 pins.

**Non-goals.** Each of the following is out of scope for #186 by construction, and each one
is fixed by a rule later in this document rather than left to an implementation:

1. **No shell.** There is no `system`, no `popen`, no command string, and no shell
   interpolation of any kind. A child is an argument vector of caller owned byte ranges,
   which section 4.2 fixes.
2. **No `fork` and no exec callback.** The surface spawns a program from a path; it never
   duplicates the current process and never runs a Drogen function or a host callback in a
   child before the exec.
3. **No daemonization.** No `setsid`, no descriptor detach, no double fork, no service
   supervision, and no user or group change.
4. **No asynchronous event loop.** There is no completion token, no future, no callback, and
   no scheduler hook. Sleep and wait are bounded waits with an explicit duration, and a
   signal is a flag the program polls.
5. **No real-time or interrupt-handler surface.** There is no signal handler that runs
   Drogen code, no timer that fires a function, no priority class, no real-time clock
   selection, and no sub-tick scheduling guarantee.

## 2. The `clock` and `proc` Capabilities and the Effect Lattice

### 2.1 The tags and their ranks

`clock` and `proc` are two new effect tags. They are appended to the table of
[CAPABILITIES.md](CAPABILITIES.md) section 1 at rank 9 and rank 10, continuing the canonical
order: `panic` is rank 6, the planned `unsafe` of section 8 of that document is rank 7, and
the planned `net` of [NET_IO.md](NET_IO.md) section 2.1 is rank 8. No existing row moves, so
the canonical order and the canonical text of every existing function type are unchanged.

| Tag | Rank | Meaning | Satisfied by |
| --- | --- | --- | --- |
| `clock` | 9 | May read a host clock and wait for a host duration. | `clock-monotonic-ns`, `clock-wall-utc`, `sleep-ns`. |
| `proc` | 10 | May spawn, wait for, signal, or observe a host process, and subscribe to a host signal. | `proc-spawn`, `proc-wait`, `proc-kill`, `proc-close`, `proc-stdin`, `proc-stdout`, `proc-stderr`, `signal-watch`, `signal-poll`, `signal-unwatch`. |

The lattice stays the flat set of independent capabilities of that section:

- `clock` is not implied by `proc`, by `io`, by `fs`, or by `net`. A module that spawns a
  child gains nothing and needs nothing from `clock`, and a module that reads a clock still
  needs `io` to print the reading.
- `proc` is not implied by `clock`, by `env`, by `fs`, or by `ffi`. Reading the host argument
  vector of the parent through `env-get-arg` is not a process operation, and spawning a child
  is not an environment read.
- Neither implies anything. Neither grants `alloc`, `io`, `panic`, or `unsafe`.
- `pure` remains exclusive: a declared set that holds `pure` and `clock` together, or `pure`
  and `proc` together, is `DRG-E3004` at the declaration, by rule 1 of that section.
- The buffer rule of that section holds unchanged: reading or writing the linear memory is
  the `alloc` effect, and entering the host clock or the host process table is the `clock` or
  `proc` effect, and neither substitutes for the other.
- The export token table of section 2 of that document is unchanged by this document.
  Neither `clock` nor `proc` is one of the four tokens there, so a function whose effect set
  holds only `clock` or only `proc` exports without a token; the tokens of that table stay the
  shipping v0.3 set until an implementation registers a fifth row.
- Both spellings of section 3 of that document hold: a new primitive is spellable bare, as
  `(clock-monotonic-ns r)`, and through the call form, as `(call clock-monotonic-ns r)`, and
  both check, lower, and emit identically.

**Composition with the sibling tags.** One function that both sleeps and spawns declares
`! (clock proc)` and renders its tags in rank order, so `clock` is written before `proc` and
after `net`. A program that keeps a deadline across a socket poll declares `net clock`; one
that prints the exit code of a child declares `proc io`; one that reads a child's standard
output through the streaming surface of [FS_IO.md](FS_IO.md) declares `proc fs alloc`. The
composition rule is the ordinary one of the flat lattice: every tag a body reaches is
declared, and no tag is ever inferred from another.

### 2.2 Effect sets per primitive

| Primitive | Effect set | Why |
| --- | --- | --- |
| `clock-monotonic-ns`, `clock-wall-utc` | `clock alloc` | the shim writes the reading into a result cell of the linear memory |
| `sleep-ns` | `clock` | the duration is one `i64` operand, so no caller buffer crosses the boundary |
| `proc-spawn`, `proc-wait`, `proc-stdin`, `proc-stdout`, `proc-stderr` | `proc alloc` | the shim reads the caller's argument or environment array, or writes a handle or an exit record at the caller's result cell |
| `proc-kill`, `proc-close` | `proc` | the arguments are two words and no buffer crosses the boundary |
| `signal-watch`, `signal-unwatch` | `proc` | one signal word in, one code out |
| `signal-poll` | `proc alloc` | the shim writes the queued count at the caller's count cell |

The two exception shapes of that table are the same shape [FS_IO.md](FS_IO.md) section 2.1
and [NET_IO.md](NET_IO.md) section 2.2 fix: a shim that carries no buffer of the caller needs
its namespace tag alone, and a shim that touches a caller buffer needs the namespace tag and
`alloc`. A function that calls `sleep-ns` from a body declaring only `! (clock)` checks clean,
and one that calls `clock-monotonic-ns` from that body does not.

### 2.3 The `DRG-E3004` rejection

A call to any primitive of section 4 from a function whose declared effect set does not
contain the tag that primitive requires (and, for the buffered forms, `alloc`) is rejected
with `DRG-E3004` and the `undeclared-effect` text of [DIAGNOSTICS.md](DIAGNOSTICS.md) section
4.3. The rules of [CAPABILITIES.md](CAPABILITIES.md) section 1 apply without exception:

- A `pure` caller is `DRG-E3004`, because `pure` is exclusive and is satisfied by nothing.
- An empty `! ()` effect set is `DRG-E3004`; the program writes `! (pure)` or the set it needs.
- The required effect set of a caller MUST be a subset of its declared set. Silent propagation
  is forbidden: the checker MUST NOT widen a caller to admit a callee, MUST NOT infer `clock`
  or `proc` from a body, and MUST NOT accept a clock reading or a spawn because a sibling
  function, a module level default, or a build flag declares the tag.
- The two namespaces are checked separately and never substitute for one another. A body
  declaring only `! (clock)` that calls `proc-spawn` is `DRG-E3004` with `proc` as the
  required effect, and a body declaring only `! (proc)` that calls `sleep-ns` is `DRG-E3004`
  with `clock` as the required effect.
- Capability flows through every frame it passes: a helper that wraps `proc-spawn` MUST
  declare `proc alloc`, and a caller of that helper MUST declare `proc alloc` too, so the
  permission is readable at every level of the call graph and no wrapper launders it. A
  closure that captures a proc handle word crosses no boundary by itself, but the closure
  body that calls a primitive of section 4 MUST declare the tag its own type carries, by the
  rule that already governs every closure type.
- A declared `clock` or `proc` tag on a function whose body holds no matching operation is
  not an error, by the rule that already governs `fs` today.
- No new diagnostic code is introduced. The registry of [DIAGNOSTICS.md](DIAGNOSTICS.md)
  section 4 and the coverage matrix of section 4.8 keep their shape, and the record carries
  the same prose repair hint that `drogen fix` already turns into the one edit that adds the
  missing tag. The `required_effects` list of the record names `clock` or `proc`, rendered in
  the rank order of [CAPABILITIES.md](CAPABILITIES.md) section 1, so `alloc` is written
  before the namespace tag when both are required and `clock` is written before `proc`.

### 2.4 Interaction with `pure`, `unsafe` (#181), `defer` (#179), `conc`, and `ffi`

**Interaction with `pure`.** Unchanged: `pure` stays exclusive and never satisfies `clock` or
`proc`. A `pure` function that reaches `clock-monotonic-ns` is `DRG-E3004`, because a clock
reading is observable host state and a sleep is an observable delay.

**Interaction with `unsafe` (#181).** The planned `unsafe` tag is independent of both tags,
exactly as section 8.1 of [CAPABILITIES.md](CAPABILITIES.md) requires:

- An unsafe block never grants `clock` or `proc`. A `(unsafe ...)` body that calls
  `proc-spawn` still needs `proc alloc` in the enclosing declaration, or the call is
  `DRG-E3004`.
- A `clock` or `proc` call never needs `unsafe`. Every primitive of section 4 bounds checks
  its own ranges and reports `os-oob` or `os-bad-handle` instead of trapping, so no clock
  reading, sleep, spawn, wait, kill, or signal subscription is one of the four operation kinds
  of section 8.2 of that document.
- A handle word is an ordinary `i32`. Constructing one, storing it in a buffer, and passing it
  to `proc-wait` needs no cast and no `unsafe`. A program that bit puns the handle word or
  indexes a handle array out of bounds needs `unsafe` for that operation, and that block does
  not change what the runtime tolerates: the shim still answers `os-bad-handle` for a handle
  word that names no live slot.

**Interaction with `defer` (#179).** The planned lexical `defer` of [CORE_IR.md](CORE_IR.md)
section 4.8 is the recommended way to reach deterministic cleanup of a child, and the two
features compose without a special rule:

    (def-fn run-once ((prog i32)) -> i32
      ! (proc alloc)
      (let h (proc-spawn ... res))
      (defer (proc-close h))
      (proc-wait h -1 out))

- `proc-close` has the effect set `proc`, so the deferred expression contributes `proc` to
  the required set of the enclosing function by section 4.8 of that document. The declaration
  therefore MUST list `proc`, or the program is `DRG-E3004`.
- The expanded defer runs on every exit edge, including every early `return` and every failing
  `try` propagation, so a child that has already been reaped is released on the error path a
  program forgets.
- A `(defer (proc-close h))` inside an `(unsafe ...)` block of issue #181 is still registered
  on the enclosing `def-fn` scope, because an unsafe block is a lexical scope for a capability
  and not a scope for `defer`.
- Until #179 lands, a program closes handles with an explicit `proc-close` on each path, and
  the rules of section 3.3 still apply.

**Interaction with `conc` ([CONCURRENCY.md](CONCURRENCY.md)).** A process is not a task, a
channel, or a scheduler yield:

- `sleep-ns` and `proc-wait` with a positive timeout are the two primitives of this document
  that may wait. They wait in the shim and call no scheduler hook, so they need no `conc` tag
  and no `conc:block` token; a program that uses them and no concurrency form declares no
  `conc`.
- A `spawn` of that document that passes a handle word to a child task carries `proc` through
  the child's own declaration, by rule 3 of section 2.3: the child declaration MUST list
  `proc`, and the parent declaring `proc` never grants it.
- The process handle table of section 3.2 belongs to the module instance, not to a task. No
  primitive of this document guarantees an ordering between two tasks that touch the same
  handle, because the answer is the host's; a program that needs an order expresses it with
  the channels of that document.

**Interaction with `ffi` (#76).** A program may still declare its own extern and reach the
host process API or the host clock directly; `ffi` pays for that call and this document
changes nothing about it. What this document fixes is the portable surface: a program that
uses it needs no `ffi`, names no platform function, and compares no platform error number.

**Interaction with ownership (#180, [OWNERSHIP.md](OWNERSHIP.md)).** A handle word is a `copy`
scalar and not an owned value: copying it needs no move, and no borrow is implied. Ownership
of the *bytes* stays where that document puts it, so no shim of this document takes ownership
of a caller buffer, of the argument array, or of an environment array, and none keeps a
pointer past the call.

## 3. Data Types, Handles, and the Portable `os-err` Model

### 3.1 Times and durations

Time is an integer on every backend and never a floating point number, so two hosts never
disagree in the last bit of a reading and no program carries a drift it did not ask for.

| Quantity | Representation | Rules |
| --- | --- | --- |
| monotonic instant | unsigned 64 bit nanoseconds since an unspecified origin chosen by the host at module start | Rendered as two little-endian `i32` words: the low word at offset `0`, the high word at offset `4`. The origin is never observable and never portable; only differences of two readings mean anything. |
| wall clock instant | signed 64 bit seconds since the UNIX epoch plus unsigned 32 bit nanoseconds, the latter in `[0, 999999999]` | Written as the 16 byte record of section 3.1.1. |
| duration | signed 64 bit nanoseconds, passed as an `i64` operand of the primitive | `0` is a no-op; a negative duration is `os-invalid-arg`, except for the `-1` wait-forever word of section 4.3. |

- **No float time.** A program never receives a `f64` second count, so no rounding, no
  precision loss after a long uptime, and no host-specific conversion is ever in play.
- **Monotonic is monotonic.** Two consecutive `clock-monotonic-ns` calls satisfy
  `second >= first` on every host, whatever the host wall clock is doing. The shim never
  derives one from the other, so moving the machine's clock cannot make a deadline fire early
  or late.
- **Wall clock can go backwards.** `clock-wall-utc` reports what the host wall clock says.
  A host may adjust it backwards, so the specification fixes that no deadline, no timeout,
  and no sleep of this document is ever measured against it.
- **Truncation is visible, not silent.** The nanoseconds field of the wall record is always
  inside its range by construction; a host that reports a reading outside it is a host the
  shim never produces a value from, and it answers `os-io-error` instead.
- **Fixed width constants.** `DRG_SLEEP_MAX_NS` and `DRG_WAIT_MAX_NS` (section 4.5) bound a
  single call. A duration above the bound is `os-invalid-arg` rather than a wait of an
  unspecified length, so a host that clamps its own timer never changes an answer.

### 3.1.1 The wall clock record

One 16 byte little-endian record names a wall clock instant. Every unused byte is zero, so
two equal instants have identical byte ranges.

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `seconds-low` | low `i32` word of the `i64` seconds since the UNIX epoch |
| `4` | `seconds-high` | high `i32` word of the same `i64`, so a negative instant before the epoch round trips |
| `8` | `nanoseconds` | `0` to `999999999` |
| `12` | `reserved` | always `0` |

The record is a caller owned cell of the linear memory, checked against the size of that
memory before a byte is written, by the range rule of section 5.5.

### 3.2 The process handle word

A child process is one opaque handle: a non-negative `i32` word that names a slot of the
module's process handle table. The table is host side state and is never addressed by the
program, so no process identifier, no `pid`, and no host process handle is ever visible in
portable code.

| Property | Rule |
| --- | --- |
| Invalid handle | `0`, every negative word, and any word past the end of the table is `os-bad-handle`. |
| Identity | A handle is an index plus a generation counter, so a handle word never names a different child after the slot is reused. |
| Reuse | A word that was closed and whose slot was reused answers `os-bad-handle`, never a fresh child. |
| Capacity | The table holds a fixed, deterministic number of slots (`DRG_PROC_MAX_HANDLES`, 16). A spawn past the capacity answers `os-resource-limit`. |
| Lifetime | The table is per module instance. Two instances of the same module do not share a handle. |
| First word | The first handle a primitive issues is `1`; the word `0` is never issued and always answers `os-bad-handle`. |
| Kind | A handle is either running (spawned, not yet reaped), reaped (its exit record is cached by section 4.3), or closed. |

Each slot holds the host process identity, the child's own liveness state, the cached exit
record of section 3.4, and the three standard stream slots the child was spawned with. The
mapping from slot state to answer is total:

| Slot state | `proc-wait` | `proc-kill` | `proc-close` | `proc-stdin` / `proc-stdout` / `proc-stderr` |
| --- | --- | --- | --- | --- |
| running | waits or answers a new exit record | signals the child | releases the slot | the handle of the pipe, or `os-invalid-arg` when the stream was not a pipe |
| reaped | answers the cached exit record again | `os-bad-handle` | releases the slot | the handle of the pipe, or an empty result cell when the stream was not a pipe |
| closed, reused, or out of range | `os-bad-handle` | `os-bad-handle` | `os-bad-handle` | `os-bad-handle` |
| `0` or negative | `os-bad-handle` | `os-bad-handle` | `os-bad-handle` | `os-bad-handle` |

A handle word is a plain value. Storing it, passing it, and comparing it need no effect
beyond the operation the caller already declared; using a stale word is an `os-bad-handle`
answer and not a trap.

### 3.3 Deterministic resource cleanup

1. **Explicit close.** `proc-close` releases the slot and answers `os-ok` on the first call
   and `os-bad-handle` on a second call for the same word. A closed slot releases the host
   process handle, and a child that is still running is **not** killed by the close: it keeps
   running, and the host answers with nothing observable. A program that wants its child gone
   calls `proc-kill` first, which is the one place a child is terminated.
2. **Deferred close.** A `(defer (proc-close h))` of issue #179 is the recommended pattern,
   and the defer rules of section 2.4 make the declaration carry `proc`.
3. **Host order at exit.** The host closes every process handle still live when `proc-exit`
   runs, in ascending handle order, and closes every pipe handle of the [FS_IO.md](FS_IO.md)
   table in the ascending order that document fixes. The order is specified so a test can
   observe it, and it never replaces an explicit close: a handle the program closed itself is
   not closed twice. A child that outlives the module is orphaned by the host as it has always
   been; no primitive of this document waits for it.
4. **No hidden owner.** No primitive of this document allocates a handle on behalf of the
   program and returns nothing: each creating primitive either answers `os-ok` and writes a
   live word, or answers an error variant and writes `0` into the result cell, so a program
   can never leak a handle it does not hold.
5. **No host reclamation knob.** The surface offers no way to hand the handle table to the
   host, no `atexit`, no finalizer, and no timeout on an unreaped child. The two points where
   a close happens, an explicit `proc-close` and the ascending order of point 3, are the whole
   set.

### 3.4 The exit record and the `exit-status` enum

`proc-wait` writes one 12 byte record at its result cell. The record is little-endian `i32`
words and every unused byte is zero:

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `tag` | one variant of the `exit-status` enum below |
| `4` | `value` | the exit code for `exited`, the signal word of section 3.6 for `signaled`, `0` otherwise |
| `8` | `reserved` | always `0` |

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `exited` | the child terminated on its own; `value` is its exit code, `0` to `255` |
| `1` | `signaled` | the child was terminated by a signal; `value` is the portable signal word of section 3.6 |
| `2` | `timed-out` | the wait deadline of section 4.3 passed with the child still running, so the record says nothing about the child |
| `3` | `unknown` | the host reaped the child but reported no statusable answer, for example a status the host cannot attribute to an exit code or a signal |
A `timed-out` record is not an error: the answer code of the call is `os-ok` and the record
carries the `timed-out` tag, so a program that wanted a bound gets the bound without having to
distinguish a timeout from a failure. `os-timed-out` remains the answer of the enum for the
host mapping of section 3.5.2 and is never the answer of `proc-wait`.

- An exit code is reported as the `i32` the host gave, masked to `0` to `255` on POSIX and to
  the low byte of the `GetExitCodeProcess` value on Win32, so the two hosts agree on every
  value a test compares.
- A signal that has no portable word in section 3.6 is reported as `sig-none` in a `signaled`
  record, never as a raw platform signal number, so no host number escapes.

### 3.5 The `os-err` enum

One portable enumeration is the whole error vocabulary of this document. Its values are the
`i32` codes a primitive returns, and they are stable: a value is never reused for a different
meaning, and a new variant is appended at the end. The names below are the constants a
program writes. The enum is separate from the `io-error` enum of [FS_IO.md](FS_IO.md) section
5.1 and from the `net-err` enum of [NET_IO.md](NET_IO.md) section 5.1 on purpose, so a clock
or process failure can never be mistaken for a file failure or a socket failure by a program
that handles all three.

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `os-ok` | the operation completed; the result cell holds the value it produced |
| `1` | `os-not-found` | the named program path, or the named host resource, does not exist |
| `2` | `os-permission-denied` | the host or the embedder refused the operation for a permission reason |
| `3` | `os-invalid-arg` | a malformed argument: a negative duration, a reserved flag bit, an empty argument vector, an embedded NUL, a stream that was not a pipe, a signal that cannot be watched |
| `4` | `os-interrupted` | a host call was interrupted; a primitive restarts it and never returns this value |
| `5` | `os-timed-out` | the host reports that a bounded host operation expired, or a deadline the shim itself imposed elapsed |
| `6` | `os-would-block` | the host reports that the operation cannot complete now; a primitive of this document never returns this value |
| `7` | `os-broken-pipe` | the pipe of a standard stream has no reader or no writer any more |
| `8` | `os-child-not-found` | the child a call names has already been reaped or never existed in the handle table |
| `9` | `os-resource-limit` | the host or the handle table of section 3.2 holds no free slot, or the spawn hit a host process limit |
| `10` | `os-not-supported` | the host has no clock, process, or signal capability at all, as section 6 fixes for Wasm |
| `11` | `os-io-error` | a host failure that names no more specific variant |
| `12` | `os-unknown` | the host value is outside every table row and cannot be classified further |
| `13` | `os-bad-handle` | the handle word names no live slot of the table of section 3.2 |
| `14` | `os-oob` | a caller range left the linear memory of the module |

`os-interrupted` and `os-would-block` exist in the enum because the host mapping of section
3.5.2 is total and needs a row for the corresponding host values. A primitive of this
document never returns either one: a host call that is interrupted is restarted inside the
shim with the remaining time of its own deadline (sections 5.3 and 5.4), and no primitive of
this document is non-blocking.

#### 3.5.1 The structured result contract

Every primitive of section 4 answers one `i32` portable `os-err` code, so a caller always
reads the same word first and never inspects a host number:

- **Code on return.** The return value is a variant of section 3.5. `os-ok` is success and
  every other variant is a failure the caller can branch on without a second call.
- **Value in the result cell.** A primitive that produces a value writes it as little-endian
  `i32` words at its `res-ptr` argument: the 8 byte monotonic reading, the 16 byte wall
  record, the handle word, the 12 byte exit record, or the queued signal count. The cell is a
  byte range of the caller's linear memory, checked against the size of that memory before a
  byte is written.
- **Zero on failure.** When a primitive fails and has a result cell, it writes `0` into that
  cell, so a caller that ignores the code still reads a safe value and never a stale handle,
  a stale reading, or a stale exit record.
- **No raw host number.** No primitive returns a POSIX `errno`, a Win32 `GetLastError` value,
  a process identifier, a host handle, or a signal number. A program that printed the return
  value of a primitive would print a variant of section 3.5 and nothing else.
- **One code per call.** A primitive answers one variant and never a bit set of them.
- **A timeout is a value.** `proc-wait` answers `os-ok` with a `timed-out` exit record when
  its deadline passes (section 3.4), and `sleep-ns` answers `os-ok` when the duration elapsed,
  so a bounded wait is never a failure a program has to unwrap from an error.

#### 3.5.2 Deterministic mapping from the two hosts

The host mapping is total, and every table below is normative as a correspondence by name:
the shim maps the host value it reads through the named row and never, in portable code,
compares a raw platform number. A host value with no row is `os-unknown`, so an unknown host
failure can never become `os-ok` and can never escape as a number.

**POSIX `errno`**

| Variant | `errno` names |
| --- | --- |
| `os-not-found` | `ENOENT`, `ENXIO`, `ESRCH` |
| `os-permission-denied` | `EACCES`, `EPERM` |
| `os-invalid-arg` | `EINVAL`, `EDOM`, `ERANGE`, `ENOEXEC`, `EISDIR` on a program path |
| `os-interrupted` | `EINTR` |
| `os-timed-out` | `ETIMEDOUT` |
| `os-would-block` | `EAGAIN`, `EWOULDBLOCK` |
| `os-broken-pipe` | `EPIPE` |
| `os-child-not-found` | `ESRCH` on a wait or a kill call, `ECHILD` |
| `os-resource-limit` | `EAGAIN` on a spawn, `EMFILE`, `ENFILE`, `ENOMEM`, `E2BIG` |
| `os-not-supported` | `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP` |
| `os-io-error` | `EIO`, `ENODEV`, `EFAULT`, `ENOTDIR`, `ENAMETOOLONG`, and every host value the rows above do not name |
| `os-bad-handle` | the shim's own table check, which reads no host value |
| `os-oob` | the shim's own range check, which reads no host value |

The shim reads the `errno` value of the call that failed and clears it before the next call,
so a stale value can never be attributed to a later failure.

**Win32 `GetLastError`**

| Variant | `GetLastError` names |
| --- | --- |
| `os-not-found` | `ERROR_FILE_NOT_FOUND`, `ERROR_PATH_NOT_FOUND`, `ERROR_MOD_NOT_FOUND` |
| `os-permission-denied` | `ERROR_ACCESS_DENIED`, `ERROR_PRIVILEGE_NOT_HELD` |
| `os-invalid-arg` | `ERROR_INVALID_PARAMETER`, `ERROR_INVALID_NAME`, `ERROR_BAD_EXE_FORMAT`, `ERROR_DIRECTORY` |
| `os-timed-out` | `ERROR_TIMEOUT`, `ERROR_SEM_TIMEOUT` |
| `os-broken-pipe` | `ERROR_BROKEN_PIPE`, `ERROR_NO_DATA` |
| `os-child-not-found` | `ERROR_NOT_FOUND`, `ERROR_INVALID_HANDLE` on a slot whose process already ended |
| `os-resource-limit` | `ERROR_NOT_ENOUGH_MEMORY`, `ERROR_OUTOFMEMORY`, `ERROR_TOO_MANY_OPEN_FILES`, `ERROR_NOT_ENOUGH_QUOTA` |
| `os-not-supported` | `ERROR_NOT_SUPPORTED`, `ERROR_INVALID_FUNCTION`, `ERROR_CALL_NOT_IMPLEMENTED` |
| `os-io-error` | `ERROR_GEN_FAILURE`, `ERROR_IO_DEVICE`, `ERROR_PIPE_BUSY`, `ERROR_PIPE_NOT_CONNECTED`, and every host value the rows above do not name |
| `os-bad-handle` | the shim's own table check, which reads no host value |
| `os-oob` | the shim's own range check, which reads no host value |

`os-interrupted` and `os-would-block` have no Win32 row: the Windows host reports neither for
the calls of section 5.4, and a value that no row names is `os-unknown` by the total mapping
rule.

#### 3.5.3 Parity rule

For the same host state and the same inputs, the two mappings above MUST produce the same
variant, and the Wasm answer MUST be `os-not-supported` where section 6 fixes it. A
conformance case therefore asserts on the variant and never on the host value, which is what
makes the two harnesses comparable byte for byte. A variant that one host cannot reach at all
is still a row of the tables and never an excuse for a different answer.

### 3.6 The signal enum and the portable Windows mapping

One portable enumeration names the host signals the surface can watch or send. Its values are
the `i32` words an exit record or a `proc-kill` argument carries, and they are stable.

| Code | Name | POSIX signal | Win32 equivalent |
| --- | --- | --- | --- |
| `0` | `sig-none` | no signal: the word a `signaled` record carries when the host number has no portable name, and the "probe liveness only" argument of `proc-kill` | no signal |
| `1` | `sig-int` | `SIGINT` | `CTRL_C_EVENT` and `CTRL_BREAK_EVENT` on the console control path |
| `2` | `sig-term` | `SIGTERM` | `CTRL_LOGOFF_EVENT` and `CTRL_SHUTDOWN_EVENT` on the console control path; no sendable equivalent |
| `3` | `sig-hup` | `SIGHUP` | `CTRL_CLOSE_EVENT` on the console control path; no sendable equivalent |
| `4` | `sig-kill` | `SIGKILL` | `TerminateProcess`; never watchable on either host |
| `5` | `sig-pipe` | `SIGPIPE` | none |
| `6` | `sig-usr1` | `SIGUSR1` | none |
| `7` | `sig-usr2` | `SIGUSR2` | none |

The mapping is deliberately lossy in one direction only, and the loss is always visible:

1. **Watching on Win32.** `signal-watch` maps the console control events of the table onto
   the four portable words above, through `SetConsoleCtrlHandler`. The signals with no
   Windows equivalent (`sig-pipe`, `sig-usr1`, and `sig-usr2`) answer `os-not-supported`
   from `signal-watch`, so a program learns at subscription time that the host cannot deliver
   it.
2. **Sending on Win32.** `proc-kill` sends `sig-kill` as `TerminateProcess`, sends `sig-int`
   as `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, ...)` on a child the shim created in its own
   process group, and answers `os-not-supported` for every other word. The shim never
   substitutes a force kill for a graceful request, so a Windows host answers the same
   question the same way on every run.
3. **Watching `sig-kill` or `sig-none`.** `signal-watch` with either word is `os-invalid-arg`
   on every host, because neither names a signal a process can subscribe to.
4. **A signal a host cannot name.** A POSIX host that reports a signal number with no row in
   the table above is reported as `sig-none` in a `signaled` exit record, never as a raw
   number, so the two hosts still agree on the words that are portable.
5. **No handler runs program code.** A watched signal only sets a host flag. Section 4.4
   fixes the polling model and section 7 point 4 the safety argument.

## 4. Surface Primitives and Signatures

Every primitive below is a Core IR built-in of the `clock` or the `proc` namespace, spelled
bare or through the call form of section 2.1, with the effect set of section 2.2. The return
value is an `i32` portable `os-err` code of section 3.5: `0` is `os-ok` and every other value
is one variant of that enum. A primitive that produces a value writes it as little-endian
`i32` words at the caller's result cell, and every caller-supplied range is checked against
the size of the linear memory before a byte is read or written, by the range rule of section
5.5.

| Core IR | Parameters | Effect set | Return |
| --- | --- | --- | --- |
| `clock-monotonic-ns` | `res-ptr i32` | `clock alloc` | `i32` |
| `clock-wall-utc` | `res-ptr i32` | `clock alloc` | `i32` |
| `sleep-ns` | `duration i64` | `clock` | `i32` |
| `proc-spawn` | `path-ptr i32`, `path-len i32`, `argv-ptr i32`, `argv-len i32`, `env-ptr i32`, `env-len i32`, `flags i32`, `res-ptr i32` | `proc alloc` | `i32` |
| `proc-wait` | `handle i32`, `timeout-ns i64`, `res-ptr i32` | `proc alloc` | `i32` |
| `proc-kill` | `handle i32`, `signal i32` | `proc` | `i32` |
| `proc-close` | `handle i32` | `proc` | `i32` |
| `proc-stdin` | `handle i32`, `res-ptr i32` | `proc alloc` | `i32` |
| `proc-stdout` | `handle i32`, `res-ptr i32` | `proc alloc` | `i32` |
| `proc-stderr` | `handle i32`, `res-ptr i32` | `proc alloc` | `i32` |
| `signal-watch` | `signal i32` | `proc` | `i32` |
| `signal-poll` | `out-ptr i32`, `out-cap i32`, `count-ptr i32` | `proc alloc` | `i32` |
| `signal-unwatch` | `signal i32` | `proc` | `i32` |

The thirteen rows above are the whole surface. A form that is not in the table is not a
primitive of this document, so there is no `sleep-ms`, no `proc-status`, no `signal-send` to
the own process, no `clock-epoch-ns`, and no combined wait on a process and a socket. The
first word of every result cell is written before the call returns `os-ok`, and `0` is
written on failure by section 3.5.1.

### 4.1 Clocks and sleep

- `clock-monotonic-ns res-ptr` writes the 8 byte monotonic reading of section 3.1 at
  `res-ptr`, low word first, and answers `os-ok`. The shim makes one host call and derives
  nothing from the wall clock, so the reading is non-decreasing across the whole life of the
  module instance.
- `clock-wall-utc res-ptr` writes the 16 byte wall record of section 3.1.1 at `res-ptr` and
  answers `os-ok`. A host reading whose nanoseconds field is outside `[0, 999999999]` is
  never turned into a value: the shim answers `os-io-error` and writes `0` into the cell.
- `sleep-ns duration` waits for the caller supplied duration in nanoseconds and answers
  `os-ok`. The duration is one `i64` operand, so no caller buffer crosses the boundary and
  the effect set is `clock` alone.
- **Bounds.** A duration of `0` is a no-op that answers `os-ok` without a host call. A
  negative duration, or one above `DRG_SLEEP_MAX_NS` of section 4.5, is `os-invalid-arg` and
  the shim waits for no time at all.
- **The wait is bounded, not exact.** The shim waits at least the requested duration and may
  return later, because no host promises a sub-tick wakeup. Two programs that sleep for the
  same duration on the same host therefore agree on the elapsed bound and not on the
  nanosecond, and no conformance case of section 8 asserts an exact wake time.
- **Restart.** A host call that returns early because it was interrupted is restarted with
  the remaining time of its own deadline, so `sleep-ns` never answers `os-interrupted` and
  never returns before the requested duration has elapsed.
- **No clock from a process.** A sleep is measured on the monotonic clock of section 3.1 and
  on nothing else, so moving the machine's wall clock cannot shorten or lengthen it.

### 4.2 `proc-spawn`: the path record, the argument vector, and the environment

`proc-spawn` is the only creating primitive of this document. It starts one program from a
path with an explicit argument vector, an explicit environment, and an explicit disposition
for each of the three standard streams. It never consults a shell, a `PATH` search, a file
association, or the environment of the parent unless the caller names the inherit disposition
of section 4.2.1.

| Argument | Rule |
| --- | --- |
| `path-ptr`, `path-len` | one byte range of the linear memory holding the path of the program to start. A length of `0` is `os-invalid-arg`. An embedded NUL byte is `os-invalid-arg`. The path is used exactly as spelled: no search path is consulted and no extension is appended. A path that does not name an executable answers `os-not-found`, or `os-permission-denied` when the host refuses it for a permission reason. |
| `argv-ptr`, `argv-len` | one packed array of 8 byte entries, each an `(ptr i32, len i32)` pair naming a byte range of the caller's memory, in the order of the argument vector. `argv-len` is the byte length of the array, so the argument count is `argv-len / 8`. A byte length that is not a multiple of 8 is `os-invalid-arg`, and so is an array of zero entries. |
| `env-ptr`, `env-len` | one packed array of the same 8 byte entry shape naming `NAME=VALUE` byte ranges. A byte length of `0` names an explicitly empty environment, which is not the parent environment: the child sees no variable at all. An entry without a `=` byte, or with an empty name, is `os-invalid-arg`. |
| `flags` | the stream disposition word of section 4.2.1. Every bit this document does not name MUST be zero, and a reserved bit set is `os-invalid-arg`. |
| `res-ptr` | the result cell of the handle word, one little-endian `i32`. On `os-ok` the cell holds the handle of section 3.2, which is never `0`. On any other answer the cell holds `0`. |

Rules that bind the creating primitive:

1. **Caller owned ranges only.** Every entry of the array is a range of the caller's linear
   memory and is validated before the shim reads a byte of it, by the range rule of section
   5.5. A range that leaves the memory is `os-oob` and no child is created.
2. **The bytes are copied, not kept.** The shim copies the path, the argument bytes, and the
   environment bytes into a host side block for the duration of the call and keeps no
   pointer into the caller's memory afterwards, by the ownership rule of section 2.4. A
   program may therefore free or overwrite the bytes as soon as the call returns.
3. **No NUL inside a byte range.** An embedded NUL in a path, in an argument, or in an
   environment entry is `os-invalid-arg`, because a portable program never needs one and a
   truncated host string would make two hosts disagree about what was passed.
4. **The child inherits no capability.** A child is a host process and not a Drogen module
   instance: it inherits no handle of the table of section 3.2, no descriptor of
   [FS_IO.md](FS_IO.md) except the three streams the caller named, and no effect tag.
5. **A failed spawn creates no handle.** A spawn that answers anything other than `os-ok`
   consumes no slot of the handle table, writes `0` into the result cell, and leaves no
   process running behind it.
6. **Deterministic capacity.** A spawn when the table of section 3.2 holds no free slot is
   `os-resource-limit` before any host call is made, so the answer does not depend on the
   host process limit of the machine.
7. **No wait before the answer.** `proc-spawn` returns as soon as the child has been created
   and never waits for the child to finish, to read its standard streams, or to be reaped.

#### 4.2.1 Standard stream dispositions and the flags word

The flags word holds three 2 bit fields, one per standard stream, and every other bit is
reserved:

| Bits | Stream | Name |
| --- | --- | --- |
| `0` to `1` | standard input | `DRG_STDIN_SHIFT` (`0`) |
| `2` to `3` | standard output | `DRG_STDOUT_SHIFT` (`2`) |
| `4` to `5` | standard error | `DRG_STDERR_SHIFT` (`4`) |

| Field value | Name | Meaning of the child's stream |
| --- | --- | --- |
| `0` | `DRG_STREAM_NULL` | the shim attaches the host null device, and the program holds no handle for it |
| `1` | `DRG_STREAM_PIPE` | the shim creates a pipe, the child gets one end, and the program reads or writes the other end through `proc-stdin`, `proc-stdout`, or `proc-stderr` |
| `2` | `DRG_STREAM_INHERIT` | the child gets the stream the parent module was started with, byte for byte, and the program holds no handle for it |
| `3` | reserved | `os-invalid-arg` |

- The default a program writes when it wants none of this is explicit: there is no implicit
  disposition, so a flags word of `0` attaches the null device to all three streams.
- A pipe stream of the child is the parent side of the pipe, exposed as an ordinary
  [FS_IO.md](FS_IO.md) descriptor by `proc-stdin`, `proc-stdout`, or `proc-stderr` of
  section 4.4, so a program reads a child's output through the streaming surface of that
  document and not through a second API.
- A stream that was not a pipe has no handle to hand out: `proc-stdout` on a stream the
  caller attached as `DRG_STREAM_NULL` or `DRG_STREAM_INHERIT` answers `os-invalid-arg`
  while the child is running and writes an empty result cell for the same question once the
  child is reaped, by the slot table of section 3.2.
- A pipe end the program never closes stays open until the program closes it explicitly or
  the host closes it in the ascending order of section 3.3 point 3, and the child sees no end
  of file until then.

### 4.3 `proc-wait`, exit records, and the deadline

`proc-wait handle timeout-ns res-ptr` waits for the child the handle names and writes the
12 byte exit record of section 3.4 at `res-ptr`.

| `timeout-ns` | Meaning |
| --- | --- |
| `-1` | wait forever, which is the one negative duration the surface accepts |
| `0` | poll: answer immediately with a `timed-out` record when the child is still running |
| positive, up to `DRG_WAIT_MAX_NS` | wait at most that many nanoseconds on the monotonic clock |

1. **The deadline is monotonic.** The wait is measured on the monotonic clock of section
   3.1, so a wall clock adjustment never shortens or lengthens it. A negative value other
   than `-1`, and a value above `DRG_WAIT_MAX_NS`, is `os-invalid-arg`.
2. **One cached record.** A reaped slot answers the exit record it already holds on every
   later `proc-wait`, byte for byte, and answers it without a host call, by the slot table of
   section 3.2.
3. **A timeout is a record, not an error.** The call answers `os-ok` and the record carries
   the `timed-out` tag of section 3.4, so a program that wanted a bound distinguishes a
   deadline from a failure by reading the tag and never by reading the code.
4. **Restart with the remaining time.** A host wait that returns because it was interrupted
   is restarted with the time that is left of the caller's own deadline, so `proc-wait` never
   answers `os-interrupted` and never returns before the deadline it reported.
5. **A handle with no child.** A word the table of section 3.2 does not hold answers
   `os-bad-handle`, and a slot whose child was already reaped answers the cached record, so
   `os-child-not-found` is the answer of a host mapping row only and never a `proc-wait`
   result on a live slot.
6. **Reaping is the host's job.** The shim reaps a child as soon as the host reports that it
   ended, so no child of a live slot is left as an unreaped zombie while the program holds
   the handle.
7. **No second release.** A `proc-wait` that answers a record never releases the slot: only
   `proc-close`, and the host order of section 3.3 point 3, release a slot.

### 4.4 Standard stream handles and the signal subscription

`proc-stdin`, `proc-stdout`, and `proc-stderr` each take one handle word and one result cell
and write the [FS_IO.md](FS_IO.md) descriptor word of the parent side of that stream at the
cell. The word they hand out belongs to the `fs` handle table of that document and not to the
process table of section 3.2, so the two tables stay separate and the descriptor is opened,
read, written, flushed, and closed by the primitives of that document alone.

- The three primitives answer `os-invalid-arg` when the named stream was not a pipe, by the
  slot table of section 3.2, and `os-bad-handle` for a word the process table does not hold.
- A second call for the same stream and the same child answers the same descriptor word and
  creates no second pipe, so a program that asks twice holds one descriptor.
- A descriptor obtained this way is closed by `fs-close` and by the host order of section 3.3
  point 3, in the ascending order that [FS_IO.md](FS_IO.md) fixes for the streams it knows.

The signal surface is three primitives and no callback:

| Primitive | Rule |
| --- | --- |
| `signal-watch signal` | subscribes the module instance to one portable signal word of section 3.6. A word that is not one of the six watchable words, `sig-kill` or `sig-none`, is `os-invalid-arg`. Subscribing twice to the same signal answers `os-ok` and keeps one flag. |
| `signal-poll out-ptr out-cap count-ptr` | writes the signal words whose flag is set, in ascending code order of section 3.6, as little-endian `i32` words into the caller's array, writes the number written at `count-ptr`, clears the flag of each signal it wrote, and answers `os-ok`. |
| `signal-unwatch signal` | clears the subscription and the flag, and answers `os-ok` on the first call for a watched signal and `os-invalid-arg` for a signal the instance does not watch. |

1. **One flag per signal.** A watched signal sets one host flag and does nothing else. Two
   occurrences before the program polls set the same flag once, because the surface reports
   that a signal arrived and never counts deliveries.
2. **No program code runs in a handler.** The host side handler of point 1 of section 5.3 on
   POSIX and of section 5.4 on Win32 sets a `volatile sig_atomic_t` flag or its Win32
   equivalent and returns. It calls no allocation, no lock, no Drogen function, no primitive,
   and no runtime helper.
3. **Polled, never delivered.** A program learns that a signal arrived only by calling
   `signal-poll` itself, so the timing of the answer is the program's and the scheduler's and
   never the host's.
4. **Bounded poll.** The caller supplies the capacity of its array in `out-cap`. A capacity
   that does not fit in the memory, by the range rule of section 5.5, is `os-oob`. A
   capacity of `0` is `os-invalid-arg`, because a program that cannot receive a word cannot
   learn what arrived. When more flags are set than the capacity holds, the ascending words
   that fit are written and their flags cleared, and the rest stay set for the next poll.
5. **No delivery while nothing is watched.** A signal the instance does not watch sets no
   flag, is dropped, and leaves the default disposition of the host in place, so the surface
   never keeps a signal from doing what the host would have done with it.
6. **A signal that ends the child.** A child the host terminates by a signal is reported in
   an exit record of section 3.4 with the portable word of section 3.6, and never with a raw
   platform number.

### 4.5 Constants and limits

| Constant | Value | Meaning |
| --- | --- | --- |
| `DRG_SLEEP_MAX_NS` | `3600000000000` | the largest duration one `sleep-ns` call accepts, one hour |
| `DRG_WAIT_MAX_NS` | `3600000000000` | the largest wait one `proc-wait` call accepts, one hour |
| `DRG_PROC_MAX_HANDLES` | `16` | the slot count of the handle table of section 3.2 |
| `DRG_SIGNAL_MAX` | `8` | the number of portable signal words of section 3.6 |
| `DRG_STDIN_SHIFT` | `0` | the shift of the standard input field of the flags word |
| `DRG_STDOUT_SHIFT` | `2` | the shift of the standard output field of the flags word |
| `DRG_STDERR_SHIFT` | `4` | the shift of the standard error field of the flags word |
| `DRG_STREAM_NULL` | `0` | the null device disposition of section 4.2.1 |
| `DRG_STREAM_PIPE` | `1` | the pipe disposition of section 4.2.1 |
| `DRG_STREAM_INHERIT` | `2` | the inherit disposition of section 4.2.1 |

Every constant is a plain `i32` or `i64` literal of the program, is fixed by this document,
and is never read from the host. The two duration bounds exist so a duration that no host
can honour is an `os-invalid-arg` answer and never a clamp, by the rule of section 3.1.

## 5. C99 Runtime Shim ABI (`include/drogen_rt.h`)

### 5.1 Signature table

Every primitive of section 4 is emitted as a call to one helper, and every helper carries the
prefix of its own namespace:

| Core IR | WebAssembly import | Signature | C99 helper |
| --- | --- | --- | --- |
| `clock-monotonic-ns` | `env.clock_monotonic_ns` | `(i32) -> i32` | `drg_clock_monotonic_ns` |
| `clock-wall-utc` | `env.clock_wall_utc` | `(i32) -> i32` | `drg_clock_wall_utc` |
| `sleep-ns` | `env.sleep_ns` | `(i64) -> i32` | `drg_sleep_ns` |
| `proc-spawn` | `env.proc_spawn` | `(i32 i32 i32 i32 i32 i32 i32 i32) -> i32` | `drg_proc_spawn` |
| `proc-wait` | `env.proc_wait` | `(i32 i64 i32) -> i32` | `drg_proc_wait` |
| `proc-kill` | `env.proc_kill` | `(i32 i32) -> i32` | `drg_proc_kill` |
| `proc-close` | `env.proc_close` | `(i32) -> i32` | `drg_proc_close` |
| `proc-stdin` | `env.proc_stdin` | `(i32 i32) -> i32` | `drg_proc_stdin` |
| `proc-stdout` | `env.proc_stdout` | `(i32 i32) -> i32` | `drg_proc_stdout` |
| `proc-stderr` | `env.proc_stderr` | `(i32 i32) -> i32` | `drg_proc_stderr` |
| `signal-watch` | `env.signal_watch` | `(i32) -> i32` | `drg_signal_watch` |
| `signal-poll` | `env.signal_poll` | `(i32 i32 i32) -> i32` | `drg_signal_poll` |
| `signal-unwatch` | `env.signal_unwatch` | `(i32) -> i32` | `drg_signal_unwatch` |

The thirteen names above are appended to the planned `clock` and `proc` namespaces of
[ABI.md](ABI.md) section 7.2 in the order of the table, and the Import section lists the
referenced primitives in that canonical order so the import indices stay deterministic. Each
name is stable and is never reused for a different signature, by the versioned ABI rules of
that document section 7.3. A module that references no primitive of this document writes no
Import entry and no import index, so it emits exactly the bytes it emits today.

Every C99 helper has the signature `int32_t drg_<name>(int32_t ...)`, is `static inline`, and
carries `DRG_MAYBE_UNUSED`, exactly like the #75 shims, so a unit that never reaches one
compiles clean under `-std=c99 -Wall -Wextra -Werror` and a link step of several generated
units has no duplicate symbol. The generated C names only the helpers the module references.

### 5.2 The feature gate

The surface is behind one compile time gate, `DRG_ENABLE_OS`, because a freestanding build
has neither a clock nor a process table to reach:

| Build | Behavior |
| --- | --- |
| `-DDRG_ENABLE_OS` on POSIX | the helpers reach `time.h`, `signal.h`, `unistd.h`, `sys/wait.h`, `spawn.h`, and `errno.h`, and they answer through the `errno` table of section 3.5.2 |
| `-DDRG_ENABLE_OS` on Win32 | the helpers reach `windows.h` and `process.h`, and they answer through the `GetLastError` table of section 3.5.2 |
| `DRG_ENABLE_OS` not defined | no platform header is included, the helpers compile as one-line stubs that answer `os-not-supported`, and a program that calls a primitive still links and still answers a value |

The gate is a build property and never a source property: the same `.drg` source compiles
with the gate on and with the gate off, and the only difference is the value the primitive
answers. A program that declares `clock` or `proc` in its effect set but never calls a
primitive is unaffected by the gate either way.

### 5.3 POSIX side

1. **Clocks.** `drg_clock_monotonic_ns` reads `clock_gettime(CLOCK_MONOTONIC)` and packs the
   `tv_sec` and `tv_nsec` fields into one unsigned 64 bit nanosecond count, or reads an
   equivalent monotonic source of the platform where that call is not visible; no other
   clock is ever read for it. `drg_clock_wall_utc` reads `clock_gettime(CLOCK_REALTIME)` and
   writes the seconds and the nanoseconds fields of section 3.1.1, refusing a nanoseconds
   field outside `[0, 999999999]` with `os-io-error`.
2. **Sleep.** `drg_sleep_ns` builds one `timespec` from the duration and loops on
   `nanosleep`, taking the `rem` field the interrupted call returned as the remaining time of
   its own deadline, so a `EINTR` restarts the wait with what is left and never surfaces.
3. **Spawn.** `drg_proc_spawn` validates every range first, copies the path, the argument
   vector, and the environment into one host side block, and starts the child through
   `posix_spawn` with a file action list that attaches the null device, a pipe end, or the
   inherited descriptor of each stream, per section 4.2.1. The shim never calls `fork`, never
   calls a shell, and never runs a Drogen function between the create and the exec.
4. **Wait.** `drg_proc_wait` polls `waitpid` with `WNOHANG` and a bounded host sleep slice
   between polls, subtracting the elapsed monotonic time from the caller's deadline, so an
   `EINTR` restarts the wait with the remaining time and the answer is bounded by the
   monotonic clock and not by a host timer resolution.
5. **Signals.** `drg_signal_watch` installs one process wide handler through `sigaction` with
   `SA_RESTART` for each of the six watchable portable words, and the handler only sets one
   `volatile sig_atomic_t` flag of the eight of `DRG_SIGNAL_MAX`. `drg_signal_poll` drains
   the flags of the watched set in ascending code order and clears what it wrote, and
   `drg_signal_unwatch` clears a flag and leaves the handler installed with an empty watched
   set.
6. **Error mapping.** Every failing host call reads `errno` immediately, maps it through the
   table of section 3.5.2, and clears the value before the next call, so a stale number can
   never be attributed to a later failure.
7. **No descriptor leak on a failed spawn.** A file action or a pipe the shim created for a
   spawn that failed is closed before the failing answer is returned.

### 5.4 Win32 side

1. **Clocks.** `drg_clock_monotonic_ns` reads `QueryPerformanceCounter` against the frequency
   `QueryPerformanceFrequency` reports, converted to nanoseconds with 128 bit integer
   arithmetic so no float and no drift enters the reading. `drg_clock_wall_utc` reads
   `GetSystemTimePreciseAsFileTime` and converts the 100 nanosecond count since 1601 to the
   UNIX epoch seconds and nanoseconds of section 3.1.1 with integer arithmetic alone.
2. **Sleep.** `drg_sleep_ns` divides the duration into slices no longer than the largest
   single `Sleep` the host accepts and subtracts the elapsed monotonic time, so a duration
   above the host timer limit is still honoured and no slice loops forever.
3. **Spawn.** `drg_proc_spawn` validates every range first, copies the three byte groups into
   one host side block, and calls `CreateProcessW` on the wide form of the path with a
   command line built from the argument vector, an environment block built from the explicit
   environment of section 4.2 with no inherited variable, and a `STARTUPINFOEX` attribute
   list that attaches the null device (`NUL`), the pipe end, or the inherited handle of each
   stream. `CreateProcessW` is called without a search path when the path is absolute and
   with the path spelled as given otherwise, so no `PATH` search, no shell, and no
   association is ever consulted.
4. **Wait, kill, and close.** `drg_proc_wait` calls `WaitForSingleObject` on the child handle
   with a timeout in milliseconds derived from the remaining monotonic deadline, then
   `GetExitCodeProcess`, and it caches the record of section 3.4 in the slot.
   `drg_proc_kill` sends `TerminateProcess` for `sig-kill` and
   `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, ...)` for `sig-int` on a child the shim
   created in its own process group, and answers `os-not-supported` for every other word,
   per section 3.6. The child handle is closed by `proc-close` and by the host order of
   section 3.3 point 3.
5. **Signals.** `drg_signal_watch` installs one `SetConsoleCtrlHandler` handler for the
   instance, and the handler maps `CTRL_C_EVENT` and `CTRL_BREAK_EVENT` to `sig-int`,
   `CTRL_LOGOFF_EVENT` and `CTRL_SHUTDOWN_EVENT` to `sig-term`, and `CTRL_CLOSE_EVENT` to
   `sig-hup`, sets the flag of that word, and returns. It calls no allocation, no lock, and no
   runtime helper. The three portable words with no Windows equivalent answer
   `os-not-supported` at watch time.
6. **Error mapping.** Every failing host call reads `GetLastError` immediately and maps it
   through the table of section 3.5.2. A value no row names is `os-unknown`.
7. **No `EINTR` and no `EAGAIN`.** The Windows calls of this section report neither, which is
   why `os-interrupted` and `os-would-block` have no Win32 row in section 3.5.2.

### 5.5 Bounds checks, the range rule, and deterministic traps

- **The range rule.** Every `(ptr, len)` pair of section 4, every entry of an argument or
  environment array, every result cell, and the caller's output array of `signal-poll` is
  checked against `drg_mem_bytes()` before a byte is read or written, through the existing
  host buffer helpers of the runtime header. A range that leaves the linear memory, or a byte
  length that overflows an `i32` once it is added to its pointer, answers `os-oob` with no
  host call at all.
- **Elements of an array.** A single entry of an ownership-free array whose own range leaves
  the memory is `os-oob` for that entry, and the whole call is refused before the child is
  created, so a spawn is never started with a truncated argument vector.
- **An odd array length.** A byte length of an argument or environment array that is not a
  multiple of 8 is `os-invalid-arg` and is never rounded, so two hosts cannot disagree about
  how many entries the caller meant.
- **A trap-free surface.** No primitive of this document traps, aborts, unwinds, or raises a
  host signal of its own. A failure of any kind is a variant of section 3.5, and the trap
  table of [ABI.md](ABI.md) section 6.6 is unchanged. An out of range handle word is
  `os-bad-handle` and never an index of a host table out of bounds, because the slot table is
  checked before it is read.
- **No new host error escapes.** No helper returns a host `errno`, a `GetLastError` value, a
  process identifier, a host handle, or a signal number, by the rule of section 3.5.1.

## 6. WebAssembly Target Semantics

The WebAssembly backend of `main` has no clock host and no process host, and a clock reading
or a spawn must therefore fail closed rather than silently do nothing.

| Target | Behavior of a module that references a `clock` or `proc` primitive |
| --- | --- |
| Wasm MVP, no `clock` or `proc` host import registered | refused at build time with `DRG-E4001`, `unsupported-ir-node` of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.4, naming the primitive and the missing host namespace |
| Wasm MVP, the `env.clock_*` or `env.proc_*` import registered by the embedding | the import is emitted exactly as section 5.1 names it, and an embedding that registers the namespace as a stub answers `os-not-supported` from every primitive of it |
| Wasm with a WASI Preview 1 or Preview 2 embedding | the `clock` primitives answer `os-not-supported`, because no deterministic clock is defined for that target; the `proc` primitives answer `os-not-supported`, because neither revision of that interface starts a child process |
| Any Wasm target with no primitive of this document referenced | unchanged bytes: no Import entry, no memory export, no call |

1. **Default deny.** The default for a Wasm build is the refusal of the first row. A program
   that wants a clock or a child on Wasm names a host that provides one, and the refusal is
   a compiler diagnostic and never a runtime surprise.
2. **One variant, not a trap.** A stub embedding answers `os-not-supported`, so a portable
   program that branches on the variant does the same thing on a Wasm host and on a C99 host
   built without `DRG_ENABLE_OS`, which is why that variant exists in section 3.5.
3. **No ambient import.** The compiler MUST NOT synthesize a clock or process import the
   module did not reference, and MUST NOT lower a primitive of this document to an extern
   the program declared, so a `clock` or `proc` capability can never be satisfied by an
   unrelated `ffi` declaration.
4. **Deterministic failure order.** When a module holds several primitives of this document,
   the refusal names the first one in source order, so two runs over the same source produce
   the same diagnostic list.
5. **No simulated clock.** The backend MUST NOT substitute a counter, a step count, the
   Wasm fuel of the embedding, or a deterministic pseudo clock for a host clock, because a
   reading that does not come from a host would make a program's timing a property of the
   compiler. A module that needs a deterministic step bound uses the runtime fuel accounting
   and not a `clock` primitive.

## 7. Security and Determinism Guarantees

1. **Explicit capability denial.** A module that uses no `clock` and no `proc` primitive
   contains no clock import, no process import, no signal handler, and no reachable shim, so
   a host can build and run it with the capability denied and observe no difference. This is
   the property OS-9 of section 8 pins.
2. **No ambient authority.** A `clock` or `proc` tag on one function grants nothing to
   another: every frame of the call graph declares the tag it needs, and neither a module
   level default, a build flag, a sibling declaration, nor an `(unsafe ...)` block grants it.
   A host that denies the capability at run time answers `os-permission-denied`, which is the
   value of the `os-err` enum and never a trap.
3. **No shell and no interpolation.** No primitive of this document builds a command line
   from a single string, consults a shell, expands a variable, or splits an argument on
   whitespace, so a caller passed byte range is one argument and can never become two or
   become a command.
4. **No program code inside a host handler.** A watched signal sets one host flag and returns.
   The handler of section 5.3 point 5 and of section 5.4 point 5 performs no allocation, takes
   no lock, calls no runtime helper, and runs no Drogen function, which is the property that
   keeps an asynchronous signal safe on both hosts. The program observes the signal only
   through `signal-poll`, at a point of its own choosing.
5. **No implicit blocking.** The only primitives of this document that wait are `sleep-ns`
   and `proc-wait`, and both are bounded by an explicit caller supplied duration measured on
   the monotonic clock. No other primitive waits on a child, on a pipe, or on a signal, and
   `proc-spawn` returns as soon as the child exists.
6. **Bounded resources.** The handle table of section 3.2 is fixed at `DRG_PROC_MAX_HANDLES`
   entries and the signal set at `DRG_SIGNAL_MAX` words, so a program can hold no unbounded
   number of processes and no unbounded number of subscriptions, and a close or an unwatch is
   the only way to release one.
7. **Time is an integer.** No primitive of this document returns or accepts a floating point
   second count, so no rounding, no precision loss after a long uptime, and no host specific
   conversion is ever in play.
8. **Total mapping.** Every host failure maps to a variant of section 3.5 and an unknown host
   value maps to `os-unknown`, so a clock or process failure is never a raw platform number
   and never a silent success.
9. **Orphans are visible, not reclaimed.** A child that outlives the module is orphaned by
   the host, as it has always been, and no primitive of this document waits for it or hides
   it. A program that wants its child gone calls `proc-kill` first, by section 3.3.
10. **Zero byte change for everyone else.** A program that uses no primitive of this document
    emits the same module bytes, the same diagnostics, and the same query record as it does
    on `main` today.

## 8. Conformance and Acceptance Test Plan

The implementation that #186 lands is accepted only when each item below passes. No test and
no Lisp build is run for this document, because the change is documentation only; the plan
is the acceptance gate of that implementation.

| Id | Case | Shape |
| --- | --- | --- |
| OS-1 | monotonic clock is non-decreasing | read `clock-monotonic-ns` twice around one bounded computation, assert `second >= first`, assert that a `sleep-ns` of one millisecond advances the reading by at least one millisecond and answers `os-ok`, assert that a duration of `0` answers `os-ok`, and assert that a negative duration and a duration above `DRG_SLEEP_MAX_NS` each answer `os-invalid-arg` |
| OS-2 | wall clock record shape | read `clock-wall-utc`, assert the nanoseconds word of offset `8` is inside `[0, 999999999]`, assert the reserved word of offset `12` is `0`, assert that two consecutive records are non-decreasing in seconds or equal, and assert that no deadline of this document is derived from the reading |
| OS-3 | spawn, exit code, and stream round trip | spawn a deterministic helper with an explicit argument vector, read its standard output through the `fs` descriptor of `proc-stdout`, assert the exact bytes, `proc-wait` with a positive deadline, assert an `exited` record with the exit code the helper was told to return, and assert `proc-close` answers `os-ok` on the first call and `os-bad-handle` on the second |
| OS-4 | explicit environment and dispositions | spawn a helper that prints one environment variable, once with an empty environment array and once with the same name set, assert the empty case prints nothing and the set case prints the exact value, assert `DRG_STREAM_NULL` gives the program no descriptor and `proc-stdout` answers `os-invalid-arg`, and assert a flags word with a reserved bit set is `os-invalid-arg` |
| OS-5 | wait deadline and kill | spawn a helper that waits for its standard input to end, `proc-wait` with `timeout-ns` of `0` and with a positive deadline and assert a `timed-out` record with the answer `os-ok` in both cases, then `proc-kill` with `sig-kill` and assert a second `proc-wait` answers a `signaled` record or an `exited` record, and assert a `proc-wait` on a reaped slot repeats the cached record byte for byte |
| OS-6 | signal subscription and poll | watch `sig-int`, raise it against the own process from the harness, assert `signal-poll` answers exactly that one word once, assert a second poll with no new arrival answers a count of `0`, assert a poll with a capacity of `0` is `os-invalid-arg`, assert watching `sig-kill` and `sig-none` is `os-invalid-arg`, and assert `signal-unwatch` answers `os-invalid-arg` for a signal the instance does not watch |
| OS-7 | handle lifecycle and error mapping parity | assert `os-bad-handle` for the word `0`, for a negative word, for a closed word, and for a word a reused slot no longer holds; assert `os-resource-limit` past `DRG_PROC_MAX_HANDLES`; assert `os-not-found` for a path that does not exist, `os-invalid-arg` for an embedded NUL in a path or an argument and for an empty argument vector, and `os-oob` for a path range and for a result cell that leave the linear memory; and assert on both hosts that the same host condition answers the same variant |
| OS-8 | negative `DRG-E3004`, and the Wasm refusal | a fixture that calls `clock-monotonic-ns` from an `! (pure)` function, one that calls `proc-spawn` from a function declaring only `! (clock)`, and one that calls `sleep-ns` from a function declaring only `! (proc)` each fail with `DRG-E3004` and the `undeclared-effect` record, with the fixture expected file under `tests/conformance/fixtures/` in the style of the existing `neg-pure-io.expected`; the same source built for the Wasm target with no host namespace registered fails with `DRG-E4001` naming the first primitive in source order, and the refusal is identical on two runs |
| OS-9 | zero byte change, and the C99 compile matrix | every example of `examples/` is built for both targets before and after the implementation lands and the two artifacts of each example are compared byte for byte, because a program that uses no primitive of this document MUST emit exactly what it emits on `main`; and the generated unit of a clock and process example compiles clean under `-std=c99 -Wall -Wextra -Werror` on POSIX with `-DDRG_ENABLE_OS`, on POSIX without it, and on a Win32 host, with the gate-off build answering `os-not-supported` from every primitive at run time |

Two determinism notes govern the whole table. First, a case prints the variants, the record
words, and the counts it observes and never a host process identifier, a host handle, a signal
number, or an absolute time, so the two harnesses agree on every byte they compare. Second,
every case is self-contained: a child is a helper binary the suite builds, every wait has a
bounded deadline, and no case depends on a host process, a network endpoint, or a wall clock
the suite does not own.

## 9. Phased Implementation Plan

| Stage | Scope | Exit condition |
| --- | --- | --- |
| 1. Checker and effect tags | the `clock` and `proc` tags at rank 9 and rank 10 of section 2.1, the effect sets of section 2.2, the `DRG-E3004` rejection of section 2.3, and the canonical rendering of the tags last | a fixture that calls a primitive without its tag is `DRG-E3004` with the tag last in `required_effects`, and existing diagnostics are unchanged byte for byte |
| 2. Clock and sleep shims | the three primitives of section 4.1, the two records of section 3.1 and section 3.1.1, the `DRG_SLEEP_MAX_NS` bound, and the `DRG_ENABLE_OS` gate of section 5.2 | OS-1, OS-2, and the gate half of OS-9 pass on the POSIX and the Win32 host, and no example artifact changes |
| 3. Process shims | `proc-spawn`, `proc-wait`, `proc-kill`, `proc-close`, the three stream primitives of section 4.4, the handle table of section 3.2, the exit record of section 3.4, and the `os-err` mapping of section 3.5.2 | OS-3, OS-4, OS-5, and OS-7 pass on both hosts and no example artifact changes |
| 4. Signal subscription | `signal-watch`, `signal-poll`, `signal-unwatch`, the portable enum of section 3.6, and the one flag handler of sections 5.3 and 5.4 | OS-6 passes on both hosts, and the handler touches nothing but its own flag |
| 5. Wasm refusal and conformance | the build time refusal of section 6, the stub embedding that answers `os-not-supported`, the nine cases of section 8, and a CI job that runs the C99 compile matrix | every case of section 8 passes on the POSIX C99 host, the Win32 C99 host, and the Wasm refusal target |

Each stage is additive and lands on its own: stage 1 changes no emitted bytes, stages 2 to 4
change no artifact of a program that uses none of this, and stage 5 adds tests and a CI job
only.

## 10. Cleanroom and Provenance

1. **Original work.** Every table, code, name, and rule of this document was written for
   Drogen from the public specification of the issues it names and from the general
   description of the host interfaces each platform documents: the POSIX clock, wait, and
   signal interfaces, the Win32 process and console control interfaces, and the `errno` and
   `GetLastError` value names. No source file, header, table, or test of another project,
   another standard library, or another runtime was copied, transcribed, or paraphrased.
2. **Value names, not value tables.** The host rows of section 3.5.2 name host constants by
   their public identifier and never by their numeric value, so the document carries no table
   derived from a platform header and a reader resolves the identifier against the host's own
   documentation.
3. **No third party specification is restated.** The portable enums of sections 3.5 and 3.6
   are Drogen's own vocabulary and were not taken from any other tool's error model, process
   API, or signal list.
4. **Sibling documents are the only internal source.** The shape of the handle table, the
   result cell, the parity rule, and the acceptance gate was carried over from
   [FS_IO.md](FS_IO.md) and [NET_IO.md](NET_IO.md) of this repository, which are themselves
   cleanroom documents of the same project.
5. **No dependency is added.** This document specifies no third party runtime, no library,
   and no host interface beyond the C standard library and the two platform interfaces the
   runtime header already reaches.
6. **License.** The specification text is contributed under `AGPL-3.0-or-later`, matching
   the repository.

## 11. Related Documents

- [CAPABILITIES.md](CAPABILITIES.md) for the effect lattice, the rank order that puts `clock`
  at rank 9 and `proc` at rank 10, and the planned `unsafe` capability of section 8.
- [FS_IO.md](FS_IO.md) for the streaming descriptor surface a child's pipe is read through,
  and for the structured result contract this document mirrors.
- [NET_IO.md](NET_IO.md) for the sibling socket surface, the readiness poll a `clock`
  deadline composes with, and the handle table model this document follows.
- [ABI.md](ABI.md) for the linear memory rules, the result cell layout, the trap table of
  section 6.6, and the planned capability namespaces of section 7.2.
- [BACKEND_WASM.md](BACKEND_WASM.md) for the Import section ordering and the host import
  table.
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the C99 runtime shim and the capability boundary
  hooks.
- [CONCURRENCY.md](CONCURRENCY.md) for the task and channel surface that stays orthogonal to
  a process handle.
- [OWNERSHIP.md](OWNERSHIP.md) for the move and borrow rules a caller buffer stays under.
- [CORE_IR.md](CORE_IR.md) section 4.8 for the `defer` cleanup that closes a handle.
- [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 for the `DRG-E3004` record shape and section
  4.4 for the `DRG-E4001` record shape.
- [FFI.md](FFI.md) for the foreign boundary a program still uses for a host function this
  surface does not offer.
- [CLEANROOM.md](CLEANROOM.md) for the cleanroom policy this document follows.
