# Drogen Compile-Time Evaluation and Static Assert Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented (#176)** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #176 (Add compile-time evaluation and static assert) |
| Implementation state | Implemented in `src/comptime/eval.lisp`, a surface to surface pass that `src/lower/lower.lisp` runs after monomorphization and before lowering. `(const-fn ...)`, `(comptime expr)`, and `(static-assert cond msg)` are accepted, the deterministic fuel budget and all four `DRG-E7xxx` diagnostics of section 5 are reported, and a module that uses none of the three forms lowers to the byte-identical artifact it produced before. Verified by `tests/comptime-tests.lisp`. |
| Depends on | `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/DIAGNOSTICS.md`, `docs/CLEANROOM.md` |

This document specifies `(const-fn ...)`, `(comptime expr)`, and `(static-assert cond msg)` as
a deterministic, fuel-bounded compile-time evaluation facility. Every form, phase, limit, and
diagnostic named below is a target the implementation of `src/comptime/eval.lisp` satisfies.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`. The rule of `docs/ABI.md` section 0.3 applies: no sentence of this document
MAY be read as a claim that a feature exists.

## 0. Scope and Status Rule

| Item | State |
| --- | --- |
| `(const-fn ...)` declaration form | Implemented (#176), `src/comptime/eval.lisp` |
| `(comptime expr)` expression form | Implemented (#176), `src/comptime/eval.lisp` |
| `(static-assert cond msg)` assertion form | Implemented (#176), `src/comptime/eval.lisp` |
| Deterministic compile-time fuel budget | Implemented (#176), `src/comptime/eval.lisp` |
| Folding of results into static data and globals | Implemented (#176), `src/comptime/eval.lisp` |
| Runtime constant folding of `src/opt/optimize.lisp` | Implemented, issue #72, unchanged |
| Runtime fuel metering of `src/opt/fuel.lisp` | Implemented, issue #96, unchanged |

Compile-time evaluation is a new phase placed between type checking and lowering. It does not
replace the runtime optimizer of issue #72 and does not change the runtime fuel metering of
issue #96. A module that uses none of the three forms MUST compile to the byte-identical
artifact the same module compiled to before this facility existed.

Out of scope for v0.1:

- Compile-time evaluation of `io`, `ffi`, `fs`, or `env` effects.
- Compile-time reflection on types, on module structure, or on the call graph.
- Cross-module compile-time evaluation beyond a `const-fn` that another module imports and
  calls at compile time from a `(comptime ...)` context (section 2.4).

## 1. Goals and Invariants

### 1.1 Determinism

Every compile-time evaluation MUST be deterministic. The same source and the same limits MUST
produce the same value, the same diagnostics, and the same emitted artifact on every run, on
every machine, and in every directory. No wall clock reading, host name, process identifier,
path, or random source MAY influence an evaluated value.

### 1.2 Zero runtime cost

A value that compile-time evaluation resolves MUST reach the emitted artifact as a literal, a
static data image, or a global initializer. No helper function, no interpreter call, and no
comptime frame MUST be emitted for a resolved expression. The emitted code MUST be byte-identical
to the code an author would have written by hand with the same literal values.

### 1.3 Fuel-bounded termination

Compile-time evaluation MUST terminate on every input. A deterministic fuel budget bounds the
evaluation, and exhausting it is a compile error, never a hang (section 5).

### 1.4 Failure is loud

An expression that cannot be evaluated at compile time MUST be rejected with a structured
diagnostic, never silently deferred to runtime. A failed `(static-assert ...)` MUST be rejected
with the message the author wrote.

## 2. Surface Syntax

All three forms follow the canonical S-expression grammar of `docs/SPEC.md` section 2 and the
reserved-symbol table of that document section 4.1. Each form has exactly one spelling. No alias
keyword, shorthand, or optional delimiter MAY exist.

### 2.1 The reserved heads

This document reserves three new head symbols. An implementation MUST add them to the reserved
table of `docs/SPEC.md` section 4.1 so that a module MUST NOT define or bind them:

- `const-fn`, a top-level declaration head.
- `comptime`, an expression head.
- `static-assert`, a module-level and function-body head.

### 2.2 `(const-fn ...)`

    (const-fn name ((p1 T1) (p2 T2) ...) -> R ! (pure) clause ... body)

- `const-fn` is a top-level declaration, placed in the module body beside `def-fn`.
- The parameter list, the `->`, the return type, the effect set, the optional `(pre ...)` and
  `(post ...)` clauses, and the single body expression use the same shape as `def-fn` in
  `docs/SPEC.md` section 4.3.
- The effect set MUST be exactly `(pure)`. Any other effect tag, including `alloc`, `io`, `ffi`,
  `panic`, `fs`, or `env`, is rejected with the proposed diagnostic of section 6.1.
- A `const-fn` is a function for the purposes of the surface type checker: its parameter and
  return types MUST be well-formed, its body MUST type check, and `recur` MUST target an
  enclosing `loop` of the same body exactly as it does for a `def-fn`.
- A call to a `const-fn` is legal from a `(comptime ...)` context and from another `const-fn`
  body. A call to a `const-fn` from ordinary runtime code is a compile error, because the
  function has no runtime lowering.
- A `const-fn` MUST NOT be exported. An entry in `(exports ...)` that names a `const-fn` is
  rejected.
- A `const-fn` MAY be called by a `(comptime ...)` expression of this module and, through the
  import of this module, of another linked module.

### 2.3 `(comptime expr)`

    (comptime expr)

- `comptime` is an expression form. Its type is the type of `expr` after evaluation.
- `expr` MUST be a compile-time evaluable expression under section 3. A non-evaluable operand
  is rejected with the proposed diagnostic of section 6.4, never deferred to runtime.
- `comptime` is legal wherever an expression of the resulting type is legal, including inside a
  `def-const` initializer, a `def-global` initializer, a `def-fn` body, a `let` binding, an
  array length position, a `match` arm body, and a nested `comptime`.
- A `comptime` expression that evaluates to a scalar literal MUST fold to that literal in the
  emitted artifact. A `comptime` expression that evaluates to an aggregate MUST fold to a
  static data image (section 4).

### 2.4 `(static-assert cond msg)`

    (static-assert cond msg)

- `static-assert` is a module-level declaration and is also legal as a leading assertion in a
  `def-fn` or `const-fn` body.
- `cond` MUST have type `bool` and MUST be compile-time evaluable under section 3.
- `msg` MUST be a string literal. It is the message reported with the failed assertion, and it
  MUST be reported verbatim.
- When `cond` evaluates to `#t`, the form produces no value, no code, and no artifact byte.
- When `cond` evaluates to `#f`, the compilation fails with the proposed diagnostic of
  section 6.2, and the diagnostic `message` MUST contain `msg`.
- `cond` MUST NOT depend on any runtime value. A non-evaluable `cond` is rejected with the
  proposed diagnostic of section 6.4.

## 3. Allowed Evaluation Subset

Compile-time evaluation operates on the same expressions as the surface language, restricted to
the subset below. Anything outside the subset is a compile error, not a runtime deferral.

Allowed:

- Every literal of `docs/SPEC.md` section 4.4: `#unit`, `#t`, `#f`, typed integer literals,
  typed float literals, string literals, and byte literals.
- Module-level `def-const` and read-only reads of a `def-global`, because reading either has no
  effect in `docs/SPEC.md` section 4.3.
- `let`, `if`, `match`, `loop`, `recur`, and `do` of the surface language.
- Calls to a `const-fn` of this module or of an imported module.
- Calls to the pure arithmetic, comparison, boolean, and conversion operators of the language,
  with the semantics of the C99 and WebAssembly backends of `docs/ABI.md` section 2, so that the
  compile-time result matches the runtime result of the same expression.
- The type constant queries of `docs/CORE_IR.md` (`struct-size`, `array-size`, `array-len`,
  `enum-size`, `enum-tag`) when their arguments are compile-time evaluable.

Forbidden, each rejected with the proposed diagnostic of section 6.1 or 6.4:

- Any effect other than `pure`: no `io` primitive, no `ffi` call, no `fs` or `env` host shim,
  no `global-set`, no `alloc`, no `arena-mark`, no `arena-reset`, and no trapping arithmetic.
- Any write to a module-level binding.
- A runtime recursive call, because it would make compile-time termination undecidable. A `loop`
  with a finite `recur` chain of the allowed subset is legal and is bounded by the fuel budget
  of section 5.
- Any expression that reads a runtime parameter or a `let` binding whose value is not
  compile-time evaluable.
- Any dependency on a clock, an environment variable, a file, or a host address.

Compile-time floating point arithmetic MUST follow the same rounding mode and the same NaN and
infinity rules the backend of the target implements, so that a folded float value equals the
value the unfolded expression would compute. A float operation whose result is NaN, infinity, or
depends on a sign of zero that the two backends disagree on MUST be rejected with the proposed
diagnostic of section 6.4 rather than folded to an ambiguous value.

## 4. Phase Ordering, Limits, and Folding

### 4.1 Phase position

Compile-time evaluation runs in one new phase of the pipeline of `docs/ARCHITECTURE.md`:

1. reader;
2. macro expander;
3. multi-module loader and linker;
4. generic monomorphization;
5. surface to Core IR lowering;
6. static type and effect checker;
7. **compile-time evaluation (this document)**;
8. optional Core IR passes;
9. backend emission.

The phase MUST run after the checker of step 6 has accepted the module, so that a `comptime`
expression and a `static-assert` condition are already type correct and effect correct when
they are evaluated. The phase MUST run before the optimizer and the backends of steps 8 and 9,
so that the values it produces are what the optimizer and both backends see. The phase MUST NOT
edit a declared effect set, MUST NOT introduce a runtime instruction, and MUST NOT change the
wasm/C99 parity of `docs/BACKEND_WASM.md`.

### 4.2 Deterministic fuel budget

The compile-time evaluator carries one fuel counter, fixed and independent of the host:

- One unit of fuel is charged at the entry of every `const-fn` call and at the head of every
  `loop` body. The charge model mirrors the runtime metering of `docs/SPEC.md` section 8.1.
- The budget defaults to a fixed constant recorded in this document when the implementation
  lands. It MUST NOT depend on the host, on a clock, or on the number of files in the build.
- A driver MAY expose the budget with a `--comptime-fuel <N>` option on `build`, `run`, and
  `test`. `N` MUST be a positive integer; `0` or a non-integer is a usage error.
- Exhausting the budget MUST fail compilation with the proposed diagnostic of section 6.3. It
  MUST NOT hang, MUST NOT truncate an evaluation, and MUST NOT fall back to a runtime value.
- The budget MUST be reported in the diagnostic `context` so a consumer can raise it.

### 4.3 Overflow, division, and bounds

Compile-time arithmetic MUST use the exact width and signedness of the declared type:

- Integer overflow wraps two's complement at the declared width, exactly as the two backends of
  `docs/ABI.md` section 2 do for the same operation, so a folded value equals the runtime value.
- Division or remainder by a zero literal, and the signed minimum divided by minus one, are
  compile errors with the proposed diagnostic of section 6.4. They are never folded to a value
  and never silently deferred to a runtime trap.
- A shift count outside `0 <= count < width` is rejected with the same diagnostic.
- An array, struct, or string index outside its compile-time known bounds is rejected with the
  same diagnostic.
- Compile-time evaluation MUST NOT allocate outside a fixed compile-time arena whose size is
  bounded by the budget of section 4.2. A `comptime` expression that would exceed it is rejected
  with the proposed diagnostic of section 6.3.

### 4.4 Folding into static data and globals

- A scalar `comptime` result MUST fold to the literal of its type in the Core IR, so the emitted
  artifact carries the literal directly.
- An aggregate `comptime` result MUST fold to one static data image in the deterministic memory
  layout of `docs/ABI.md`. The image bytes are the layout of the aggregate, padding included,
  and are identical on WebAssembly and on C99.
- A `def-const` or `def-global` whose initializer is a `(comptime ...)` MUST receive the folded
  value as its initializer. The runtime cost of a folded `def-const` is zero and the runtime
  cost of a folded `def-global` is the cost of reading the global, with no evaluation at startup.
- Folding MUST preserve the source map of issue #104: the emitted literal carries the span of
  the `comptime` form, and `resolve-trap-location` on the emitted artifact MUST still report the
  mapping of the enclosing function.
- Two builds of the same source MUST produce byte-identical static data images.

## 5. Diagnostics

The codes below are **proposed** for issue #176 and are not registered in
`docs/DIAGNOSTICS.md` section 4 today. An implementation that lands this facility MUST register
them there with the names given here, following the stability rule of that document section 4.7.
Each record uses the envelope of `docs/DIAGNOSTICS.md` section 2, and the implementation
proposes a new `stage` value `comptime` for the field of section 2.2.

| Code (proposed) | Name (proposed) | Condition | `expected` / `found` |
| --- | --- | --- | --- |
| `DRG-E7001` | `comptime-effectful-operation` | A compile-time evaluation reaches an operation whose effect is not `pure`. | `expected`: `["pure"]`; `found`: the effect tag observed. |
| `DRG-E7002` | `static-assert-failed` | A `(static-assert cond msg)` condition evaluated to `#f`. | `expected`: `"#t"`; `found`: `"#f"`. The `message` MUST contain the author string `msg` verbatim. |
| `DRG-E7003` | `comptime-fuel-exhausted` | The deterministic compile-time fuel budget of section 4.2 is spent. | `expected`: the budget; `found`: the fuel consumed. The `context` carries the budget and the construct. |
| `DRG-E7004` | `comptime-non-constant-operand` | An operand of `comptime` or of a `static-assert` condition is not compile-time evaluable, includes a division or remainder by zero, a shift count out of range, an out of bounds index, or an ambiguous float result. | `expected`: `"compile-time constant"`; `found`: the shape of the operand or the failing operation. |

- Every one of the four codes MUST be reported with the `span` of the offending form and MUST
  carry a `repair_hint` when the repair is known: raising the fuel budget for `DRG-E7003`,
  rewriting the operand for `DRG-E7004`, removing the effectful call for `DRG-E7001`, and
  correcting the asserted condition for `DRG-E7002`.
- A `(static-assert ...)` failure MUST NOT be reported as a generic `DRG-E3003`, and an effectful
  compile-time call MUST NOT be reported as a generic `DRG-E3004`.
- The diagnostic list MUST be sorted by the rule of `docs/DIAGNOSTICS.md` section 1.2, so two
  runs over the same input produce byte-identical diagnostics.

## 6. Compatibility and Determinism Rules

- A module that uses no `const-fn`, no `comptime`, and no `static-assert` MUST compile to the
  exact bytes it compiled to before this facility existed, and the build cache key of
  `src/cache.lisp` MUST NOT change for such a module.
- A build that does not pass `--comptime-fuel` MUST use the default budget of section 4.2 and
  MUST NOT record a different artifact than another build with the same default.
- The compile-time phase MUST NOT write to disk except the ordinary build outputs, and MUST NOT
  read any host state that is not part of the module inputs.
- Compile-time evaluation MUST be observably identical whether the target is `wasm` or `c`: the
  folded values, the static data images, and the diagnostics MUST be the same on both backends.

## 7. Verification Plan

An implementation MUST add automated tests that are deterministic and free of host state:

1. Lookup-table generation. Generate a small static lookup table with a `const-fn` and a
   `comptime` expression, build for both `wasm` and `c`, and assert that the emitted static data
   image is byte-identical on both targets and equals the image of the same table written as a
   literal by hand.
2. Static-assert pass fixture. A module with a true `(static-assert ...)` MUST compile with zero
   diagnostics and MUST emit the byte-identical artifact of the module without the assertion.
3. Static-assert fail fixture. A module with a false `(static-assert ...)` MUST fail with one
   `DRG-E7002` diagnostic whose `message` contains the author string verbatim, and MUST emit no
   artifact.
4. Deterministic fuel-limit fixture. A `const-fn` with an unbounded `loop` MUST fail with one
   `DRG-E7003` diagnostic, and two runs MUST produce the same diagnostic bytes. A finite chain
   that fits inside the budget MUST compile.
5. Zero runtime cost. Compare the emitted artifact of a module that computes a value with
   `(comptime ...)` against the artifact of the same module with the value written as a literal:
   the two MUST be byte-identical on both backends, and the compiled program MUST print the same
   output under the `tests/conformance/` oracle of issue #98.
6. Effect refusal. A `(comptime ...)` around an `io` call, an `ffi` call, a `global-set`, an
   allocation, or a division by zero MUST each fail with the proposed diagnostic of section 5,
   and MUST NOT produce a runtime instruction.
7. Determinism. Two builds of the same module in two separate temporary directories MUST produce
   byte-identical artifacts and byte-identical diagnostics.

A failure of any check is a test failure reported with the case name and the expected and actual
values.

## 8. Cleanroom and License

All text, identifiers, and rules in this document and in the code that implements it are original
cleanroom work written for Drogen under `AGPL-3.0-or-later`. New source files MUST carry the SPDX
header `;;;; SPDX-License-Identifier: AGPL-3.0-or-later` on line 1.
