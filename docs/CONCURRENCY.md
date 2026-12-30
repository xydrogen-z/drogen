# Drogen Deterministic Structured Concurrency and Actor Model Specification v0.1

| Field | Value |
| --- | --- |
| Status | Specification / Design Proposal (v0.1 draft) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #95 (Specify deterministic structured concurrency and actor model) |
| Depends on | `docs/CORE_IR.md`, `docs/ABI.md`, `docs/ARCHITECTURE.md`, `docs/ROADMAP.md` |

This document specifies the planned concurrency model of Drogen: structured tasks inside an
explicit `scope`, message passing over bounded typed channels, and a deterministic
scheduling mode used for tests and machine verification.

**Concurrency is planned and is not implemented today.** No `spawn`, `scope`, `chan`,
`send`, `recv`, `join`, `cancel`, or `conc` effect tag exists in the reader, the expander,
the lowering pass, the checker, or either backend. Every such surface construct is rejected
today with `DRG-E4001` (`unsupported-ir-node`) at stage `lower`. The `conc` effect tag
proposed in section 1.4 is not yet part of the five-tag lattice of `docs/CORE_IR.md`
section 5.1, and the diagnostic codes proposed in section 7.1 are not yet registered in
`docs/DIAGNOSTICS.md`. Nothing in this document MAY be read as a claim that any concurrency
primitive, scheduler, or channel is implemented. Each item below becomes real only when its
tracking issue lands with tests and updates the affected specification documents.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Design Invariants

Every concurrency construct, Core IR node, scheduler rule, and backend lowering MUST
preserve these invariants. A design change that violates one of them is rejected, not
negotiated.

### 1.1 Zero shared mutable memory between tasks

Two tasks MUST NOT be able to reach the same mutable byte of linear memory. Every value a
task can write is either a local of that task, a slot of its own arena, or a message it
owns exclusively after a channel transfer. There is no `atomic`, no compare-and-swap, no
memory-order annotation, and no data race in the language definition, because a well-typed
program has no construct that could express one.

- A task body MUST NOT reference a module level mutable global.
- A task body MUST NOT capture a mutable reference from the enclosing scope by alias; a
  captured value is copied into the child arena as described in section 3.3.
- A channel is a queue of moved values, not a shared cell. The sender loses access to a
  moved payload at the point of the send, and the receiver gains it at the point of the
  receive, so at most one task owns a given payload at any moment.

Any attempt to express sharing is a static error, not a runtime race (section 7.1).

### 1.2 Isolated linear-memory arenas per actor or task

Linear memory stays the single page of `docs/ABI.md` section 3.1. Isolation is achieved by
partitioning it, not by abandoning determinism. Every task owns a private arena carved from
the page, and the arena of task `k` is disjoint from the arena of task `j`, from the static
data region, and from every other task arena.

| Property | Rule |
| --- | --- |
| Arena ownership | Exactly one task owns one arena for the whole lifetime of the task. |
| Arena bounds | A task access outside its own arena is refused by the checker when the offset is static and traps with `DRG-E4002` when it is dynamic. |
| Arena placement | Task arenas are carved deterministically in spawn order, so the same program and the same spawn order produce the same offsets on every machine. |
| Arena release | A task arena is reclaimed when its `scope` exits, and never before every task it owns has joined or cancelled. |
| Region interaction | The `region-push` and `region-pop` stack of `docs/CORE_IR.md` section 3.5 is per task and never shared across a task boundary. |

The region map of `docs/ABI.md` section 3.3 reserves `0xC000` to `0xFFFF` for the call
arena. The concurrency work extends that map with a planned task arena band; the exact split
is fixed by the implementation issue that introduces task arenas, and MUST NOT move any
address already fixed by `docs/ABI.md`.

### 1.3 Explicit structured lifetime, no detached zombie tasks

A task is created only inside a `scope`, and the `scope` does not exit until every task it
spawned has either completed, cancelled, or trapped. There is no `detach`, no fire and
forget spawn, and no way to move a task handle outside the scope that owns it.

- `scope` is a terminator in the strict sense: control leaves it only after supervision of
  every child task has finished (section 2.2).
- A task handle, a channel endpoint, or a scope handle MUST NOT be returned from, stored
  beyond, or captured outside the scope that owns it. Escaping is the static error of
  section 7.1.
- Because every task is joined before its scope exits, a program that terminates has no
  running, scheduled, or half-finished task. There are no zombie tasks and no shutdown
  races.

### 1.4 Explicit effect and capability gating

Concurrency is an effect. A function that spawns, sends, receives, or blocks is not `pure`,
and the checker MUST refuse a concurrency construct in a function whose declared effect set
does not carry the required tag.

This document proposes one additional effect tag, `conc`, extending the lattice of
`docs/CORE_IR.md` section 5.1:

| Tag | Meaning in the Core IR | Status |
| --- | --- | --- |
| `pure` | No allocation, no I/O, no foreign call, no checked failure, no concurrency. | Implemented (v0.1) |
| `alloc` | Contains allocation or region operations, or calls a function that does. | Implemented (v0.1) |
| `io` | Reads or writes state outside the function through an `io` capability. | Implemented (v0.1) |
| `ffi` | Calls across a foreign boundary. | Implemented (v0.1) |
| `panic` | May abort through a checked failure. | Implemented (v0.1) |
| `conc` | Spawns a task, operates on a channel, or blocks on a join or a receive. | Proposed (#95), not implemented |

Rules proposed for the extended lattice:

- `conc` MUST be admitted in the same well-formedness rules as the existing tags: it is
  distinct, it is never combined with `pure`, and the canonical serialization appends it
  after `panic`, so the serialization of every existing five-tag set is byte-identical to
  today's.
- The subset rule of `docs/CORE_IR.md` section 5.3 applies unchanged: a function that calls
  a `conc` function MUST declare `conc` itself, and a violation is `DRG-E3004`.
- A function whose declared set is exactly `{pure}` is provably race-free and
  single-threaded, and remains so regardless of what concurrent code runs elsewhere in the
  program. This is the reason concurrency is a tag and not an implicit property of a call
  graph.

### 1.5 Deterministic output and deterministic execution

The determinism invariant of `AGENTS.md` and `docs/ARCHITECTURE.md` extends from compilation
to execution in the deterministic scheduling mode of section 4: the same program, the same
inputs, the same seed, and the same fuel MUST produce the same schedule, the same message
interleaving, and the same observable output on every machine and on every backend.

## 2. Task and Actor Lifecycle

An actor is a task with a mailbox, that is, a task that owns one or more bounded typed
channels. The lifecycle below applies to both a bare task and an actor.

### 2.1 `spawn` inside a structured `scope`

The proposed surface spelling is a sketch of intent, not an implemented form; the exact
grammar is fixed by the implementation issue, in the single-form canonical style of the
language.

```
(scope
  (let h (spawn (fn-task ...)))
  ...)
```

Normative rules for `spawn`:

1. `spawn` MUST appear inside the body of an enclosing `scope`. A `spawn` outside any
   `scope` is rejected.
2. `spawn` returns a task handle bound in the enclosing scope. The handle is affine: it is
   consumed by exactly one `join` or `cancel`.
3. The spawned child inherits the capability set of its parent, restricted to the set the
   child declaration names. A child MUST NOT be granted a capability the parent does not
   hold.
4. The child owns a fresh arena (section 1.2). Its arguments are copied into that arena
   before the child can run, so the parent and the child never alias an argument payload.

### 2.2 Supervised join and cancel on scope exit

`scope` is a structured supervisor with one fixed exit protocol, independent of which
backend runs it:

| Step | Action |
| --- | --- |
| 1 | Run the scope body in the parent task until it reaches its own end, a `return`, or a trap. |
| 2 | Record the body outcome as completed, cancelled, or trapped, and record the request. |
| 3 | If the body completed, request every still running child to complete and then join it. |
| 4 | If the body trapped or was cancelled, request every still running child to cancel and then join it. |
| 5 | Wait until every child has reached a terminal state. A child that does not observe a cancellation request in time is still joined, never abandoned. |
| 6 | Release every child arena, in reverse spawn order. |
| 7 | Propagate the outcome: the scope result for a completed body, or the structured trap of section 2.3. |

- Cancellation is cooperative at explicit blocking points: a `recv`, a `send` on a full
  channel, and a `join`. There is no asynchronous interruption at an arbitrary instruction,
  so cancellation cannot corrupt an in-flight computation.
- A child that has already reached a terminal state when the cancellation request arrives is
  unaffected; cancelling a completed task is a no-op, not an error.
- The join order is fixed: children are supervised in spawn order, so the supervisor's
  decision sequence is a pure function of the spawn sequence and the observable events.

### 2.3 Deterministic trap propagation

A trap inside a task is a structured value, never a process abort and never a silent drop.

- A child trap MUST be reported to the supervising scope as a structured failure carrying
  the trapping code and the task identity, and MUST NOT unwind through an unrelated parent
  frame.
- The two supported outcome shapes are the parent scope's structured failure and an
  explicit `res<T, Trap>` result type, where `Trap` is the structured trap value of
  `docs/DIAGNOSTICS.md` reduced to its code and fields. A signature chooses one shape; the
  choice is visible in the type, never inferred.
- The first trap in a scope decides the scope outcome. Every other child is cancelled and
  joined before the scope exits, so the program still ends with zero running tasks.
- Trap propagation is deterministic: with the same seed and fuel, the same trap is the first
  trap on every machine, because the schedule is identical (section 4).

## 3. Typed Channels and Message Passing

### 3.1 Bounded typed channels `(chan T cap)`

A channel is a bounded queue with one static element type `T` and one static capacity
`cap`.

| Rule | Statement |
| --- | --- |
| Type | `(chan T cap)` names a channel whose payloads have type `T`. |
| Capacity | `cap` is a compile-time integer constant with `cap >= 1`. `cap = 0` is a rendezvous channel and is out of scope for v0.1; it is rejected, not synthesized. |
| Bounds | `cap` is a static upper bound on the number of buffered payloads. A channel never grows past `cap`, so channel storage is a fixed byte range in the owning scope arena and its offsets are deterministic. |
| Endpoints | Creating a channel produces a send endpoint and a receive endpoint in the creating scope; both are affine handles that MUST be consumed and MUST NOT escape the scope. |
| Closure | Closing the send endpoint makes further receives return the closed status once the buffer is drained. |

Channel storage size and layout follow the deterministic layout rules of `docs/ABI.md`
section 4, so the byte range of a channel buffer is computable at compile time.

### 3.2 Copy, move, and ownership rules

A payload crosses a channel by exactly one of two rules, chosen by the payload type and
never by the caller:

| Payload class | Transfer rule |
| --- | --- |
| Scalar (`i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `bool`, `unit`, and their aggregates over scalars) | Copied by value into the channel buffer; the sender keeps its own copy. |
| Fat pointer and view (`str`, `bytes`, `slice<T>`) | Serialized into the channel storage as the `(ptr: u32, len: u32)` pair of `docs/ABI.md` section 5, with the pointed bytes copied into the receiving task arena, so the received view never points into the sender arena. |
| Owned aggregate containing a fat pointer or a view | Moved cleanly per `docs/ABI.md`: the payload bytes are copied, every embedded fat pointer is relocated to the receiving task arena, and the sender copy is invalidated at the point of the send. |

Consequences that MUST hold:

1. Zero aliasing. After a send, no task holds two reachable references to the same mutable
   byte, and no received view can reach the sender arena.
2. A moved payload can be neither sent again nor read again by the sender. Using a moved
   value is a static error at stage `checker`.
3. A payload that cannot be serialized by the rules above is not sendable; a `(chan T cap)`
   whose `T` has no transfer rule is rejected at `checker` with `DRG-E3003`.
4. The transferred bytes are canonical: padding bytes are zero per `docs/ABI.md` invariant
   2, so a message payload compares byte-equal on both backends.

### 3.3 Backpressure and timeout semantics

- A `send` on a channel whose buffer holds `cap` payloads blocks the sender until a receiver
  frees a slot, unless the sender explicitly requests the non-blocking form.
- A `recv` on an empty open channel blocks the receiver until a payload arrives or the send
  endpoint is closed.
- Timeouts are explicit values, never implicit timers: a blocking `send` or `recv` MAY carry
  a timeout in the explicit scheduling-fuel domain of section 4, so that "time" is a
  deterministic count of scheduler steps rather than a wall-clock reading. A wall-clock
  timeout would break the determinism invariant and is a non-goal (section 7.2).
- The result of a blocking operation is a structured value distinguishing four outcomes:
  `ok`, `full-timeout`, `empty-timeout`, and `closed`. The distinction is in the type, so a
  caller cannot mistake a timeout for a closed channel.
- A blocked task holds no shared state and no lock. Blocking is a scheduling event, so
  backpressure cannot deadlock the scheduler; a genuine deadlock (all tasks blocked with no
  enabled event) is reported deterministically as a structured failure.

## 4. Deterministic Scheduling Mode (For Testing and AI Verification)

The defining property of the model is that a concurrent program has one observable
behaviour, not a set of allowed behaviours. The deterministic mode is the reference
semantics against which every other mode is compared.

### 4.1 Single-threaded cooperative scheduler keyed by seed and fuel

- The deterministic scheduler runs on exactly one thread and exactly one task at a time.
  It is cooperative: a task yields only at a scheduling point, namely at `spawn`, at a
  blocking `send` or `recv`, at a `join`, and at the end of a task.
- The scheduler is keyed by an explicit `seed` and an explicit `fuel`, both values of the
  program rather than host state. Issue #96 owns the runtime that consumes them.
- `fuel` bounds the number of instruction steps a task may execute before it yields. When
  fuel is exhausted the task is placed back in the ready set and the scheduler picks the
  next one. Fuel is a deterministic budget, never a wall-clock interval.
- `seed` fixes the order in which enabled tasks are chosen when more than one is ready.
  `seed = 0` selects plain FIFO insertion order; a non-zero seed selects a fixed
  round-robin rotation derived from the seed by a documented integer rule, so that an
  implementation can reproduce another implementation's order exactly.
- Fuel is a total budget for a run. Reaching zero while tasks are still runnable is a
  deterministic structured failure, never an infinite loop and never a hang.

### 4.2 Determinism across machines and backends

Given the same program, the same inputs, the same seed, and the same fuel:

1. The schedule, meaning the complete sequence of task switches, MUST be identical.
2. The message interleaving across every channel MUST be identical.
3. The observable output, including which trap fired first, MUST be byte-identical.
4. The result MUST be identical on the WebAssembly backend and on the C99 backend.

Every source of nondeterminism that a host could contribute MUST be removed from the
observable behaviour of the deterministic mode: no wall clock, no host thread identity, no
address-dependent ordering, no hash iteration order, no uninitialized arena memory. The
compiler determinism invariant of `AGENTS.md` therefore covers the executed program in this
mode, not only the emitted bytes.

### 4.3 How the deterministic mode is used

- Tests assert an exact output transcript, not a set of permitted assertions, so a
  concurrency regression is a diff.
- A machine verifier, including an AI reviewer, can re-derive an execution by rerunning the
  program with the same seed and fuel, and the trace is a bounded, finite object.
- The deterministic mode is the first mode every backend implements (section 6). A parallel
  mode is admitted only after the deterministic mode agrees across backends.

## 5. Capability Boundaries

Concurrency operations are capability gated exactly as the boundary effects of
`docs/CORE_IR.md` section 5.4 are. A capability token never satisfies the subset rule by
itself: a function that spawns still MUST declare `conc`, so the permission is visible at
every level it passes through.

### 5.1 Operation gating table

| Operation | Effect required | Planned capability token | Granted to a `pure` function |
| --- | --- | --- | --- |
| `spawn` | `conc` | `conc:spawn` | Never |
| `send` | `conc` | `conc:send` | Never |
| `recv` | `conc` | `conc:recv` | Never |
| `join` or `cancel` | `conc` | `conc:spawn` (the handle owner already holds it) | Never |
| Blocking `send`, `recv`, or `join` (any operation that may yield to the scheduler) | `conc` | `conc:block` | Never |
| Creating a `scope` or a `(chan T cap)` with no operation inside it | none | none | Allowed, but it yields no observable effect |

- The token names `conc:spawn`, `conc:send`, `conc:recv`, and `conc:block` are proposed and
  are not yet part of the capability namespaces of `docs/ABI.md` section 7.2. Registering
  them there, with the versioned stability rules of section 7.3 of that document, is part
  of the implementation issue.
- A module MUST NOT claim a capability token that no declaration in the module uses, and a
  module that claims no token MUST NOT contain a `conc` declaration. The permission surface
  stays exact and enumerable from the generated output, as rule 4 of `docs/ABI.md` section
  7.3 requires.
- A `pure` function is syntactically incapable of reaching a channel, a task handle, or a
  scheduler operation, because every such operation is behind a token it cannot hold. A
  `pure` function is therefore provably race-free and single-threaded, and calling it from a
  concurrent context cannot change its meaning.
- A host callout from a task crosses the `ffi` or `io` boundary and MUST carry the matching
  token in addition to `conc`. A host callout is a scheduling point, so it is also subject to
  `conc:block`.

### 5.2 Capability inheritance

A child task inherits the parent capability set narrowed to the tokens the child declaration
names. A scope that holds `conc:spawn` MAY create a child that does not, and the child then
cannot spawn further tasks. This makes the maximum concurrency of a program a static,
readable property of its declarations.

## 6. Backend Mapping Strategy

Both backends start with the deterministic mode of section 4 and gain parallelism only
later, behind an explicit opt-in that never changes the deterministic mode's behaviour.

| Concern | WebAssembly target | Native C99 target |
| --- | --- | --- |
| Phase 1 executor | Single-threaded cooperative scheduler in guest code: one task per region of the single linear-memory page, context switch as an explicit state machine over explicit continuation state | Cooperative fiber or explicit state-machine executor in the runtime header, one task per C struct with its own arena range |
| Phase 1 determinism | Same seed and fuel produce the same schedule and trace; validated in Node against the C99 transcript | Same seed and fuel produce the same schedule and trace; compiled with `-std=c99 -Wall -Wextra -Werror` |
| Phase 1 blocking | A blocking operation returns control to the scheduler loop; no host trap and no spin | A blocking operation returns control to the scheduler loop; no busy wait and no signal |
| Phase 2 (optional) | Host or shared-memory workers behind the shared-memory proposal, each with an isolated arena; enabled only when explicitly requested | OS thread pool with one isolated arena per worker and no shared mutable state between arenas |
| Determinism obligation | Phase 2 MUST NOT alter the deterministic mode; the free-running mode is a separate, explicitly selected mode | Phase 2 MUST NOT alter the deterministic mode; the free-running mode is a separate, explicitly selected mode |

Additional constraints for both targets:

1. The deterministic mode MUST NOT depend on host threads, host signals, `setjmp`,
   `longjmp`, or a host compiler extension. A fibre that needs a platform detail is a
   non-portable implementation detail and is refused in favour of the explicit state machine.
2. A parallel mode is a later, optional mode with an isolated arena per worker. It never
   exists in v0.1 and never becomes the default.
3. Task arenas are allocated from the single page of `docs/ABI.md` section 3.1 in the
   deterministic spawn order, so task offsets observed by a test are stable across runs.
4. Both backends MUST emit the same channel payload layout, so a transcript recorded on one
   backend is reproducible on the other.

## 7. Diagnostic Codes and Non-Goals

### 7.1 Planned checker errors

The following codes are proposed by this document. They are NOT yet registered in
`docs/DIAGNOSTICS.md`, and no implementation emits them today; registering them is part of
the implementation issue. Existing codes that already cover a concurrency mistake are
reused.

| Proposed code | Planned name | Rule | Stage |
| --- | --- | --- | --- |
| `DRG-E3007` | `shared-mutable-state` | No implicit shared mutable state: a task body references a mutable global, captures a mutable reference by alias, or writes outside its own arena. | `checker` |
| `DRG-E3008` | `unjoined-scope-escape` | Unjoined scope escape: a task handle, channel endpoint, or scope handle escapes the scope that owns it, or a `spawn` appears outside any `scope`. | `checker` |
| `DRG-E3009` | `channel-type-mismatch` | Channel type mismatch: a send or receive payload type, or a channel capacity, disagrees with the declared `(chan T cap)` type. | `checker` |

| Reused code | Situation |
| --- | --- |
| `DRG-E3001` | An unbound task handle, channel endpoint, or scope label. |
| `DRG-E3003` | A payload type in a channel with no transfer rule, or a moved value used again. |
| `DRG-E3004` | A concurrency operation in a function whose declared effect set lacks `conc`, or an unused or ungranted concurrency capability token. |
| `DRG-E4001` | Any backend refusal of a planned concurrency node that the backend does not implement. |
| `DRG-E4002` | An access outside the task arena, or an exhausted task arena. |
| `DRG-E4003` | The deterministic mode observed a schedule that its own seed and fuel rule does not predict. |

Diagnostics are emitted in the fixed order of `docs/DIAGNOSTICS.md` section 1.2, sorted by
code, stage, and source location, so a concurrency error report is byte-identical across
runs.

### 7.2 Non-Goals

The following are explicitly out of scope for this specification and for any implementation
of it:

- Lock-free shared-memory CAS primitives: no `atomic` type, no compare and swap, no memory
  ordering annotations, and no shared mutable memory of any kind.
- Implicit async coloring everywhere: concurrency is an explicit effect and an explicit
  `scope`, never a colour the checker propagates through unrelated signatures.
- Detached tasks and fire-and-forget spawn: every task is joined before its scope exits.
- Preemptive scheduling: yielding happens only at the explicit scheduling points of section
  4.1.
- Wall-clock timeouts and host timers in the deterministic mode: time is fuel, not a clock.
- Distributed or remote actors: messages are in-process channel payloads only.
- A default parallel runtime: parallelism is a later, optional, explicitly selected mode.

### 7.3 Follow-up work

| Item | Scope | Tracking issue |
| --- | --- | --- |
| Deterministic scheduler runtime | Seed and fuel rules, FIFO and round-robin selection, deterministic trace output | #96 |
| Core IR concurrency nodes and checker rules | `scope`, `spawn`, `join`, `chan`, `send`, `recv`, the `conc` tag, and the codes of section 7.1 | Implementation issue to be opened |
| Backend task executors | Phase 1 cooperative executor on both backends, cross-backend transcript comparison | Implementation issue to be opened |

## Related Documents

- [CORE_IR.md](CORE_IR.md)
- [ABI.md](ABI.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [ROADMAP.md](ROADMAP.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)

