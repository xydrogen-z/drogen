# Drogen Deterministic SSA Core IR Optimizer Specification v0.1

| Field | Value |
| --- | --- |
| Status | Planned / Design Proposal (v0.1 draft, #189) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler passes, or pass tables. |
| Issue | #189 (Upgrade Core IR optimizer to SSA form with inlining, CSE, LICM, and DCE) |
| Depends on | `docs/CORE_IR.md`, `docs/DIAGNOSTICS.md`, `docs/ABI.md`, `docs/CAPABILITIES.md`, `docs/CONCURRENCY.md`, `docs/DEBUG_INFO.md`, `docs/NATIVE_CODEGEN.md` |
| Related issues | #72 (implemented local peephole optimizer), #179 (`defer` scope cleanup), #181 (`unsafe` capability and blocks), #188 (atomic orderings), #190 (bounds check elimination and escape analysis), #192 (debug info spans) |

**The SSA optimizer of this document is implemented up to phase M5 of section 9.2.** The
`-O0`, `-O1`, `-O2`, and `-Os` flags of `src/cli.lisp` select a level, the level joins the
cache key of `src/cache.lisp`, and `optimize-ir-pipeline` in `src/opt/passes.lisp` runs
the passes of section 4 that phases M1 to M5 name. What is shipped, with its tests, is:
the level group of section 2.1 and the cache key of section 2.4; the CFG, the dominance
analysis, the effect metadata, and the span recording of sections 3.2 to 3.6 as internal
`ssa-` scaffolding in `src/opt/optimize.lisp`; the copy and constant propagation of
section 4.3, the constant folding and identity rules of section 4.4, and the dead pure
instruction elimination of section 4.8 at `-O1`; the function inlining of section 4.5,
the value numbering and common subexpression elimination of section 4.6, the loop
invariant code motion of section 4.7, and the unreachable function elimination of section
4.8 at `-O2` and `-Os`; and the benchmark set of section 8 under `tests/bench` with its
report script `scripts/opt-benchmark.lisp`. What is still planned is: the materialized SSA
destruction and re-emission of section 4.9 (the passes of this revision rewrite the
structured Core IR under an SSA analysis, exactly as phase M3 does), the `--opt-stats`
statistics record of section 7.2, the `--dump-ir` dump of section 7.3, the two internal
diagnostics of section 7.1, and the remaining `-Os` guards of section 2.2 beyond the
inline size guard. Nothing in this document MAY be read as a claim that a pass, flag,
statistic, diagnostic, or level it does not name above is shipped.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Purpose, Scope, Non-Goals, and Relation to #72

### 1.1 Purpose

The #72 optimizer of `src/opt/optimize.lisp` is a purely local, tree-shaped rewrite: it
sees one instruction list at a time, folds literal operators, drops an `if` whose condition
is a literal, and removes a `let %tN` whose temporary is never referenced. It never looks
at more than one instruction, it has no notion of control flow, and it cannot answer the
questions that make optimization pay off: is this expression computed twice, is this load
loop-invariant, can this callee be opened up at this call site, is this binding dead across
a join point.

Issue #189 replaces that ceiling with a deterministic SSA optimizer. The goals are:

- one canonical pass pipeline with an explicit, versioned order, so that two builds of one
  source agree byte for byte on every host and every run;
- explicit optimization levels (`-O0`, `-O1`, `-O2`, `-Os`) that a user selects, that the
  build cache key records, and that never leak into the bytes of a different level;
- analyses with real scope: dominators, dominance frontiers, value numbering, natural
  loops, and a whole-module call graph;
- transformations that are semantics preserving under the wrapping arithmetic, trap
  ordering, fuel accounting, and effect lattice of `docs/CORE_IR.md`.

### 1.2 Scope of this document

This document specifies:

1. the optimization levels and their CLI integration in `src/cli.lisp` (section 2);
2. the internal deterministic SSA form over the Core IR (section 3);
3. the canonical pass pipeline and its exact ordering (section 4);
4. the soundness, determinism, and semantic-preservation invariants every pass MUST
   satisfy (section 5);
5. the interaction with #179, #181, #188, #190, and #192 (section 6);
6. the planned diagnostics and the pass statistics and IR dump reporting contract
   (section 7);
7. the benchmark plan (section 8) and the conformance test plan and roadmap (section 9).

### 1.3 Non-goals

- No new Core IR form. The serialized Core IR of `docs/CORE_IR.md` keeps its structured
  `if`, `block`, `loop`, `br`, `br-if`, `return`, and `unreachable` forms and its flat
  A-normal-form instruction list. The SSA form of section 3 is an internal analysis form
  that never reaches `emit-wasm-module`, `emit-c99-module`, or `emit-wat-module`.
- No machine-level optimization, no instruction selection, no register allocation, and no
  target peephole work. Those belong to the native backend path of
  `docs/NATIVE_CODEGEN.md` and the WebAssembly emitter of `docs/BACKEND_WASM.md`.
- No value range analysis beyond the constant propagation of section 4.3. Bounds check
  elimination and escape analysis are issue #190 and use the hooks of section 6.
- No parallel or heap-allocated optimization: no auto-vectorization, no loop unrolling, no
  profile-guided optimization, no availability of host profiling data of any kind.
- No optimization level accepted from configuration files, environment variables, or the
  source text. The level of one build comes from the command line of that build only.
- No semantic change for a build that passes no level flag. A `-O0` build and a build with
  no flag MUST produce the same bytes, the same cache key, and the same exit code.

### 1.4 Relation to the #72 local peephole optimizer

The #72 entry point `optimize-ir-module` (`node &key (level 1)`) keeps its signature and
its two documented levels. It is redefined as a compatibility shim over the pipeline of
section 4:

| #72 behaviour | Status after #189 |
| --- | --- |
| `level 0` returns the module unchanged with every counter zero | Kept exactly. `level 0` stays a pure identity function. |
| `level 1` constant folding, branch selection, dead pure temporary elimination, fixed point, at most `*opt-max-passes*` iterations | Kept as the `-O1` subset of section 2.3: the three rewrites remain, now performed on SSA values instead of one instruction list. |
| stats plist `(:folded N :branches N :dce N :passes K)` | Kept as the leading four keys of the `-O1` statistics record, extended by the counters of section 7.2 behind them. |
| `*opt-max-passes*` = 4 iteration cap | Kept as the pipeline iteration cap of section 4.11. |

The three #72 rewrites MUST remain semantics preserving exactly as the header comment of
`src/opt/optimize.lisp` states them: integer and bool operators over literals fold with
wrapping two's complement arithmetic and the WebAssembly shift mask; float operators, the
trapping `div` and `rem` operators, the trapping float to integer truncations, and every
call, memory, field, array, arena, io, and panic instruction are never folded; a dead
temporary is removed only when its right-hand side is strictly pure.

### 1.5 Implementation status on `main`

The facts an implementer of #189 starts from, each verifiable in the named file:

| Item | State on `main` | File |
| --- | --- | --- |
| `optimize-ir-module` | Implemented, exported, tested, and called by no compiler stage. It keeps the #72 signature and its two levels unchanged | `src/opt/optimize.lisp`, `src/package.lisp`, `tests/opt-tests.lisp` |
| Fuel metering `instrument-ir-fuel` | Implemented and called inside both emitters when `--max-fuel` is given | `src/opt/fuel.lisp`, `src/backend/wasm/wasm-emitter.lisp`, `src/backend/native/c99-emitter.lisp` |
| Optimization level flag | `-O0`, `-O1`, `-O2`, `-Os`, and `--opt-level <value>` for `build`, `run`, and `test`, parsed by `cli-opt-level-option` | `src/cli.lisp`, `tests/cli-tests.lisp` |
| Level in the cache key | `cache-key` takes `:opt`, holding the canonical level text, and joins it only when it is not `O0` | `src/cache.lisp`, `tests/cache-tests.lisp` |
| CFG, dominator, loop, or call graph analysis | The CFG, the dominance analysis, and the dominance frontiers of section 3.3 are implemented as `ssa-` scaffolding | `src/opt/optimize.lisp` |
| Pipeline entry point | `optimize-ir-pipeline` runs the section 4 passes at one level keyword; the driver calls it at every level but `:O0` | `src/opt/passes.lisp`, `src/cli.lisp` |
| Value numbering and CSE (P5) | Implemented for pure, non trapping typed opcodes over the dominance relation, at `-O2` and `-Os` | `src/opt/passes.lisp`, `tests/opt-tests.lisp` |
| Inlining (P4) | Implemented for small, pure, non recursive, single exit callees under the size, depth, and frame caps, at `-O2` and with the stricter `-Os` size guard | `src/opt/passes.lisp`, `tests/opt-tests.lisp` |
| Loop invariant motion (P6) | Implemented for pure, non trapping bindings whose operands are defined outside the loop, at `-O2` and `-Os` | `src/opt/passes.lisp`, `tests/opt-tests.lisp` |
| Unreachable function elimination (P7) | Implemented from the exports, address taken, and call graph roots of section 4.8, at `-O2` and `-Os` | `src/opt/passes.lisp`, `tests/opt-tests.lisp` |
| Benchmark set and report | The four programs of section 8 are checked in under `tests/bench` and the report of section 8 is generated by `scripts/opt-benchmark.lisp` | `tests/bench`, `scripts/opt-benchmark.lisp` |

## 2. Optimization Levels and CLI Integration

### 2.1 Flag spelling and parse rules

`src/cli.lisp` gains one option group, recognized by one new pure helper, the way
`cli-contracts-option` already recognizes `--contracts`:

| Spelling | Accepted by | Meaning |
| --- | --- | --- |
| `-O0` | `build`, `run`, `test` | Level 0: no optimization. |
| `-O1` | `build`, `run`, `test` | Level 1: the baseline optimizing level. |
| `-O2` | `build`, `run`, `test` | Level 2: the full pipeline. |
| `-Os` | `build`, `run`, `test` | Level 3 shape: the full pipeline with size guards. |
| `--opt-level <value>` | `build`, `run`, `test` | The long spelling of the same four levels, with `0`, `1`, `2`, or `s` as the value token. |

Rules:

- The helper returns the pair `(values ok level)`, exactly like `cli-contracts-option`
  returns `(values ok mode)`. `level` is one of the four interned keywords `:O0`, `:O1`,
  `:O2`, `:Os`; `ok` is nil when the option is present with a value that is not one of the
  four, and the command then fails with a usage error and exit code 2.
- `--opt-level` MUST be added to the value option list of `cli-value-option-p`, so that
  `cli-positionals` does not read the level token as an input file name. The four `-O`
  tokens begin with a hyphen and are therefore already skipped by `cli-positionals`.
- The default, when no level option is given, is `:O0`.
- When several level options are given in one invocation, the last one wins. A repeated
  level is never a usage error.
- Every one of the four spellings MUST appear in `*cli-usage-text*` for the `build`, `run`,
  and `test` commands, and the parse rules MUST be covered by tests in
  `tests/cli-tests.lisp`.
- The `check`, `expand`, `query`, `lint`, `doc`, `format`, `fix`, and `pkg` commands do
  not accept a level option; passing one is a usage error.

### 2.2 Level definitions

| Level | Name | Definition |
| --- | --- | --- |
| `-O0` | none | The driver calls no optimizer stage. Output bytes, cache key, and exit code MUST equal the output of the same commit for a build that passed no level flag. |
| `-O1` | baseline | SSA construction, sparse copy and constant propagation, the #72 rewrite set, dead code elimination inside a function, and re-emission. No inlining, no value numbering, no loop movement, no whole-module function elimination. |
| `-O2` | full | Every pass of section 4, under the caps of section 4.11. |
| `-Os` | size | Every pass of section 4, with the size guards of section 4.5 and section 4.7: an inlining or loop-motion transformation MUST NOT be applied when it grows the estimated instruction count. |

`-O2` implies `-O1`, and `-Os` implies `-O2` subject to its size guards. A pass that `-O1`
runs MUST produce the same result inside `-O2` and `-Os` as it does inside `-O1` on the
same input, unless a documented ordering rule of section 4.1 makes that impossible.

### 2.3 Pass schedule per level

The pass identifiers are fixed and are used verbatim in the statistics record of
section 7.2 and in the conformance tests of section 9.1.

| ID | Pass | `-O0` | `-O1` | `-O2` | `-Os` | Section |
| --- | --- | --- | --- | --- | --- | --- |
| P0 | Input verification | no | yes | yes | yes | 4.1 |
| P1 | SSA construction | no | yes | yes | yes | 4.2 |
| P2 | Copy and constant propagation | no | yes | yes | yes | 4.3 |
| P3 | Algebraic simplification and strength reduction | no | fold only | yes | yes | 4.4 |
| P4 | Deterministic function inlining | no | no | yes | guarded | 4.5 |
| P5 | Global value numbering and CSE | no | no | yes | yes | 4.6 |
| P6 | Natural loop detection and LICM | no | no | yes | guarded | 4.7 |
| P7 | Dead code and unreachable function elimination | no | instructions only | yes | yes | 4.8 |
| P8 | SSA destruction and re-emission | no | yes | yes | yes | 4.9 |
| P9 | Output verification | no | yes | yes | yes | 4.10 |

"fold only" in the P3 row means the constant folding and identity rewrites of #72 and no
strength reduction. "guarded" in the P4 and P6 rows means the size guards of section 2.2.

### 2.4 Build cache key inclusion

`cache-key` in `src/cache.lisp` gains one keyword argument, `:opt`, holding the canonical
level text of one build:

| Level | Canonical text |
| --- | --- |
| `-O0` or no level flag | `O0` |
| `-O1` | `O1` |
| `-O2` | `O2` |
| `-Os` | `Os` |

Rules:

- The canonical level text joins the digest only when it is not `O0`. A build with no level
  flag and a build with an explicit `-O0` therefore produce the same key and share one
  artifact, and every key a build of `main` before #189 produced stays valid, exactly as the
  `contracts` argument of `cache-key` already keeps a key unchanged when it is nil.
- A build of level `O1`, `O2`, or `Os` MUST NOT reuse, read, or overwrite the artifact of
  a different level, because the emitted bytes are a function of the level.
- The level participates in the key exactly like `--max-mem` and `--max-fuel` do: it is
  written into the emitted artifact, so two builds of one source at two levels can never
  share one artifact.
- The `--no-cache` and `--emit-sourcemap` paths of `cli-build` bypass the cache as they do
  today, at every level.
- The cached bytes of a hit MUST be the bytes of the miss at the same level. The level is
  never read from a cache entry, and no cache entry records it.

### 2.5 Reproducible-build invariants

- `drogen build` at a fixed level, fixed source, fixed target, fixed `--max-mem`, fixed
  `--max-fuel`, and fixed `--contracts` MUST emit the same bytes on every run, in every
  process order, on every host architecture, and under every locale.
- No pass may read the clock, the environment, the file system, the source path, or any
  other host state. The only inputs of the pipeline are the Core IR node, the level
  keyword, and, for a metered build, the fuel budget.
- No pass may iterate a hash table, a set, or a property list whose order is not fixed by
  the rules of section 3. Every traversal over blocks, values, functions, or globals is
  over an ascending index assigned by section 3.2 or over declaration order.
- The level of one build MUST NOT change the `drogen check` diagnostics, the `check`
  exit code, the `query` record, or the `lint` output of the same source. The optimizer
  runs after validation and never repairs, removes, or reorders a diagnostic.

## 3. Deterministic SSA Core IR

### 3.1 Why an internal SSA form

The Core IR is in A-normal form with structured control flow and named locals, so a value
that crosses a join point travels through a local. That is exactly what makes the #72
rewriter blind: two writes of the same value to one local reach a join, and a local that is
written once and read once carries no information about which definition reached which use.

The optimizer therefore converts a function body into a static single assignment form,
performs every transformation there, and converts the result back to the structured Core IR
at the end of the pipeline. The serialized form never changes, so both backends and the
validator of `docs/CORE_IR.md` section 6 see the same IR they see today.

### 3.2 CFG representation

A function body is lowered into a control flow graph of blocks:

| Record | Fields |
| --- | --- |
| `ssa-block` | A dense index, an optional region tag, a parameter list of `ssa-value`s, an instruction list, and one terminator. |
| `ssa-term` | One of jump (to a block, with one incoming value per target parameter), branch (a condition value, then a jump, then a jump), return (one value), unreachable, and trap. |
| `ssa-instr` | One Core IR instruction with value operands and one result `ssa-value`, its effect metadata of section 3.5, and its source span of section 3.6. |
| `ssa-value` | A dense index, a type, a defining instruction or parameter, and a use list. |
| `ssa-fn` | The original function node, the block vector, the entry block index, the region tree, and the analysis caches. |

Rules:

- Block indices are assigned by the first-appearance order of the blocks in a pre-order walk
  of the structured body that visits an `if` arm after its condition, a `then` arm before
  its `else` arm, and a `loop` body before its back edge. This order is a total order on
  the blocks of one function and is independent of any hash table.
- Value indices are assigned in the same walk, in instruction order, with the value of a
  block parameter numbered at its block entry.
- The entry block is block index 0. A block with no predecessor other than itself is
  unreachable and is kept in the graph until P7, so that P1 to P6 see one shape.
- A block terminator is the only instruction that transfers control. The Core IR
  structures `if`, `block`, and `loop` disappear from the graph and survive only in the
  region tree.
- A local of the source function becomes one `ssa-value` per definition plus, where the
  region tree requires it, block parameters. A parameter of the function is an
  `ssa-value` defined at entry.

### 3.3 Dominance tree and dominance frontiers

P1 computes, once per function, the following and caches them on the `ssa-fn`:

| Analysis | Definition | Requirement |
| --- | --- | --- |
| Reachability | Block B is reachable when a path from the entry block reaches it. | Computed by a worklist over block index order. |
| Reverse post-order | A topological order of the acyclic part of the CFG. | The order MUST be the deterministic one produced by a worklist that pushes successors in ascending block index. |
| Immediate dominator | The last strict dominator of each reachable block, computed by the standard iterative intersection of predecessors over the reverse post-order. | Iterates until no immediate dominator changes; the number of iterations is recorded in the statistics of section 7.2. |
| Dominator tree | The immediate dominator of each block as a parent link. | Enables the "A dominates B" query in `O(1)` with an entry and exit stamp of a pre-order walk over the tree. |
| Dominance frontier | For a block B that has two or more predecessors, the set of blocks where a definition of B's values is incomplete. | Stored as an ascending block index list, never as a set with unspecified iteration order. |

No pass may recompute the dominator tree while a transformation is in flight; a pass that
creates or deletes an edge marks the analysis stale and the pipeline recomputes it before
the next pass runs.

### 3.4 Canonical block-parameter form

**The canonical merge form of this specification is a block parameter, not a phi node.**
Every block carries an ordered parameter list, and every incoming edge supplies exactly one
value per parameter.

Justification, in the order that decided it:

1. **It matches the Core IR that has to be re-emitted.** `docs/CORE_IR.md` section 4.6 keeps
   a branch value-free on purpose: a value that reaches a join point is written to a local
   before the branch. A phi node names a source instruction at the join and would have to
   be turned back into a local write on every predecessor edge anyway; a block parameter is
   already that edge's write, so re-emission is a direct reading of the parameter list.
2. **It survives WebAssembly MVP structured control flow.** A phi is a stack-shape
   obligation at the target label that WebAssembly MVP cannot express, because a branch
   carries no values. A block parameter becomes an explicit local write on the branch,
   which is the shape both emitters of `docs/BACKEND_WASM.md` and
   `docs/BACKEND_NATIVE.md` already produce for a branch.
3. **It has no lost-copy or swap problem.** Phi nodes require the parallel copy of all phi
   operands at once. Block parameters localize the same copy to one edge and one parameter
   list, so SSA destruction of section 4.9 is edge-local.
4. **It is a total order with no ambiguity.** The parameter list is ordered, so two runs
   over the same input produce the same list and the same serialized text in the IR dump of
   section 7.3.

Rules for the block-parameter form:

- The entry block MUST have no parameters.
- A reachable block with exactly one predecessor MUST have no parameters; its values are
  inherited from that predecessor, and any parameter on a single-predecessor block is a
  well formedness failure of P9 that MUST be removed by P1 rather than reported.
- A reachable block with two or more predecessors has one parameter per source local that
  is live at its entry and at least one distinct incoming value. Unused parameters are
  removed before P9.
- Parameters of one block are ordered by the ascending block index of the first predecessor
  that supplies a value for them; a parameter contributed by several predecessors takes the
  position of its lowest predecessor index. Ties are impossible because a parameter is
  identified by its source local, so the source declaration order of the function breaks
  one.
- A jump to a block supplies values positionally, matching the parameter list length. A
  mismatch is an internal failure of the pass that produced it and MUST be reported as
  `DRG-E3007` (section 7.1).
- A `return`, `unreachable`, and a branch to a block with no parameters supply no values.
- Self-parameterization is forbidden: a parameter's incoming value on an edge from the
  block itself is the parameter of the previous iteration, exactly as a loop-carried value
  behaves in the Core IR, and P1 MUST create the parameter for it rather than dropping the
  edge.

### 3.5 Effect, capability, and fuel metadata

Every `ssa-instr` carries the effect information the passes need, derived once in P1 from
the table of `docs/CORE_IR.md` section 4.7 and the declarations of the module:

| Flag | True when | Used by |
| --- | --- | --- |
| `pure` | The instruction has no effect, may not trap, and reads no memory that a write could change. | P3, P5, P7 |
| `trapping` | The instruction may abort through a checked failure: `div`, `rem`, a trapping conversion, `unreachable`, and an instrumented fuel tick. | P3, P6, P7 |
| `reads-memory` | `load`, `field-get`, `array-get`, `tag-get`, `global-get`. | P5, P6 |
| `writes-memory` | `store`, `field-set`, `array-set`, `global-set`. | P5, P6 |
| `allocating` | `alloc`, `region-push`, `region-pop`, `closure-make`. | P5, P6, P7 |
| `barrier` | Any call whose declared effect set contains `io` or `ffi`, any `unsafe` operation of #181, any atomic operation of #188, and an instrumented fuel tick. | P5, P6 |
| `effect-set` | The declared effect set the instruction itself reports, as the union rule of `docs/CORE_IR.md` section 5.3 computes it. | P6, P7 |
| `fuel-tick` | Set on the instrumented tick instruction of `src/opt/fuel.lisp` only. | P4, P6, P7 |

Rules:

- The metadata is a function of the instruction head and the module declarations only. It
  MUST NOT depend on the level, on the pass in flight, or on the statistics.
- A `call-indirect` is a barrier unless its callee atom carries a statically known function
  type whose declared effect set is `pure` and the atom is a `fn-ref` of a known function,
  in which case it is treated exactly like the direct call to that function.
- The unknown-effect rule of section 5: an instruction whose effect metadata cannot be
  determined from the module MUST be treated as a barrier, a write, and a trap at once.
  Git-style conservative rules are the only safe default; a pass never assumes purity it
  cannot prove.

### 3.6 Source span preservation

Spans are the contract of `docs/DEBUG_INFO.md` section 2 and of the traceback of
`docs/DIAGNOSTICS.md` section 8. Every `ssa-instr` therefore keeps the span of the Core IR
node it was produced from, and no pass may invent one:

| Situation | Span rule |
| --- | --- |
| An instruction copied unchanged | The span of the source instruction is kept, field for field. |
| An instruction rewritten to an equivalent one | The new instruction takes the span of the instruction it replaces, as `opt-make-list-node` in `src/opt/optimize.lisp` already does. |
| A value substituted for a use | The use keeps its own span; the substituted value keeps the span of its definition. |
| A block parameter | The span of the lowest-index predecessor terminator that supplies it. |
| An instruction removed by DCE | Its span is removed with it and nothing moves into the gap. |
| An instruction of an inlined callee | The span of the callee's instruction, recorded as the span of the call site's source unit as well, so a trap in an inlined body resolves to the source line of the callee instruction. |
| A Core IR node with no span | The span of the enclosing function node, and the enclosing function node's span when that one is absent too. |

The optimized source map of a build at `-O1` and above is computed from the surviving
instructions in their post-optimization order, because the mapping of
`src/sourcemap.lisp` is derived from the emitted artifact. An implementation MUST NOT
recompute a span from the surface text at any level.

### 3.7 SSA to structured re-emission

The pipeline is a closed loop over the existing structured form, so the CFG never becomes
irreducible:

- **Region tree.** P1 records, for every block, the `block` or `loop` region it belongs to,
  as a tree that mirrors the nesting of the source body. The tree is a record on the
  `ssa-fn` and is preserved by every pass.
- **Structured edges only.** A pass MUST NOT create an edge that breaks the region tree.
  Two cases arise in practice. (a) Inlining a callee that returns from nested structure
  creates one new exit edge, and P4 models it as one new `block` region around the inlined
  body at the call site, which is expressible with the existing `block` form and one `br`
  per return. (b) A loop rotation or tail duplication is out of scope, so no pass needs a
  second entry into an existing block.
- **Refusal is legal.** A pass that cannot apply a transformation inside the region tree
  MUST refuse it and return the input unchanged for that site, and MUST count the refusal
  in the statistics of section 7.2. A refusal is never an error and never a diagnostic.
- **Deterministic re-emission.** P8 walks the region tree in pre-order and writes, for each
  region, the `block` or `loop` form with its blocks' instructions in block index order and
  its terminator as the matching `br`, `br-if`, `return`, `unreachable`, or `if` form. The
  temporary numbering is then renumbered `%t0`, `%t1`, ... in that walk, so the emitted
  function satisfies the deterministic-temporary invariant of `docs/CORE_IR.md` section 6
  and its `locals` member lists temporaries in ascending order.

## 4. Canonical Pass Pipeline and Ordering

### 4.1 Fixed ordering

The pipeline of one build runs the passes in exactly this order, and no other:

```
P0 verify -> P1 ssa -> P2 copy-const -> P3 simplify -> P4 inline
   -> P5 gvn -> P6 licm -> P7 dce -> P8 destroy -> P9 verify
```

- One **round** is P2 through P7, followed by the re-computation of the analyses they
  invalidated. The pipeline runs at most `*opt-max-passes*` rounds of section 4.11 and
  stops as soon as a round changes nothing.
- P0 runs once before the first round and P9 once after the last one. P1 runs once, and P8
  runs once, at the end.
- The order is fixed data, one list per level, and is not computed or sorted at run time.
- A pass MUST NOT reorder the rounds, and no level adds a pass that is not in the table of
  section 2.3.
- P0 verifies the input module with `check-ir-module`, the validator of
  `docs/CORE_IR.md` section 6, and the pipeline is a pure function from a valid module to a
  valid module. A module that fails P0 is rejected before any optimization, with the
  existing diagnostics; the optimizer never repairs a rejected program.

### 4.2 P1 SSA construction

1. Flatten the structured body into blocks and terms, in the walk order of section 3.2.
2. Compute reachability, the reverse post-order, the immediate dominators, the dominator
   tree, and the dominance frontier by section 3.3.
3. Place one block parameter per source local at the blocks that the dominance frontier of
   its defining blocks names, by the rule of section 3.4.
4. Rename: every read of a local becomes the current `ssa-value` of that local, and every
   write creates a new `ssa-value` and updates the mapping for the dominated subgraph.
5. Replace every temporary `%tN` with its defining `ssa-value`, so a temporary that is
   bound once and read once disappears from the value graph.
6. Compute the effect metadata of section 3.5 for every instruction.

The pass MUST NOT change the observable instruction order of any block, MUST NOT remove a
trapping or barrier instruction, and MUST preserve every span.

### 4.3 P2 copy and constant propagation

A sparse, worklist based propagation over the dominator tree:

- A copy is a block parameter whose incoming values are all the same value, or a definition
  whose value is an identity operation the P3 rules name. The copy is replaced by its
  operand at every use, and the definition becomes dead.
- A constant is a `const` binding, a literal operand, or a `global-get` of a global whose
  initializer is a literal and whose `(mut)` marker is absent (`docs/CORE_IR.md`
  section 2.2). Propagation of an immutable global is legal; propagation of a mutable
  global is not.
- A value is constant when every incoming value of its block parameter is a constant with
  the same type and the same bits. A value is `overdefined` as soon as one incoming value
  is unknown, and the parameter is then left alone.
- The propagation MUST NOT fold a trapping instruction of `docs/CORE_IR.md` section 4.7
  into a constant when the fold could suppress a trap, and MUST NOT fold across a barrier.
- The pass is idempotent: a second run on its own output changes nothing.

### 4.4 P3 algebraic simplification and strength reduction

The pass works on one instruction at a time with constants known from P2:

| Rule class | Rewrites | Guards |
| --- | --- | --- |
| Constant folding | The #72 folding set of `docs/SPEC.md` section 2.6 and the opcode table of `docs/CORE_IR.md` section 4.4: integer arithmetic with the WebAssembly wrapping rule of section 5, integer and float comparisons, bool operators, and the total conversions. | Never folds a trapping `div`, `rem`, or `-trunc-` conversion, never folds a float operator that could be inexact at a different precision, and never folds across a barrier. |
| Identity | `x + 0`, `x - 0`, `x or 0`, `x xor 0`, `x * 1`, `x and -1`, `x shl 0`, `x shr-s 0`, `x shr-u 0`, `bool.not (bool.not x)`, and the double negation of a signed integer. | The operand MUST be pure and non-trapping, so the rewrite cannot move or remove a trap. |
| Annihilator | `x * 0`, `x and 0`, `x rem-u 1`, `x rem-s 1`, `x or -1`. | The operand MUST be pure and non-trapping: the rewrite MUST NOT remove a trap that the operand could raise. |
| Reassociation | `(x + c1) + c2`, `(x - c1) - c2`, `(x * c1) * c2`, and the same for `and`, `or`, `xor`, fold into one constant operation. | Integer operations only, both constants of the same type, and only for the wrapping operators. No reassociation of a float operator, because float addition is not associative. |
| Strength reduction | `x * 2^k` becomes `x shl k`; `x div-u 2^k` becomes `x shr-u k`; `x div-s 2^k` becomes the deterministic signed divide by a power of two sequence; `x rem-u 2^k` becomes `x and (2^k - 1)`. | The constant MUST be a positive power of two of the operand width. A signed `div-s` reduction MUST keep the trap on the overflow case (`i32.min` by `-1`) and is refused when the sequence would add more instructions than the level allows. |
| Branch selection | `if #t` and `if #f` collapse to their taken arm, as #72 does. | Both arms stay type checked; the discarded arm is removed by P7 only when it has no effect and no trap. |
| Reuse of a computed identity | `x eq x`, `x ne x` for an integer, `x le-s x` and `x ge-s x` for an integer. | The operand MUST be pure and non-trapping; a float operand is never rewritten this way because of `NaN`. |

Strength reduction is the "fold only" boundary of the `-O1` row in section 2.3: at `-O1`
the pass applies the first, second, sixth, and seventh rows and nothing else.

### 4.5 P4 deterministic function inlining

Inlining opens a call site of a module-local function whose body is small enough. The
decision MUST be a pure function of the module and the level, so the same call site is
inlined in the same way in every run.

| Input to the cost model | Definition |
| --- | --- |
| `size(f)` | The number of `ssa-instr` and terms in `f`, after P3. |
| `depth(f)` | The longest chain of module-local calls from `f` to a leaf, computed bottom-up over the call graph; a recursive function has `depth` infinity. |
| `site(x)` | The same size measure applied to the call site: the call plus the binding that consumes its result. |
| `budget(L)` | A constant per level: `size(f) <= budget` for the site to be eligible. |

Eligibility rules, all mandatory:

- **Recursion.** A function that is on a cycle of the module call graph, including a direct
  self call, MUST NOT be inlined.
- **Depth.** Inlining MUST NOT create a call chain deeper than the depth it replaced; the
  guard is `depth(f) <= depth(entry) + 1`, and a chain of more than 8 inline levels from
  one root is refused.
- **Fuel.** A function that contains a `fuel-tick` instruction MUST NOT be inlined unless
  the tick is emitted at the inline site, so that the tick count of section 5 is
  unchanged. A build with `--max-fuel` therefore keeps one tick per inlined call.
- **Effects and capabilities.** A callee whose declared effect set is not a subset of the
  caller declared set MUST NOT be inlined. A callee that carries the `io`, `ffi`, or
  `panic` tag MAY be inlined when the caller declares that tag, and the inlined body keeps
  its instructions unchanged. No inlining may introduce an effect into a `pure` function.
- **Frame.** A callee with more parameters, locals, or return values than the fixed
  inline budget of the implementation MUST NOT be inlined, so the inline expansion cannot
  grow the frame of the caller beyond a fixed bound. The bound is a named constant in
  `src/opt/inline.lisp` and is reported in the statistics.
- **Capability tokens.** Inlining MUST NOT move a capability-gated call out of a function
  whose export declaration carries the matching token of `docs/CAPABILITIES.md` section 2
  above the boundary that holds it. Concretely, a callee that calls an `io` or `ffi`
  import MUST NOT be inlined into a caller that is not itself exported with the matching
  token.
- **Size guard at `-Os`.** An inlining that increases the estimate of the total function
  size is refused.
- **Barriers.** A callee whose body contains an `unsafe` operation of #181 or an atomic of
  #188 MAY be inlined only when its own body is single block and has no branch, so that no
  ordering rule could be affected by the move.

Transformation rules:

- The callee body is copied into the caller, the parameters are bound to the argument
  `ssa-value`s, and the caller local write of the result is replaced by the returned value.
- Every return of the callee becomes a jump to one new inline exit block that P4 creates as
  a `block` region at the call site (section 3.7).
- The inline is a single-entry, single-exit region; no other control edge is created.
- The order of the call arguments and of the statements around the site MUST be preserved.
- Each inline is counted in the statistics, and a refusal is counted separately with its
  reason.

### 4.6 P5 global value numbering and CSE

Value numbering runs over the dominator tree in the reverse post-order of section 3.3, and
reuses a value that is available along every path to the use:

- Two instructions are congruent when they have the same head, the same operand value
  numbers, the same result type, and the same effect metadata. Congruence is
  value-based, not text-based.
- Available expressions are killed by any instruction with `writes-memory` or `barrier`, so
  a numbering computed before a store or a call is not used after it. A numbering of a
  `load` or a `global-get` is killed by any write, and a numbering of an `alloc` is never
  reused because two allocations are two objects of `docs/CORE_IR.md` section 3.5.
- A trapping instruction is available only in the block where it is already executed, so
  CSE MUST NOT eliminate a trap of a later block, and MUST NOT introduce a trap on a path
  that did not have it.
- A congruent pair is merged by redirecting the later instruction's uses to the earlier
  value; the later instruction becomes dead and P7 removes it.
- The pass is idempotent and does not change the instruction order of any block.

### 4.7 P6 natural loop detection and LICM

Loops come from the structured `loop` regions of the region tree, and P6 also detects the
natural loops of the CFG as a cross-check:

1. A loop header is a block that dominates itself through one back edge. The loop body is
   the set of blocks that reach the back edge source without leaving the dominance
   relation. Both the region tree and the natural loop of the CFG MUST agree; a
   disagreement is an internal failure reported as `DRG-E3007`.
2. A loop is a candidate for motion when it is a `loop` region of the Core IR, which is
   the only shape a `recur` of `docs/SPEC.md` section 4.7 can produce today.
3. An instruction inside a loop is loop-invariant when every operand is a constant or
   defined outside the loop, and the instruction head is pure and has no side effect.

Motion rules, and the guards that make them sound:

- **Effect guard.** An instruction with `writes-memory`, `allocating`, or `effect-set` that
  is not `pure` MUST NOT be moved. A `load` MAY be moved only when no instruction with
  `writes-memory` or `barrier` exists anywhere in the loop body; otherwise the load may
  read a different value on a later iteration and MUST stay.
- **Trap guard.** A trapping instruction MUST NOT be hoisted unless the block that would
  receive it dominates the loop body and the block is guaranteed to execute on every entry
  to the loop. Hoisting a trap above the loop changes the trap order of section 5 and is
  forbidden. The only exception is a trap that P2 proved unreachable for the constant
  operands, which is a trap the spec already removes.
- **Fuel guard.** A `fuel-tick` MUST NOT be moved, hoisted, or duplicated. The tick count
  of one iteration is fixed by `src/opt/fuel.lisp` and is an observable quantity.
- **Barrier guard.** The loop must be free of `barrier` instructions for any motion to be
  considered, except for motion of an instruction that is itself proved pure and
  non-trapping with operands defined outside the loop.
- **Region guard.** The destination block is the unique preheader, which P6 creates as one
  new `block` region immediately before the `loop` only when the preheader does not
  already exist and the guard of section 3.7 holds. Creating a preheader MUST NOT change
  the observable instruction order of the loop entry.
- **Size guard at `-Os`.** Motion that would need a preheader spanning more than the size
  of the loop body is refused.

### 4.8 P7 dead code elimination and unreachable function elimination

Instruction level, at every optimizing level:

- An instruction whose result has no use and whose metadata is `pure` and not `trapping`
  is removed, which is the #72 dead temporary rule applied to SSA values.
- A block that is unreachable from the entry block is removed with its instructions, and so
  is a `block` or `loop` region whose body became empty.
- A block parameter with no use is removed, and the matching argument is dropped from every
  incoming edge; a block that is left with a single predecessor loses its parameters by
  section 3.4.
- An instruction MUST NOT be removed when it is `trapping`, `writes-memory`, `allocating`,
  a `barrier`, or a `fuel-tick`, whatever its result use count is. A discarded `unit`
  binding of a call is therefore kept exactly as `docs/CORE_IR.md` section 4.8 requires for
  an expanded `defer`, and so is the read of a deferred cleanup's result.

Function level, at `-O2` and `-Os` only:

| Root | Rule |
| --- | --- |
| Exported function | Every name in the `exports` member of the module is a root, in declaration order. |
| FFI root | Every function reachable from an `ffi` import or export boundary, and every function named by a capability token in the sense of `docs/CORE_IR.md` section 5.4, is a root. |
| Address taken | Every function named by a surviving `fn-ref` instruction is a root, and so is the function type it is used at. |
| Indirect call | A `call-indirect` marks every function whose type is compatible with the callee atom type as a root, because the target is not statically known. |
| Retention marker | A function whose name begins `__drg_` is a runtime entry point and is a root. |
| Fuel global | A metered build keeps the fuel global and every instruction that touches it. |

The pass removes every function of the `fns` member that is not a root and is not reachable
from a root, together with its `locals` entry, in one deterministic sweep in declaration
order. Removal MUST NOT change the order of the surviving members, MUST NOT renumber a
global, and MUST NOT remove an `imports`, `types`, or `globals` member that a surviving
function still names.

### 4.9 P8 SSA destruction and parallel copies

P8 turns the graph back into the structured form of `docs/CORE_IR.md` section 4.6:

1. **Materialization.** Each block parameter that is still live at the end of P7 becomes a
   source local of the function, with the type of the parameter. The name is a fresh
   deterministic name that cannot collide with a source local: `__drg_ssa_N` with `N` the
   parameter value index, which keeps the `__drg_` namespace of `src/opt/fuel.lisp` and is
   outside the surface naming style.
2. **Parallel copy.** On each incoming edge the parameters of the target block form one
   parallel copy whose sources are the incoming values. The copy is written into the
   predecessor block before its terminator as a sequence of `let` bindings, one per
   parameter, in parameter order.
3. **Ordering within the copy.** The copies of one edge are emitted in a dependency order:
   a copy whose source is the target of another copy of the same edge is emitted first. A
   cycle is broken with one fresh temporary, in the ascending parameter index order, so the
   result is deterministic. This is the only place where a copy order can matter, and the
   rule is total.
4. **Re-emission.** The region tree is walked in pre-order and the forms of section 3.7 are
   written. Instruction order inside a block is the block index order of P1, unchanged by
   P2 to P7 except by removal.
5. **Renumbering.** Temporaries are renamed `%t0`, `%t1`, ... in the emission order of the
   Core IR validator of `docs/CORE_IR.md` section 6, and the `locals` member is written in
   the same order. A parameter or local of the source function keeps its original name.

### 4.10 P9 output verification

P9 runs three checks and reports `DRG-E3007` (section 7.1) on the first failure:

1. The re-emitted module passes `check-ir-module`, the validator of `docs/CORE_IR.md`
   section 6, which covers the deterministic temporary numbering, the terminator rules, the
   effect soundness rule, and the layout rule.
2. Every source local of the input that is written reaches the same set of uses, and the
   effect set of every function is a subset of its declared set (a second reading of the
   subset rule of `docs/CORE_IR.md` section 5.3).
3. The re-emitted module is a fixed point of one identity re-run: optimizing at the same
   level twice produces the same text, which is the determinism check of section 5.

### 4.11 Fixed point and iteration caps

- The round cap is `*opt-max-passes*` = 4, the value `src/opt/optimize.lisp` already
  defines. It is named once and read by every level.
- A round stops the pipeline as soon as it changes nothing, exactly as the #72 loop does.
- A pass that hits an internal limit refuses the transformation and counts the refusal; it
  MUST NOT raise an error, and the pipeline MUST still emit a correct module.
- Reaching the cap with changes still pending is not an error and produces no diagnostic.
  The pipeline emits the module of the last completed round.
- Every cap named in this document is a named constant, appears in the statistics record
  of section 7.2, and is covered by a conformance test of section 9.1.

## 5. Soundness, Determinism, and Semantic-Preservation Invariants

Every pass of section 4 MUST satisfy all of the following. A conformance test of
section 9.1 names each invariant by its identifier.

| ID | Invariant |
| --- | --- |
| INV-1 | **Wrapping integer arithmetic.** No rewrite may change a bit of a wrapping result. An identity or annihilator rewrite is applied only when the operand is pure and non-trapping, so a rewrite never turns a trap into a value or a value into a trap. |
| INV-2 | **Trap ordering.** The order in which traps may fire, and the set of paths that reach a trap, is unchanged. A trap is never deleted, never duplicated, never moved before a trap that preceded it, and never hoisted above a guard that used to run first. |
| INV-3 | **Float semantics.** No float operator is folded, reassociated, or rewritten by an identity that fails for `NaN` or a signed zero. `x * 1.0`, `x + 0.0`, and `x eq x` are never rewritten for a float operand. |
| INV-4 | **Fuel accounting.** A metered build ( `--max-fuel` ) charges exactly the same number of ticks at every level for every input. Because `instrument-ir-fuel` ticks every function entry and every loop head, the optimizer runs on the instrumented module when a budget is given, and a `fuel-tick` is a barrier that no pass may move, duplicate, or remove. |
| INV-5 | **Effect soundness.** The required effect set `N(f)` of every function after optimization is a subset of its declared set `D(f)`, and no pass introduces an effect the declaration lacks. |
| INV-6 | **Memory and volatile barriers.** No rewrite crosses a `writes-memory` instruction, and no value numbered before a write is reused after it. A `load` is never hoisted above a store or a barrier. |
| INV-7 | **IO and FFI barriers.** A call whose effect set contains `io` or `ffi` is a barrier: no instruction before it may move after it and none after it may move before it, at any level. |
| INV-8 | **Atomic and unsafe barriers.** An atomic of #188 and an `unsafe` operation of #181 are barriers regardless of their memory order, because a `relaxed` operation still constrains reordering of the surrounding atomics. |
| INV-9 | **Allocation identity.** Two `alloc` or `closure-make` results are never merged, never eliminated when the region escapes, and never hoisted out of a loop. A `region-push` and `region-pop` pair is never reordered, separated, or removed. |
| INV-10 | **No new form.** The optimizer emits only the Core IR forms of `docs/CORE_IR.md` section 4.7. No phi node, no new opcode, no new effect tag, and no new instruction head is added to the serialized IR. |
| INV-11 | **Determinism.** Two runs over one input, at one level, on any host, produce the same bytes, the same statistics record, and the same IR dump. No pass reads the clock, the environment, the file system, or a hash table iteration order. |
| INV-12 | **Byte-for-byte reproducibility of `-O0`.** A build with no level flag and a build with `-O0` emit the bytes, the cache key, the diagnostics, and the exit code of `main` before #189. |

## 6. Interaction With Related Specifications

### 6.1 Bounds check elimination and escape analysis (#190)

Issue #190 consumes the analyses of section 3 and MUST NOT modify the SSA form itself:

- P1 records, per function, the dominator tree, the natural loops, and the value graph, and
  exposes them as one read-only query record on the `ssa-fn`.
- A #190 pass reads that record and inserts or removes a bounds check, an `array-len`
  guard, or an allocation site. It runs after P4 and before P5 in the schedule of a level
  that enables it, and it MUST register its own counters in the statistics record of
  section 7.2.
- The #190 pass MUST obey the guards of section 4.7 for anything it moves, and the effect
  and trap invariants of section 5 unconditionally.

### 6.2 `defer` cleanup edges (#179)

- A `defer` never reaches the optimizer: `docs/CORE_IR.md` section 4.8 expands it in
  lowering, and the optimizer sees only the expanded instruction sequence.
- The expansion of an exit edge is a sequence of `unit` bindings whose results are
  discarded. P7 MUST keep every instruction of such a sequence that is not `pure`, which is
  the rule section 4.8 states for a discarded `unit` binding. A cleanup call is not removed
  by any level.
- The saved return local of the expansion is a real local. P1 promotes it like any other
  local, and P4 MUST NOT drop the copy that saves the return value before the expanded
  cleanup runs, because the cleanup sequence may not overwrite it.
- Inlining over a `defer`-expanded callee body is legal only when the callee has no
  duplicated exit edge, which is the single-exit rule of section 4.5.

### 6.3 `unsafe` operations (#181)

- An operation that the checker of `docs/CAPABILITIES.md` section 8.2 requires an `unsafe`
  tag for is a barrier of section 3.5.
- An `(unsafe ...)` block of `docs/CAPABILITIES.md` section 8.3 lowers, if it survives
  lowering, to the instructions it contains. The block boundary is recorded on the
  instructions it contains as the barrier flag, so the optimizer never reorders an
  operation of the block across the boundary.
- Inlining a callee that contains an unsafe operation follows the single-block rule of
  section 4.5.

### 6.4 Atomic orderings as barriers (#188)

- Every atomic operation of #188 is a barrier at every level, including a `relaxed` one,
  because a compiler that reorders two atomics breaks the ordering contract of the pair
  even when neither is `seq_cst`.
- A `seq_cst` atomic additionally forbids moving any memory instruction across it. The
  metadata of section 3.5 marks such an instruction `barrier` and `writes-memory` at once.
- P6 MUST NOT hoist an atomic out of a loop, and MUST NOT sink one. A loop that contains
  an atomic has no candidate instruction that may cross it.

### 6.5 Debug information spans (#192)

- The span rules of section 3.6 are the contract `docs/DEBUG_INFO.md` section 2 relies on.
  A build with `--debug` MUST be able to resolve a machine offset to the span of the Core
  IR instruction that produced it at every level.
- An inlined instruction carries the span of the callee instruction, so a debug record of
  an inlined body names the callee source unit. A build with `--debug` therefore records
  the call site span as well (section 3.6), which is the seam #192 needs for an inlined
  frame; leaving the inlined frame reconstruction out is a documented non-goal of
  `docs/DEBUG_INFO.md` section 1.
- `--debug` bypasses the build cache at every level, exactly as `docs/DEBUG_INFO.md`
  section 2 requires.
- The source map of `docs/DIAGNOSTICS.md` section 8 and the trap traceback of that section
  keep working at every level: the surviving instruction keeps its span, and the optimized
  map is derived from the emitted artifact.

### 6.6 Other documents

- The validator of `docs/CORE_IR.md` section 6 whose invariant P9 re-checks.
- The effect lattice of `docs/CORE_IR.md` section 5 and the capability tokens of
  `docs/CAPABILITIES.md` section 2.
- The concurrency model of `docs/CONCURRENCY.md` does not exist on `main`; when it lands,
  an actor message send or receive is a barrier of section 3.5, and the scheduling of
  `docs/CONCURRENCY.md` section 4.1 is unaffected because determinism is preserved by
  INV-11.
- The ABI of `docs/ABI.md` is untouched: the optimizer changes no calling convention, no
  layout, and no symbol name, and the `__drg_` local names of section 4.9 are internal to
  the function frame.

## 7. Planned Diagnostics and Reporting Contract

### 7.1 Planned diagnostic codes

The codes of this section are **planned (#189) and are not registered in
`docs/DIAGNOSTICS.md`**. They MUST NOT be emitted by `main`, and no file of `src/` names
them today. They become registered only when issue #189 lands and adds them to the
registry of `docs/DIAGNOSTICS.md` section 4.3 and to the coverage matrix of
`docs/DIAGNOSTICS.md` section 4.8.

| Code | Name | Stage | Condition |
| --- | --- | --- | --- |
| `DRG-E3007` | `optimizer-invariant-violation` | `opt` | A pass produced an internal shape its own contract forbids: a block parameter list whose length disagrees with an incoming edge, a loop header disagreement between the region tree and the natural loop, or a P9 check failure. Never raised for a rejected user program, which the validator rejects first with its own code. |
| `DRG-E4003` | `determinism-verification-failure` | `opt` | Reused from the reserved code of `docs/DIAGNOSTICS.md` section 4.4. Raised when the identity re-run of P9 of section 4.10 produces different text from the first run. |

Rules:

- Both codes are internal compiler failures, not user errors. A build that raises one MUST
  exit 1 and MUST NOT write an artifact, exactly as a rejected build does.
- No level change, no flag, and no source program may cause `DRG-E3007` or `DRG-E4003`
  except through a genuine optimizer defect.
- A refusal of section 3.7 is not a diagnostic. A pass that refuses a transformation
  leaves the module correct and reports nothing.
- The codes keep the subsystem digit convention of `docs/DIAGNOSTICS.md` section 4: `3` is
  the IR and checker subsystem, and `4` is the backend and determinism subsystem.
- A future numeric decision is allowed to differ, but the two conditions above MUST have a
  registered code before any implementation of a pass that can detect them is merged.

### 7.2 Pass statistics

A build at any level MAY report one statistics record through the new flag
`--opt-stats`, accepted by `build`, `run`, and `test`. The record is one JSON object or one
S-expression, selected by the same `--diag-format json|sexp` option the other commands
already use, written to the out stream, and it MUST NOT change the exit code.

| Field | Type | Meaning |
| --- | --- | --- |
| `level` | string | One of `O0`, `O1`, `O2`, `Os`, the canonical level text of section 2.4. |
| `rounds` | integer | How many rounds of section 4.11 ran. |
| `passes` | array | One object per pass that ran, in the order of section 4.1. |
| `passes[].id` | string | `P0` to `P9`. |
| `passes[].name` | string | The pass name of the section 2.3 table. |
| `passes[].changed` | integer | How many rewrites the pass applied. |
| `passes[].refused` | integer | How many transformations the pass refused under section 3.7. |
| `passes[].counter` | object | The pass counters, keys fixed by the pass and sorted by key. |
| `totals` | object | The sum of the `changed` and `refused` fields and the caps of section 4.11, in sorted key order. |

Rules:

- The key order of every object is fixed and sorted; the array of `passes` is in pipeline
  order, never sorted by name.
- Floating point numbers MUST NOT appear, so two hosts cannot disagree on formatting.
- The record is a pure function of the module, the level, and the caps, and MUST be
  identical byte for byte between runs.
- A build with no `--opt-stats` writes nothing extra, and the flag does not participate
  in the cache key because it changes no emitted byte.
- `-O0` reports `rounds` 0 and an empty `passes` array. It never reports a counter it did
  not compute.

### 7.3 IR dump

A new flag `--dump-ir` on `build`, `run`, and `test` writes the canonical Core IR text of
the module at one of four points:

| Value | Point in the pipeline |
| --- | --- |
| `input` | Before P0, which is the lowered module of `lower-module`. |
| `ssa` | After P1 and P2, in the internal SSA form of section 3. |
| `post` | After P9, which is the module both backends would receive. |
| `all` | All three, separated by a form-feed-free `; --- ` banner line naming the point. |

Rules:

- The dump is deterministic text, one form per line, in the printer style of
  `src/printer/`, with no host path, no timestamp, and no address.
- The `input` dump of an `-O0` build MUST equal the `post` dump of the same build.
- The dump is written to the out stream, and `--dump-ir` does not participate in the cache
  key.
- A dump is a development surface: it MUST NOT be parsed by any other tool, and its exact
  text may change in a patch release as long as it stays deterministic.

## 8. Benchmark Plan

Every benchmark runs on both backends of `docs/ABI.md` section 0, with one process per
configuration, and reports the four metrics of the table for the four levels.

| Metric | Definition | Method | Gate |
| --- | --- | --- | --- |
| Runtime speed | Wall time of one run of a fixed benchmark program, and the deterministic operation count the program reports itself | Median of 9 runs after one warm-up, per level, per backend | `-O2` MUST NOT be slower than `-O1`, and `-O1` MUST NOT be slower than `-O0` beyond the noise floor |
| Wasm size | Byte length of the `.wasm` artifact | Exact file length | `-Os` MUST NOT be larger than `-O2` on any benchmark, and `-O2` MUST NOT be larger than `-O0` on the aggregate |
| C99 size | Byte length of the `.c` artifact | Exact file length | Same rule as the Wasm size |
| Compile time | Wall time of `drogen build` from a cache miss, per level | Median of 5 runs | `-O2` MUST stay within 3 times the `-O0` compile time on every benchmark, and `-Os` within 3 times |

Additional gates:

- **Bit-exact parity.** The four levels MUST produce the same program output for every
  benchmark, including the trap message and the trap position when a benchmark traps on
  purpose. A level that changes any byte of the program output is a defect, not a win.
- **Reproducibility.** Two builds of one benchmark at one level are compared byte for byte,
  in separate processes, in separate working directories, and with the cache disabled.
- **Metered parity.** One benchmark is built with `--max-fuel` at all four levels and MUST
  consume exactly the same number of ticks at every level, per INV-4.
- **Benchmark set.** The set is checked in under `tests/bench/`, holds between 8 and 16
  programs, and covers: a tight integer loop, a recursive function, a small function called
  in a loop, a struct-heavy access chain, a bounds-checked array walk, an immutable global
  chain, a string and bytes view walk, an io call inside a loop, and one program that
  traps on purpose.
- **Recording.** The benchmark report is a table with one row per benchmark and one column
  group per level, generated by a script in `scripts/`, and it MUST NOT be checked in with
  host paths or timestamps.

State of the benchmark set on `main`: `tests/bench` holds four programs today
(`int-loop`, `sum-calls`, `cse-chain`, and `trap-div`), which cover the tight integer
loop, the small function called in a loop, the repeated pure expression, and the program
that traps on purpose. The remaining categories of the list above are not checked in yet,
so the set is below the eight program floor of this section, and the compile time metric
is reported by hand rather than by a checked in harness.
`scripts/opt-benchmark.lisp` prints the Wasm and C99 byte length of every program at
`-O0` and `-O2`, the result the program computes, and the milliseconds of one fixed count
of calls, and it fails its own parity line when the two levels disagree on a result.
`tests/opt-tests.lisp` pins the size gate over the same fixtures.

## 9. Conformance Test Plan and Roadmap

### 9.1 Conformance tests

Each test is one assertion family over one or more levels. The names are normative for the
`tests/` file that implements them and for the roadmap gate that requires it.

| ID | Test | Levels | Passes or invariant it pins |
| --- | --- | --- | --- |
| OPT-1 | A program produces the same output at `-O0`, `-O1`, `-O2`, and `-Os`, on both backends. | all | Whole pipeline soundness |
| OPT-2 | `-O0` and a build with no level flag emit identical bytes and one cache key. | `-O0` | INV-12, section 2.4 |
| OPT-3 | The build cache stores a distinct artifact per level, and a hit at one level never serves another level. | all | Section 2.4 |
| OPT-4 | A wrapping overflow, a signed division overflow, and a remainder by zero keep their exact result or trap at every level. | all | INV-1, INV-2 |
| OPT-5 | Trap ordering: a program with two possible traps traps on the same one, at the same source span, at every level. | all | INV-2 |
| OPT-6 | A metered build consumes the same number of ticks at every level, including with a callee that is eligible for inlining. | all | INV-4 |
| OPT-7 | An `io` call inside a loop is executed the same number of times at every level, and nothing from the loop is hoisted across it. | all | INV-7, section 4.6 |
| OPT-8 | A store in a loop body blocks the motion of a load of the same location, at every level. | `-O2`, `-Os` | INV-6, section 4.7 |
| OPT-9 | A recursive function is never inlined, and the inlining chain never exceeds the depth cap. | `-O2`, `-Os` | Section 4.5 |
| OPT-10 | A dead pure binding and an unreachable block disappear at `-O1`; a dead effectful or trapping binding survives at every level. | `-O1`, `-O2`, `-Os` | Section 4.8 |
| OPT-11 | An exported function and a function named by a surviving `fn-ref` survive unreachable function elimination, while a function that is reachable from nothing is removed. | `-O2`, `-Os` | Section 4.8 |
| OPT-12 | An atomic operation and an `unsafe` operation are barriers: no instruction crosses them at any level. | all | INV-8, section 6.4 |
| OPT-13 | The statistics record is identical byte for byte between two runs of one level and carries no float. | all | INV-11, section 7.2 |
| OPT-14 | The `input` dump of an `-O0` build equals its `post` dump, and every dump is free of host paths and timestamps. | `-O0` | Section 7.3 |
| OPT-15 | P9 fails with `DRG-E3007` when an injected pass produces a block with a parameter count that disagrees with an incoming edge, and the build writes no artifact. | test only | Section 7.1, section 4.10 |
| OPT-16 | Every span of every surviving instruction resolves to a source position at every level, and an inlined instruction resolves to the callee source unit. | all | Section 3.6, section 6.5 |

### 9.2 Roadmap

| Phase | Work | Gate |
| --- | --- | --- |
| M1 | The flag, the level keyword, the usage text, and the cache key of section 2, with P0 and P9 only, and a no-op pipeline. | OPT-2, OPT-3, OPT-14 |
| M2 | The CFG, the dominance analysis, block parameters, and re-emission (P1, P8), with no transformation. Internal scaffolding only, see the status note below the table. | OPT-1, OPT-2, OPT-16 |
| M3 | P2, P3, and P7 at `-O1`, and the `optimize-ir-module` compatibility shim of section 1.4. | OPT-4, OPT-5, OPT-10, and the existing `tests/opt-tests.lisp` suite unchanged |
| M4 | P5 value numbering and P6 LICM with the guard set. | OPT-7, OPT-8, OPT-12 |
| M5 | P4 inlining with the cost model and the caps, then the function level elimination of section 4.8. | OPT-6, OPT-9, OPT-11 |
| M6 | The statistics, the IR dump, the diagnostics of section 7.1, the benchmark report of section 8, and the `-Os` size guards. | OPT-13, OPT-15, and the benchmark gates |
| M7 | The #190 hooks of section 6.1, opened only after #190 lands. | The conformance tests of #190 |

Status of M2 on `main`: the deterministic CFG builder, the dominance analysis (reachability,
reverse post-order, immediate dominators, the dominator tree stamps, and the dominance
frontiers), the block parameter arity check, the effect metadata of section 3.5, and the
span preservation of section 3.6 are implemented as internal `ssa-` scaffolding in
`src/opt/optimize.lisp` and pinned by `tests/opt-tests.lisp`.

Status of M4 and M5 on `main`: the value numbering and common subexpression elimination
of section 4.6, the inlining of section 4.5 with the `-Os` size guard of section 2.2, the
loop invariant code motion of section 4.7, and the unreachable function elimination of
section 4.8 are implemented in `src/opt/passes.lisp` and pinned by `tests/opt-tests.lisp`.
The four passes are AST rewrites over the structured Core IR guided by the SSA analysis,
like the passes of M3, so the materialized SSA destruction of section 4.9 is still
planned. Every cap of section 4.5 is a named constant in that file, a refusal is counted
and never raised, and a pass that cannot prove a transformation safe leaves the module
unchanged. The `-O2` and `-Os` rows of the schedule are otherwise the `-O1` rows plus
those four passes, and `-O0` still returns the input node itself.

Status of M3 on `main`: the CLI option group of section 2.1 and the cache key of section
2.4 are wired, and `optimize-ir-pipeline` runs the copy and constant propagation of
section 4.3, the constant folding and identity rules of section 4.4, and the dead pure
instruction elimination of section 4.8 over the SSA form of section 3. The pipeline is a
pure function of the module and the level, it re-validates its own output with the output
verification of section 4.10 and returns its input unchanged whenever that check fails,
and `-O0` never enters it, so a build with no level flag is byte for byte the build of the
tree before #189. `optimize-ir-module` keeps its #72 signature, level 0 identity, and
level 1 rewrites unchanged; the pipeline runs that rewrite set first and then the SSA
passes on its result. The re-emission of section 3.7, value numbering, inlining, loop
motion, the whole-module function elimination of section 4.8, and the size guards of
`-Os` are still planned.

Rules for the roadmap:

- A phase registers no optimization of a later phase and enables no level beyond the passes
  it specifies.
- A phase that cannot satisfy its gate does not land, and the level it touches keeps the
  behaviour of the previous phase.
- Each phase updates this document in the same pull request that implements it, replacing
  the "planned" statement of the affected section with the state of the merged tree.

## 10. Cleanroom and Provenance

This specification is original cleanroom work released under `AGPL-3.0-or-later`, the
license of every tracked file of this repository. It contains no third-party source code,
no pass table copied from another compiler, and no diagnostic table copied from another
project.

The mechanisms are described here in the author's own words and were chosen from the
published literature of compiler construction only:

- static single assignment form with block parameters, dominance frontiers, and sparse
  conditional constant propagation;
- dominance tree based value numbering and common subexpression elimination;
- natural loop detection, the dominance relation of a loop header, and loop-invariant code
  motion with its trap and effect guards;
- bottom-up inline heuristics with a size cost model and recursion, depth, and frame caps;
- reachability based dead code and dead function elimination over a call graph rooted at
  the module boundary.

No identifier, comment, or sentence of this document is copied from any other project.
The concrete names of this document (`ssa-block`, `ssa-value`, `ssa-fn`, `__drg_ssa_N`,
`--opt-level`, `--opt-stats`, `--dump-ir`, and the OPT-1 to OPT-16 identifiers) are
original to Drogen and are fixed by this document for the implementation to use.

### Related Documents

- [CORE_IR.md](CORE_IR.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [ABI.md](ABI.md)
- [CAPABILITIES.md](CAPABILITIES.md)
- [CONCURRENCY.md](CONCURRENCY.md)
- [DEBUG_INFO.md](DEBUG_INFO.md)
- [NATIVE_CODEGEN.md](NATIVE_CODEGEN.md)
- [BACKEND_WASM.md](BACKEND_WASM.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [ARCHITECTURE.md](ARCHITECTURE.md)
- [SPEC.md](SPEC.md)
- [ROADMAP.md](ROADMAP.md)
- [CLEANROOM.md](CLEANROOM.md)
