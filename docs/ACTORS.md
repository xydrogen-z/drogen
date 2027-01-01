# Drogen Isolated-Arena Actors, Typed Channels, and Deterministic Scheduler Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Planned (#187), not yet implemented on `main`** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #187 (this document), #95 (`CONCURRENCY.md`, the model this document completes), #188 (`THREADS.md`, planned sibling), #180 (`OWNERSHIP.md`, planned sibling), #181 (`unsafe` capability and blocks), #179 (`defer` scope cleanup), #96 (fuel metering, implemented) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CAPABILITIES.md](CAPABILITIES.md), [CONCURRENCY.md](CONCURRENCY.md), [THREADS.md](THREADS.md), [OWNERSHIP.md](OWNERSHIP.md), [ABI.md](ABI.md), [CORE_IR.md](CORE_IR.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [SPEC.md](SPEC.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [BACKEND_WASM.md](BACKEND_WASM.md) |
| Implementation state | Planned. `main` ships no `conc` effect tag, no `chan-tx` or `chan-rx` type, no actor entry table, no actor handle table, no mailbox, no deterministic scheduler, and no scheduler trace. |

This document specifies the work of issue #187: the executable half of the actor model that
[CONCURRENCY.md](CONCURRENCY.md) describes. It fixes an isolated-arena actor with a private
arena, typed channel endpoints `chan-tx T` and `chan-rx T` over a bounded ring, the spawn,
supervise, and stop lifecycle, and a deterministic scheduler that is fuel bounded, has fixed
tie-breaks, and replays from a seed. It is the deterministic counterpart of the
capability gated OS threads of [THREADS.md](THREADS.md) and never replaces them.

Nothing here describes shipped behaviour. [CAPABILITIES.md](CAPABILITIES.md) stays the
normative record of the effect lattice and of the `fs` and `env` shims of `main`, and every
name, code, flag, and argument list below is normative only for the planned scope this
document defines. A form that is not spelled here is not part of the surface, and a program
that uses one is `DRG-E4001` until the tracking issues land.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
[CORE_IR.md](CORE_IR.md).

## 1. Purpose, Scope, and Non-Goals

[CONCURRENCY.md](CONCURRENCY.md) states what a concurrent Drogen program may mean: tasks with
private arenas, bounded channels, a `scope` that outlives no child, and a deterministic
scheduling mode. It states no table, no handle, no primitive, no fuel quantum, and no tie-break
rule, so no compiler and no runtime can be built from it alone. This document is the missing
half: the slots, the words, the scheduling points, and the order in which two ready actors are
chosen.

Two properties decide every rule below. First, **an actor holds no shared mutable byte**: its
arena is its own, a payload crosses a channel by move or by deep copy, and a program has no
instruction that could name another actor's storage. Second, **a schedule is a value**: the
ready set is an ordered list, the tie-break is a total order, fuel is an integer, and the same
program with the same seed and the same fuel therefore produces the same trace, the same
message interleaving, and the same trap on every machine and on both backends.

| Item | In scope for #187 |
| --- | --- |
| Capability | one new effect tag, `conc`, at rank 12 of the effect lattice, gated by the existing `DRG-E3004` diagnostic |
| Actors | an actor handle word, a private arena, one mailbox of typed channels, a fixed actor entry table, and the spawn, supervise, join, and stop lifecycle |
| Channels | the affine endpoint pair `chan-tx T` and `chan-rx T` over a bounded ring of capacity `cap >= 1`, with blocking, non-blocking, close, and drain behavior |
| Scheduler | a single-threaded cooperative round-robin scheduler with a fuel quantum, a total tie-break order, and a seedable replay mode |
| Determinism | one documented schedule rule, one trace shape, and byte-identical behaviour on the Wasm single-threaded host and on the C99 runtime |
| Static rules | sendability of a channel payload, endpoint affinity, arena confinement, and the escape refusal of section 5 |
| Errors | one portable `conc-err` enum, mapped deterministically from the two runtimes |
| Backends | C99 through `include/drogen_rt.h` with a single-threaded executor; Wasm through the same executor inside guest code, with no host thread and no shared linear memory |

The whole-file `fs` and `env` shims of issue #75, the streaming surface of
[FS_IO.md](FS_IO.md), the socket surface of [NET_IO.md](NET_IO.md), the clock and process
surface of [OS_RUNTIME.md](OS_RUNTIME.md), and the OS thread surface of [THREADS.md](THREADS.md)
are not redefined and not renumbered. A module that uses no actor primitive emits the same
bytes it emits on `main` today, which AC-8 of section 7 pins.

### 1.1 Non-Goals

Each of the following is out of scope for #187 by construction, and each one is fixed by a rule
later in this document rather than left to an implementation:

1. **No preemptive scheduling and no host thread.** The scheduler is cooperative and
   single-threaded. An actor yields at a scheduling point of section 4.2 and nowhere else, and
   no actor ever runs on a second host thread. Parallel actor execution is the explicit,
   separate, and later mode of section 1.3, and no rule of this document changes when it
   arrives.
2. **No shared mutable memory and no atomic cell.** No primitive of this document gives two
   actors a common mutable byte. A program that wants a shared counter uses a message, which is
   the property that keeps the zero-sharing invariant of [CONCURRENCY.md](CONCURRENCY.md)
   section 1.1 provable rather than tested.
3. **No unbounded mailbox and no unbounded channel.** Every channel has a static capacity fixed
   at creation. There is no `send` that grows a buffer, no drop-oldest policy, and no
   backpressure-free mode, so the memory an actor program can use is a static property.
4. **No detached actor, no anonymous task, and no unjoined scope.** An actor outlives its
   supervisor only as long as the supervisor's exit protocol of section 2.5 runs. There is no
   `detach`, no fire and forget spawn, and no actor that outlives the module instance.
5. **No select, no timeout by wall clock, and no priority.** There is no `select` over several
   channels, no timer, and no priority class. Blocking is bounded by fuel and never by a clock,
   because a clock reading would break the determinism invariant of section 4.
6. **No distributed actor, no remote address, and no serialization format.** A channel payload
   is an in-process value copy. There is no wire encoding, no actor name registry, no node, and
   no location transparency.
7. **No dynamic dispatch and no reflection over actors.** There is no way to compute an actor
   entry word, to inspect an actor's state, to enumerate a mailbox, or to resume a stopped
   actor.

### 1.2 The three concurrent surfaces and how they compose

Drogen has, or plans, three separate surfaces that can touch more than one point of control.
They are three independent rows of the effect lattice of [CAPABILITIES.md](CAPABILITIES.md)
section 1, and neither implies another.

| Surface | Document | Schedules on | Shared mutable state | Determinism |
| --- | --- | --- | --- | --- |
| Actor (`conc`) | this document | one cooperative deterministic scheduler | none, ever | strong: same seed and fuel give one trace on every machine |
| OS thread (`threads`) | [THREADS.md](THREADS.md) | the host scheduler | only through cells the shim owns, with an explicit ordering | none promised, and deliberately traded away |
| Linear ownership (`own`, `borrow`, `borrow-mut`) | [OWNERSHIP.md](OWNERSHIP.md) | not applicable: a static discipline | not applicable | a static property, checked before code generation |

The three compose by these rules, and this section is normative for the composition:

1. **A `conc` function is not thereby a `threads` function.** A function that spawns an actor
   and a function that spawns an OS thread declare two different tags, and the subset rule of
   [CAPABILITIES.md](CAPABILITIES.md) section 1 rejects a caller that declares only one of
   them.
2. **An actor body that declares no `threads` cannot be reached by a host thread.** A module
   that declares `conc` and no `threads` has exactly one point of control at a time, on every
   backend, with no exception. This is the reason the actor surface is the default concurrently
   shaped surface and the thread surface is opt in.
3. **A `threads` primitive inside an actor body is an explicit source decision.** A body that
   calls one declares `threads` itself, gains nothing from its supervisor, and from that point
   on loses the strong determinism of this document for the data it touches. The checker
   neither forbids the combination nor infers it.
4. **An owned value crosses a channel by the rules of [OWNERSHIP.md](OWNERSHIP.md).** A send
   that moves an `(own T)` invalidates the sender's binding at the point of the send, exactly
   as a move does, and a use of that binding afterwards is the ownership conflict of that
   document, not a new rule of this one.
5. **An `unsafe` block grants no actor rule.** A `(unsafe ...)` block of issue #181 never lets
   an endpoint escape its scope, never makes a non sendable payload sendable, and never lets a
   value name another actor's arena. It may only unlock the four unchecked operation kinds that
   document names.
6. **A `(defer expr)` runs before the scope's supervised exit.** A deferred expression of issue
   #179 inside a scope body runs at the same scope exit as it does today, and the supervised
   join of section 2.5 runs after it, so a deferred `chan-close-tx` still releases a blocked
   receiver before the scope joins it.
7. **Ownership of a handle word is affine, and an affine handle is not a shared value.** A
   `chan-tx T` and a `chan-rx T` are linear values that CANNOT be duplicated, so no two actors
   can hold the same endpoint. Sharing a mailbox is done by creating a second channel, never by
   copying a handle.

## 2. The Isolated-Arena Actor Model

An actor is the unit of concurrency of this document. It is one entry function, one private
arena, one mailbox of typed channel endpoints, and one handle word that names its slot in the
actor table. It runs on the single scheduler thread of section 4 and it never runs anywhere
else.

### 2.1 Actor identity, the handle word, and the actor table

Every actor is named by one opaque handle: a non-negative `i32` word that names a slot of a
fixed table the module instance owns. The table is host side state and is never addressed by
the program, so no host pointer, no stack address, and no host thread identity is ever visible
in portable code.

| Property | Rule |
| --- | --- |
| Table | `DRG_ACTOR_MAX_HANDLES` slots, `16`, with the handle range `1` to `16`. |
| Identity | A handle is an index plus a generation counter, so a word never names a different actor after a slot is reused. |
| First word | The first handle a table issues is `1`; the word `0` is never issued and always answers `ac-bad-handle`. |
| Invalid handle | `0`, every negative word, and every word past the end of the table is `ac-bad-handle`. |
| Reuse | A word whose slot was reused answers `ac-bad-handle`, never a fresh actor. |
| Capacity | A spawn when the table holds no free slot answers `ac-resource-limit` before the actor is created, so the answer never depends on the host. |
| Lifetime | Each table is per module instance. Two instances of the same module do not share an actor handle. |
| Plain value | Storing, passing, and comparing a handle word is a copy of an `i32` and needs no effect beyond the operation the caller already declared. |

| Slot state | `actor-stop` | `actor-join` | `chan-tx` send to it | `actor-spawn` |
| --- | --- | --- | --- | --- |
| live, running or ready | requests a stop at the next scheduling point and answers `ac-ok` | waits until the actor is terminal and writes its `i32` result word | delivers per section 3 | the slot is not free |
| live, blocked on a channel | as above, and the actor wakes with the `ac-stopped` outcome | as above | delivers per section 3 | the slot is not free |
| terminal, joined | `ac-ok`, with no further effect | writes the cached result word again, byte for byte | `ac-stopped` | the slot is not free until the supervisor releases it |
| terminal, released | `ac-bad-handle` | `ac-bad-handle` | `ac-bad-handle` | the slot is free |
| out of range, `0`, or negative | `ac-bad-handle` | `ac-bad-handle` | `ac-bad-handle` | not applicable |

- **Exactly one host thread per actor.** The scheduler of section 4 is single-threaded, so the
  count of actors a program can create is exactly the count of slots the table has, and no
  actor ever races another on a shared instruction.
- **An actor is not an object.** There is no method on an actor, no field, and no way to read
  its arena. The only operations that name an actor are the five of section 6.1 that take a
  handle word.
- **A handle does not outlive its supervisor.** [CONCURRENCY.md](CONCURRENCY.md) section 1.3
  makes a handle affine and scope bound; the escape rule of section 5.2.4 is the static half
  and the release rule of section 2.5 is the dynamic half.

### 2.2 The private arena

Every actor owns one arena for its whole lifetime. The arena is a byte range of the linear
memory of [ABI.md](ABI.md) section 3.1, and it is disjoint from the static data region, from
every other actor arena, and from the supervisor's own arena.

| Property | Rule |
| --- | --- |
| Ownership | Exactly one actor owns one arena, from the spawn of section 2.4 until its release. |
| Placement | Arenas are carved deterministically in spawn order, so the same program with the same spawn order produces the same offsets on every machine and on both backends. |
| Bounds | An access outside the owning arena is refused by the checker when the offset is static and answers `ac-arena-bounds` when it is dynamic, following the out of bounds rule of [ABI.md](ABI.md) section 3.4 with the arena range in place of the page range. |
| Zeroing | A fresh arena is zeroed before the actor runs, so an uninitialized slot can never be observed and no host memory can leak into an observable value. |
| Release | An arena is released at the actor's terminal transition, in reverse spawn order among the actors that terminate in the same step, and never before the arena of a child actor it supervised. |
| Region interaction | The `region-push` and `region-pop` stack of [CORE_IR.md](CORE_IR.md) section 3.5 is per actor and is reset with the arena. |
| Zero sharing | No instruction of this document reads or writes a byte outside the arena of the running actor, and no actor can name another actor's arena, because the only value that could carry such an address is refused by section 5.2.1. |

The linear memory of `main` is one page of 64 KiB with the region map of [ABI.md](ABI.md)
section 3.3. This document adds a planned actor arena band to that map; the exact split is
fixed by the implementation issue that introduces the scheduler, and MUST NOT move any address
already fixed by [ABI.md](ABI.md). A module that spawns no actor keeps exactly the map of
today, so a program that uses no primitive of this document is byte identical to `main`.

Two consequences are worth stating plainly:

1. **A pointer never crosses the boundary.** Because a channel payload is a value and not an
   address, and because every value that names a linear memory address is refused at the
   boundary, the arena of actor `k` is not reachable from actor `j` by any typed program. The
   isolation is a property of the type system and not a runtime check.
2. **Allocation inside an actor is deterministic.** An `alloc` inside an actor bump allocates
   from that actor's arena in instruction order, so the offset a test observes is a pure
   function of the program, not of a host allocator.

### 2.3 Message transfer: move and deep copy

A payload crosses a channel by exactly one rule, chosen by the payload type and never by the
caller. The rule is the one [CONCURRENCY.md](CONCURRENCY.md) section 3.2 states, spelled here
as a table an implementation can read off.

| Payload class | Transfer rule | Sender after the send |
| --- | --- | --- |
| Scalar (`i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `bool`, `unit`) and an aggregate over scalars | copied by value into the ring slot | keeps its own copy |
| Fat pointer and view (`str`, `bytes`, `slice<T>`) | the `(ptr: u32, len: u32)` descriptor of [ABI.md](ABI.md) section 5 is written into the slot and the pointed bytes are copied into the receiving actor's arena before the receive returns | keeps its own copy |
| `(own T)` whose `T` is sendable | moved: the bytes are written into the slot, every embedded fat pointer is relocated into the receiving arena at receive time, and the sender's binding is dead at the point of the send | the binding is dead and a use afterwards is a static error |
| A struct, array, enum, tuple, `opt`, or `res` whose every component is sendable | copied or moved by the rule of its components, and moved if any component is owned | as the component rules say |
| Anything the checker classifies as not sendable, and a channel endpoint `chan-tx T` or `chan-rx T` | refused at the boundary | not applicable |

The consequences that MUST hold:

1. **Zero aliasing.** After a send no two actors hold a reachable reference to the same mutable
   byte, and a received view never points into the sender arena.
2. **A moved payload is used once.** A send of an owned payload is a move: the source binding
   is dead, a second send of the same binding is refused, and reading it afterwards is refused.
   A refused or non-blocking send that did not enqueue the payload does not move it, which is
   the one exception the specification states explicitly.
3. **Copies are canonical.** Padding bytes of a copied payload are zero per [ABI.md](ABI.md)
   invariant 2, so the same message payload compares byte equal on both backends.
4. **Payload layout is shared.** Both backends emit the same channel payload layout, so a trace
   recorded on one backend is reproducible on the other, exactly as [CONCURRENCY.md](CONCURRENCY.md)
   section 6 point 4 requires.
5. **A payload is never partially delivered.** A send either enqueues the whole payload or
   enqueues nothing, and a receive either dequeues the whole payload or leaves the slot alone,
   so an interrupted send cannot leave a torn value in the ring.
6. **No allocation on the receive path.** The receiving arena is sized at spawn time to hold
   the maximum in flight bytes of the actor's mailbox, which is a static quantity read off the
   declared capacities, so a receive never fails for want of arena space.

### 2.4 The actor entry table and the entry word

`actor-spawn` does not name a function by pointer or by closure. It names an entry by its index
in a fixed table the module declares, in the style of the `(exports ...)` member of
[CORE_IR.md](CORE_IR.md) section 2 and the `(thread-entries ...)` member of
[THREADS.md](THREADS.md) section 4.2:

    (ir-module drogen-example/pingpong
      (version "0.1")
      (actor-entries (worker pong))
      ...)

| Rule | Statement |
| --- | --- |
| Shape | `(actor-entries (Name ...))` is a module member, and its names are assigned indices `0` to `n - 1` in the order they are written. |
| Members | Every name MUST be a `def-fn` of the same module. A name that is an `import`, an `extern`, or a name the module does not define is `DRG-E3003`. |
| Signature | Every entry MUST have the exact type `(fn (i32 i32) (i32) E)`: the mailbox word, the argument word, and the result word a join returns. |
| Effects | The entry's effect set is checked exactly like any other function's. It MUST declare `conc` itself to touch a channel or spawn an actor, and it gains nothing from the spawning caller's declaration. |
| Index | The entry word passed to `actor-spawn` MUST be a literal `i32` inside the range of the table. A non-literal, a negative literal, and a literal at or past the end are `DRG-E3035`. |
| Absent member | A module with no `(actor-entries ...)` member has an empty table, and every `actor-spawn` in it is `DRG-E3035`. |
| Canonical order | The member is serialized in source order after the `exports` member, so the index of an entry is stable across runs and across backends. |
| No dynamic dispatch | Two spawns of the same entry are two independent actors with separate arenas and separate mailboxes. There is no way to compute an entry word. |

The mailbox word is the `i32` handle of the entry's own receive endpoint, which the runtime
writes into the fixed offset of the actor arena that the implementation issue pins, so an entry
can receive a message without a second channel being passed in the argument word. The
argument word is the single `arg` word the spawning call supplies, transferred by the rules
of section 2.3.

### 2.5 Spawn, supervise, and stop: the fixed lifecycle

An actor has exactly four states and exactly one transition out of each of them. The state
machine is the same on both backends and it is the whole lifecycle.

| State | Meaning | Leaves the state when |
| --- | --- | --- |
| created | the slot is allocated and the arena is carved and zeroed, and the entry has not run | the scheduler first selects it, which moves it to ready |
| ready | runnable, holding a fuel quantum of section 4.2 | it yields, blocks, or terminates |
| blocked | waiting for a channel event, a join, or its own fuel quantum | the event it waits for becomes true, or a stop is requested |
| terminal | returned, stopped, or trapped, with its result word cached | the supervisor joins it and releases the slot and the arena |

The lifecycle verbs are three, and they are the whole supervision surface:

| Verb | Normative rule |
| --- | --- |
| spawn | Creates one slot, carves one zeroed arena in spawn order, and puts the actor in `created`. Spawn returns as soon as the slot exists and never waits for the entry to run. A failed spawn consumes no slot, writes `0` into its result cell, and leaves nothing behind. |
| supervise | A `scope` body is the supervisor: it does not exit until every actor it spawned has reached `terminal`, by the fixed exit protocol below. There is no supervisor object a program can name, and no way to hand an actor to another scope. |
| stop | Requests a stop. A ready actor moves to terminal at its next scheduling point with the `ac-stopped` outcome; a blocked actor wakes with `ac-stopped`; an actor already terminal is unaffected and the answer is still `ac-ok`. A stop never interrupts an instruction in flight, so it cannot corrupt a partly computed value. |

The supervised exit protocol is the one [CONCURRENCY.md](CONCURRENCY.md) section 2.2 fixes,
spelled as steps with a fixed order:

| Step | Action |
| --- | --- |
| 1 | Run the scope body until its own end, a `return`, or a trap. |
| 2 | Record the body outcome as completed, stopped, or trapped. |
| 3 | If the body completed, let every still live actor finish and join it. |
| 4 | If the body trapped or was stopped, request every still live actor to stop and join it. |
| 5 | Wait until every actor has reached a terminal state. An actor that does not observe the stop at its next scheduling point is still joined and never abandoned, because the scheduler keeps running it until it reaches a scheduling point. |
| 6 | Release every arena and every slot in reverse spawn order. |
| 7 | Propagate the outcome: the scope result for a completed body, or the structured trap of [CONCURRENCY.md](CONCURRENCY.md) section 2.3. |

Three notes bind the protocol:

1. **Deterministic drain before release.** A channel that still holds queued payloads at step 4
   is drained in queue order before its endpoints are closed, so a payload a program managed to
   send is never silently lost and the drain order is a function of the enqueue order.
2. **A trap is a value.** A trap inside an actor is a structured failure carrying the trapping
   code and the actor handle, it never unwinds through an unrelated frame, and the first trap
   in a scope decides the scope outcome.
3. **No zombie actor.** Because step 5 waits for every actor, a program that terminates has no
   running, ready, or half-finished actor, and no shutdown race exists in the programming model.

### 2.6 The mailbox

An actor's mailbox is the set of its receive endpoints. It is created with the actor and does
not outlive it.

| Property | Rule |
| --- | --- |
| Shape | The mailbox word of section 2.4 names one `chan-rx` endpoint that the runtime creates with the actor and closes at its terminal transition. |
| Additional endpoints | A further endpoint reaches an actor through an argument payload or through a channel, and is then owned by the actor by the affinity rule of section 3.6. |
| Ordering | Messages in one mailbox are delivered first in, first out across every send endpoint, by section 3.5. |
| Length | `chan-len` on a receive endpoint answers the exact number of buffered payloads, so an actor can make a deterministic queue length decision without a race. |
| No inspection | There is no primitive that lists, peeks, or reorders a mailbox, and no primitive that reads a payload without dequeuing it. |

## 3. Typed Channels, Bounded Rings, and Backpressure

A channel is the only way two actors exchange data. It is a bounded ring of one element type
with one static capacity, and it has two affine endpoint types that name the two halves.

### 3.1 Endpoint types and channel creation

| Rule | Statement |
| --- | --- |
| Types | `(chan-tx T)` is the send endpoint type and `(chan-rx T)` is the receive endpoint type for the same element type `T`. |
| Both or neither | Creating a channel produces one `chan-tx T` and one `chan-rx T` in the same call. There is no way to create a send endpoint without a receive endpoint or to clone either one. |
| Copyable | No. Both endpoint types are affine: a binding is consumed by a send, a receive, a close, or a move into a payload, and a second use is refused. |
| Sendable | No. A channel endpoint is not a sendable payload by section 2.3, so a program that wants an actor to send on a channel it did not create creates the endpoint inside that actor and sends a payload back over the endpoint it already holds. |
| Capacity | `cap` is a compile-time integer constant with `1 <= cap <= DRG_CHAN_MAX_CAP`. `cap = 0` is a rendezvous channel and is out of scope for v0.1: it is refused and never synthesized. |
| Type agreement | A `chan-tx T` MUST be paired with a `chan-rx T` of the same `T`. A pairing of different element types, and a capacity that disagrees with the declared type, is `DRG-E3032`. |
| Storage | The ring is a byte range of the creating scope's arena whose size is `cap` times the payload stride, so the byte range is computable at compile time and its offsets are deterministic. |
| Handle words | The runtime keeps one channel table of `DRG_CHAN_MAX_HANDLES` slots, `32`, with the same identity, reuse, and capacity rules that section 2.1 fixes for the actor table. |

### 3.2 The bounded ring

The buffer of a channel is a ring of `cap` slots and two monotone counters. The counters are
integers and never wrap in a program that is bounded by fuel, so the specification keeps them as
unbounded counts and the implementation may size them as it likes.

| Word | Meaning |
| --- | --- |
| `head` | the index of the oldest buffered payload, which is the next payload a receive will copy out |
| `count` | the number of buffered payloads, satisfying `0 <= count <= cap` |
| slot | one payload stride of bytes, which is either filled or empty, and never partly filled |

| Ring state | `chan-send` (blocking) | `chan-try-send` | `chan-recv` (blocking) | `chan-try-recv` |
| --- | --- | --- | --- | --- |
| `count < cap` and a receiver waits | enqueues and hands the payload to the waiting receiver in the same step | enqueues, and the receiver stays queued | delivers if buffered, else blocks | delivers if buffered, else `ac-empty` |
| `count < cap` and no receiver waits | enqueues and answers `ac-ok` without blocking | enqueues and answers `ac-ok` | blocks | `ac-empty` |
| `count = cap` | blocks until a receive frees a slot, then enqueues | answers `ac-full` and leaves the ring untouched | delivers the oldest payload and frees one slot | delivers the oldest payload |
| send endpoint closed, `count > 0` | not applicable | not applicable | drains the remaining payloads, then `ac-closed` | drains, then `ac-closed` |
| send endpoint closed, `count = 0` | not applicable | not applicable | answers `ac-closed` immediately | answers `ac-closed` immediately |
| receive endpoint closed | answers `ac-closed` | answers `ac-closed` | answers `ac-closed` | answers `ac-closed` |

- **A handoff to a waiting receiver is immediate and direct.** When a receiver is already
  blocked and the ring is empty, the payload is copied into the receiving arena and the receiver
  becomes ready in that same scheduler step, so the receive never observes an intermediate
  "arrived but not visible" state. The observable ordering is therefore independent of whether
  the implementation copies through the ring slot or straight into the receiver.
- **A try that fails moves nothing.** A `chan-try-send` that answers `ac-full` and a
  `chan-try-recv` that answers `ac-empty` leave every binding live and every slot unchanged,
  which is the one exception to the move-on-send rule of section 2.3.
- **No overflow, no growth, and no eviction.** A full ring never discards the oldest payload,
  never grows, and never overwrites a slot.
- **The ring is zeroed on close.** After the last release of a channel, every slot byte is
  zero, so a payload from a finished scope can never be observed from a later one.

### 3.3 Backpressure

Backpressure is the whole purpose of a bounded ring, and these rules are what it means.

1. **A blocking send on a full channel blocks the sender.** It becomes a blocked actor in the
   state of section 4.1, it holds no lock and no shared state, and it is woken when a receive
   frees a slot.
2. **A blocking receive on an empty channel blocks the receiver.** It is woken by a send or by
   the close of the send endpoint.
3. **Blocking is a scheduling event and never a busyloop.** A blocked actor consumes no fuel
   while it waits, and the scheduler selects an enabled actor or reports the quiescent state of
   section 4.6. There is no spin, no related yield loop, and no timeout poll of a host.
4. **Fuel bounds a wait.** The total fuel budget of a run is the only bound on how long a
   blocked actor may wait: a run that reaches the budget while any actor is enabled answers
   `ac-fuel-exhausted` as the deterministic structured failure of
   [CONCURRENCY.md](CONCURRENCY.md) section 4.1, never a hang.
5. **A full channel is the backpressure signal.** A program that wants to observe pressure uses
   `chan-try-send` and reads the outcome word, or `chan-len` on the receive endpoint and reads
   the queue length. Both readings are exact and neither races, because only one actor runs at
   a time.

### 3.4 Closed channels

| Event | Normative effect |
| --- | --- |
| Close the send endpoint | No further send is accepted. A queued payload is still delivered, so the receive side drains the ring and then answers `ac-closed`. |
| Close the receive endpoint | Every send on the paired endpoint answers `ac-closed`. A payload already in the ring is abandoned and the ring is zeroed when the channel is released. |
| Both endpoints closed | The slot is released at once, and any handle word that named the channel answers `ac-bad-handle` from then on. |
| Close is idempotent by consumption | An endpoint is affine, so it is closed at most once by a program. The runtime still answers `ac-closed` rather than trapping if a second close is observed through the table. |
| Close while a peer blocks | The peer wakes in the same scheduler step with the `ac-closed` outcome, so no actor stays blocked on a channel that can never deliver. |
| Scope exit | The supervised exit of section 2.5 closes every endpoint the scope owns, in reverse creation order, after draining, so a leaked endpoint cannot outlive its scope. |

### 3.5 Deterministic ordering guarantees

These are the ordering properties a program may rely on, and the list is exhaustive.

1. **Per channel, first in first out.** Payloads leave a channel in the order they entered it.
   A ring that is full and then drained returns the payloads in enqueue order, on both backends.
2. **Per endpoint, program order.** Two sends from one actor on one endpoint enter the ring in
   the order the program executed them, because one actor runs one instruction at a time.
3. **Direct handoff preserves order.** A payload handed straight to a waiting receiver keeps its
   place: no payload can overtake one that was enqueued earlier on the same channel.
4. **One mailbox, one order.** An actor's mailbox of section 2.6 is one channel, so a mailbox
   has one total delivery order even when several peers hold send endpoints to it.
5. **Waking order is the ready order.** When one step would wake several blocked actors, they
   become ready in ascending actor handle order, which is the tie-break rule of section 4.3.
6. **No other ordering is promised.** Nothing in this document orders messages across two
   different channels, orders the side effects of two different actors, or promises that a
   stopped actor observed every message that was queued for it. A program that needs any of
   those builds it out of a channel and an acknowledgement payload.

### 3.6 Endpoint affinity and escape

An endpoint is affine and scope bound. These four rules are checked statically and are the
subject of the diagnostics of section 5.2.

| Id | Rule | Code |
| --- | --- | --- |
| C1 | A `chan-tx T` or `chan-rx T` binding MUST be used exactly once: one send, one receive, one close, or one move. A second use is refused. | `DRG-E3032` |
| C2 | An endpoint MUST NOT escape the scope that created it: it MUST NOT be returned, stored in a global, captured by a closure the scope does not own, or placed in a channel payload. | `DRG-E3033` |
| C3 | A scope that creates a channel MUST close or drain both of its endpoints before it exits, so an endpoint never dies with a payload it could have delivered. | `DRG-E3033` |
| C4 | A send MUST use the `chan-tx T` of the matching `T`, and a receive MUST write into a destination of exactly `T`, with the result cell wide enough for the payload stride. | `DRG-E3032` |

## 4. The Deterministic Scheduler

The scheduler is the reference semantics of a concurrent Drogen program. It runs on exactly one
thread, it runs exactly one actor at a time, and given the same program, the same inputs, the
same seed, and the same fuel it produces the same schedule on every machine and on both
backends. This section is the whole rule set.

### 4.1 Scheduler state

| Component | Rule |
| --- | --- |
| Ready set | An ordered list of actor handles, in the order the scheduler of section 4.3 chose to admit them. The list is a value and never a host priority queue. |
| Running actor | Exactly one actor handle, or none between steps. |
| Fuel | One non-negative integer for the whole run, plus the remaining quantum of the running actor. Fuel is the deterministic budget of [CONCURRENCY.md](CONCURRENCY.md) section 4.1 and is metered by the fuel pass of issue #96, which `main` already implements as `(fuel-tick)` and `--max-fuel`. |
| Seed | One integer fixed at run start, used only by the rotation rule of section 4.4. |
| Step counter | One monotone integer incremented at every scheduling point, so a trace line carries a step number and a trace is comparable line by line. |
| Wait table | For each blocked actor, the single event it waits for: a slot in a named channel, the close of a named channel, the terminal state of a named actor, or its own fuel quantum. |
| Trace | An ordered list of step records, produced only when a trace is requested, shaped by section 4.7. |

### 4.2 Scheduling points and the fuel quantum

A scheduling point is a program point at which the running actor may leave the processor.
There are exactly five, and no other instruction is a scheduling point.

| Scheduling point | What happens at it |
| --- | --- |
| `actor-yield` | the actor stays ready and is placed at the back of the ready list |
| a blocking `chan-send`, `chan-recv`, `actor-join`, or `actor-stop` | the actor leaves the ready list and enters the wait table of section 4.1, unless the operation completes without blocking, in which case it consumes one quantum step and continues |
| the end of an actor entry | the actor becomes terminal with its result word cached |
| a trap | the actor becomes terminal with its structured trap recorded |
| quantum expiry | the actor has consumed its full quantum of fuel ticks and is placed at the back of the ready list without having executed a scheduling instruction of its own |

Rules for the quantum:

1. **The quantum is a fuel count.** The default quantum is `DRG_SCHED_QUANTUM`, `1024` ticks,
   and a program MAY fix another value with the `--actor-quantum` build option of section 6.3.
2. **The quantum is never read from a clock.** No rule of this document reads a host clock, a
   host timer, a host thread identity, or a host random source.
3. **A quantum expiry is not an error.** It is an ordinary preemption between instructions, and
   the actor resumes at its next ready turn with a fresh quantum.
4. **Fuel is the total budget.** A quantum decision next to the last tick is never made: the
   run answers `ac-fuel-exhausted` when the budget reaches `0` with an actor still enabled.
5. **Cooperative cancellation is a scheduling point.** A stop request of section 2.5 is
   observed at the next scheduling point, so a stop cannot interrupt an instruction and cannot
   leave a half written ring slot.

### 4.3 Fixed tie-breaks

When more than one actor is ready, the choice is a total order, and the order is a function of
the program alone.

| Id | Rule |
| --- | --- |
| T1 | The ready list is served in the order actors were admitted to it. With `seed = 0`, that is plain first in first out. |
| T2 | An actor that became ready at step `n` is admitted at the tail of the ready list, in ascending actor handle order among the actors of that step. |
| T3 | A block and a wake of two actors at one step is resolved by T2, so the lower handle is admitted first. |
| T4 | The supervisor of section 2.5 joins its children in ascending actor handle order, which is the spawn order of the scope. |
| T5 | Arena carving and arena release are ordered by actor handle, so the offset of each arena is a function of the spawn order. |
| T6 | The drain of section 2.5 step 4 empties a channel in queue order, and the channels of one scope are drained in reverse creation order. |
| T7 | A tie that T1 to T6 do not resolve cannot occur: every actor of a run has a distinct handle, so the order is total. |

### 4.4 Seedable replay mode

`seed` fixes the selection order when more than one actor is ready, and the rule is written out
here so that one implementation can reproduce another implementation's order exactly.

| Rule | Statement |
| --- | --- |
| S1 | `seed = 0` selects plain first in first out over the ready list. |
| S2 | A non-zero `seed` selects a rotation over the ready list that skips `(seed mod len)` positions from the head at the first step of the run and at every point the ready list changes length, counted over the state of the ready list after the admission of the step. |
| S3 | The rotation is an integer rule over the ready list and never a host random number generator, a hash of an address, or a shuffle seeded from the environment. |
| S4 | The same `seed`, the same `fuel`, and the same inputs produce the same schedule, the same message interleaving, and the same output transcript byte for byte. |
| S5 | A run that observes a schedule its own seed and fuel rule does not predict is `DRG-E4003`, the existing determinism verification failure, and never a silent difference. |
| S6 | Replay is a verification tool and not a semantic guarantee about any other mode. A future parallel mode of section 1.1 point 1 has its own explicitly selected and non deterministic rule and never changes S1 to S5. |

### 4.5 Starvation guarantee

Because the quantum is finite and the ready list is a queue, no enabled actor starves.

1. **Bounded admission wait.** An actor admitted to the ready list at step `n` runs before any
   actor already on the list has run more than `len(ready-list)` further turns, where the list
   length is the maximum over the interval, because every turn ends with the running actor at the
   tail.
2. **A blocked actor that becomes enabled is admitted by T2.** It is therefore the next actor of
   its step and no later than the end of one turn of the queue.
3. **A continuously ready actor cannot exclude an equal one.** Each of two continuously ready
   actors runs once per round, in the order the round admitted them.
4. **A supervisor cannot starve a child and a child cannot starve its supervisor.** The
   supervisor of section 2.5 has no privileged priority: it is an actor on the same ready list
   when its scope body runs, and it waits through the same scheduler when it joins.
5. **The guarantee is bounded by fuel, not by time.** A program that would need more than the
   budget answers `ac-fuel-exhausted` and that answer is itself deterministic.

### 4.6 Quiescence, deadlock, and fuel exhaustion

| Situation | Answer |
| --- | --- |
| No actor is ready and at least one actor waits on an event that a running actor could still produce | the scheduler continues when that event occurs, so this state is never observed between steps |
| No actor is ready and every live actor waits on a peer that cannot produce the event, such as two receivers on channels whose send endpoints are closed, or an `actor-join` cycle | `ac-deadlock`, a deterministic structured failure, reported with the ascending handle list of the actors that are waiting. A per channel cycle that leaves the run deadlocked is always reported deterministically because the ready set is empty and the wait table is a total function |
| No actor is ready and every actor is terminal | the run completes and answers `ac-ok` with the supervisor's result |
| Fuel reaches `0` while an actor is enabled | `ac-fuel-exhausted` |
| A host call fails inside an actor | an ordinary `conc-err` value of section 6.2 that the actor branches on, never a host abort |
### 4.7 Parity across the Wasm single-threaded host and the C99 runtime

One rule set, two executors, byte-identical behaviour.

| Concern | Wasm target | C99 target |
| --- | --- | --- |
| Executor | one explicit state machine inside guest code, one actor per region of the single 64 KiB memory page, no host import for scheduling, no Wasm thread and no shared memory | one explicit state machine in the runtime header, one actor per C struct with its own arena range, compiled with `-std=c99 -Wall -Wextra -Werror` |
| Context switch | an explicit branch on a saved continuation index, never a host call, a host fibre, `setjmp`, or `longjmp` | the same explicit branch, with the same continuation index values, never a host fibre, `setjmp`, or `longjmp` |
| Ring layout | the payload ring of section 3.2 in the page | the same ring at the same relative offsets |
| Handles and errors | the enum values of section 6.2, as little-endian `i32` words | the same values, in the same words |
| Trace | one record per scheduler step, in one line shape | the same record, byte for byte |
| Differences allowed | none in an observable value, a trace record, or an emitted status code | none in an observable value, a trace record, or an emitted status code |

The trace record of one scheduler step is one line of text with these fields, in this order:

| Field | Content |
| --- | --- |
| step | the step counter of section 4.1 |
| event | one of `spawn`, `run`, `yield`, `block`, `wake`, `send`, `recv`, `close`, `stop`, `term`, `trap`, `quiet` |
| actor | the handle word of the actor the record is about |
| fuel | the remaining total fuel after the step |
| value | the result or payload word of the step when the event carries one, and `-` otherwise |

Two rules bind the trace. First, it carries no host address, no host thread identity, no host
lock identity, and no wall clock reading, so the two backends agree on every byte they compare.
Second, it is produced only when a trace is requested, so a program that asks for no trace pays
nothing for it and emits nothing extra.

## 5. Capabilities, Effects, and Planned Diagnostics

### 5.1 The `conc` tag and its rank

`conc` is one new effect tag. It is appended to the table of [CAPABILITIES.md](CAPABILITIES.md)
section 1 at rank 12, continuing the canonical order: `pure` is rank 0, `alloc` rank 1, `io`
rank 2, `ffi` rank 3, `fs` rank 4, `env` rank 5, `panic` rank 6, the planned `unsafe` of issue
#181 is rank 7, `net` of [NET_IO.md](NET_IO.md) is rank 8, `clock` and `proc` of
[OS_RUNTIME.md](OS_RUNTIME.md) are ranks 9 and 10, and the planned `threads` of
[THREADS.md](THREADS.md) is rank 11. No existing row moves, so the canonical text of a type
that names no new tag is byte identical to today.

| Rule | Statement |
| --- | --- |
| Distinct | `conc` is a flat independent row of the lattice and never a hierarchy: a `(conc)` function is not thereby a `(threads)` function and a `(threads)` function is not thereby a `(conc)` function. |
| Exclusive `pure` | `pure` stays exclusive: a set that contains `conc` never contains `pure`. |
| Subset rule | A function that calls a `conc` function MUST declare `conc` itself, and a violation is `DRG-E3004` with `conc` last in `required_effects`. |
| Canonical rendering | The tag renders last among the tags of a set, so the rendering of every existing set is unchanged. |
| `pure` is still raceless | A function whose declared set is exactly `{pure}` remains provably race free and single threaded, because it cannot reach a channel, a handle, or a scheduling point. |

### 5.2 Operation gating and the static rules

| Operation | Effect set required | Granted to a `pure` function |
| --- | --- | --- |
| `chan-new` | `conc alloc` | never |
| `chan-send`, `chan-try-send` | `conc alloc` when the payload carries a view, `conc` otherwise | never |
| `chan-recv`, `chan-try-recv`, `chan-len` | `conc alloc` | never |
| `chan-close-tx`, `chan-close-rx` | `conc` | never |
| `actor-spawn` | `conc alloc` | never |
| `actor-stop`, `actor-yield` | `conc` | never |
| `actor-self` | `conc alloc`, because it writes the handle word into a caller cell | never |
| `actor-join` | `conc alloc`, because the result word is written to a caller cell | never |
| `sched-fuel` | `conc alloc` | never |
| creating a `scope` with no actor primitive inside it | none | allowed, and it yields no observable effect |

Six further static rules complete the set. The first three were stated in sections 2 and 3 and
are collected here with their codes so the checker has one table to implement.

| Id | Rule | Code |
| --- | --- | --- |
| A1 | A channel payload MUST have a sendable type of section 2.3. A payload type with no transfer rule, and a use of a value after a move, are refused. | `DRG-E3031` |
| A2 | An endpoint is used exactly once, and its element type and capacity MUST agree with the declaration of the channel. | `DRG-E3032` |
| A3 | An endpoint, an actor handle, and a scope bound value MUST NOT escape the scope that owns them, and both endpoints of a channel MUST be closed or drained before that scope exits. | `DRG-E3033` |
| A4 | A stop MUST NOT be issued from the stopped actor's own body, and a join MUST NOT name the calling actor, which are the two self reference forms the wait table cannot answer. | `DRG-E3034` |
| A5 | The `actor-spawn` entry word MUST be a literal `i32` inside the module's actor entry table of section 2.4. | `DRG-E3035` |
| A6 | A schedule sensitive read MUST NOT appear inside an actor body: no wall clock, no host thread identity, no address of a value, and no iteration over a container whose order the language does not define. | `DRG-E3036` |

### 5.3 Planned diagnostics

Six codes are proposed for the rules of this section. They are **planned and are not yet
registered in [DIAGNOSTICS.md](DIAGNOSTICS.md)**. The `DRG-E3xxx` band of that document holds
`DRG-E3001` to `DRG-E3006` today, `DRG-E3007` to `DRG-E3009` are claimed by
[CONCURRENCY.md](CONCURRENCY.md), `DRG-E3010` is claimed by [PATTERNS.md](PATTERNS.md), and
`DRG-E3020` to `DRG-E3024` are claimed by [THREADS.md](THREADS.md), so this document reserves
the next free block. Each code MUST be registered as a row of that section before an
implementation reports it. Until they are registered, an implementation of a rule of this
section reports the existing `DRG-E3003` type mismatch record with the same prose, and the
diagnostic stream keeps the structure it has.

| Code | Name | Condition | Rule |
| --- | --- | --- | --- |
| `DRG-E3031` | `non-sendable-payload` | a channel payload type has no transfer rule, or a moved payload is used again | A1, section 2.3 |
| `DRG-E3032` | `endpoint-misuse` | an affine endpoint binding is used twice, or an endpoint element type or capacity disagrees with its channel declaration | A2, C1, C4 |
| `DRG-E3033` | `endpoint-escape` | an endpoint, an actor handle, or a scope bound value escapes its owning scope, or a scope exits with an open undrained endpoint | A3, C2, C3 |
| `DRG-E3034` | `self-reference` | an actor stops or joins itself, so a wait table entry would name the actor it waits for | A4 |
| `DRG-E3035` | `bad-actor-entry` | the entry word of `actor-spawn` is not a literal index inside the module's actor entry table | A5, section 2.4 |
| `DRG-E3036` | `nondeterministic-source` | an actor body reads a wall clock, a host thread identity, an address, or an unordered container iteration order | A6, section 4.2 point 2 |

Three notes bind those codes:

1. **Deterministic order.** The checker reports the first offending site in the order:
   declaration order, then source position, then operand position, so two runs over one source
   produce one list.
2. **No `DRG-E4001` for these.** An actor using module is well formed once the feature lands, so
   a violation of this section is a static rejection and never an unsupported node.
3. **The record carries the operand.** Each record names the offending operand, the class the
   checker gave it, and the value of the offending literal, by the shape
   [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 fixes for the effect record.

| Reused code | Situation |
| --- | --- |
| `DRG-E3001` | an unbound actor handle, endpoint binding, or scope label |
| `DRG-E3003` | a malformed actor entry table member, or an implementation that reports one of the six codes above before those codes are registered |
| `DRG-E3004` | a concurrency operation in a function whose declared effect set lacks `conc`, or lacks `alloc` for a primitive whose effect set names both |
| `DRG-E4001` | a backend refusal of a planned actor node that the backend does not implement |
| `DRG-E4002` | an access outside an actor arena, or an exhausted actor arena |
| `DRG-E4003` | the run observed a schedule its own seed and fuel rule does not predict |

### 5.4 Interaction with the sibling surfaces

The composition rules were stated in section 1.2 and are restated here as the checker sees them,
so one table answers the question for the two remaining sibling documents.

| Sibling | Rule |
| --- | --- |
| `unsafe` (#181) | A `(unsafe ...)` block grants no rule of this document. It unlocks its own operation kinds and never makes a non sendable payload sendable, never lets an endpoint escape, and never lets a value name another actor's arena. |
| `own`, `borrow`, `borrow-mut` (#180) | A send of an owned payload moves it, so a use after the send is the ownership conflict of that document. A borrow is never sendable, and a value the checker classifies as class neither never crosses a channel boundary. |
| `threads` (#188) | A tag is not inferred. An actor body that calls a thread primitive declares `threads` itself, and from then on the strong determinism of section 4 no longer covers the data it touches. A module with no `threads` declaration has one point of control at every instant. |
| `defer` (#179) | A deferred expression inside a scope body runs before the supervised join of section 2.5, so a deferred close of a send endpoint releases a blocked receiver before the scope drains and joins. |
| fuel metering (#96, implemented) | The scheduler consumes the `(fuel-tick)` budget the fuel pass already inserts, so `--max-fuel` bounds an actor run with no new flag and no new pass. |

## 6. Surface Primitives, Signatures, and Limits

Every primitive below is a Core IR built-in of the actor surface, with the effect set of section
5.2. The return value is an `i32` `conc-err` code of section 6.2: `0` is `ac-ok` and every
other value is one variant of that enum. A primitive that produces a value writes it as
little-endian `i32` words at the caller's result cell, and every caller supplied range is
checked against the arena of the running actor before a byte is read or written.

### 6.1 The primitive table

| Core IR | Parameters | Effect set | Return |
| --- | --- | --- | --- |
| `chan-new` | `cap i32`, `tx-ptr i32`, `rx-ptr i32` | `conc alloc` | `i32` |
| `chan-send` | `tx i32`, `payload-ptr i32` | `conc alloc` | `i32` |
| `chan-try-send` | `tx i32`, `payload-ptr i32`, `outcome-ptr i32` | `conc alloc` | `i32` |
| `chan-recv` | `rx i32`, `out-ptr i32` | `conc alloc` | `i32` |
| `chan-try-recv` | `rx i32`, `out-ptr i32`, `outcome-ptr i32` | `conc alloc` | `i32` |
| `chan-close-tx` | `tx i32` | `conc` | `i32` |
| `chan-close-rx` | `rx i32` | `conc` | `i32` |
| `chan-len` | `rx i32`, `res-ptr i32` | `conc alloc` | `i32` |
| `actor-spawn` | `entry i32`, `cap i32`, `arg-ptr i32`, `res-ptr i32` | `conc alloc` | `i32` |
| `actor-stop` | `actor i32` | `conc` | `i32` |
| `actor-join` | `actor i32`, `res-ptr i32` | `conc alloc` | `i32` |
| `actor-self` | `res-ptr i32` | `conc alloc` | `i32` |
| `actor-yield` | none | `conc` | `i32` |
| `sched-fuel` | `res-ptr i32` | `conc alloc` | `i32` |

The fourteen rows above are the whole surface. A form that is not in the table is not a
primitive of this document, so there is no `chan-select`, no `chan-peek`, no `chan-grow`, no
`actor-detach`, no `actor-sleep`, no `actor-priority`, and no `actor-name`. Every result cell is
written before the call returns `ac-ok`, and `0` is written on failure.

### 6.2 The `conc-err` enum and the outcome word

| Value | Name | Meaning |
| --- | --- | --- |
| `0` | `ac-ok` | the operation completed |
| `1` | `ac-full` | a non blocking send found the ring full and moved nothing |
| `2` | `ac-empty` | a non blocking receive found the ring empty and dequeued nothing |
| `3` | `ac-closed` | the endpoint, or its peer, is closed |
| `4` | `ac-stopped` | the actor was stopped |
| `5` | `ac-bad-handle` | the handle word is `0`, negative, out of range, or names a released slot |
| `6` | `ac-resource-limit` | the actor table or the channel table holds no free slot |
| `7` | `ac-invalid-arg` | a capacity outside `1` to `DRG_CHAN_MAX_CAP`, a payload stride that exceeds the ring, or a null result cell |
| `8` | `ac-arena-bounds` | an access outside the running actor's arena |
| `9` | `ac-deadlock` | no actor is ready and every live actor waits on an event that cannot occur |
| `10` | `ac-fuel-exhausted` | the fuel budget reached zero with an actor still enabled |

The outcome word is separate from the status. A blocking send that completed has status `ac-ok`
and no outcome word; a `chan-try-send` writes `1` into its outcome cell when the payload was
enqueued and `0` when it was not, and answers `ac-ok` in both cases. The status distinguishes a
refused operation from a completed one, and the outcome word distinguishes the two completed
arms, so a program never mistakes a full channel for a closed one.

### 6.3 Constants, options, and limits

| Constant | Value | Meaning |
| --- | --- | --- |
| `DRG_ACTOR_MAX_HANDLES` | `16` | the slot count of the actor table of section 2.1 |
| `DRG_CHAN_MAX_HANDLES` | `32` | the slot count of the channel table of section 3.1 |
| `DRG_CHAN_MAX_CAP` | `64` | the largest capacity a `chan-new` call accepts |
| `DRG_SCHED_QUANTUM` | `1024` | the default fuel quantum of section 4.2 |
| `DRG_ACTOR_MAX_PAYLOAD` | `256` | the largest payload stride a channel accepts, in bytes |

| Option | Meaning |
| --- | --- |
| `--actor-quantum <n>` | overrides `DRG_SCHED_QUANTUM` for one build, and the value is recorded in the artifact so two builds are comparable |
| `--actor-seed <n>` | the seed of section 4.4, default `0` |
| `--actor-trace <path>` | writes the trace of section 4.7 to a file, and a build with no trace option produces no trace |
| `--max-fuel <n>` | the existing fuel budget of issue #96, which bounds an actor run with no new flag |

## 7. Conformance and Verification Plan

The implementation that #187 lands is accepted only when each item below passes. No test and no
build is run for this document, because the change is documentation only; the plan is the
acceptance gate of that implementation.

| Id | Case | Shape |
| --- | --- | --- |
| AC-1 | spawn, send, and receive | one actor is spawned, receives one payload on its mailbox, returns a word, and `actor-join` reports exactly that word; a second join reports the same word byte for byte; a spawn past `DRG_ACTOR_MAX_HANDLES` answers `ac-resource-limit` and writes `0` into its result cell; a `chan-try-recv` on a fresh channel answers `ac-empty` and dequeues nothing |
| AC-2 | bounded backpressure | a channel of capacity `cap` accepts exactly `cap` sends with no receiver, the `cap + 1` call blocks, a `chan-try-send` at that point answers `ac-full` and leaves the ring untouched, a receive then admits the waiting sender, and the join order of the two actors is the order the trace records, on both backends |
| AC-3 | arena isolation | a fixture that returns a view of an actor arena payload into the parent's arena is refused by the checker with `DRG-E3031`, a fixture that passes a linear memory address as a channel payload is refused with the same code, and a run in which two actors each allocate the same offset inside their own arena observes no interference, because the two arenas are disjoint byte ranges |
| AC-4 | replay determinism | one program of four actors, three channels, and one stop request is run ten times with the same seed and the same fuel and produces the same trace and the same output transcript on every run; the same program with `seed = 0` produces the first in first out order of T1; one line of the trace is then perturbed by hand and the harness reports `DRG-E4003` |
| AC-5 | Wasm and C99 parity | the same source built for the Wasm target and for the C99 target produce byte-identical trace files and byte-identical standard output for every case of AC-1 to AC-4, and the Wasm build registers no host import for scheduling and emits no thread instruction and no shared memory |
| AC-6 | lifecycle and supervision | a scope body that traps stops every live actor, drains each channel in queue order, releases the arenas in reverse spawn order, and propagates the structured trap of [CONCURRENCY.md](CONCURRENCY.md) section 2.3; a stop of an actor already terminal answers `ac-ok`; `actor-self` inside an entry answers that actor's own handle; a join of the calling actor is refused by the checker with `DRG-E3034` |
| AC-7 | deadlock and fuel exhaustion | two actors that each block on a channel whose other endpoint is closed produce `ac-deadlock` with the ascending handle list of the waiting actors, on both backends; a program bounded by `--max-fuel 64` that would otherwise run forever produces `ac-fuel-exhausted` and never hangs, and the same budget produces the same answer on every run |
| AC-8 | zero impact parity | every example of `examples/` is built for both targets before and after the implementation lands and the two artifacts of each example are compared byte for byte, because a program that uses no primitive of this document MUST emit exactly what it emits on `main`; a fixture that calls `chan-send` from an `! (pure)` function fails with `DRG-E3004` and the `undeclared-effect` record, in the style of the existing `neg-pure-io.expected` fixture |

Three determinism notes govern the whole table. First, a case prints the values it asserts, the
status codes it observes, and the counts its own program computes, and never a host address, a
host thread identity, or a wall clock reading, so the two harnesses agree on every byte they
compare. Second, every case is self-contained: a case that needs two actors spawns both, bounds
every loop with a count, and depends on no host state the suite does not own. Third, a case that
could hang is bounded by an outer harness timeout, and the timeout is a failure of that case and
never a success of an `ac-ok`.

## 8. Phased Implementation Plan

| Stage | Scope | Exit condition |
| --- | --- | --- |
| 1. Tag, entry table, and diagnostics | the `conc` tag at rank 12 of section 5.1, the effect sets of section 5.2, the `DRG-E3004` rejection, the `(actor-entries ...)` member of section 2.4, and the six codes of section 5.3 registered in [DIAGNOSTICS.md](DIAGNOSTICS.md) | a fixture that calls an actor primitive without its tag is `DRG-E3004` with `conc` last in `required_effects`, the entry table serializes deterministically, and existing diagnostics are unchanged byte for byte |
| 2. Channels and the ring | the eight `chan-*` primitives of section 6.1, the ring of section 3.2, the close and drain rules of section 3.4, and the channel table | AC-1, AC-2, and the channel half of AC-3 pass on both backends, and a fixture with a duplicate endpoint use is `DRG-E3032` |
| 3. Actors and arenas | the actor table, the private arena, the mailbox, the lifecycle of section 2.5, and the six `actor-*` primitives | AC-3 and AC-6 pass, the arena offset of each actor is stable across runs, and the checker refuses an endpoint escape with `DRG-E3033` |
| 4. The scheduler | the ready list, the quantum, the five scheduling points, the tie-breaks T1 to T7, the seed rule S1 to S6, and the trace of section 4.7 | AC-4 passes, and the two backends produce byte-identical traces for every case of AC-1 to AC-4 |
| 5. Parity, deadlock, and conformance | the Wasm single-threaded executor, the C99 executor, the quiescence and deadlock answers of section 4.6, a CI job that runs the C99 matrix and the Wasm target, and the eight cases of section 7 | AC-5, AC-7, and AC-8 pass, and every case of section 7 passes on the C99 host, the Wasm target, and the deadlock harness |

Each stage is additive and lands on its own: stage 1 changes no emitted bytes, stages 2 to 4
change no artifact of a program that uses none of this, and stage 5 adds tests and a CI job
only. A stage that cannot meet its exit condition without weakening a rule of section 3 or
section 4 is a specification change and not an implementation detail.

## 9. Cleanroom, Provenance, and Related Documents

### 9.1 Cleanroom and provenance

1. **Original work.** Every table, code, name, and rule of this document was written for Drogen
   from [CONCURRENCY.md](CONCURRENCY.md) and from the general description of bounded queue
   scheduling: a ring buffer with a head and a count, a ready queue served in order, and a
   budget counted in steps. No source file, header, table, or test of another project, another
   language, or another runtime was copied, transcribed, or paraphrased.
2. **Mechanisms, not text.** The idea of an actor with a mailbox, of a bounded channel, and of a
   round-robin scheduler predates this repository and is described in public literature. This
   document restates none of that text: the handle tables, the `conc-err` enum, the tie-break
   rules, the trace shape, and the acceptance gate are Drogen's own vocabulary and were written
   from scratch.
3. **No value table from another standard.** No constant of section 6.3 is taken from a
   platform header or from another language's runtime constant; each value is a Drogen limit
   fixed by the rules of this document alone.
4. **Sibling documents are the only internal source.** The shape of the handle table, the
   result cell, the entry table, the parity rule, the fail-closed refusal, and the acceptance
   gate were carried over from [THREADS.md](THREADS.md), [FS_IO.md](FS_IO.md),
   [NET_IO.md](NET_IO.md), and [OS_RUNTIME.md](OS_RUNTIME.md) of this repository, which are
   themselves cleanroom documents of the same project.
5. **No dependency is added.** This document specifies no third party runtime, no library, no
   scheduler of another project, and no host interface beyond the C standard library. The
   executor is an explicit state machine in the emitted unit, on both backends.
6. **License.** The specification text is contributed under `AGPL-3.0-or-later`, matching the
   repository.

### 9.2 Related documents

- [CONCURRENCY.md](CONCURRENCY.md) for the actor model, the channel rules, the deterministic
  scheduling mode, and the diagnostic codes this document extends.
- [THREADS.md](THREADS.md) for the capability gated OS thread surface this document cooperates
  with, for the sendable and shareable classes, and for the handle table model it mirrors.
- [OWNERSHIP.md](OWNERSHIP.md) for the move and borrow rules a channel payload follows and for
  the diagnostic style of section 5.3.
- [CAPABILITIES.md](CAPABILITIES.md) for the effect lattice, the rank order that puts `conc` at
  rank 12, and the export token table.
- [CORE_IR.md](CORE_IR.md) section 2 for the `(exports ...)` and `(globals ...)` members the
  actor entry table is modelled on, and section 3.5 for the region stack an actor resets.
- [ABI.md](ABI.md) for the linear memory rules, the region map of section 3.3, the out of bounds
  rule of section 3.4, and the fat pointer layout of section 5.
- [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.3 for the effect record shape and section 4.4 for
  the `DRG-E4001` record shape.
- [BACKEND_WASM.md](BACKEND_WASM.md) for the statement that the Wasm backend emits no thread
  instruction, and [BACKEND_NATIVE.md](BACKEND_NATIVE.md) for the C99 runtime shim.
- [SPEC.md](SPEC.md) section 3.3 for the effect tag rules of the surface language, and section
  8.1 for the fuel metering this document reuses.
- [CLEANROOM.md](CLEANROOM.md) for the cleanroom policy this document follows.
