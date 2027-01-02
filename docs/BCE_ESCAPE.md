# Drogen Bounds-Check Elimination and Escape Analysis Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented (#190)** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Related issues | #190 (this document), #189 (SSA Core IR optimizer), #170 (stack-allocated aggregates), #169 (typed pointers), #172 (`POINTER_ARITH.md`, pointer arithmetic and slice sub-ranging), #171 (`ALLOCATORS.md`, pool and slab allocators), #180 (`OWNERSHIP.md`), #179 (`defer` scope cleanup), #72 (the deterministic Core IR optimizer) |
| Provenance | Cleanroom, original work. No third-party source, tables, or runtime code. |
| Depends on | [CORE_IR.md](CORE_IR.md), [ABI.md](ABI.md), [ALLOCATORS.md](ALLOCATORS.md), [POINTER_ARITH.md](POINTER_ARITH.md), [OWNERSHIP.md](OWNERSHIP.md), [CAPABILITIES.md](CAPABILITIES.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [ARCHITECTURE.md](ARCHITECTURE.md) |
| Implementation state | Implemented in `src/opt/bce-escape.lisp`, wired into `optimize-ir-pipeline` (`src/opt/passes.lisp`) and `--opt-report` (`src/cli.lisp`), with unit and differential tests in `tests/opt-analysis-tests.lisp`. `:O0` remains strict identity. BCE rewrites provably safe `array-get`/`array-set` (and `stack-array-get`/`stack-array-set` inside `alloc`-effect functions) to unchecked address arithmetic + `mem-load-*`/`mem-store-*`; `slice-get`/`slice-set`/`ptr-add` are analyzed and reported in the decision map while kept checked in Core IR because no unchecked slice-pointer opcode exists without extending the Core IR instruction set. Escape analysis promotes eligible `no-escape` `(alloc Type (align A))` sites to the existing `#170` `stack-alloc`/`stack-field-*`/`stack-array-*` instructions at `:O2`/`:Os` inside arena-quiet functions, within the 1024-byte / 64-object / 8-byte alignment caps. |

This document specifies the work of issue #190: two whole-function analyses over the Core IR
of [CORE_IR.md](CORE_IR.md), a range analysis that lets a backend drop a bounds check that the
analysis proves can never fail, and an intraprocedural escape analysis that lets a backend
build an arena-allocated aggregate in the stack frame of the function instead. Both are
compiler-internal: no surface form, no type, no effect tag, no runtime helper, and no
diagnostic code is added to the language.

Every rule below is normative for the implementation of issue #190. Any site that
does not satisfy a proof or safety condition keeps its check or stays in the arena and
reports the fallback, as section 3.6 and section 4.7 require.
The CLI surface of this document is `--opt-report [<path>]`, paired with the existing
`-O0|-O1|-O2|-Os` / `--opt-level 0|1|2|s` option group of `src/cli.lisp`.

## 1. Purpose, Scope, and Non-Goals

A Drogen program writes an index into an `(array-get ptr Type idx)` of
[CORE_IR.md](CORE_IR.md) section 4.5.2, into a `(slice-get s idx)` of
[POINTER_ARITH.md](POINTER_ARITH.md) section 4.3, or into a `(ptr-add p n)` of that document
section 2.3, and each of those is a checked trap. That is the point of the checked forms: an
out of range access reaches `drg_trap` on the C99 backend and `unreachable` on the WebAssembly
backend, at the position [POINTER_ARITH.md](POINTER_ARITH.md) section 3.1 fixes, and never
touches a byte of linear memory. The cost of that guarantee today is one compare and one
branch per access, including for the access the source spelled as `(loop ((i i32 0i32)) ...)`
over a four element array, where the index is provably in range before the loop even starts.

Symmetrically, a program that builds a point record, fills two fields, and reads them back
allocates the record from the bump arena of [ALLOCATORS.md](ALLOCATORS.md) section 1.1, even
though no value of that record outlives the call and the arena bump one allocation per
invocation can be observed through `arena-mark`. The record would fit in the frame of the
function that created it.

Issue #190 gives the compiler two analyses that recover both costs without weakening any
guarantee:

| Item | In scope for #190 |
| --- | --- |
| Range facts | a per temporary interval domain over the 64 bit mathematical integers, with an explicit top and bottom |
| Bounds-check elimination (BCE) | removal of a check whose predicate the range facts prove true on every path that reaches it |
| Induction variables | monotonicity facts for a `loop` carried local, derived from the preheader initialisation, the back-edge update, and a dominating guard |
| Escape lattice | the four point domain of section 4.1 over one allocation, computed by a worklist fixpoint |
| Promotion | arena-to-stack promotion of an allocation whose escape value is `no-escape`, inside the frame rules of [ABI.md](ABI.md) section 5.2 |
| Report | a deterministic JSON optimization report behind `--opt-report` |
| Gate | an opt level ladder that leaves the level 0 output byte identical to today |

The relationship to the neighbouring issues is the following, and it is the reason this
document depends on them:

- **#189, the SSA Core IR optimizer.** This document specifies two analyses and the two
  rewrites they authorise. It does not change the pass driver, the fixed-point discipline, or
  the rewrite catalogue of #189, and it does not require the flat A-normal form of
  [CORE_IR.md](CORE_IR.md) to become an SSA form with phi nodes. Every rule below is stated
  over the lexical `let` bindings the IR already has, so an implementation MUST be able to run
  the analysis before #189 and inside its pipeline after #189 without a change to any fact.
- **#170, stack aggregates.** Promotion is only meaningful once a function frame has a
  documented region to promote into, so section 4.6 borrows the shadow stack frame of
  [ABI.md](ABI.md) section 5.2 and the sret rule of section 6.5. Until #170 lands, escape
  analysis runs and reports and never promotes.
- **#169 and #172, typed pointers and slice rules.** The checked primitives whose checks this
  document may remove are the ones those documents define: `array-get` and `array-set` of
  [CORE_IR.md](CORE_IR.md) section 4.5.2, `ptr-add`, `ptr-offset`, `ptr-sub`, `slice-sub`, and
  `slice-set` of [POINTER_ARITH.md](POINTER_ARITH.md). Their trap messages, trap order, and
  parity obligation are unchanged by this document.

Non-goals:

1. No vectorization, no unrolling, no promotion of a check across a call, and no check motion
   out of a loop. A check is either removed or stays exactly where the lowerer put it.
2. No interprocedural analysis. There is no whole-program escape summary, no function
   specialization on a range, and no inlining in this document.
3. No aliasing model beyond the invalidation rule of section 3.5, no points-to set, and no
   attempt to prove that two pointers are distinct.
4. No new type, no new effect tag, no new instruction, no new runtime helper, and no new
   diagnostic code. A program accepted today is accepted with the same diagnostics.
5. No change to any emitted byte at opt level 0, and no change to any observed value or any
   observed trap at any level.

## 2. Where the Analyses Sit

### 2.1 Input

The input of both analyses is one Core IR module node, exactly the `(ir-module ...)` form of
[CORE_IR.md](CORE_IR.md) section 2.1 after lowering and after the type and effect checker of
section 6 has accepted it. The analyses read the forms the IR already carries:

| Form | What the analysis reads |
| --- | --- |
| `(let %tN (i32.add %a %b))` | the operator name, its operand atoms, and the result type of `%tN` in `locals` |
| `(const %tN i32 42i32)` | the literal value and its type |
| `(let %tN (array-get %p Type idx))` | the checked predicate `0 <= idx < N`, where `N` is the `(array-len Type)` constant |
| `(let %tN (slice-get %s idx))` | the checked predicate `0 <= idx < len(s)`, where `len(s)` is a memory word |
| `(let %tN (ptr-add %p n))` | the checked range `[0x0008, DRG_MEM_SIZE]` of the 64 bit result |
| `(let %tN (alloc Type (align A)))` | the allocated type, its `size` and `align` from section 3.3 of [ABI.md](ABI.md) |
| `(loop $lN ...)`, `(block $bN ...)`, `(if %c (then ...) (else ...))` | the nesting that gives dominance, section 3.4 |
| `(br $lN)`, `(br-if $lN %c)`, `(return %v)`, `(unreachable)` | the edges of the intraprocedural dataflow |

No analysis reads the source text, the source map, a file, a clock, a hash table iteration
order, or the host. Both are pure functions of that module node, in the sense
[ALLOCATORS.md](ALLOCATORS.md) section 6.2 fixes for the allocator traces: the same input node
always produces the same facts, the same elision decisions, and the same report bytes.

### 2.2 Output

Each analysis returns two values: a decision map and a statistics plist.

- The **BCE decision map** assigns every checked instruction of the module one of `:elide` or
  `:keep`, keyed by the function name and the temporary number of the check, in declaration
  order.
- The **escape decision map** assigns every `alloc` instruction of a function one of the four
  lattice values of section 4.1 plus, for `no-escape`, the byte offset the promoted object
  takes in the frame.
- The **statistics plist** carries one counter per rule name in a fixed order, so the report
  of section 5.3 is a deterministic function of the decision maps.

A rewrite that consumes a decision map is a separate, deliberately trivial function: it
replaces an `array-get` or `array-set` with the unchecked addressing step of the same
element stride, and it replaces an `alloc` with a frame offset use. Both rewrites are
specified in section 3.6 and section 4.6 and neither introduces a new instruction.

### 2.3 Level gating

Both analyses are gated by the optimization level, in the sense the existing optimizer of
issue #72 already uses (`optimize-ir-module` takes a `level` keyword and level 0 returns the
node unchanged with every counter zero).

| Level | Analyses run | Rewrites applied | Report |
| --- | --- | --- | --- |
| 0 | none | none | absent |
| 1 | range analysis, escape analysis | bounds-check elimination only | written when `--opt-report` is given |
| 2 | range analysis, escape analysis | bounds-check elimination and escape promotion | written when `--opt-report` is given |

The default level is 1. Level 2 stays opt-in until the gate of section 6 passes for both
backends, because promotion changes the storage of an object and the plan requires a
differential parity run before that becomes a default. The level is a pure function input: two
compilations of one module at one level produce byte identical artifacts and byte identical
reports, which is the property issue #99 already checks for the reproducible build job.

An implementation MUST NOT run either analysis at level 0, because level 0 is the documented
identity setting, and a program compiled at level 0 MUST produce the exact bytes
[ALLOCATORS.md](ALLOCATORS.md) section 6.4 calls the zero-byte-change invariant, so it is the
reference side of every differential run in section 6.

## 3. Bounds-Check Elimination

### 3.1 The range domain

A range fact is attached to one atom of one program point. The domain is the flat lattice of
intervals over the mathematical integers with an explicit bottom and top:

| Element | Meaning |
| --- | --- |
| `bottom` | no value reaches this point along the path the fact was derived from |
| `[lo, hi]` | the value is at least `lo` and at most `hi`, both integers held in 64 bit signed arithmetic |
| `top` | nothing is known |

The order is the interval order: `bottom` is below every interval, `top` is above every
interval, and `[lo1, hi1] <= [lo2, hi2]` when `lo2 <= lo1` and `hi1 <= hi2`. The join is the
hull, `[lo1, hi1] join [lo2, hi2] = [min(lo1, lo2), max(hi1, hi2)]`, with `bottom` as the
identity and `top` as the absorber. A single constant `k` is the degenerate interval `[k, k]`,
and a fact of the form `[k, k]` is the only form in which the analysis recovers a constant
that the #72 folder did not already fold.

Two conventions keep the domain total and free of host arithmetic:

1. Both endpoints are stored in 64 bit signed arithmetic, never in the width of the analysed
   type. An `i32` temporary carries a fact whose endpoints lie inside
   `[-2147483648, 2147483647]` unless the fact is `top`, so a comparison of two endpoints
   cannot overflow the host integer of an implementation in any language that has a 64 bit
   integer.
2. A fact that would need an endpoint outside the 64 bit signed range is `top`. The interval
   `[lo, hi]` with `lo > hi` is `bottom`, and every transfer rule below returns `bottom` for
   `bottom` operands, so no rule has to special case an unreachable point.

A fact is a fact about the value of an atom at one program point, not about the atom globally.
The analyser therefore keeps a map from an atom to its fact, keyed by the temporary number
and the parameter name of the IR, and never mutates a fact in place: every step produces a new
map, and the map of a sequence of instructions is the map of its last instruction.

### 3.2 Transfer rules

Every rule below is written for the type prefix of the opcode, so `i32.add` and `i64.add`
share one rule with the width of their own prefix. The rules for the checked instructions are
given with the predicate the checker emits today, so an implementation reads the predicate it
already has rather than a second description of it.

| Instruction | Result fact |
| --- | --- |
| `(const %t T k)` | `[k, k]` |
| parameter `p` | `top` |
| `(i32.add a b)` | the hull of the exact sum, when both operands have a fact and `lo(a) + lo(b)` and `hi(a) + hi(b)` both lie inside the type range; otherwise `top` |
| `(i32.sub a b)` | the hull of the difference under the same condition |
| `(i32.mul a b)` | the hull of the four endpoint products when both operands have a fact, every operand is non negative, and the largest product lies inside the type range; otherwise `top` |
| `(i32.and a b)`, `(i32.or a b)`, `(i32.xor a b)` | `top`, except that `and` with a non negative mask keeps the lower endpoint at `0` and the upper endpoint at most the mask |
| `(i32.shl a k)` | the hull of `[lo, hi] * 2^k` when both endpoints are non negative and the product lies inside the type range; otherwise `top` |
| `(i32.shr-u a k)` | `[lo >> k, hi >> k]` when both endpoints are non negative; otherwise `top` |
| comparison operator | `[0, 1]` |
| `(i32.div-s a b)`, `(i32.rem-s a b)` and the unsigned forms | `top` |
| a trapping conversion | `top` |
| a widening conversion | the interval scaled to the wider width, unchanged |
| a narrowing or wrapping conversion | `top`, except that `i32.to-u32` and `i32.to-u64` keep a non negative interval unchanged |
| `(load ...)`, `(field-get ...)`, `(array-get ...)`, `(slice-get ...)`, `(tag-get ...)`, `(global-get ...)`, `(call ...)`, `(call-indirect ...)` | `top` |
| `(struct-size T)`, `(array-size T)`, `(array-len T)`, `(enum-size T)`, `(enum-tag T V)` | `[k, k]`, the constant the rule of [CORE_IR.md](CORE_IR.md) section 4.5.1 to 4.5.3 already computes |
| `(i32.eqz a)` | `[0, 1]` |
| an atom with no entry in the map | `top` |

The result of a checked access is `top`, and the reason is section 3.5: a `slice-get` reads
linear memory that a store through another binding may have written.

A refined fact comes from a dominating branch. Inside the `then` arm of
`(if %c (then A) (else B))` where `%c` is the comparison `(i32.lt-s %x %y)`, the map for `A`
is the join of the fact of `%c` being true, which is the refinement `x <= y - 1`, with the map
that reaches the `if`. Sibling arms refine on the negated condition in the same way. The
refining rules are, and only are, the six integer comparisons and their unsigned siblings:

| Condition known true | Refinement applied in the dominated region |
| --- | --- |
| `a < b` signed | `hi(a) := min(hi(a), hi(b) - 1)` and `lo(b) := max(lo(b), lo(a) + 1)` |
| `a <= b` signed | `hi(a) := min(hi(a), hi(b))` and `lo(b) := max(lo(b), lo(a))` |
| `a > b`, `a >= b` | the same two rules with the operands swapped |
| `a < b` unsigned | the same as signed, applied to the non negative intervals, when both operands are known non negative |
| `a == b` | the intersection of the two facts, applied to both atoms |
| `a != b` | no refinement |
| `bool.not c` | the negation of the refinement of `c` |

A refinement that would produce an empty interval produces `bottom` for the arm. A refinement
of a `bottom` fact is `bottom`, and a refinement of `top` on one side leaves the other side
`top`.

### 3.3 Joins, widening, and iteration caps

The IR is structured, so a join point is one of three shapes and the analyser handles each
one without a control flow graph:

1. **Arm join.** After `(if %c (then A) (else B))` the map is the pointwise join of the map at
the end of `A` and the map at the end of `B`, with the join of section 3.1.
2. **Block exit.** A `block` has no map of its own beyond the sequence it contains, because a
   `br` to a `block` label leaves the block and its facts leave with it.
3. **Loop header.** A `loop` is the one cycle in the graph. The header map is initialised to
   the map that reaches the loop, and it is refined by the map that arrives over each back
   edge, in the textual order of the `br` and `br-if` instructions that carry a label of that
   loop. The analyser iterates header, body, and back edges until a full iteration rewrites
   no header fact, and it stops at the fixed cap of eight iterations. A header fact that has
   not converged by then is set to `top`, which is the widening rule, so the analysis always
   terminates and always terminates with the same facts on the same input.

A loop-carried local is, in ANF, an ordinary `let` binding that the body overwrites before
the back edge. The analysis uses the last value of the iteration, so the header map of
iteration `n + 1` is the join of the entry map and the map at the end of iteration `n`. The
join is the hull, which is exactly how the two endpoints of a walking induction variable
widen: the lower endpoint stays at the entry constant and the upper endpoint follows the
update until the loop guard caps it.

### 3.4 Dominance and the lexical rule

The IR of [CORE_IR.md](CORE_IR.md) section 4.6 is structured, and a structured instruction
sequence has a dominance order that is the textual order inside a sequence plus the nesting
order of the blocks that contain it. The analyser fixes it once, in this order:

- An instruction dominates every instruction after it in the same sequence.
- The header of an `if` dominates both arms.
- An enclosing `block`, `loop`, or arm dominates everything inside it.
- An instruction in a `then` arm does not dominate the `else` arm, and an instruction inside a
  loop body does not dominate the code after the loop.
- A fact read from a loop header dominates the loop body only in the iteration it was
derived for, which is why section 3.7 states the monotonicity proof in the header, not in the
body.

A single lexical rule follows and is the whole of the dominance check for BCE: an elision of a
check at instruction `i` is legal only when every fact it rests on is attached to an atom at a
program point that dominates `i`. Facts that arrive over a back edge satisfy the rule only
through the loop header of section 3.3 and only under section 3.7. A fact that arrives from a
branch refinement satisfies the rule only inside the dominated arm, so the arm refinement of
section 3.2 is never visible after the `if` has joined.

An implementation MUST NOT elide a check on a fact that is merely computed at the same
instruction or later, and MUST NOT use a fact from an unreachable arm to justify a check in
its sibling. A check in a `then` arm that is justified only by the `else` arm's refinement is
a defect, and section 6 lists a fixture for exactly that shape.

### 3.5 Invalidation, overflow, and checks that must be preserved

This section is the set of rules that outranks every elision. A check that any of them
protects stays.

- **Signed overflow.** Every arithmetic fact of section 3.2 is the mathematical interval, and
the WebAssembly and C99 backends both compute `i32.add`, `i32.sub`, `i32.mul`, and the shifts
by wrapping. A fact from a wrapping operator is therefore only sound when the result range
lies inside the type range, and section 3.2 already returns `top` in every other case. No rule
may widen a fact across a wrap: an index `i` with the fact `[2147483646, 2147483647]` that is
incremented once has the fact `top` afterwards, not `[-2147483648, -2147483646]`, and its
next array access keeps its check. The same rule forbids the classic rewrite of a guard
`i + 1 < n` into `i < n - 1` when `n` may be the minimum value of its type.
- **Trapping arithmetic is never a source of facts.** `i32.div-s`, `i32.rem-s` and the trapping
  float conversions report `panic` in [CORE_IR.md](CORE_IR.md) section 4.4, and their result
  fact is `top`. Their own trap stays: a division by zero or a trapping truncation is a
  guarded failure of [ABI.md](ABI.md) section 6.6 and this document never removes it, however
  good the range facts are.
- **Dynamic length.** A `slice-get` or `slice-set` check of [POINTER_ARITH.md](POINTER_ARITH.md)
  section 4.3 is a check against a `len` word in linear memory, and that word has no fact
  unless a guard dominates the access. The single form that produces a fact is the branch
  refinement of section 3.2 over a `slice-len` binding that is still valid under the next
  rule. A `slice-len` read is not re-checked after a store and the analysis MUST NOT assume
  that a second `slice-len` returns the same value as the first: the first value is a fact
  about the word at read time, not an invariant of the descriptor.
- **Aliased mutation.** Every instruction that writes linear memory invalidates the facts
  derived from memory: `store`, `field-set`, `array-set`, `enum-set`, `slice-set`, and the
  stores of a `closure-make`. So does a `call` or `call-indirect` whose declared effect set is
  not `pure`, because [CAPABILITIES.md](CAPABILITIES.md) section 1 lets an `alloc` callee write
  through any offset it can name. After an invalidation, every fact that came from `load`,
  `field-get`, `array-get`, `slice-len`, `tag-get`, or `enum-is` is `top`, and every fact that
  came from a constant, a parameter, or an arithmetic operator is kept, because those cannot
  alias.
- **No elision of a check that could fire.** The single rule that dominates all the others: an
  elision is legal only when the fact proves the checked predicate true for every value the
  operand can hold on every path that reaches the check. If the analysis is unsure, the check
  stays. The analysis has no heuristic, no probability, and no suppression list: a check is
  removed because a fact proves the predicate, and for no other reason.

Two further rules complete the list, and both are about the observation of a trap rather than
the soundness of a fact:

- **Trap order.** [POINTER_ARITH.md](POINTER_ARITH.md) section 3.1 fixes the order of the
  checks of one primitive as the range check, the alignment check, and the access. An elision
  removes a check that always passes, so the remaining order is the same order with a check
  that could not fire removed: no observable trap is created, none is destroyed, and none
  moves relative to another.
- **Backend parity.** The WebAssembly backend observes a trap as an `unreachable` with no
  message and the C99 backend observes it as the message of [ABI.md](ABI.md) section 6.6, so
  the position of a check is the observable part on the WebAssembly side
  ([POINTER_ARITH.md](POINTER_ARITH.md) section 7.2). Because an elision only ever removes a
  check that cannot fire, both backends stay in the parity of section 7.4 of that document.

### 3.6 The elision rule and its rewrite

A checked arithmetic instruction becomes an unchecked one of the same width and stride. The
rule removes the predicate; it never removes an effect other than the trap the predicate
carries, and it never changes the address arithmetic.

| Checked form | Rewrite when the predicate is proved | Carry the effect |
| --- | --- |
| `(let %t (array-get %p Type idx))` | the address of element `idx` computed with the stride of [ABI.md](ABI.md) section 4.2 and the `load` of its element type, with both bounds compares dropped | `alloc` stays |
| `(array-set %p Type idx %v)` | the same address and the `store` of `%v` | `alloc` stays |
| `(let %t (slice-get %s idx))` | the address `ptr + idx * size-of(T)` computed with the 64 bit rule of [POINTER_ARITH.md](POINTER_ARITH.md) section 2.3 and the `load` of `T`, with the index check dropped | `alloc` stays |
| `(slice-set %s idx %v)` | the same address and the `store` of `%v` | `alloc` stays |
| `(let %t (ptr-add %p n))` | the same 64 bit sum with the `[0x0008, DRG_MEM_SIZE]` compare dropped, and still one `i64` arithmetic sequence and one `i32.wrap_i64` | `alloc` stays |

The rewrite is legal only on a check the decision map marks `:elide`, and a rewrite that
touches an instruction the map marks `:keep` is a defect. The rewrite MUST keep the effect
set of the enclosing function exactly as the declaration spells it: an `alloc` or `panic`
that was declared because of a check that is now gone stays declared, since the declaration is
part of the program and the level is not.

Two properties of the rewrite are obligations on the implementation:

1. **No new instruction.** Every rewritten form is composed from the instructions of
   [CORE_IR.md](CORE_IR.md) section 4.7 that the lowerer and the backend already emit, so the
   complete instruction list does not grow.
2. **No change to the address.** The value the access computes is the same value the checked
   form computed, so the byte the program reads or writes is the same byte, and the
   observable memory of the program is unchanged.

### 3.7 Induction variables and monotonicity

Most of the checks a real loop carries are on an index that the loop itself walks, and the
facts of section 3.2 alone never bound such an index, because its update is a join around a
back edge. This section fixes the one extra rule that recovers the bound, and it is stated so
that the proof is a function of four syntactic facts, not of a theorem prover.

A local `i` of a `loop $l` is a **bounded induction variable** of that loop when all four hold:

1. **Preheader initialisation.** Before the loop, the binding that the loop reads carries a
   fact `[lo0, hi0]` under section 3.4, from a constant, from a dominating guard refinement,
   or from a parameter constrained by a guard.
2. **Single monotone update.** Every write to `i` on a path to a back edge of `$l` is one of
   `i32.add i k`, `i32.sub i k`, `i32.add i %y`, or `i32.sub i %y` with a constant `k`, or a
   `%y` whose fact the header already bounds on the correct side. When there is no increment or
   the increment changes sign between paths, the rule does not apply.
3. **Guard in the header.** The back edge of `$l` is guarded by a comparison of `i` with a
   bounded atom, in the shape `(br-if $l (i32.lt-s %i %n))` for an increasing variable or
   `(br-if $l (i32.gt-s %i %n))` for a decreasing one, or the same comparison tested by an `if`
   whose live arm reaches the back edge.
4. **No wrap.** The fact of the guard's other operand and the increment are such that the
   arithmetic of condition 2 cannot wrap before the guard stops the loop: for an increasing
   variable, `hi(n) - 1 + k` lies inside the type range; for a decreasing one,
   `lo(n) + 1 - k` does.

When all four hold, the body fact is: in the body of `$l`, for an increasing variable, `i` is
at least `lo0` and strictly below `n`, so its hull is `[lo0, hi(n) - 1]`. Since section 3.2
normally proves `hi(n) <= N - 1` for the `(array-len T)` constant of a fixed array, the check of an `(array-get %p T %i)` in the body is then proved by
section 3.6 and is removed. For a decreasing variable the two bounds swap: `i <= hi0` and
`i > n` in the body, which proves an `array-get` only when `lo(n) >= 0` was established by
condition 1.

This is the whole of the monotonicity rule. It derives no fact about the number of iterations,
it does not bound the trip count, and it never crosses a call: a call inside the body
invalidates the memory-derived operand of the guard by section 3.5, so the check stays.

### 3.8 BCE counters

The decision map of section 2.2 is reported through four counters, in this fixed order:

| Counter | Meaning |
| --- | --- |
| `checks_seen` | the number of checked arithmetic instructions the analysis visited |
| `elided_constant` | the number elided from a fact whose endpoints are equal |
| `elided_range` | the number elided from a non degenerate interval, including an induction variable bound |
| `kept` | the number left, which is `checks_seen` minus the two elision counters |

A check that is visited twice because of the loop header iteration of section 3.3 is counted
once. The counters are integers, never strings, and they are summed over the functions of the
module in the declaration order of the `(fns ...)` member.

## 4. Escape Analysis and Arena-to-Stack Promotion

### 4.1 The escape lattice

The escape value of one allocation site is one of four points of a chain. The chain is total,
and the join of two values is the higher one, which is what makes the fixpoint of section 4.3
converge without a tie break.

| Value | Meaning | Promotable |
| --- | --- | --- |
| `no-escape` | no reference to the object is reachable outside the function body, no address of it is compared, printed, or converted, and the object is dead by the last instruction of the body | yes |
| `arg-escape` | the object or its address is passed to a call, is stored into an allocation that lives in another function's region, or its numeric address is made observable by a comparison, a conversion, or an `io` call | no |
| `return-escape` | the object or its address is reachable from the value a `return` carries | no |
| `heap-escape` | the object or its address is written into a module global by `global-set`, or into an arena allocation that outlives the call, or captured by a closure record | no |

The order is `no-escape < arg-escape < return-escape < heap-escape`. The order above
`no-escape` is a total order of the reason a promotion is refused, and the reason reported is
the join of the reasons the fixpoint collected. Two refinements of the top two points are part
of the lattice but do not need their own row, because they are reported as the reason text
of section 4.8 and do not change the join:

- A value captured by a `closure-make` of [CORE_IR.md](CORE_IR.md) section 4.5.5 is a
  `heap-escape`, because the environment record is itself an arena allocation that a callee may
  keep and a closure may outlive the frame of the function that made it.
- A value stored into an object whose own escape value is `v` with `v` above `no-escape` takes
  at least `v`, which is how a store into a second object propagates the class of the
  container. The propagation is section 4.3.

`bottom` is part of the internal domain for an unreachable point, and a `bottom` join with any
other value is that other value. The published map of section 2.2 never reports `bottom` and
reports `no-escape` for an unreachable site.

### 4.2 Allocation sites

The analysis covers the allocation instructions the IR has today, and one that arrives with
#170:

| Instruction | Object | Analysed | Reason |
| --- | --- | --- | --- |
| `(let %p (alloc Type (align A)))` | the object of type `Type` at `%p` | yes | the one promotion target of this document |
| `(let %c (closure-make ...))` | the environment record | no | the record is written by `closure-make` only and is immutable once written; a promoted record would change the representation of a closure value, which [ABI.md](ABI.md) section 6.7 fixes as the record offset. A record is therefore always an `alloc` and always `heap-escape` |
| `(alloc-bytes n)` and the arena helpers of [ALLOCATORS.md](ALLOCATORS.md) section 1.1 | a byte block of a size computed at run time | no | the type is unknown, the alignment is the fixed `8`, and the block is reachable by `arena-mark` arithmetic; no promoted form exists |
| `(region-push scratch ...)` | the per-call bump region | no | the region is the whole of what promotion replaces, and it is a frame-like object already |
| the stack aggregate of [ABI.md](ABI.md) section 5.2, when #170 lands | a value aggregate | no | the object is already in a frame and needs no analysis |

An `alloc` instruction of a type whose layout has a size of zero is `no-escape` by definition
and is removed by the ordinary dead temporary elimination of #72, so it never reaches the
promotion of section 4.6. An `alloc` of a type larger than the promotion cap of section 4.5 is
`no-escape` and is refused by that cap, not by the lattice.

### 4.3 The dataflow and its worklist

The analysis is intraprocedural: one function at a time, in the declaration order of the
`(fns ...)` member, and every function is analysed from an empty escape map. The analysis is
flow insensitive inside the function, which is deliberate: the promotion decision is one
storage choice for the whole live range, and a flow sensitive lattice would not change any
decision it makes for the four classes of section 4.1 except to refuse a promotion on one path
and grant it on another, which the storage choice cannot represent.

The fixpoint is a worklist over the allocation sites in the order their `alloc` instructions
appear in the body, and the transfer function of one allocation site is a walk over the whole
body in textual order in which each use of the site's temporary raises its value:

| Use of the address `%p` | Effect on the value |
| --- | --- |
| `field-get`, `field-set`, `tag-get`, `array-get`, `array-set`, `slice-get`, `slice-set`, `load`, `store` on `%p` or on an offset of `%p` | none |
| passed to a `call` or `call-indirect` in a parameter whose type is `(borrow T)` or `(borrow-mut T)` of [OWNERSHIP.md](OWNERSHIP.md) section 2.2 | none |
| passed to a `call` or `call-indirect` in any other parameter, including an `i32` parameter and a `borrow` of an enclosing aggregate | `arg-escape` |
| the operand of an arithmetic, comparison, conversion, or `io` call that observes the address | `arg-escape` |
| an atom of a `return` | `return-escape` |
| the value stored by `global-set` | `heap-escape` |
| the value stored by a `field-set`, `array-set`, `enum-set`, or `store` into an object `q` with the value `v` | at least `v` |
| captured by a `closure-make` | `heap-escape` |

The worklist runs the transfer function of every site whose value changed, in the site order
above, and stops when a full pass raises no site. The lattice is finite and the join is
monotone, so the loop terminates. An implementation MUST use that site order, MUST NOT use a
hash table iteration order, and MUST NOT stop on a different condition, because the reported
per function counters of section 4.8 must be the same on every run.

A site that is never used at all keeps `no-escape`, and its promotion is refused by the frame
the rule of section 4.5 rather than by the lattice: a dead object is removed by #72 first.

### 4.4 Interaction with `own`/`borrow` (#180) and `defer` (#179)

The escape lattice is a compiler internal storage decision, and it does not replace the
ownership checks of [OWNERSHIP.md](OWNERSHIP.md) section 3. Four rules keep the two apart:

1. **The ownership checker runs first.** Both #180 and #179 are checked before the analyses of
   this document, so a rejected program never reaches them and an implementation never
   diagnoses an ownership error in the optimizer.
2. **A borrow parameter does not raise the class.** Section 4.3 gives a `(borrow T)` parameter
   of a call no raise, because [OWNERSHIP.md](OWNERSHIP.md) section 3.3 already forbids the
   callee from retaining it: a callee that stores, returns, or globally captures a borrow while
   the owner is dead is rejected with `DRG-E3003`. The promotion therefore keeps every byte the
   callee may read alive for exactly the duration of the call. A `(borrow-mut T)` parameter is
   allowed for the same reason and by the XOR rule of section 3.2 of that document no second
   borrow of the same object can be live at the same time.
3. **Promotion never turns an owned value into a copy.** An `(own T)` value that owns a
   promoted object keeps its one owner, its move sites, and its disposal at scope exit. The
   object's storage changes from the arena to a frame slot and nothing else: the disposal
   becomes a no-op on the bump pointer, and the `alloc` effect of the enclosing function stays
   declared, because [OWNERSHIP.md](OWNERSHIP.md) section 3.1 makes effects a property of the
   declaration and not of the emit.
4. **`defer` uses are uses at every exit edge.** A deferred expression of
   [CORE_IR.md](CORE_IR.md) section 4.8 is expanded by the lowerer before this analysis runs,
   so the uses of the object inside the deferred instructions are ordinary uses in the body
   and the walk of section 4.3 sees them at the exit edges where they were expanded. Because
   the frame slot of a promoted object is restored after the expanded exit sequence, a
   deferred expression that reads the object reads exactly the bytes it reads today. A
   deferred expression that takes the address of the object by a plain `i32` use raises
   `arg-escape` by section 4.3 and the object stays in the arena.

### 4.5 The stack frame size cap

The promoted storage of one function is a fixed constant of this document, so the promotion
decision of section 4.6 is deterministic across implementations:

| Constant | Value | Meaning |
| --- | --- | --- |
| promotion unit cap | `1024` bytes | the largest total of promoted object bytes one function may hold |
| promotion object cap | `64` objects | the largest number of promoted objects one function may hold |
| promotion alignment | `8` bytes | the fixed alignment of a promoted slot, the `DRG_ARENA_ALIGNMENT` of [ABI.md](ABI.md) section 6.2 |

The cap is applied in the allocation order of the body: an object is promoted when the sum of
the bytes of the objects already promoted in that function plus the `size` of the object,
rounded up to the alignment of section 3.3 of [ABI.md](ABI.md), is at most `1024`, and when
the count of objects promoted is at most `64`. The first object that would exceed either
bound is not promoted, and every later object of the same function is not promoted either,
which makes the decision stable under a reordering of that tail and simple to test. The
exact reason reported for a refused object is `frame-cap`.

The cap is a bound on the frame bytes this document adds and on no other frame memory. It does
not count the locals, the shadow stack frame of [ABI.md](ABI.md) section 5.2, or any object the
author placed on the stack through #170.

### 4.6 Promotion and the frame rewrite

An allocation `(let %p (alloc Type (align A)))` whose value is `no-escape` is replaced by a
slot in the frame of the function, under the following conditions, all of which MUST hold:

1. **The frame contract of #170 is in place.** Promotion uses the shadow stack frame of
   [ABI.md](ABI.md) section 5.2 and the offset rule of its section 6.5: an object is the
   `i32` absolute offset of its first byte in linear memory, and the allocator field reads it
   from there. On a backend that has not implemented #170 a promotion result MUST be reported
   and MUST NOT change the emitted code.
2. **The frame is quiet about the arena.** The function body contains no instruction of the
   arena family other than the promoted `alloc` instructions themselves (specifically no
   `region-push`, `region-pop`, `alloc-bytes`, `arena-mark`, `arena-reset`), and no `call` or
   `call-indirect` whose declared effect set contains `alloc`. This condition is what makes
   the promotion unobservable: the bump pointer of [ALLOCATORS.md](ALLOCATORS.md) section 1.1
   is never read or written by a function that satisfies it except by an `alloc` that this
   analysis removes, so no program point can compare the arena state before and after.
3. **The effect set is immutable.** The enclosing function keeps its declared `alloc` effect
   even when every one of its allocations is promoted. Promotion is a storage choice, not a
   capability change, and a declaration that drops `alloc` would be a different program.
4. **The address is derived in one place.** The object's address is used only as the pointer
   operand of the instruction classes that section 4.3 allows without a raise, never as a
   value, so an implementation has only one form to rewrite.

The frame slot assignment is deterministic: promoted objects are placed in the order of the
allocation instructions of the body, each at the next offset of the frame region aligned up to
`max(4, A)`, where `A` is the alignment operand of the `alloc` instruction, and the total of
the frame region is the sum of the aligned sizes. The object is zero filled by the frame
reservation of [ABI.md](ABI.md) section 5.2 before the first read, which makes the program
observe exactly the bytes a fresh arena allocation of [ALLOCATORS.md](ALLOCATORS.md) section
6.3 observes, and no more.

The rewrite replaces one `alloc` by one `i32` frame offset computation, which on the WebAssembly
backend is a constant `local.set` of the frame pointer plus the slot offset, and on the C99
backend is a constant offset into the shadow frame buffer. It adds no instruction to the
complete list of [CORE_IR.md](CORE_IR.md) section 4.7, and it introduces no pathology in the
emitted unit: no host pointer, no aliasing access, no signed overflow, exactly as
[POINTER_ARITH.md](POINTER_ARITH.md) section 7.3 requires of an integer address model.

### 4.7 Fallback to the arena

An allocation whose value is not `no-escape`, or whose promotion is refused by the cap of
section 4.5 or by a condition of section 4.6, stays an ordinary `alloc` instruction in the
bump arena. The fallback is a no-op: no instruction is added, no instruction is removed, and
the emitted bytes are the bytes the same module has today, exactly as
[ALLOCATORS.md](ALLOCATORS.md) section 6.4 requires for a program that reaches for no new
feature.

The fallback is per site and not per function: one function may promote one allocation and
keep a second in the arena, because the frame cap of section 4.5 is an object level budget.
The only function level refusal is the arena quiet condition of section 4.6, which refuses
every site of a function that reads or writes the arena itself.

The reason a site falls back is recorded in the report of section 5.3 with one of the fixed
texts `arg-escape`, `return-escape`, `heap-escape`, `frame-cap`, `arena-busy`, and
`backend-unsupported`. The last one is the state of `main` today: the analysis can run and
report, and the backend that has not implemented #170 emits the arena allocation and reports
the reason.

### 4.8 Escape counters

The escape analysis reports six counters per module, in this fixed order, summed over the
functions in declaration order:

| Counter | Meaning |
| --- | --- |
| `sites` | the number of `alloc` instruction sites the analysis classified |
| `promoted` | the number of sites the rewrite of section 4.6 changed |
| `promoted_bytes` | the sum of the sizes of the promoted objects, rounded to the alignment of their slot |
| `frame_cap_bytes` | the `1024` of section 4.5, reported so a reader can see the budget the run used |
| `fallback` | `sites` minus `promoted` |
| `sites_no_escape` | the number of sites whose lattice value is `no-escape`, whether or not the rewrite changed them |

## 5. Determinism and the Optimization Report

### 5.1 Fixed worklist order

Every order the two analyses depend on is fixed by this document, and an implementation that
differs in any of them is non conforming:

| Order | Fixed by |
| --- | --- |
| the functions of a module | the declaration order of the `(fns ...)` member |
| the instructions of a body | the textual order of the sequence, with the arms of an `if` visited `then` before `else` |
| the allocation sites of section 4.3 | the order of their `alloc` instructions in the body |
| the back edges of a loop of section 3.3 | the textual order of the `br` and `br-if` instructions that name the loop label |
| the join of two arm maps | the join of section 3.1, which is a hull and therefore commutative |
| the counters | the order of the tables in section 3.8 and section 4.8, and no other order |

Neither analysis reads a hash table in an order the implementation does not control, a wall
clock, a random seed, an environment variable, the working directory, a file, the host name,
the user name, or a pointer value of the host image. Neither analysis keeps state between two
calls of the compiler: an analysis map is a fresh object per module, so compiling module A and
module B in one process gives each one the facts it would get alone, which is the property
[ALLOCATORS.md](ALLOCATORS.md) section 6.2 calls a pure function of its arguments.

### 5.2 Zero observable change

For every program, at every level of section 2.3, and on both backends:

1. The program computes the same values and writes the same bytes into linear memory as it
   does at level 0.
2. The program traps on the same operation, or on none, as it does at level 0. An elision
   removes a check the facts prove impossible to fail, so the set of fires of every remaining
   trap is exactly the set of fires at level 0.
3. The program writes the same output, byte for byte, and exits with the same status.
4. The program produces the same diagnostics, in the same order, with the same spans.
5. The WebAssembly and C99 builds agree on all four points above, which is the parity
   obligation of [POINTER_ARITH.md](POINTER_ARITH.md) section 7.4 and
   [ALLOCATORS.md](ALLOCATORS.md) section 6.2.
6. At level 0, the emitted artifacts are the exact bytes the same program produced before #190
   landed, which is the zero-byte-change invariant of [ALLOCATORS.md](ALLOCATORS.md) section
   6.4 and the reproducibility check of issue #99.

The only new output is the report of section 5.3, and only when it is asked for. A program that
passes no `--opt-report` and reads no new flag sees no new file and no new line of output.

### 5.3 The `--opt-report` flag and its JSON shape

**Implemented (#190).** The flag is one of the options of the existing
`drogen build` command in `src/cli.lisp`. When passed without a following non-flag path
it writes the JSON report to stdout; when passed as `--opt-report <path>` it writes the
same text to `<path>`, replacing it. When absent, no report text is produced.

| Form | Meaning |
| --- | --- |
| `--opt-report` | write the JSON report of the build to standard output, after the artifact lines |
| `--opt-report <path>` | write the same text to the file `<path>`, replacing it |
| absent | no report text is produced and the output of the command is unchanged |

The report is one JSON object, written in UTF-8, with two spaces of indentation, one newline
at the end, keys in the fixed order below, and no timestamp, no duration, no host path, and no
version of the host compiler. The function array is the declaration order of the `(fns ...)`
member.

```json
{
  "schema_version": 1,
  "tool": "drogen-opt-report",
  "opt_level": 1,
  "bce": {
    "checks_seen": 3,
    "elided_constant": 1,
    "elided_range": 1,
    "kept": 1
  },
  "escape": {
    "sites": 1,
    "promoted": 0,
    "promoted_bytes": 0,
    "frame_cap_bytes": 1024,
    "fallback": 1,
    "sites_no_escape": 1
  },
  "functions": [
    {
      "name": "sum",
      "checks_seen": 3,
      "elided_constant": 1,
      "elided_range": 1,
      "kept": 1,
      "sites": 1,
      "promoted": 0,
      "fallback": 1
    }
  ]
}
```

Rules of the shape:

- Every numeric field is a JSON number and never a string. `opt_level` is the level the build
  ran at, so a level 1 report and a level 2 report of the same program differ exactly in the
  fields that the difference of their level produces.
- `functions` lists every function of the module, in declaration order, including one that
  contains no check and no allocation (all of its fields zero).
- A `fallback_reasons` object is present next to `escape` when at least one site fell back,
  keyed by the reason texts of section 4.7 in the order that section lists them, so the order
  of the keys is fixed and not the order of a hash table.
- The report is a function of the module node and the level only. Two builds of one module at
  one level produce byte identical report text, and the report of a run on the WebAssembly
  target and of a run on the C99 target is byte identical, because the analyses run before the
  target is chosen.
- A level 0 build with `--opt-report` writes the same object with `"opt_level": 0` and every
  counter zero, because the flag reports and does not enable an analysis.

## 6. Conformance and Verification Plan (Implemented, #190)

### 6.1 Gate

Implemented checks live in `tests/opt-analysis-tests.lisp` (registered in `drogen.asd` and
`tests/suite.lisp`) covering range/BCE elision, trap preservation (`trap-late-index`,
`trap-negative-index`, `trap-arm-leak`, `trap-after-store`, `trap-after-call`, `trap-wrap`,
`trap-div-zero`), escape analysis and promotion caps/fallback reasons, `--opt-report` JSON
schema and determinism, `:O0` identity, and `:O0` vs `:O2` differential parity (including
Node.js WebAssembly execution when available).

### 6.2 Differential parity of ON and OFF

The whole conformance suite that exists when the implementation lands is run twice, once at
level 0 and once at level 2, on both the WebAssembly and the C99 backend, and the two
transcripts are compared field by field:

1. Same returned value for every program that completes.
2. Same trap decision at the same source operation for every program that traps, matched the
   way [POINTER_ARITH.md](POINTER_ARITH.md) section 7.4 matches it: the WebAssembly trap has
   no text, so the comparison is the position, and the C99 text is the message of the checked
   primitive.
3. Same standard output and same exit status.
4. Same diagnostic set for every rejected program, at every level.

A single difference at any level of this comparison fails the gate. The differential runner is
the same one the existing reproducible build job of issue #99 uses, with the level as the
independent variable.

### 6.3 Trap preservation

The plan includes explicit fixtures whose only purpose is to refute an unsound elision. Each
one is a program that traps at run time, compiled at level 2, and each one MUST still trap at
the same operation with the same message as level 0:

| Case | Shape | Why the check must stay |
| --- | --- | --- |
| `bce/trap-late-index` | a loop over an array of 4 that reads index 4 on its fifth iteration, the index bounded only by a parameter | `hi(n)` is `top`, so no fact exists |
| `bce/trap-negative-index` | `(array-get p Type %i)` with a parameter `i` | a parameter has fact `top` |
| `bce/trap-arm-leak` | a check in the `else` arm of an `if` whose `then` arm established the bound | the fact does not dominate the sibling arm |
| `bce/trap-after-store` | a `slice-len` read, then a `slice-set` into the descriptor word, then a `slice-get` past the new length | the store invalidates the length fact by section 3.5 |
| `bce/trap-after-call` | a `slice-len` read, then an `alloc` callee that may write the descriptor, then a `slice-get` past the length | a non pure call invalidates it |
| `bce/trap-wrap` | a loop whose index is incremented past the maximum of its type before the guard | a wrapping add loses the fact by section 3.5 |
| `bce/trap-div-zero` | a guarded division alongside an elided check | a trapping arithmetic instruction is never removed |
| `bce/trap-slice-neg` | `(slice-get s %i)` with a parameter `i` negated by `i32.sub` | the result of the subtraction is `top` |

Each fixture also asserts, from the report of section 5.3, that `elided_range` and
`elided_constant` are both zero on the function that traps, so a fixture cannot pass because
the analysis simply did nothing.

### 6.4 Non escaping promotion

| Case | Shape | Expected |
| --- | --- | --- |
| `escape/promote-struct` | `alloc` of a two word struct, fields written and read, no other use | report `promoted: 1`, same returned value as level 0, level 2 frame bytes equal the reported `promoted_bytes` |
| `escape/promote-no-use` | an `alloc` whose value is never read | the dead site is removed by #72 before the analysis, and the report shows no site |
| `escape/promote-borrow-arg` | the address passed to a callee in a `(borrow T)` parameter | report `promoted: 1`, and the callee reads the value it reads at level 0 |
| `escape/promote-show-mut` | the address passed in a `(borrow-mut T)` parameter | report `promoted: 1`, and the callee writes the byte it writes at level 0 |
| `escape/promote-two` | two non escaping allocations in one function | `promoted: 2`, `promoted_bytes` the sum of the aligned sizes |
| `escape/promote-zero-size` | an `alloc` of a zero sized type | no promotion, and the zero byte object is removed by #72 |
| `escape/arena-quiet-fail` | a non escaping `alloc` in a function that also calls `arena-mark` | no promotion, reason `arena-busy` |

Every promotion case also checks that a program cannot observe the difference: a companion
program of the same shape that prints the value reads the same bytes with the promotion on
and off, and the promoted bytes of a fresh slot are the zero fill the fresh arena block of
[ALLOCATORS.md](ALLOCATORS.md) section 6.3 reads.

### 6.5 Escaping fallback

| Case | Shape | Expected |
| --- | --- | --- |
| `escape/return-addr` | the address is the atom of a `return` | `return-escape`, no promotion, arena allocation unchanged |
| `escape/arg-plain` | the address is passed to a callee in an `i32` parameter | `arg-escape`, no promotion |
| `escape/addr-compare` | the address is compared with `i32.eq` | `arg-escape`, no promotion |
| `escape/global-store` | the address is written by `global-set` | `heap-escape`, no promotion |
| `escape/closure-capture` | the address is captured by a `closure-make` | `heap-escape`, no promotion |
| `escape/store-into-escaping` | the address is stored into a second object that is returned | the value of the second object propagates by section 4.1, so both are `return-escape` |
| `escape/cap-exceeded` | more than `1024` non escaping bytes or more than `64` non escaping objects in one function | the first sites are promoted, the tail reports `frame-cap` |
| `escape/defer-plain` | a `defer` expanded at the exit edge reads a promoted object | `promoted: 1`, same bytes before and after the exit edge as level 0 |

Every fallback case asserts two things: the report names the reason, and both backends emit the
level 0 artifact byte for byte for the same function.

### 6.6 Determinism and report checks

1. **Byte identical reports.** Two builds of one fixture at one level produce byte identical
   report text, checked against a stored `.expected` file the way the conformance fixtures
   store their expected diagnostics today.
2. **Target independence.** The report of a WebAssembly build and of a C99 build of one module
   is byte identical, because both analyses run before the target is chosen.
3. **Stable under a repeated build.** A build of one fixture in a fresh process, in a process
   that compiled another fixture first, and in a process that compiled the same fixture twice
   produces the same bytes.
4. **Level 0 identity.** Every example of `examples/` is built with `drogen build --target
   wasm` and `--target c` at level 0 and compared byte for byte with the artifact of the same
   example built before #190 lands, which is the check [ALLOCATORS.md](ALLOCATORS.md) section
   7.1 item 9 states for its own change.
5. **Level ladder.** A report at level 1 has `promoted: 0` and `promoted_bytes: 0` on every
   function, even when the escape analysis classifies a site `no-escape`, because section 2.3
   does not allow promotion at level 1.
6. **Report shape.** The report of section 5.3 validates against the JSON grammar of
   [DIAGNOSTICS.md](DIAGNOSTICS.md) section 2 and parses with the JSON reader of the
   repository, with the key order and the field names of the example above.

### 6.7 Fixtures and layout

The planned fixtures live under `tests/conformance/fixtures/` with the existing naming
convention of [ALLOCATORS.md](ALLOCATORS.md) section 7.2: `pos-` for an accepted program and
`neg-` for a rejected one, with a `.expected` file next to a fixture that asserts a report or a
trap. The unit level cases live in a new `tests/opt-analysis-tests.lisp` beside the existing
checker tests, and they call the two analysis entry points of section 2.2 directly on a small
Core IR node and compare the returned decision map and statistics plist with a literal
expected value. On `main` today every fixture of section 6.4 that requires a promotion is
expected to report `backend-unsupported` rather than to fail, so the runner distinguishes the
planned unsupported case from a failing check.

## 7. Provenance (Implemented, #190)

This document is original cleanroom work released under `AGPL-3.0-or-later`, and it follows
the policy of [CLEANROOM.md](CLEANROOM.md). Every rule of it is derived from documents this
repository already holds: the instruction forms and the structured control flow of
[CORE_IR.md](CORE_IR.md) sections 4 and 4.6, the layout and trap rules of [ABI.md](ABI.md)
sections 3.3, 4, 5.2, and 6.6, the arena and its invariants of [ALLOCATORS.md](ALLOCATORS.md)
sections 1.1 and 6, the checked primitives and their trap order of
[POINTER_ARITH.md](POINTER_ARITH.md) sections 2, 3, and 4, the borrow escape rule of
[OWNERSHIP.md](OWNERSHIP.md) section 3.3, and the effect lattice of
[CAPABILITIES.md](CAPABILITIES.md) section 1.

The range domain, the interval join, the loop header widening, and the fixed worklist are
generic compiler analysis vocabulary that many compilers share, and they are stated here for
the Drogen IR and its layout rules rather than adapted from any other implementation. No
text of an external compiler, paper, table, or runtime was copied, no source of a third party
project was read while writing this document, and every sentence and every name in it was
written for this document.

No personal path, no secret, and no credential appears in this document, and it contains no
em-dash and no en-dash. All ranges and all offsets in it are written with a hyphen.

## 8. Open Questions for the Implementation of #190

These are recorded so the implementation does not have to guess, and none of them blocks the
target specified above.

1. **The name of the report flag.** This document uses `--opt-report` and one path argument.
   Whether the report is also reachable from the JSON diagnostics of `drogen check` is a
   separate question and does not change the object of section 5.3.
2. **Whether the range analysis is shared with #189.** When the SSA Core IR optimizer of
   #189 lands, the range facts can be read from its own analysis instead of being recomputed
   per function. The rules of section 3 are stated so that both readings give the same
   decisions, and the report counters are then the counters of the shared pass.
3. **Whether a promoted object may be a closure record.** Section 4.2 says no, because
   [ABI.md](ABI.md) section 6.7 fixes the representation of a closure value as the record
   offset. If a later specification changes that representation, a promoted environment record
   could be added without changing the lattice.
4. **Whether the frame cap is per function or per frame of a call chain.** Section 4.5 fixes
   it per function, which is a local decision and therefore easy to report and to bound. A
   global bound on a call chain belongs to the backend frame rules of #170.
5. **The exact spelling of the unchecked `array-get` in the rewrite.** Section 3.6 describes the
   rewrite by the address it computes rather than by a new Core IR opcode. Whether the emitted
   form is a plain `load` on a computed address or a dedicated internal node is an
   implementation detail, as long as it adds no opcode to the list of [CORE_IR.md](CORE_IR.md)
   section 4.7 and the report does not change.
