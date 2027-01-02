# Pattern Matching Guards, Nested Patterns, and Wildcard Destructuring (Shipped, #178)

| Field | Value |
| --- | --- |
| Status | Shipped (#178): wildcards, literal patterns, guards, `opt` and `res` patterns, tuple patterns, struct patterns, nested payload patterns, and the reachability check of section 4 |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #178 (Add pattern matching guards, nested patterns, and wildcard destructuring) |
| Depends on | `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/DIAGNOSTICS.md`, `docs/OWNERSHIP.md`, `docs/BACKEND_WASM.md`, `docs/BACKEND_NATIVE.md` |

**Status: shipped (#178).** The wildcard arm `(_ body)`, the literal pattern `(0i32
body)` on a `bool` or integer scrutinee, and the guard `(Pattern bind (when g) body)
shipped with #241. The nested literal pattern on a variant payload, such as `(square 0i32
body)`, and the struct pattern `(struct point ((x 0i32) (y y)) body)` on a `def-struct`
scrutinee shipped with #245. This change adds the rest of the pattern grammar of section
2.2 that the v0.1 type system can carry: the `opt` and `res` patterns of a `(opt T)` and a
`(res T E)` scrutinee, the `(tuple p1 ... pn)` pattern of a `def-array` aggregate, the
reachability check that reports `DRG-E3010`, and an exhaustiveness check that covers
nested variants, `opt`, `res`, tuples, and guarded arms. A program that writes one of
those forms no longer reaches `DRG-E4001`: the lowerer lowers it, and the checks below
apply to it.

Two parts of the grammar of section 2.2 stay unimplemented, and section 0 keeps track of
them row by row. A nested pattern whose position has a scalar type, which is every payload
and every field of the v0.1 subset, is `DRG-E3003` at stage `lower`: no payload or field
type has a layout of its own, so `(opt (opt i32))` is not a value v0.1 can build. The
array pattern `[p1 ... pn]` is not implemented either, because the reader has no bracket
form outside the binding list of a `let`.

One consequence of the decision tree lowering is worth stating plainly: a `match` that
lowers to the chain of `if` instructions instead of the flat Core IR `match` instruction
needs a trailing unguarded wildcard arm, because the chain has no fallthrough branch
after its last test. That is the shape section 6.1 of `docs/PATTERNS.md` and the
`DRG-E3005` repair hint of `src/lower/lower.lisp` already require, and this change keeps
it. A flat `opt`, `res`, or enum match that names every constructor needs no wildcard arm,
because it lowers to the `match` instruction whose exhaustiveness rule is section 4.1.

The normative words MUST, MUST NOT, SHOULD, and MAY carry the meaning given in
`docs/CORE_IR.md`. A MUST states a requirement on the compiler.

## Status at a glance

| Section | Status | Implementation on `main` |
| --- | --- | --- |
| 1. Motivation and current gap | Shipped (#178) | Wildcards, literal patterns, guards, `opt`, `res`, tuple, and struct patterns |
| 2. Surface syntax and grammar | Shipped (#178) | Section 0 lists the row by row status |
| 3. Dynamic semantics and evaluation order | Shipped for the forms above | `lower-match-chain` in `src/lower/lower.lisp` |
| 4. Exhaustiveness and reachability | Shipped | `ir-check-match-coverage` and `ir-check-match-reachability` for the flat case, `lower-chain-coverage-diag` and `lower-chain-reachability-diag` for the chain |
| 5. Core IR lowering | Shipped for the forms above | No new Core IR instruction; the chain of `if` instructions |
| 6. Conformance test plan | Shipped | `tests/lower-tests.lisp` checks both backends per program, and the `pos-pattern-*` and `neg-pattern-*` fixtures cover both backends end to end |
| 7. Non-goals | Informative | Not applicable |

## 0. What the compiler supports today and what it rejects

The status column below is the only part of this document that describes the current
tree. Every other table in this document is normative for the planned feature.

| Construct | Status | Where the decision is made |
| --- | --- | --- |
| Surface `(match ptr Name (Variant body) ...)` | Supported, one arm per declared variant | `lower-match-head`, `lower-match-arm-parts` |
| Surface `(match ptr Name (Variant bind body) ...)` with a scalar payload bind | Supported | `lower-match-arm-records` |
| Payload bound to `_` | Supported | `lower-match-arm-records`; `ir-check-match-arm` |
| Arm for a variant that carries no payload, written with a bind | Rejected `DRG-E3003` at stage `lower` | `lower-match-arm-records` |
| Missing variant, no wildcard | Rejected `DRG-E3005` | `ir-check-match-coverage` |
| Duplicate arm, unknown variant, unknown type name | Rejected `DRG-E3001` | `ir-check-match-arm` |
| Arms that disagree on their type | Rejected `DRG-E3003` | `ir-check-match` |
| Caller without the `alloc` effect | Rejected `DRG-E3004` | `ir-check-match` |
| Core IR arm with the wildcard variant `_` | Supported | `ir-check-match-arm`, `ir-check-match-coverage` |
| Surface wildcard arm `(_ body)` | Supported | `lower-chain-arm`; `lower-match-arm-records` |
| Surface guard `(Variant bind (when g) body)` | Supported | `lower-chain-arm`, `lower-chain-guard` |
| Nested literal pattern on a variant payload, such as `(square 0i32 body)` | Supported, the payload is read after the tag test and compared with the typed equality operator | `lower-chain-arm-payload-steps`, `lower-literal-pattern-test` |
| Nested pattern whose position has a scalar type, such as `(square (square v) body)` | Rejected `DRG-E3003` at stage `lower`, because no v0.1 payload type has an inner position | `lower-chain-arm-payload-steps` |
| Nested pattern whose position has an aggregate type | Not implemented, because no v0.1 payload or field type is an aggregate | `lower-chain-arm-payload-steps`, `lower-struct-pattern-plan` |
| Struct pattern `(struct TypeName ((field pattern) ...))` on a `def-struct` scrutinee | Supported, one `field-get` per named field in declaration order | `lower-struct-pattern-plan`, `lower-struct-pattern-pairs` |
| Struct pattern naming an undeclared field, the wrong struct, or one field twice | Rejected `DRG-E4001` at stage `lower` | `lower-struct-pattern-pairs` |
| Literal pattern on a `bool` or integer scrutinee | Supported | `lower-literal-test`, `lower-match-chain` |
| Scrutinee that is a `bool` or an integer type | Supported | `lower-match-head` |
| `opt` pattern `(opt/some p)` or `(opt/none)` on an `(opt T)` scrutinee | Supported, the payload is read with `enum-payload` after the tag test | `lower-match-head`, `lower-chain-arm` |
| `res` pattern `(res/ok p)` or `(res/err p)` on a `(res T E)` scrutinee | Supported, the same way | `lower-match-head`, `lower-chain-arm` |
| `opt` or `res` pattern written with the bare variant name, as `(some p)` | Supported, both spellings name the same variant | `lower-opt-res-pattern-variant` |
| Tuple pattern `(tuple p1 ... pn)` on a `def-array` scrutinee | Supported, one `array-get` per element in index order | `lower-tuple-pattern-plan` |
| Tuple pattern of the wrong arity | Rejected `DRG-E3002` at stage `lower` | `lower-tuple-pattern-plan` |
| Tuple pattern written outside the pattern position of an arm | Rejected `DRG-E4001` at stage `lower` | `lower-chain-arm` |
| Array pattern `[p1 ... pn]` | Not implemented, because the reader has no bracket form outside a `let` binding list | `src/reader/reader.lisp` |
| Unreachable arm, `DRG-E3010` | Supported, reported on the first offending arm in source order | `lower-chain-reachability-diag` for the chain and `ir-check-match-reachability` for the flat match |
| Surface pattern grammar of `docs/SPEC.md` section 4.4 beyond these rows | Documented but not implemented | `src/lower/lower.lisp` |

Two consequences follow and both MUST be resolved by #178 rather than silently left
inconsistent:

1. The surface pattern grammar printed in `docs/SPEC.md` section 4.4 now lists exactly the
   forms the tree implements, and that section states the two rows that stay
   unimplemented, the nested aggregate payload and the array pattern, together with the
   code each of them reports.
2. The `match` row of `docs/SPEC.md` section 4.4 now names the scrutinee types the tree
   accepts: a declared `enum`, a `def-struct`, a `def-array`, an `(opt T)`, a `(res T E)`,
   a `bool`, and the integer types. An `(opt T)` and a `(res T E)` reach `match` through
   their fixed `none`, `some`, `err`, and `ok` variants of `docs/CORE_IR.md` section 4.5.4.

## 1. Motivation and the current gap

A `match` on `main` is one level deep. An arm names one variant of one enum and, at most,
binds that variant's single scalar payload to one name. Everything a realistic program
needs to express about a value's shape therefore has to be written as a nest of `if`
tests and `match` statements in the body of an arm, which has three costs:

1. **The shape is written twice.** The pattern a program means, and the sequence of tests
   it writes to recover it, are two different pieces of text. The second is easy to get
   wrong and the exhaustiveness rule of `DRG-E3005` no longer covers it, so a missing case
   becomes a runtime fallthrough instead of a compile error.
2. **Nothing is shared across a shape.** Two arms that differ only in one nested tag must
   repeat the outer variant, the payload bind, and the whole nested test. When the outer
   form changes, every copy changes.
3. **The decision tree is built by hand.** The deterministic order the specification
   promises, outer test before inner test, left field before right field, is a property of
   the source text rather than of the compiled artifact.

The planned feature closes the gap in three parts:

- **Nested patterns.** A pattern positions itself inside an aggregate: an enum variant
  payload, a struct field, a tuple slot, an array element, an `opt`, or a `res`. A nested
  pattern consumes the payload type of the position it sits in and MUST agree with it.
- **Guards.** An arm may carry a `(when expr)` predicate that runs only after its
  structural pattern has matched. A guard can therefore test a value the pattern bound, or
  anything else its effect set allows, and the flag guard has been waiting for can be
  tested without a second `if`.
- **Wildcard destructuring.** `_` in any pattern position matches any value of that
  position's type, binds nothing, and is never an error. A trailing wildcard arm makes a
  `match` total, and a wildcard nested inside a constructor, as in `(Some _)`, lets a
  program name the constructor it cares about while discarding the payload that comes with
  it.

The feature is purely additive at the surface. Every program that compiles on `main` MUST
continue to compile with the same meaning, and every diagnostic on `main` MUST keep its
code and its condition.

## 2. Surface Syntax and Grammar

### 2.1 Arm form

The arm list of a `match` keeps the round bracket delimiters of `docs/SPEC.md` section 2.
An arm has four optional parts in a fixed order:

```
arm     = "(" pattern [ "(" "when" expr ")" ] body ... ")"
```

- The first element is the pattern.
- An optional guard is written as the second element of the arm, in a round bracket list
  whose head is the symbol `when` followed by exactly one expression. A `when` list is
  recognized by its position and its head only. A guard MUST hold exactly one expression,
  and a `when` with zero or more than one expression is `DRG-E3002`.
- The remaining elements are the arm body, treated exactly as the arm body of today: a
  sequence of expressions whose last one is the arm value, or a sequence that ends in a
  tail position. An arm with an empty body is `DRG-E3002`.

The guard is not a general expression form. `(when g)` is legal only as the second element
of a `match` arm, and any occurrence of `when` anywhere else is `DRG-E3001` at stage
`lower`, with a repair hint that names the arm form. `when` is therefore not a reserved
word of the module namespace: a `def-fn` or a binding named `when` is unaffected.

### 2.2 Pattern grammar

```
pattern = "_"
        | name
        | literal
        | "(" "Some" pattern ")"
        | "(" "None" ")"
        | "(" "Ok" pattern ")"
        | "(" "Err" pattern ")"
        | "(" TypeName pattern ")"
        | "(" "struct" TypeName { "(" keyword pattern ")" } ")"
        | "(" "tuple" { pattern } ")"
        | "[" { pattern } "]"
```

- `_` is the wildcard. It matches any value, binds nothing, and MUST be accepted in every
  position a pattern is accepted.
- `name` is a variable binding. The name is introduced into the scope of the guard and the
  body of that arm, and into no other scope. It MUST NOT already be bound earlier in the
  same pattern, and it MUST NOT shadow a name visible in the enclosing scope;
  `docs/SPEC.md` section 4.4 makes shadowing `DRG-E3001` in v0.1 and #178 does not relax
  that rule. A repeated or shadowing name is `DRG-E3001`.
- `literal` is one of the literal forms of `docs/SPEC.md` section 2: a `bool` literal
  `#t` or `#f`, an integer literal with its width suffix, a `str` literal, a `bytes`
  literal, and `#unit`. A literal pattern matches when the scrutinee at that position is
  equal to the literal. Equality is the equality `docs/SPEC.md` section 4.5 already defines
  for the type: bitwise for `bool`, the integer and `f32` and `f64` types, and by length
  and content for `str` and `bytes`. A `f64` literal pattern that is not exactly
  representable in the literal's width is `DRG-E1005` at stage `reader`, as it already is
  outside a pattern.
- `(Some p)`, `(None)`, `(Ok p)`, and `(Err p)` are the `opt` and `res` patterns. They are
  spelled as written, in the canonical capital form of `docs/SPEC.md` section 2.3, and they
  require the scrutinee position to be an `(opt T)` or a `(res T E)` with the matching
  payload type. `(None)` takes no subpattern; a `(None p)` is `DRG-E3002`.
- `(TypeName p)` is a declared enum variant with one nested pattern for its payload. A
  variant that carries no payload is written `(TypeName)` and takes no subpattern. The
  surface `opt` and `res` constructors have their own spelling above and MAY also be
  written `(none)`, `(some p)`, `(err p)`, and `(ok p)`; both spellings lower the same way.
- `(struct TypeName ((field p) ...))` destructures a struct by field. Every named field
  MUST be a declared field of `TypeName`, a field MUST NOT be named twice, and a struct
  field that is not named in the pattern is left unbound, exactly as if it were `_`. The
  order of the `(field p)` pairs does not matter. A pattern that names a field the struct
  does not declare is `DRG-E3001`.
- `(tuple p1 ... pn)` destructures a tuple of arity `n`. The arity MUST match, and a
  pattern of the wrong arity is `DRG-E3002`.
- `[p1 ... pn]` destructures an array or a fixed-size array type of `n` elements, in index
  order. The length MUST match and a mismatch is `DRG-E3002`.
- A struct, tuple, or array at the top of an arm is written in the same syntax. The grammar
  has no separate top-level form.

### 2.3 Scrutinee types

The scrutinee of a `match` MUST have a type the patterns can inspect. #178 admits the
enum types of `docs/SPEC.md` section 4.3, the `(opt T)` and `(res T E)` types of
`docs/CORE_IR.md` section 4.5.4, `bool`, the integer and float types, `str`, `bytes`, the
struct types of `docs/SPEC.md` section 4.3, and the tuple and array types. A scrutinee of
any other type, including a closure type, is `DRG-E3003`.

### 2.4 Examples

The programs below are written in the planned spelling of the feature, with the arm list
of `docs/SPEC.md` section 2 in square brackets. The shipped surface writes the enum and
struct scrutinee as `(match p shape arm ...)` and `(match p point arm ...)` with round
bracket arms, as `examples/pattern_match_demo.drg` does. The `classify` program also needs
the `opt` patterns, which are not shipped, and the `pair-sum` program needs the tuple
type, which no part of the tree declares yet.

```
(def-enum shape (empty) (square i32) (rectwide i64))

(def-fn area [s i32] -> i32
  (match s shape
    [(empty) 0i32]
    [(square n) (i32.mul n n)]
    [(rectwide _) 0i32]))
```

```
(def-fn classify [v (opt (opt i32))] -> i32
  (match v (opt (opt i32))
    [(some (some n)) (when (i32.gt n 0i32)) n]
    [(some (some _)) 0i32]
    [(some (none)) (-1i32)]
    [(_) (-2i32)]))
```

```
(def-fn step [p point] -> i32
  (match p point
    [(struct point ((x 0i32) (y y))) y]
    [(struct point ((x x) (y 0i32))) x]
    [(_) 0i32]))
```

```
(def-fn pair-sum [t (tuple i32 i32)] -> i32
  (match t (tuple i32 i32)
    [(tuple a b) (i32.add a b)]))
```

## 3. Dynamic Semantics and Evaluation Order

The semantics of a `match` are fully determined by its source text. No arm may be
reordered and no test may be skipped on a path where the specification says it runs.

### 3.1 Deterministic arm order

Arms are tried in source order, top to bottom. The first arm whose pattern matches and
whose guard holds produces the value of the `match`; no later arm runs, and no later arm's
pattern or guard is evaluated. The order is a property of the source and MUST NOT depend on
the compiler, the backend, the map and set iteration order of the implementation language,
or the order in which a decision tree was built.

### 3.2 Left-to-right structural tests

Within one pattern, the structural tests run in a fixed order that follows the writer's
text:

- For an enum or `opt` or `res` pattern, the tag test runs before any test of the payload.
- For a struct pattern, the fields are tested in the order the declaration lists them, not
  the order the pattern lists them, so that two patterns that name the same fields in
  different orders produce the same sequence of tests.
- For a tuple or array pattern, the elements are tested in index order, left to right.
- A nested pattern runs after the test of the position that encloses it and before the test
  of the next position of the same level.

A test of a position that a previous test on the same path already decided is not repeated
on that path. A test of a position that a pattern's wildcard or binding covers does not
exist at all: `_` and a name match without reading a tag, a field, or an element.

The observable consequence is that the order in which traps can occur is fixed. A test of a
struct field or an array element of a scrutinee whose tag already failed MUST NOT run on
that path, so a program cannot observe a trap from an arm that would not have been
selected.

### 3.3 Guard evaluation

A guard runs only after the structural pattern of its own arm has matched. A guard MUST NOT
be evaluated speculatively for an arm whose structural match failed, and a guard of arm
`i` MUST NOT be evaluated while arm `j`, `j < i`, still has a chance to match.

A guard is an ordinary expression. It is evaluated once per arm attempt, its value MUST
have type `bool`, and a guard of any other type is `DRG-E3003`. A guard that evaluates to
`#f` rejects the arm, and the next arm of the `match` is tried. A guard that traps
aborts the whole `match` with the trap semantics of `docs/SPEC.md`; a rejected arm is not a
trap, and a trap in a guard of an arm that is reached is not converted into a fallthrough.

### 3.4 Binding scope and immutability

- The names a pattern binds are in scope in that arm's guard and in that arm's body, and
  nowhere else. They are not in scope in a later arm, in a guard of a later arm, or after
  the `match`.
- A binding introduced by a pattern is immutable. There is no assignment form for a local
  in v0.1, so a pattern binding cannot be reassigned; a `let` in the arm body that reuses
  the name is a shadowing attempt and is `DRG-E3001`, as it is today.
- Bindings are established before the guard runs. A guard MAY read any name its own
  pattern bound, including names bound by nested positions, and MUST NOT read a name that a
  later arm binds.
- Every binding of a matched arm exists on every path that enters the arm body. A guard
  that fails leaves no binding behind, and the arm body runs only after the guard has
  returned `#t`.
- A pattern that binds the same name twice, directly or through nested positions, is
  `DRG-E3001`, and the diagnostic names the position of the first binding.

### 3.5 Effects and capabilities

The effect rules of `docs/SPEC.md` section 4.10 are unchanged and extend to patterns and
guards in three places:

- A `match` that inspects memory requires the `alloc` effect on the enclosing function, as
  it does today, because the tag and payload reads lower onto the same memory primitive
  that a struct or array read uses. A caller without `alloc` is `DRG-E3004`.
- The effect set of a `match` expression is the union of the effect sets of every guard and
  every arm body, whether or not a particular path reaches them. A guard that calls an
  `io` primitive therefore makes the whole `match`, and the enclosing function, require
  `io`, and a function that declares `pure` is rejected with `DRG-E3004`.
- A literal pattern on `str` or `bytes` reads static data that the module already holds. It
  introduces no new effect and no runtime helper.

### 3.6 Interaction with ownership (#180) and defer (#179)

Both of these features are planned and neither exists on `main`.

- **Ownership.** The rules of `docs/OWNERSHIP.md` section 4.2 apply unchanged to a nested
  pattern. Matching an owned scrutinee consumes it, and the payload selected by the arm is
  moved into the arm's bindings. A nested pattern that binds an owned value binds it
  linearly; a position written `_` discards its value and the disposal of that value is
  the normative scope-exit disposal of the owning scope. A guard reads its bindings but
  MUST NOT move an owned binding out of them, because a rejected guard would then leave the
  value moved and no arm to consume it. A guard that moves an owned binding is
  `DRG-E3003` with a repair hint that names the guard. Testing an owned value through a
  pattern does not copy it.
- **Deferred cleanup.** The lexical scope rules of `docs/SPEC.md` section 4.10 make the arm
  body the innermost scope of a `defer` written in an arm. A `(defer expr)` in an arm body
  runs when that arm body exits, on the fallthrough of the body, on an explicit `return`
  that leaves it, and on early propagation from a `try` inside it. A guard is NOT a lexical
  scope of its own: a `(defer expr)` inside a guard is `DRG-E3003`, because a guard
  expression that fails discards its value and the specification does not define a scope
  for it to attach to. Deferred expressions of the arm body MUST NOT run for an arm whose
  structural match or guard failed, because the body was never entered.

## 4. Exhaustiveness and Reachability Checking

### 4.1 The matrix model

The checker models a `match` as a pattern matrix. A row is one arm and a column is one
position of the scrutinee shape. A position is either inspected, when the pattern at that
position is a constructor or a literal, or wild, when the pattern at that position is `_`
or a binding.

For a scrutinee type the checker enumerates the constructors of that type in the fixed
order of this table. The order is the order the specification uses for a witness, not the
order tests run in.

| Scrutinee type | Constructors, in witness order |
| --- | --- |
| `bool` | `#t`, `#f` |
| enum `T` | the declared variants, in declaration order |
| `(opt T)` | `none`, `some` |
| `(res T E)` | `err`, `ok` |
| struct `T` | one constructor, with one column per declared field |
| tuple of arity `n` | one constructor, with `n` columns |
| array of length `n` | one constructor, with `n` columns |
| integer, float, `str`, `bytes` | an infinite set of literals; an enumeration is only finite when a wildcard row covers the position |

A usefulness test answers, for one candidate arm, whether any value can reach it. The
specification states the test as a rule on the matrix, using the terminology of a
matrix specialization:

- A matrix is empty when it has no rows.
- An arm is useful when the matrix of the arms above it does not cover its pattern. A
  pattern is uncovered when some value matches it and matches none of the rows above.
- To specialise a matrix on the constructor `c`, keep the rows whose pattern at the first
  position is `c`, replace that position by the subpatterns of `c`, and keep the rows whose
  pattern at that position is wild.
- To default a matrix, keep the rows whose pattern at the first position is wild, and drop
  the rest.
- A matrix with an empty first column is useful when it is empty, that is, the rows above
  cover everything. This is the base of the recursion.

The rules below are the normative obligations of the checker that lands with #178:

1. **Exhaustive or rejected.** A `match` MUST be rejected with `DRG-E3005` when the matrix
   of its arms does not cover every constructor of the scrutinee type to the full depth of
   the pattern shape. The diagnostic MUST name at least one missing value, the witness,
   built from the constructors of the table in the fixed order, and MUST carry the witness
   in `found` and the expected set in `expected`.
2. **Guards do not discharge.** An arm whose pattern is followed by a `when` guard covers
   nothing for the purpose of exhaustiveness. The reason is semantic, not syntactic: a
   guard can fail at runtime, so a guarded arm is a test, not a guarantee. A `match` whose
   only arms are guarded needs a final unguarded arm, usually `_`, or it is `DRG-E3005`.
3. **Unguarded arms count.** An arm with no guard covers its pattern exactly as its pattern
   says, and a nested unguarded pattern discharges the cases it covers one for one.
4. **Finite witness preference.** When a type has finitely many constructors, the witness
   the diagnostic names MUST be one of them in the witness order of the table. When a type
   has infinitely many, the witness MUST use `_` for that position rather than a made-up
   literal, so that the diagnostic stays stable across implementations.
5. **Reachability.** An arm whose pattern is not useful against the matrix of the arms
   above it is unreachable and MUST be rejected. Unreachability is reported only for arms
   with no guard, because a guarded arm is always a reachable test. A wildcard arm that
   follows a wildcard arm, a variant arm that follows the same variant, and a redundant
   nested pattern such as `(Some _)` after `(Some 0i32)` and `(Some _)` are all
   unreachable. The code is `DRG-E3010` of section 4.3.
6. **Determinism of the report.** The checker MUST report at most one diagnostic per arm,
   MUST report the first offending arm in source order for a reachability violation, and
   MUST produce the same diagnostic bytes for the same input on every run, in keeping with
   `docs/DIAGNOSTICS.md` section 1.2.

The `opt` and `res` patterns of `docs/CORE_IR.md` section 4.5.4 are two-constructor types
like any enum, so a `match` on an `(opt T)` that misses `none` or `some` is the same
`DRG-E3005` it already is on `main`. A nested wildcard makes a requirement smaller and
never larger: `(Some _)` covers every `some` of any payload, and the checker MUST accept it
as covering both `some` cases of the inner type.

### 4.2 Worked example

The matrix of the `classify` program of section 2.4 is exhaustive. Its third arm covers
`some (none)`, the second covers the remaining `some` cases, and the fourth covers
`none`. Remove the fourth arm and the checker MUST report `DRG-E3005` with the witness
`(none)`, because the first arm is guarded and therefore covers nothing, the second arm
covers `some` at the top level only, and no unguarded arm covers `none`.

A `match` on `(opt i32)` with the arms `(some 0i32)`, `(some _)`, and `(_)` is exhaustive
and every arm is reachable. The same three arms with `(_)` first make every later arm
unreachable, and the checker MUST report `DRG-E3010` on the second arm, the first
unreachable one in source order.

### 4.3 Diagnostic code table

The table aligns with the registry of `docs/DIAGNOSTICS.md` section 4.3. The last column
records what the tree does as of this change; every row of the table is implemented.

| Code | Name | Condition | Stage | Status |
| --- | --- | --- | --- | --- |
| `DRG-E3005` | `non-exhaustive-match` | The pattern matrix does not cover the scrutinee type, including the case where the only arm covering a constructor is guarded. The diagnostic names the witness. | `ir`, `lower` | Registered and implemented: `ir-check-match-coverage` for the flat `match`, which covers enums, `(opt T)`, and `(res T E)`, and `lower-chain-coverage-diag` for the chain of `if` instructions |
| `DRG-E3001` | `unbound-symbol` | A pattern binds a name twice, a pattern shadows a visible name, a guard reads a name bound by a later arm, a struct pattern names an undeclared field, an enum pattern names an undeclared variant, `when` is written outside an arm guard, or a binding is referenced outside its arm. | `ir`, `lower` | Registered and implemented |
| `DRG-E3002` | `arity-mismatch` | A tuple or array pattern has the wrong number of subpatterns, `(None p)` carries a subpattern, a `(when ...)` guard holds other than one expression, or an arm has an empty body. | `ir`, `lower` | Registered and implemented |
| `DRG-E3003` | `type-mismatch` | A guard is not `bool`, a literal pattern's type disagrees with its position, a nested pattern is applied to a payload of another type, arms disagree on their type, the scrutinee type is not matchable, a guard moves an owned binding (#180), or a `(defer expr)` appears in a guard (#179). | `ir` | Registered and implemented |
| `DRG-E3004` | `undeclared-effect` | The guard or arm effect union is not covered by the enclosing declaration, or the `match` reads memory without `alloc`. | `ir` | Registered and implemented |
| `DRG-E3010` | `unreachable-pattern-arm` | An unguarded arm is not useful against the arms above it: it follows an unguarded wildcard arm, it repeats the whole pattern of an earlier unguarded arm, or it names a constructor an earlier unguarded arm already covers. | `ir`, `lower` | Registered in `docs/DIAGNOSTICS.md` section 4.3 and implemented in `ir-check-match-reachability` for the flat `match` and `lower-chain-reachability-diag` for the chain |

A `match` that is malformed before it reaches the checker, for example a guard with no
body or a nested pattern in a position that is not a symbol, is rejected at stage `lower`
with the code of the table above when one applies. A form the pattern grammar of section
2.2 does not admit at all, such as an array pattern, is rejected with `DRG-E4001`.

## 5. Core IR Lowering

### 5.1 No new Core IR node

Nested patterns and guards lower onto the Core IR that already exists. No new instruction,
no new type node, and no new runtime helper is introduced, so neither backend of
`docs/BACKEND_WASM.md` and `docs/BACKEND_NATIVE.md` needs a change beyond the shared
lowering in `src/lower/lower.lisp`. The instructions the lowering is allowed to use are
`enum-is`, `enum-payload`, `enum-tag`, `field-get`, `array-get`, the typed comparisons of
`docs/CORE_IR.md` section 4.5, `let`, `block`, `br-if`, and the `match` instruction of
`docs/CORE_IR.md` section 4.5.3. The flat enum `match` instruction stays as it is and is
still the lowering of a one-level enum match, so a program of today lowers to the same
instruction sequence it lowers to on `main`.

### 5.2 Decision tree

The lowering builds one decision tree for the whole `match` and emits it once, in source
order. Each internal node is one test on one position:

- an enum, `opt`, or `res` position becomes an `enum-is` test against the constructor of
the node, or an `enum-tag` read when the node tests more than two constructors;
- a struct position becomes a `field-get` of one field;
- a tuple or array position becomes an `array-get` of one index;
- a literal position becomes the typed comparison of the literal's type, on the value read
  by the enclosing position;
- a wildcard or binding position produces no test; a binding position becomes a `let` that
  names the value the position reads.

The emission of a node follows section 3.2: the outer position is tested before the inner
position it encloses, the fields of a struct are tested in declaration order, the elements
of a tuple or array are tested in index order, and the arms are laid out in source order.
A leaf of the tree is an arm body. The guard of an arm sits on the edge into its leaf, so
the edge is taken only when the guard is `#t`: a failed guard jumps to the dispatch point
of the next arm, which is the same decision tree node the next arm starts at.

### 5.3 Determinism obligations

The following obligations are the ones a test can observe.

1. The tree is built from the pattern matrix alone. Two runs over the same module MUST
   produce byte-identical Core IR and byte-identical emitted Wasm and C99 output.
2. A sub-test that a previous node on the same path already decided MUST NOT be emitted
   again, so the trap order of a program is fixed.
3. A wildcard or binding position MUST NOT read the tag, field, or element it covers, so an
   unguarded `(_)` arm is one unconditional jump and a trap cannot be introduced by a
   position the source never inspects.
4. A guard MUST be emitted on the path that already passed the structural tests of its arm
   and MUST NOT be hoisted above them or duplicated.
5. The order in which temporaries are created MUST follow the tree walk, so the temporary
   numbering of two equivalent programs is the same.
6. A jump table evaluating a contiguous integer-tag comparison chain MAY replace the tree
   only when it produces the same observable behaviour: no guard, no trap-order change, and
   no read of a position the source never inspects. When a backend takes that option, the
   other backend MUST take it too. The decision tree of section 5.2 is the normative
   lowering and the jump table is a permitted optimisation.

### 5.4 Wasm MVP and C99 parity

Because the tree is emitted once by the shared lowerer, the parity of the two backends is
structural rather than argued. Every node maps to an available instruction of the Wasm
MVP subset of `docs/BACKEND_WASM.md` section 2.2, which already lists `enum-is`,
`enum-payload`, `field-get`, `array-get`, the comparisons, and structured `block` and
`br_if`; a test on a tag is the `i32.eq` of an `i32` read against a constant, and the
constant is the tag `enum-tag` reports. C99 emits the same tree as the same sequence of
field reads, tag comparisons, and `if` statements, with the same temporary order and the
same trap points. Neither backend may reorder the tests to save a branch.

The `alloc` effect required by a memory reading test is the effect of the enclosing
function, as it is today, so no new capability and no new import is introduced. A `match`
that the checker accepted therefore compiles on both backends with no change to their
refused construct lists.

## 6. Conformance Test Plan

A fixture of `tests/conformance/fixtures` is Core IR text, so a surface program of #178 is
checked where it is lowered: `tests/lower-tests.lisp` runs every such program through the
lowerer, the checker, and both emitters, and the assertions named below are the ones that
do it. The `pos-pattern-*` and `neg-pattern-*` fixtures are the Core IR half: the
conformance runner emits both a WebAssembly module and a strict C99 translation unit from
each one, so a construct that only one backend could lower is a conformance failure.

### 6.1 Positive fixtures

| Fixture | What it proves |
| --- | --- |
| `tests/conformance/fixtures/pos-pattern-opt.drg` | A `match` on an `(opt i32)` names both constructors, binds the `some` payload, and needs no wildcard arm. |
| `tests/conformance/fixtures/pos-pattern-res.drg` | The same for a `(res i32 i32)`: the `err` constructor is the tag both backends compare against and the payload offset is the one `ir-enum-info` computes. |
| `tests/conformance/fixtures/pos-pattern-wildcard.drg` | The wildcard arm ends the chain, binds nothing, and reads no payload of the variant it covers. |

### 6.2 Negative fixtures

The conformance runner compares a `neg-*.drg` fixture against the code in the matching
`neg-*.expected` file.

| Fixture | Expected code |
| --- | --- |
| `tests/conformance/fixtures/neg-pattern-exhaustive.drg` | `DRG-E3005`, because a `match` on an `(opt i32)` that names only `some` has no arm for `none` |
| `tests/conformance/fixtures/neg-pattern-unreachable.drg` | `DRG-E3010`, because the arm below the wildcard arm is reached by no value |

### 6.3 Surface assertions

The surface forms are checked where they are lowered, in the assertions of
`tests/lower-tests.lisp`: `lt-check-match-wildcard`, `lt-check-match-literals`,
`lt-check-match-guards`, `lt-check-match-nested`, `lt-check-match-struct`,
`lt-check-match-opt-res`, `lt-check-match-tuple`, and `lt-check-match-reachability`.
Each one runs its program through the lowerer, checks the Core IR it produced, and then
requires the checker and both emitters to accept it.

A guard of a type other than `bool` is the `lt-check-match-guards` assertion that runs the
checker over the lowered module, a tuple pattern of the wrong arity is the
`lt-check-match-tuple` assertion, and a guarded arm that covers nothing is the
`lt-check-match-guards` and `lt-check-match-opt-res` assertions alike.

### 6.4 Unit assertions

- `tests/lower-tests.lisp`: the tree walk of section 5.2 emits tests in the order of
  section 3.2, a wildcard position emits no read, and the lowering of a one-level enum
  match is byte-identical to the instruction sequence the tree emitted before #178.
- `tests/checker-tests.lisp`: an exhaustiveness witness is stable and names the missing
  constructors in witness order; a guarded arm never discharges a case; an unreachable arm
  is reported once, on the first offending arm; a repeated or shadowing pattern binding is
  `DRG-E3001`; a struct pattern that names an undeclared field is `DRG-E3001`.
- `tests/wasm-backend-tests.lisp` and `tests/c99-backend-tests.lisp`: a module using nested
  patterns compiles with no new refusal, and the diagnostic count is zero.

### 6.5 Backend parity

One differential fixture runs under both backends exactly as the existing `run_*_wasm.mjs`
and `run_*_c99.c` drivers do. The fixture must print the same bytes and exit with the same
code from both, for every arm of a guarded and nested `match`, including:

- a match whose guard fails on every value but one;
- a match whose nested pattern fails at the second level;
- a match whose guard traps, which must abort with the same trap on both backends;
- a match whose `(_)` arm is taken because every earlier guard failed.

The parity check compares the two runs byte for byte, and a difference in the trap point
or in the number of `alloc` bytes consumed by a nested `match` fails the check.

## 7. Non-Goals

- No binding in a pattern other than a plain name. There is no `as` alias, no rest
  pattern, no slice pattern, and no pattern that binds two positions at once.
- No refinement type or type test inside a pattern. A pattern tests structure and
  equality against a literal, never the type of a value at runtime, so there is no
  polymorphic pattern and no downcast.
- No mutation of a scrutinee through a pattern. A pattern reads and binds; it cannot write
  a field, an element, or a tag.
- No or-pattern. A disjunction of patterns would change the reachability model of section
  4, and it is out of scope for #178.
- No partial move out of an aggregate, which `docs/OWNERSHIP.md` section 4.2 also excludes.
- No change to the diagnostic envelope, the encodings, or the sort order of
  `docs/DIAGNOSTICS.md`.
- No new backend opcode, import, or runtime helper, and no change to the `alloc` effect of a
  memory reading test.
- No syntactic sugar that expands a pattern into a `match`, such as a `(let (p) e)` or a
  lambda pattern. Pattern positions are the scrutinee of a `match` and nothing else.

## 8. Related Documents

- `docs/SPEC.md` section 4.4: the `match` row and the pattern grammar that #178 completes.
- `docs/SPEC.md` section 4.10 and issue #179: `(defer expr)` scope cleanup, which the arm
  body participates in.
- `docs/CORE_IR.md` sections 4.5.3 and 4.5.4: the enum `match` instruction and the `opt`
  and `res` constructors the patterns lower onto.
- `docs/DIAGNOSTICS.md` section 4.3: the registry the table of section 4.3 of this
  document aligns with.
- `docs/OWNERSHIP.md` section 4.2 and issue #180: the move and disposal rules a matched
  scrutinee follows.
- `docs/BACKEND_WASM.md` sections 2.2 and 2.3, and `docs/BACKEND_NATIVE.md` section 0.1:
  the instructions and the refused construct lists of the two backends.
- `docs/ABI.md` sections 4.1, 4.2, 4.3, and 4.4: the struct, array, enum, `opt`, and `res`
  layouts the tests read.
- `docs/ROADMAP.md`: the issue list this proposal belongs to.

