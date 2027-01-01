# Drogen Socket and Non-Blocking Readiness I/O Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Proposed Specification — Refs #185**, not yet implemented on `main` |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #185 (this document), #184 (streaming `fs` descriptors, planned sibling), #181 (`unsafe` capability and blocks), #179 (`defer` scope cleanup), #180 (ownership and move checking), #186 (async I/O follow-up) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CAPABILITIES.md](CAPABILITIES.md), [ABI.md](ABI.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [BACKEND_WASM.md](BACKEND_WASM.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [FS_IO.md](FS_IO.md), [CONCURRENCY.md](CONCURRENCY.md), [CORE_IR.md](CORE_IR.md), [SPEC.md](SPEC.md) |
| Implementation state | Planned. `main` ships no socket shim, no `net` effect tag, no `net-err` enum, and no readiness poll. |

This document specifies the work of issue #185: a small, capability gated TCP and UDP socket
surface and one deterministic, non-blocking readiness poll that behaves identically on the
C99 backend (POSIX and Winsock2) and fails closed on a WebAssembly target that offers no
socket host imports.

Nothing here describes shipped behaviour. [CAPABILITIES.md](CAPABILITIES.md) stays the
normative record of the effect lattice and of the `fs` and `env` shims of `main`, and every
name, code, flag, and argument list below is normative only for the planned scope this
document defines. A form that is not spelled here is not part of the surface, and a program
that uses one is `DRG-E4001` until the tracking issues land.

## 1. Purpose and Scope

A program that needs to exchange bytes over a socket today can only reach one through `ffi`
(issue #76), which means declaring a host C ABI signature by hand and inheriting whatever
that host does: a blocking `connect`, a `SIGPIPE` that kills the process, a `errno` number
that means different things on different systems, and event ordering that no test can pin.
That is not a capability boundary a Drogen program can be audited against.

Issue #185 gives the language one explicit socket surface with the properties the rest of
the host boundary already holds: the capability is named in the source, the buffer is owned
by the caller, an ordinary network failure is an ordinary value the program branches on, and
the same program produces the same answer on every backend that has the capability.

| Item | In scope for #185 |
| --- | --- |
| Capability | a new `net` effect tag, gated by the existing `DRG-E3004` diagnostic |
| TCP | listen, accept, connect, read, write, close on a connected stream socket |
| UDP | bind, send, receive, close on a datagram socket |
| Readiness | one non-blocking `poll` over a caller-supplied entry array with a monotonic deadline |
| Handles | one opaque handle word per socket or listener, closed by one `sock-close` |
| Addresses | one 24 byte address record for IPv4 and IPv6, with no name resolution |
| Errors | one portable `net-err` enum mapped deterministically from POSIX `errno` and Winsock2 `WSAGetLastError` |
| Backends | C99 (POSIX and Winsock2) through `include/drogen_rt.h`; deterministic fail-closed refusal on Wasm without socket host imports |

The two whole-file `fs` shims of issue #75 and the streaming surface of
[FS_IO.md](FS_IO.md) are not redefined and not renumbered, and neither is the `fs` effect tag.
A module that uses no `net` primitive emits the same bytes it emits on `main` today, which
net-8 of section 9 pins.

## 2. The `net` Capability and the Effect Lattice

### 2.1 The tag and its rank

`net` is one new effect tag. It is appended to the table of
[CAPABILITIES.md](CAPABILITIES.md) section 1 at rank 8, after `panic` at rank 6 and after
the planned `unsafe` of section 8 of that document at rank 7, so the canonical order and the
canonical text of every existing function type are unchanged.

| Tag | Rank | Meaning | Satisfied by |
| --- | --- | --- | --- |
| `net` | 8 | May open, read, write, or poll a host socket. | `tcp-listen`, `tcp-accept`, `tcp-connect`, `sock-read`, `sock-write`, `udp-bind`, `udp-send`, `udp-recv`, `sock-close`, `poll`. |

The lattice stays the flat set of independent capabilities of that section:

- `net` is not implied by `fs`, by `ffi`, by `io`, or by `conc`. A module that reads a file
  or declares an extern gains nothing and needs nothing from `net`, and a module that reads
  a socket still needs `fs` to touch a file and `io` to print.
- `net` implies nothing. A socket operation never grants `alloc`, `io`, `panic`, or
  `unsafe`.
- `pure` remains exclusive: a declared set that holds `pure` and `net` together is
  `DRG-E3004` at the declaration, by rule 1 of that section.
- The buffer rule of that section holds unchanged: reading or writing the linear memory is
  the `alloc` effect, and entering the host network is the `net` effect, and neither
  substitutes for the other.
- The export token table of section 2 of that document is unchanged by this document. `net`
  is not one of the four tokens there, so a function whose effect set holds only `net`
  exports without a token; the tokens of that table stay the shipping v0.3 set until an
  implementation registers a fifth row.
- Both spellings of section 3 of that document hold: a new primitive is spellable bare, as
  `(tcp-listen addr backlog res)`, and through the call form, as
  `(call tcp-listen addr backlog res)`, and both check, lower, and emit identically.

### 2.2 Effect sets per primitive

| Primitive | Effect set | Why |
| --- | --- | --- |
| `tcp-listen`, `tcp-accept`, `tcp-connect`, `sock-close` | `net` | the shim carries the address record of section 3.3, which the caller already holds, and no buffer shares its extent with caller data |
| `sock-read`, `sock-write`, `udp-send`, `udp-recv` | `net alloc` | the shim reads or writes caller-owned bytes of the linear memory |
| `udp-bind` | `net` | the address record is the only buffer and it is the caller's own record |
| `poll` | `net alloc` | the shim both reads the entry array and writes the result array of the caller |

The two exception shapes of that table are intentional and are the same shape
[FS_IO.md](FS_IO.md) section 2.1 fixes: a shim that carries no byte buffer of the caller
needs `net` alone, and a shim that touches a caller buffer needs `net alloc`. A function that
calls `sock-close` from a body declaring only `net` checks clean, and one that calls
`sock-close` from an `! (pure)` body does not.

### 2.3 The `DRG-E3004` rejection

A call to any primitive of section 4 from a function whose declared effect set does not
contain `net` (and, for the buffered forms, `alloc`) is rejected with `DRG-E3004` and the
`undeclared-effect` text of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3. The rules of
[CAPABILITIES.md](CAPABILITIES.md) section 1 apply without exception:

- A `pure` caller is `DRG-E3004`, because `pure` is exclusive and is satisfied by nothing.
- An empty `! ()` effect set is `DRG-E3004`; the program writes `! (pure)` or the set it
  needs.
- The required effect set of a caller MUST be a subset of its declared set. Silent
  propagation is forbidden: the checker MUST NOT widen a caller to admit a callee, MUST NOT
  infer `net` from a body, and MUST NOT accept a socket operation because a sibling
  function, a module level default, or a build flag declares `net`.
- Capability flows through every frame it passes: a helper that wraps `sock-write` MUST
  declare `net alloc`, and a caller of that helper MUST declare `net alloc` too, so the
  permission is readable at every level of the call graph and no wrapper launders it.
- A declared `net` tag on a function whose body holds no socket operation is not an error,
  by the rule that already governs `fs` today.
- No new diagnostic code is introduced. The registry of [DIAGNOSTICS.md](DIAGNOSTICS.md)
  section 4 and the coverage matrix of section 4.8 keep their shape, and the record carries
  the same prose repair hint that `drogen fix` already turns into the one edit that adds the
  missing tag. The `required_effects` list of the record names `net`, or `net alloc` in the
  rank order of [CAPABILITIES.md](CAPABILITIES.md) section 1, so `net` is last.

### 2.4 Interaction with `pure`, `unsafe` (#181), `defer` (#179), `conc`, and `ffi`

**Interaction with `pure`.** Unchanged: `pure` stays exclusive and never satisfies `net`. A
`pure` function that reaches a socket primitive is `DRG-E3004`.

**Interaction with `unsafe` (#181).** The planned `unsafe` tag is independent of `net`,
exactly as section 8.1 of [CAPABILITIES.md](CAPABILITIES.md) requires:

- An unsafe block never grants `net`. A `(unsafe ...)` body that calls `sock-read` still
  needs `net alloc` in the enclosing declaration, or the call is `DRG-E3004`.
- A `net` call never needs `unsafe`. Every primitive of section 4 bounds checks its own
  ranges and reports `net-oob` instead of trapping, so no socket operation is one of the
  four operation kinds of section 8.2 of that document.
- A handle word is an ordinary `i32`. Constructing one, storing it in a buffer, and passing
  it to `sock-write` needs no cast and no `unsafe`. A program that bit puns the handle word
  or indexes a handle array out of bounds needs `unsafe` for that operation, and that block
  does not change what the runtime tolerates: the shim still answers `net-bad-handle` for a
  handle word that names no live slot.

**Interaction with `defer` (#179).** The planned lexical `defer` of
[CORE_IR.md](CORE_IR.md) section 4.8 is the recommended way to reach deterministic socket
closing, and the two features compose without a special rule:

    (def-fn exchange ((s i32)) -> i32
      ! (net alloc)
      (let l (tcp-listen addr 16 res))
      (defer (sock-close l))
      (tcp-accept l out peer))

- `sock-close` has the effect set `net`, so the deferred expression contributes `net` to the
  required set of the enclosing function by section 4.8 of that document. The declaration
  therefore MUST list `net`, or the program is `DRG-E3004`.
- The expanded defer runs on every exit edge, including every early `return` and every
  failing `try` propagation, so a socket is closed on the error path a program forgets.
- A `(defer (sock-close h))` inside an `(unsafe ...)` block of issue #181 is still
  registered on the enclosing `def-fn` scope, because an unsafe block is a lexical scope for
  a capability and not a scope for `defer`.
- Until #179 lands, a program closes handles with an explicit `sock-close` on each path, and
  the rules of section 3.2 still apply.

**Interaction with `conc` ([CONCURRENCY.md](CONCURRENCY.md)).** A socket is not a channel and
a poll is not a scheduler yield, and the two documents do not overlap:

- `poll` with a positive timeout is the one primitive of this document that may wait. It
  waits in the shim and calls no scheduler hook, so it needs no `conc` tag and no
  `conc:block` token; a program that uses `poll` and no concurrency form declares no `conc`.
- A `spawn` that passes a handle word to a child task carries `net` through the child's own
  declaration, by rule 3 of section 2.3: the child declaration MUST list `net`, and the
  parent declaring `net` never grants it.
- A handle table of section 3.1 belongs to the module instance, not to a task. No primitive
  of this document guarantees ordering between two tasks that touch the same handle, because
  the answer is the host's; a program that needs an order expresses it with the channels of
  that document.

**Interaction with `ffi` (#76).** A program may still declare its own extern and reach the
host socket API directly; `ffi` pays for that call and this document changes nothing about
it. What this document fixes is the portable surface: a program that uses it needs no
`ffi`, names no platform function, and compares no platform error number.

**Interaction with ownership (#180, [OWNERSHIP.md](OWNERSHIP.md)).** A handle word is a
`copy` scalar and not an owned value: copying it needs no move, and no borrow is implied.
Ownership of the *bytes* stays where that document puts it, so a socket shim never takes
ownership of a caller buffer and never keeps a pointer past the call.

## 3. Handles, Addresses, and the Error Model

### 3.1 The handle word

A listener and a socket share one opaque representation: a non-negative `i32` word that names
a slot of the module's socket handle table. The table is host side state and is never
addressed by the program, so no offset, no socket number, and no host descriptor number is
ever visible in portable code.

| Property | Rule |
| --- | --- |
| Invalid handle | `0`, every negative word, and any word past the end of the table is `net-bad-handle`. |
| Identity | A handle is an index plus a generation counter, so a handle word never names a different socket after the slot is reused. |
| Reuse | A word that was closed and whose slot was reused answers `net-bad-handle`, never a fresh socket. |
| Capacity | The table holds a fixed, deterministic number of slots (`DRG_NET_MAX_HANDLES`, 32). An open past the capacity answers `net-toomany`. |
| Lifetime | The table is per module instance. Two instances of the same module do not share a handle. |
| Kind | A handle created by `tcp-listen` is a listener and a handle created by `tcp-accept`, `tcp-connect`, or `udp-bind` is a socket. A socket is a connection socket or a datagram socket, fixed at creation. |
| First word | The first handle a primitive issues is `1`; the word `0` is never issued and always answers `net-bad-handle`. |

The kind of a handle is checked on every call, and the answer is total:

| Word | `sock-read` / `sock-write` | `tcp-accept` | `udp-send` / `udp-recv` | `poll` | `sock-close` |
| --- | --- | --- | --- | --- | --- |
| a live connection socket | the operation runs | `net-bad-handle` | `net-bad-handle` | reported | `net-ok` |
| a live datagram socket | `net-bad-handle` | `net-bad-handle` | the operation runs | reported | `net-ok` |
| a live listener | `net-bad-handle` | the operation runs | `net-bad-handle` | reported as failed, word 2 `net-invalid-arg` | `net-ok` |
| a closed, reused, or out of range word | `net-bad-handle` | `net-bad-handle` | `net-bad-handle` | reported as failed, word 2 `net-bad-handle` | `net-bad-handle` |

A handle word is a plain value. Storing it, passing it, and comparing it need no effect
beyond the operation the caller already declared; using a stale word is a `net-bad-handle`
answer and not a trap.

### 3.2 Deterministic resource cleanup

1. **Explicit close.** `sock-close` releases the slot and answers `net-ok` on the first call
   and `net-bad-handle` on a second call for the same word. Closing a socket that still has
   unread bytes discards them; the surface offers no half-close and no linger knob, so the
   first `net-ok` from `sock-close` is the whole of the close.
2. **Deferred close.** A `(defer (sock-close h))` of issue #179 is the recommended pattern,
   and the defer rules of section 2.4 make the declaration carry `net`.
3. **Host order at exit.** The host closes every socket still live when `proc-exit` runs, in
   ascending handle order. The order is specified so a test can observe it, and it never
   replaces an explicit close: a handle the program closed itself is not closed twice.
4. **No hidden owner.** No primitive of this document allocates a handle on behalf of the
   program and returns nothing: each creating primitive either answers `net-ok` and writes a
   live word, or answers an error variant and writes `0` into the result cell, so a program
   can never leak a handle it does not hold.
5. **No host reclamation knob.** The surface offers no way to hand the handle table to the
   host, no `atexit`, no finalizer, and no timeout on an idle socket. The two points where a
   close happens, an explicit `sock-close` and the ascending order of point 3, are the whole
   set.

### 3.3 The address record

One 24 byte little-endian record names an endpoint on every backend. Every unused byte is
zero, so two equal endpoints have identical byte ranges.

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `family` | `net-af-inet` (`4`) for IPv4, `net-af-inet6` (`6`) for IPv6; any other word is `net-invalid-addr` |
| `4` | `port` | `0` to `65535`, written as a plain `i32`; a value outside that range is `net-invalid-addr`, and `0` means "let the host pick one" on a bind and is `net-invalid-addr` on a connect or a send |
| `8` | `addr-0` | IPv4: the four address bytes in network order followed by twelve zero bytes; IPv6: the sixteen address bytes in network order |

Rules that hold on every backend:

1. **No byte order leak.** The port word is an integer the program reads and writes as an
   `i32`; the shim does every byte swap, so no portable program ever applies
   `htons`, `ntohs`, `htonl`, or `ntohl`. The address bytes are the network order bytes of
   the address, which is the one order both hosts agree about.
2. **Trailing bytes are checked.** An IPv4 record whose twelve trailing address bytes are
   not all zero is `net-invalid-addr`, so two spellings of one endpoint never have two
   different byte ranges.
3. **No name resolution.** An address record holds an address. The surface offers no call
   that turns a host name into an address, and no shim consults a resolver, a hosts file, a
   search domain, or an `AI_*` flag, so no shim's answer depends on the host's naming
   configuration.
4. **No host dialect.** The program never sees a `sockaddr`, a `sockaddr_in6`, a scope id,
   or a family mismatch error; it sees the record of the table above, or `net-invalid-addr`.
5. **Buffer range first.** The record is a caller-owned 24 byte range of the linear memory,
   checked against the size of that memory before a byte is read or written. A range that
   leaves the memory is `net-oob`, never a trap.
6. **In/out cell on a bind.** `tcp-listen` and `udp-bind` treat the record as an in/out
   cell: after a successful call the shim writes the address the host actually bound over
   the record, so a program that asked for port `0` learns the assigned port from the same
   24 bytes. On any error the record is left unchanged.

## 4. Surface Primitives and Signatures

Every primitive below is a Core IR built-in of the `net` namespace, spelled bare or through
the call form, with the effect set of section 2.2. The return value is an `i32` portable
`net-err` code of section 5: `0` is `net-ok` and every other value is one variant of the
enum. A primitive that produces a value writes it as one or more little-endian `i32` words
at the caller's result cell, and every caller-supplied range is checked against the size of
the linear memory before a byte is read or written.

| Core IR | Parameters | Effect set | Return |
| --- | --- | --- | --- |
| `tcp-listen` | `addr-ptr i32`, `backlog i32`, `res-ptr i32` | `net` | `i32` |
| `tcp-accept` | `listener i32`, `res-ptr i32`, `addr-ptr i32` | `net` | `i32` |
| `tcp-connect` | `addr-ptr i32`, `res-ptr i32` | `net` | `i32` |
| `sock-read` | `sock i32`, `out-ptr i32`, `out-cap i32`, `res-ptr i32` | `net alloc` | `i32` |
| `sock-write` | `sock i32`, `data-ptr i32`, `data-len i32`, `res-ptr i32` | `net alloc` | `i32` |
| `udp-bind` | `addr-ptr i32`, `res-ptr i32` | `net` | `i32` |
| `udp-send` | `sock i32`, `addr-ptr i32`, `data-ptr i32`, `data-len i32`, `res-ptr i32` | `net alloc` | `i32` |
| `udp-recv` | `sock i32`, `out-ptr i32`, `out-cap i32`, `res-ptr i32`, `addr-ptr i32` | `net alloc` | `i32` |
| `sock-close` | `sock i32` | `net` | `i32` |
| `poll` | `entries-ptr i32`, `entry-count i32`, `timeout-ms i32`, `results-ptr i32`, `count-ptr i32` | `net alloc` | `i32` |

### 4.1 TCP

- `tcp-listen addr-ptr backlog res-ptr` creates a connection socket, binds it to the address
  record at `addr-ptr` (in/out, by section 3.3 point 6), starts listening with a backlog of
  `backlog` pending connections, writes the listener handle at `res-ptr`, and answers
  `net-ok`. A `backlog` below `1` is `net-invalid-arg`; a `backlog` above
  `DRG_NET_BACKLOG_MAX` (`128`) is clamped to it, so two backends never disagree about the
  host's own cap. A port already bound by another holder is `net-addr-in-use`; the shim
  never sets a reuse option that would hide it.
- `tcp-accept listener res-ptr addr-ptr` accepts one pending connection. When a connection
  is pending, the shim writes the new connection socket handle at `res-ptr`, writes the peer
  address record at `addr-ptr`, and answers `net-ok`. When no connection is pending the
  call answers `net-would-block` and writes `0` at `res-ptr`; `addr-ptr` may be `0`, which
  means the caller discards the peer record, and any other `addr-ptr` is a 24 byte range
  checked like every other range.
- `tcp-connect addr-ptr res-ptr` creates a connection socket and starts a connection to the
  address record. The call never blocks:
  - When the host reports the connection established at once, the shim writes the handle at
    `res-ptr` and answers `net-ok`.
  - When the host reports the connection still in progress, the shim keeps the handle live,
    writes it at `res-ptr`, and answers `net-would-block`. The caller then puts the handle
    in a `poll` call; the entry's word 2 of section 4.5 carries the outcome, `net-ok` when
    the connection is established and the failure variant otherwise.
  - When the host refuses at once, the answer is the failure variant of section 5 and the
    result cell holds `0`; the shim closes the socket it created, so a failed connect never
    leaves a handle for the program to leak.

### 4.2 UDP

- `udp-bind addr-ptr res-ptr` creates a datagram socket, binds it to the address record at
  `addr-ptr` (in/out, by section 3.3 point 6), writes the handle at `res-ptr`, and answers
  `net-ok`. A port already bound by another holder is `net-addr-in-use`.
- `udp-send sock addr-ptr data-ptr data-len res-ptr` sends the `data-len` bytes at `data-ptr`
  as one datagram to the address record at `addr-ptr`, writes the number of payload bytes
  the host accepted at `res-ptr`, and answers `net-ok`. A datagram is atomic: the count is
  either `data-len` or the call failed, and the shim never splits one datagram across two
  host calls. A `data-len` of `0` sends one empty datagram and answers `net-ok` with a count
  of `0`, which is the one case where `0` is a success count.
- `udp-recv sock out-ptr out-cap res-ptr addr-ptr` receives one datagram, copies at most
  `out-cap` bytes of it at `out-ptr`, writes the byte count at `res-ptr`, writes the sender
  address record at `addr-ptr` (`0` means discard), and answers `net-ok`. When nothing is
  pending the answer is `net-would-block` with a count of `0`. A datagram longer than
  `out-cap` is `net-msg-size`, the count is `0` written to the result cell, and the datagram
  is consumed and discarded, so a caller that retries with a larger buffer never sees a
  truncated datagram and never sees the same datagram twice.

### 4.3 Non-blocking and partial transfer semantics

Every primitive of this document is non-blocking with one exception, `poll` with a positive
timeout, which waits for readiness and never for data:

- **`sock-read sock out-ptr out-cap res-ptr`** moves at most `out-cap` bytes from the
  connection into `out-ptr`, writes the count at `res-ptr`, and answers `net-ok`. A count
  above `0` is a short read the caller continues from; a count of `0` with `net-ok` is an
  orderly peer close and is never an error; `net-would-block` with a count of `0` means no
  byte is available now and the caller may retry the identical call. An `out-cap` of `0` is
  `net-invalid-arg`, so a zero count with `net-ok` always means end of stream.
- **`sock-write sock data-ptr data-len res-ptr`** accepts at most `data-len` bytes of the
  connection, writes the count actually handed to the host at `res-ptr`, and answers
  `net-ok`. A short count is not an error: the caller learns how much was consumed and
  continues from there, and the specification never claims that one write is one message.
  `net-would-block` with a count of `0` means the caller should retry the same call later.
  A `data-len` of `0` answers `net-ok` with a count of `0` and touches no host state, which
  makes it the deterministic probe of the connect outcome of section 4.5 as well.
- **Interrupts are never surfaced.** The shim restarts a host call that was interrupted by a
  signal and answers with the result of the restarted call, so `net-interrupted` exists in
  the enum for the host mapping of section 5 and is never the answer of a primitive that
  finished its work.
- **No silent block.** No primitive of this document except `poll` waits for a host answer
  it has not already received, and the shim never loops on `net-would-block` internally.

### 4.4 `poll`: entries, results, and the deadline

`poll entries-ptr entry-count timeout-ms results-ptr count-ptr` reports, in a deterministic
order, which of the caller's handles are ready.

**Entries.** The `entry-count` records of 8 bytes at `entries-ptr` are:

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `handle` | a handle word of section 3.1 |
| `4` | `interest` | one bit set: `net-interest-read` (`1`), `net-interest-write` (`2`), or `1|2` for both; any other bit is `net-invalid-arg` |

**Results.** The `entry-count` records of 12 bytes at `results-ptr` are written only for the
entries that are ready, in ascending entry index order, and `count-ptr` receives one word
holding the number of records written:

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `handle` | the handle of the entry, echoed |
| `4` | `ready` | one or more bits: `net-ready-read` (`1`), `net-ready-write` (`2`), `net-ready-failed` (`4`); no bit outside those three is ever set |
| `8` | `code` | a `net-err` variant: `net-ok` for a ready socket, or the outcome of a pending operation on that socket, for example the `net-conn-refused` of a refused connect of section 4.1 |

**Ordering.** The deterministic tie-break is the caller's entry index, and nothing else:

- A result record at position `j` of the result array belongs to the smallest entry index
  that is not already reported and is ready, which means the results are in ascending entry
  index order and a program can pair each result with its entry by the handle it echoed and
  by the order.
- Host event arrival order, the host's own descriptor numbers, and the order the host's
  event mechanism returns are never observable: the shim collects the host answer for each
  entry and then emits the records in the order of the entry array.
- A handle that appears in two entries is reported in both, in ascending entry index order,
  with the identical readiness and code, because the readiness is a snapshot taken once per
  handle per call.
- An entry whose handle is a listener, a closed word, or an out of range word is reported as
  ready with `net-ready-failed` and the variant of section 3.1 in the `code` word, so an
  invalid handle is a value the caller reads and never a silent omission.

**Deadline.** `timeout-ms` is an explicit bound and the shim never waits past it:

| Value | Meaning |
| --- | --- |
| `0` (`net-poll-now`) | take one readiness snapshot and return at once, ready or not |
| `1` to `DRG_NET_POLL_MAX_MS` (`2147483`, about 35 minutes) | wait until at least one entry is ready or until a monotonic deadline that many milliseconds away has passed |
| `-1` (`net-poll-forever`) | wait until at least one entry is ready; a conforming embedding MAY impose its own upper bound and answer `net-timed-out` rather than wait forever |
| any other value, including a value below `-1` | `net-invalid-arg` with a count of `0` |

- The deadline is measured against a monotonic clock that never jumps backwards, so a host
  clock adjustment cannot turn a bounded wait into an unbounded one.
- `net-timed-out` is the answer when the deadline passes with no ready entry; the count is
  `0` and no result record is written. Timeout is a value and never an error the program
  has to distinguish from a signal.
- The answer is `net-ok` exactly when the count is at least `1`. A count of `0` with
  `net-ok` is never produced.
- `entry-count` below `1` is `net-invalid-arg`, and `entry-count` above
  `DRG_NET_MAX_HANDLES` times the number of entries one handle can appear in is not a
  syntax limit; the array simply has to fit the linear memory, or the call is `net-oob`.
- Readiness is a snapshot and is never consumed: two consecutive `poll` calls over the same
  entries over the same host state answer identically, and the shim never drains a socket.
- **Determinism note.** A poll with a positive timeout depends on host timing for *what* is
  ready, and never for *the order of the records it writes*. A conformance case therefore
  either polls a readiness the test has already established, or polls with `net-poll-now`,
  and it compares the record order, the bits, and the codes, never a wall clock reading.

### 4.5 The pending-operation outcome

One mechanism covers the outcome of an operation that ended asynchronously:

1. When `tcp-connect` answers `net-would-block`, the socket is in the connecting state and
   its outcome is not yet known.
2. The first `poll` entry that covers that socket takes the host's pending error once, maps
   it through the table of section 5, and stores the variant in the handle slot, so the
   `code` word of that record is the outcome.
3. Every later `poll` over the same handle reports the same `code` word from the slot, so
   the answer is idempotent and does not depend on how many times the caller polls.
4. A `sock-write` of `0` bytes answers `net-ok` on a connected socket, and on a socket whose
   connect failed answers the stored variant, so a program that has already polled has a
   second, deterministic way to read the outcome without a poll at all.

### 4.6 Constants and limits

| Name | Value | Meaning |
| --- | --- | --- |
| `net-af-inet` | `4` | the IPv4 family word of an address record |
| `net-af-inet6` | `6` | the IPv6 family word of an address record |
| `net-interest-read` | `1` | a `poll` entry asks for read readiness |
| `net-interest-write` | `2` | a `poll` entry asks for write readiness |
| `net-ready-read` | `1` | the socket can be read without blocking |
| `net-ready-write` | `2` | the socket can be written without blocking |
| `net-ready-failed` | `4` | the socket carries a failure; the `code` word says which |
| `net-poll-now` | `0` | a snapshot poll that never waits |
| `net-poll-forever` | `-1` | a poll that waits for readiness |
| `DRG_NET_MAX_HANDLES` | `32` | the socket handle table size of section 3.1 |
| `DRG_NET_BACKLOG_MAX` | `128` | the largest backlog `tcp-listen` accepts |
| `DRG_NET_ADDR_BYTES` | `24` | the size of an address record of section 3.3 |
| `DRG_NET_POLL_ENTRY_BYTES` | `8` | the size of one `poll` entry |
| `DRG_NET_POLL_RESULT_BYTES` | `12` | the size of one `poll` result record |
| `DRG_NET_POLL_MAX_MS` | `2147483` | the largest accepted `timeout-ms` |

The constants are named once so a program writes `net-interest-read` and never a bare
number, and so a backend and a program can never disagree about a size.

## 5. Portable `net-err` Enum and the Structured Result Contract

### 5.1 The enum

One portable enumeration is the whole error vocabulary of this document. Its values are the
`i32` codes a primitive returns, and they are stable: a value is never reused for a different
meaning, and a new variant is appended at the end. The names below are the constants a
program writes. The enum is separate from the `io-error` enum of [FS_IO.md](FS_IO.md)
section 5.1 on purpose, so a socket failure can never be mistaken for a file failure by a
program that handles both.

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `net-ok` | the operation completed; the result cell holds the value it produced |
| `1` | `net-would-block` | the call would block, or a connect is in progress; the caller retries the identical call, or polls the handle |
| `2` | `net-conn-refused` | the peer refused the connection |
| `3` | `net-conn-reset` | the peer reset the connection |
| `4` | `net-timed-out` | the `poll` deadline passed with no ready entry |
| `5` | `net-addr-in-use` | the address and port are held by another holder |
| `6` | `net-invalid-addr` | the address record is not an acceptable endpoint |
| `7` | `net-broken-pipe` | the peer has closed and the write cannot be delivered |
| `8` | `net-interrupted` | a host call was interrupted; a primitive restarts it and never returns this value |
| `9` | `net-permission-denied` | the host or the embedder refused the operation for a permission reason |
| `10` | `net-not-supported` | the host has no socket capability at all, as section 7 fixes for Wasm |
| `11` | `net-in-progress` | the host reports the operation already running; carried by the polling state of section 4.5 and never by a fresh call |
| `12` | `net-invalid-arg` | a malformed argument: a bad interest bit, a bad timeout, a zero capacity, a handle of the wrong kind inside a `poll` entry |
| `13` | `net-bad-handle` | the handle word names no live socket or listener, or the wrong kind of one |
| `14` | `net-toomany` | the handle table of section 3.1 holds no free slot |
| `15` | `net-oob` | a caller range left the linear memory of the module |
| `16` | `net-unreachable` | no host or network route to the address |
| `17` | `net-msg-size` | the datagram is longer than the caller's buffer or the host's datagram size |
| `18` | `net-io` | a host socket failure that names no more specific variant |

### 5.2 The structured result contract

Every primitive of section 4 answers one `i32` portable `net-err` code, so a caller always
reads the same word first and never inspects a host number:

- **Code on return.** The return value is a variant of section 5.1. `net-ok` is success and
  every other variant is a failure the caller can branch on without a second call.
- **Value in the result cell.** A primitive that produces a value writes it as little-endian
  `i32` words at its `res-ptr` argument: the handle word, the byte count, or the number of
  ready `poll` entries. The cell is a byte range of the caller's linear memory, checked
  against the size of that memory before a byte is written.
- **Zero on failure.** When a primitive fails and has a result cell, it writes `0` into that
  cell, so a caller that ignores the code still reads a safe value and never a stale handle
  or a stale count.
- **No raw host number.** No primitive returns a POSIX `errno`, a Winsock2 `WSAE*` value, a
  host socket number, or a descriptor. A program that printed the return value of a
  primitive would print a variant of section 5.1 and nothing else.
- **Byte counts are counts.** A count of `0` with `net-ok` is an orderly peer close on
  `sock-read`, an empty datagram on `udp-send`, and a no-op probe on `sock-write`. A short
  count is not an error. `net-would-block` is the only variant that asks for a retry of the
  identical call.
- **One code per call.** A primitive answers one variant and never a bit set of them, so a
  program that handles `net-would-block` and `net-ok` has handled every case a non-blocking
  stream socket can produce before a peer fails.

### 5.3 Deterministic mapping from the two hosts

The host mapping is total, and every table below is normative as a correspondence by name:
the shim maps the host value it reads through the named row and never, in portable code,
compares a raw platform number. A host value with no row is `net-io`, so an unknown host
failure can never become `net-ok` and can never escape as a number.

**POSIX `errno`**

| Variant | `errno` names |
| --- | --- |
| `net-would-block` | `EAGAIN`, `EWOULDBLOCK`, `EINPROGRESS` |
| `net-conn-refused` | `ECONNREFUSED` |
| `net-conn-reset` | `ECONNRESET`, `ECONNABORTED`, `ENOTCONN`, `ESHUTDOWN` |
| `net-timed-out` | `ETIMEDOUT` |
| `net-addr-in-use` | `EADDRINUSE` |
| `net-invalid-addr` | `EADDRNOTAVAIL`, `EAFNOSUPPORT`, `EPROTONOSUPPORT`, `ESOCKTNOSUPPORT`, `EINVAL` on an address argument |
| `net-broken-pipe` | `EPIPE` |
| `net-interrupted` | `EINTR` |
| `net-permission-denied` | `EACCES`, `EPERM` |
| `net-not-supported` | `ENOSYS`, `EOPNOTSUPP`, `EPFNOSUPPORT` |
| `net-in-progress` | `EALREADY` |
| `net-invalid-arg` | `EINVAL` on an argument that is not an address, `EBADF` on a range check the shim performs itself |
| `net-bad-handle` | `EBADF`, `ENOTSOCK` |
| `net-toomany` | `EMFILE`, `ENFILE` |
| `net-unreachable` | `ENETUNREACH`, `EHOSTUNREACH`, `ENETDOWN`, `EHOSTDOWN` |
| `net-msg-size` | `EMSGSIZE` |
| `net-io` | `EIO`, `ENOBUFS`, `ENOMEM`, `ENODEV`, and every host value the rows above do not name |

The shim reads the `errno` value of the call that failed and clears it before the next call,
so a stale value can never be attributed to a later failure.

**Winsock2 `WSAGetLastError`**

| Variant | `WSAE*` names |
| --- | --- |
| `net-would-block` | `WSAEWOULDBLOCK` |
| `net-conn-refused` | `WSAECONNREFUSED` |
| `net-conn-reset` | `WSAECONNRESET`, `WSAECONNABORTED`, `WSAENOTCONN`, `WSAESHUTDOWN` |
| `net-timed-out` | `WSAETIMEDOUT` |
| `net-addr-in-use` | `WSAEADDRINUSE` |
| `net-invalid-addr` | `WSAEADDRNOTAVAIL`, `WSAEAFNOSUPPORT`, `WSAEPROTONOSUPPORT`, `WSAESOCKTNOSUPPORT` |
| `net-broken-pipe` | `WSAESHUTDOWN` on a write, and a zero byte `send` on a socket the peer closed |
| `net-interrupted` | `WSAEINTR` |
| `net-permission-denied` | `WSAEACCES`, `WSAEISCONN` refused by a policy hook, `WSAEINVAL` on a blocked bind |
| `net-not-supported` | `WSAEOPNOTSUPP`, `WSASYSCALLFAILURE` from a Winsock library that implements no socket provider |
| `net-in-progress` | `WSAEINPROGRESS`, `WSAEALREADY` |
| `net-invalid-arg` | `WSAEINVAL` on an argument that is not an address |
| `net-bad-handle` | `WSAENOTSOCK`, `WSAEBADF` |
| `net-toomany` | `WSAEMFILE` |
| `net-unreachable` | `WSAENETUNREACH`, `WSAEHOSTUNREACH`, `WSAENETDOWN`, `WSAEHOSTDOWN` |
| `net-msg-size` | `WSAEMSGSIZE` |
| `net-io` | `WSAENOBUFS`, `WSAEIO`, `WSANOTINITIALISED` after a failed startup, and every host value the rows above do not name |

`WSANOTINITIALISED` is mapped rather than assumed away: the runtime shim performs its
Winsock startup once, and a startup that fails answers `net-not-supported` from every
primitive of section 4, so a program running on a host without Winsock sees one deterministic
variant and never a crash.

### 5.4 Parity rule

For the same host state and the same inputs, the two mappings above MUST produce the same
variant, and the Wasm answer MUST be `net-not-supported` where section 7 fixes it. A
conformance case therefore asserts on the variant and never on the host value, which is what
makes the two harnesses comparable byte for byte.

## 6. C99 Runtime Shim ABI (`include/drogen_rt.h`)

### 6.1 Signature table

Every primitive of section 4 is emitted as a call to one helper, and every helper carries the
`net` prefix of the runtime header:

| Core IR | WebAssembly import | Signature | C99 helper |
| --- | --- | --- | --- |
| `tcp-listen` | `env.net_tcp_listen` | `(i32 i32 i32) -> i32` | `drg_net_tcp_listen` |
| `tcp-accept` | `env.net_tcp_accept` | `(i32 i32 i32) -> i32` | `drg_net_tcp_accept` |
| `tcp-connect` | `env.net_tcp_connect` | `(i32 i32) -> i32` | `drg_net_tcp_connect` |
| `sock-read` | `env.net_sock_read` | `(i32 i32 i32 i32) -> i32` | `drg_net_sock_read` |
| `sock-write` | `env.net_sock_write` | `(i32 i32 i32 i32) -> i32` | `drg_net_sock_write` |
| `udp-bind` | `env.net_udp_bind` | `(i32 i32) -> i32` | `drg_net_udp_bind` |
| `udp-send` | `env.net_udp_send` | `(i32 i32 i32 i32 i32) -> i32` | `drg_net_udp_send` |
| `udp-recv` | `env.net_udp_recv` | `(i32 i32 i32 i32 i32) -> i32` | `drg_net_udp_recv` |
| `sock-close` | `env.net_sock_close` | `(i32) -> i32` | `drg_net_sock_close` |
| `poll` | `env.net_poll` | `(i32 i32 i32 i32 i32) -> i32` | `drg_net_poll` |

The ten names above are appended to the planned `net` namespace of [ABI.md](ABI.md) section
7.2 in the order of the table, and the Import section lists the referenced primitives in that
canonical order so the import indices stay deterministic. Each name is stable and is never
reused for a different signature, by the versioned ABI rules of that document section 7.3. A
module that references no `net` primitive writes no Import entry and no import index, so it
emits exactly the bytes it emits today.

Every C99 helper has the signature `int32_t drg_net_<name>(int32_t ...)`, is `static inline`,
and carries `DRG_MAYBE_UNUSED`, exactly like the #75 shims, so a unit that never reaches one
compiles clean under `-std=c99 -Wall -Wextra -Werror` and a link step of several generated
units has no duplicate symbol. The generated C names only the helpers the module references.

### 6.2 The feature gate

The socket surface is behind one compile time gate, `DRG_ENABLE_NET`, because a socket
implementation pulls in a platform header that a freestanding build does not have:

| Build | Behavior |
| --- | --- |
| `-DDRG_ENABLE_NET` on POSIX | the helpers reach the socket declarations of the standard C library and the POSIX `sys/socket.h`, `netinet/in.h`, and `poll.h` interfaces |
| `-DDRG_ENABLE_NET` on Win32 | the helpers reach Winsock2, and the header includes `winsock2.h` before any other Windows header it needs, so the winsock1 symbols never collide |
| `DRG_ENABLE_NET` not defined | no socket header is included, the helpers compile as one-line stubs that answer `net-not-supported`, and a program that calls a socket primitive still links and still answers a value |

The gate is a build property and never a source property: the same `.drg` source compiles
with the gate on and with the gate off, and the only difference is the value the primitive
answers. A program that declares `net` in its effect set but never calls a primitive is
unaffected by the gate either way.

### 6.3 POSIX side

1. **One handle table.** A fixed table of `DRG_NET_MAX_HANDLES` slots holds the host
   descriptor, the kind (listener, connection, datagram), and a generation counter, and a
   program word is a slot index plus the generation that was current when the word was
   issued, so a stale word is `net-bad-handle`. The word `0` is never issued.
2. **Non-blocking from creation.** Each descriptor is put into non-blocking mode with
   `fcntl(F_SETFL, O_NONBLOCK)` at creation, before any connect, accept, or receive, so no
   primitive ever blocks on a host call except the one `poll` wait of section 4.4.
3. **No `SIGPIPE`.** The write path passes `MSG_NOSIGNAL` where the platform defines it and
   else sets `SO_NOSIGPIPE` once on the descriptor at creation, so a write to a closed peer
   answers `net-broken-pipe` and never kills the process.
4. **Deterministic socket options.** `SO_REUSEADDR` and `SO_REUSEPORT` are never set, so a
   bound port answers `net-addr-in-use` and a test can observe it; an IPv6 listener sets
   `IPV6_V6ONLY` to `1`, so an IPv6 socket never silently accepts an IPv4 peer and the two
   backends answer the same family question the same way; the surface exposes no option
   knob at all.
5. **Polling.** `poll` is `poll(2)` with a timeout in milliseconds, walked against a
   monotonic clock so an `EINTR` restart re-enters with the remaining time rather than with
   the original timeout. The result is collected per entry and then re-emitted in the entry
   index order of section 4.4, so the host's own ordering is unobservable.
6. **Connect outcome.** The `SO_ERROR` value of a connecting socket is read once and stored
   in the slot as section 4.5 fixes, because a readiness event alone never tells a portable
   program whether the connect succeeded.
7. **Range checks first.** Every caller range is checked against `drg_mem_bytes()` before a
   byte is read or written, through the same range helper the #75 shims use, and a range that
   leaves the memory answers `net-oob` with no host call at all.

### 6.4 Win32 and Winsock2 side

1. **Startup.** The first helper that needs Winsock runs `WSAStartup(MAKEWORD(2, 2), &wsa)`
   once, guarded by a static flag, and a startup failure answers `net-not-supported` from
   every primitive. The helper registers no `WSACleanup` at exit, so the close points of
   section 3.2 stay exactly two.
2. **Handle types.** A host socket is a `SOCKET` and the slot stores it as a `uintptr_t`, so
   the `INVALID_SOCKET` value is a slot-local comparison and never a program visible number;
   a close is `closesocket`, never `close`.
3. **Non-blocking from creation.** Each socket is put into non-blocking mode with
   `ioctlsocket(s, FIONBIO, &one)` at creation, before any connect, accept, or receive.
4. **No `SIGPIPE` on the Windows host.** Winsock has no `SIGPIPE`, so a write to a closed
   peer answers `net-broken-pipe` through the `WSAECONNABORTED` and `WSAESHUTDOWN` rows of
   section 5.3, and the write path passes no signal option at all.
5. **Polling.** `poll` is `WSAPoll` with a timeout in milliseconds, walked against
   `GetTickCount64`, because `WSAPoll` cannot report a connect failure through its event
   bits; this is exactly why section 4.5 reads
   `getsockopt(s, SOL_SOCKET, SO_ERROR, ...)` into the `code` word of the result record. The
   result is re-emitted in the entry index order of section 4.4.
6. **Deterministic socket options.** The Winsock side sets the same options as point 4 of
   section 6.3: no reuse option, `IPV6_V6ONLY` set on an IPv6 socket, and no other knob.
7. **No wide characters.** An address record holds bytes and an integer port, so no path
   conversion, no locale, and no code page is ever consulted by a socket primitive.

### 6.5 No new trap

The socket family introduces no trap of its own. A failure of any kind is a variant of
section 5.1, and the trap table of [ABI.md](ABI.md) section 6.6 is unchanged. An out of range
handle word is `net-bad-handle` and never an index into a host table out of bounds; the slot
table is checked before it is read. No primitive of this document aborts, unwinds, or raises
a host signal, so a program that checks its return codes never dies on a socket.

## 7. WebAssembly Target Semantics

The WebAssembly backend has no socket host on the deterministic target, and a socket must
therefore fail closed rather than silently do nothing.

| Target | Behavior of a module that references a `net` primitive |
| --- | --- |
| Wasm MVP, no `net` host import registered | refused at build time with `DRG-E4001`, `unsupported-ir-node` of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.4, naming the primitive and the missing host namespace |
| Wasm MVP, `env.net_*` import registered by the embedding | the import is emitted exactly as section 6.1 names it, and an embedding that registers the namespace as a stub answers `net-not-supported` from every primitive |
| Wasm with a WASI Preview 1 or Preview 2 embedding | the primitives answer `net-not-supported`, because Preview 1 has no socket interface and the Preview 2 `wasi:sockets` interface requires a capability the embedding grants explicitly |
| Any Wasm target with no `net` primitive referenced | unchanged bytes: no Import entry, no memory export, no call |

1. **Default deny.** The default for a Wasm build is the refusal of the first row. A program
   that wants a socket on Wasm names a host that provides one, and the refusal is a compiler
   diagnostic and never a runtime surprise.
2. **One variant, not a trap.** A stub embedding answers `net-not-supported`, so a portable
   program that branches on the variant does the same thing on a Wasm host and on a C99 host
   built without `DRG_ENABLE_NET`, which is why `net-not-supported` exists in section 5.1.
3. **No ambient import.** The compiler MUST NOT synthesize a socket import the module did not
   reference, and MUST NOT lower a `net` primitive to an extern the program declared, so a
   `net` capability can never be satisfied by an unrelated `ffi` declaration.
4. **Deterministic failure order.** When a module holds several `net` primitives, the refusal
   names the first one in source order, so two runs over the same source produce the same
   diagnostic list.

## 8. Security and Determinism Guarantees

1. **Explicit capability denial.** A module that uses no `net` primitive contains no socket
   import, no socket helper call, and no reachable socket path, so a host can build and run
   it with the capability denied and observe no difference. This is the property net-8 of
   section 9 pins.
2. **No ambient authority.** A `net` tag on one function grants nothing to another: every
   frame of the call graph declares the tag it needs, and neither a module level default, a
   build flag, a sibling declaration, nor an `(unsafe ...)` block grants it. A host that
   denies the capability at runtime answers `net-permission-denied`, which is the value of
   the `net-err` enum and never a trap.
3. **No implicit blocking.** No primitive of this document but `poll` waits on the host, no
   primitive performs a blocking connect, accept, read, write, send, or receive, and no
   shim resolves a name. The `poll` wait is bounded by an explicit caller supplied timeout
   and a monotonic clock, so a program cannot be parked by the library.
4. **No ambient name resolution.** The surface has no primitive that turns a host name into
   an address, and none consults a resolver, a hosts file, or a search domain, so a socket
   program's behavior cannot depend on the naming configuration of the machine it runs on.
5. **Interrupt and signal safety.** A write to a closed peer answers `net-broken-pipe` and
   never raises `SIGPIPE`; a signal interrupted host call is restarted inside the shim and
   never surfaces as a spurious failure; no primitive raises a host signal of its own.
6. **Fuel and timeout interaction.** The fuel accounting of the runtime counts the calls a
   program makes, and a `poll` wait counts as one call with the elapsed wait reported by the
   answer and not by a step count. A host that bounds execution with its own wall clock time
   limit MAY terminate the process during a `poll` wait, and the surface offers no way to
   observe that: a program that needs a bound uses a finite `timeout-ms` of its own.
7. **Loopback-only testability.** Every conformance case of section 9 uses the loopback
   address of the `127.0.0.0/8` block or of `::1`, and a host that refuses to bind a
   non-loopback address still runs the whole suite. No case reaches the network, so the
   suite needs no network access, no external server, and no port that another job holds.
8. **Bounded resources.** The handle table of section 3.1 is fixed at
   `DRG_NET_MAX_HANDLES` entries and the backlog at `DRG_NET_BACKLOG_MAX`, so a program can
   hold no unbounded number of descriptors, and a close is the only way to release one.
9. **Total mapping.** Every host failure maps to a variant of section 5.1 and an unknown
   host value maps to `net-io`, so a socket failure is never a raw platform number and never
   a silent success.
10. **Zero byte change for everyone else.** A program that uses no primitive of this
    document emits the same module bytes, the same diagnostics, and the same query record
    as it does on `main` today.

## 9. Conformance and Acceptance Test Plan

The implementation that #185 lands is accepted only when each item below passes. No test and
no Lisp build is run for this document, because the change is documentation only; the plan
is the acceptance gate of that implementation.

| Id | Case | Shape |
| --- | --- | --- |
| NET-1 | loopback TCP echo round trip | bind a listener on `127.0.0.1` port `0`, read the assigned port from the in/out record, connect a second socket, accept, write a fixed byte pattern, read it back, and assert the exact bytes, the short count rule, the orderly close count of `0` with `net-ok`, and `sock-close` answering `net-ok` on the first call and `net-bad-handle` on the second |
| NET-2 | loopback UDP round trip | bind a datagram socket on `127.0.0.1` port `0`, `udp-send` one fixed datagram to that port, `udp-recv` it, assert the exact payload, the exact sender record, and that a datagram longer than the caller buffer answers `net-msg-size` with a count of `0` and is consumed once |
| NET-3 | deterministic readiness and timeout | put two sockets in one entry array, poll with `net-poll-now` and assert the result records come back in ascending entry index order with the expected bits; poll with a timeout of one millisecond on a socket the test has established as not ready and assert `net-timed-out` with a count of `0`; poll a closed word and assert `net-ready-failed` with `net-bad-handle` in the `code` word; assert a second poll of the same entries answers identically |
| NET-4 | negative `DRG-E3004` | a fixture that calls `tcp-listen` from an `! (pure)` function and one that calls `sock-read` from a function declaring only `! (net)` each fail with `DRG-E3004` and the `undeclared-effect` record, with the fixture expected file under `tests/conformance/fixtures/` in the style of the existing `neg-pure-io.expected` |
| NET-5 | C99 compile check | the generated unit of a socket example compiles clean under `-std=c99 -Wall -Wextra -Werror` on POSIX with `-DDRG_ENABLE_NET`, on POSIX without it, and on a Winsock2 host, and the gate-off build answers `net-not-supported` from every primitive at run time |
| NET-6 | Wasm capability-absent check | the same source built for the Wasm target fails with `DRG-E4001` naming the first `net` primitive in source order and the missing namespace, and the refusal is identical on two runs |
| NET-7 | handle lifecycle and error mapping parity | assert `net-bad-handle` for a closed socket, for the word `0`, for a negative word, for a listener passed to `sock-read`, for a socket passed to `tcp-accept`, and for a datagram socket passed to `sock-read`; assert `net-toomany` past `DRG_NET_MAX_HANDLES`; and assert on both hosts that a refused connect, a reset peer, a bound port taken twice, and a write to a closed peer each answer the same variant |
| NET-8 | zero byte change | every example of `examples/` is built for both targets before and after the implementation lands, and the two artifacts of each example are compared byte for byte, because a program that uses no `net` primitive MUST emit exactly what it emits on `main` |

Two determinism notes govern the whole table. First, a case prints the variants, the counts,
and the record words it observes and never a host descriptor number or a port the host chose,
so the two harnesses agree on every byte they compare. Second, every case binds and connects
only loopback endpoints of section 8 point 7, so the suite needs no network and no fixed
port.

## 10. Phased Implementation Plan

| Stage | Scope | Exit condition |
| --- | --- | --- |
| 1. Checker and effect tag | the `net` tag at rank 8 of section 2.1, the effect sets of section 2.2, the `DRG-E3004` rejection of section 2.3, and the canonical rendering of the tag last | a fixture that calls a `net` primitive without the tag is `DRG-E3004` with `net` last in `required_effects`, and existing diagnostics are unchanged byte for byte |
| 2. C99 runtime shims and lowering | the ten helpers of section 6.1, the handle table of section 3.1, the address record of section 3.3, the `net-err` mapping of section 5.3, the `DRG_ENABLE_NET` gate of section 6.2, and the lowering of the ten primitives | a generated socket unit compiles clean on POSIX and on Winsock2, with the gate on and off, and no example artifact changes |
| 3. Wasm refusal | the build time refusal of section 7 and the stub embedding that answers `net-not-supported` | NET-6 passes and a program that uses no `net` primitive emits unchanged bytes |
| 4. Conformance and CI matrix | the eight cases of section 9, the loopback harness pair in the style of the existing `run_fs_env_demo_wasm.mjs` and `run_fs_env_demo_c99.c` pair, and a CI job that runs the C99 compile matrix | every case of section 9 passes on the POSIX C99 host, the Winsock2 host, and the Wasm refusal target |

Each stage is additive and lands on its own: stage 1 changes no emitted bytes, stage 2 changes
no artifact of a program that uses no `net` primitive, and stage 4 adds tests and a CI job
only.

## 11. Non-Goals

1. **No TLS, no QUIC, no encrypted transport.** This document specifies plaintext TCP and
   UDP framing only. There is no handshake, no certificate, no cipher suite, and no
   cryptographic state of any kind, and the surface offers no way to wrap a socket.
2. **No async or await runtime.** There is no completion token, no future, no callback, and
   no event loop in #185. Readiness is one poll with an explicit deadline, and the general
   asynchronous surface stays with [CONCURRENCY.md](CONCURRENCY.md) and the follow-up work
   of #186.
3. **No name resolution and no resolver threads.** The surface has no primitive that turns a
   host name into an address, no background thread, no cache, and no timeout on a lookup. A
   program that needs a name resolves it outside the language through `ffi` (issue #76) and
   passes the resulting address record to a primitive of section 4, where a resolver thread
   is out of scope by construction: a host thread would make the answer of a call depend on
   scheduling, which is the property this document exists to remove.
4. **No host event mechanism.** `epoll`, `kqueue`, `IOCP`, `io_uring`, and `select` are not
   named, not imported, and not reachable from portable code. A backend that uses one
   internally must still answer in the entry index order of section 4.4.
5. **No raw or privileged sockets.** There is no `net-raw` flag, no `SO_BROADCAST`, no
   multicast join, no `SO_BINDTODEVICE`, and no socket option knob at all: the option set of
   section 6.3 point 4 is fixed by the specification and not by the program.
6. **No local or Unix domain sockets.** The address record of section 3.3 has the families
   `4` and `6` only, so an `AF_UNIX` path, a named pipe, and a socket pair are outside the
   surface and remain an `ffi` matter.
7. **No half close and no linger control.** `sock-close` closes a socket completely, and the
   surface has no `shutdown`, no send timeout, and no receive timeout.
8. **No file-descriptor unification.** A socket handle is not an `fs` handle of
   [FS_IO.md](FS_IO.md), and a program cannot pass one where the other is expected: the two
   handle tables, the two enums, and the two namespaces stay separate.
9. **No new diagnostic code.** Every rejection of this document is the existing `DRG-E3004`
   or the existing `DRG-E4001` for a target without the capability, so the registry of
   [DIAGNOSTICS.md](DIAGNOSTICS.md) keeps its shape.
10. **No change to a program that uses none of this**, as net-8 of section 9 pins.

## 12. Related Documents

- [CAPABILITIES.md](CAPABILITIES.md) for the effect lattice, the rank order, and the planned
  `unsafe` capability of section 8.
- [FS_IO.md](FS_IO.md) for the sibling streaming surface, the handle table model, and the
  structured result contract this document mirrors.
- [ABI.md](ABI.md) for the linear memory rules, the result cell layout, the trap table of
  section 6.6, and the planned capability namespaces of section 7.2.
- [BACKEND_WASM.md](BACKEND_WASM.md) for the Import section ordering and the host import
  table.
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the C99 runtime shim and the capability boundary
  hooks.
- [CONCURRENCY.md](CONCURRENCY.md) for the task and channel surface a socket composes with.
- [OWNERSHIP.md](OWNERSHIP.md) for the move and borrow rules a caller buffer stays under.
- [CORE_IR.md](CORE_IR.md) section 4.8 for the `defer` cleanup that closes a handle.
- [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 for the `DRG-E3004` record shape and section
  4.4 for the `DRG-E4001` record shape.
- [FFI.md](FFI.md) for the foreign boundary a program still uses for a name lookup or a
  socket option this surface does not offer.
- [CLEANROOM.md](CLEANROOM.md) for the cleanroom policy this document follows.

