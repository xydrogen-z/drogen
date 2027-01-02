# Drogen Parametric Generics Extension Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented (#177)** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #177 (Extend parametric generics across enums, closures, traits, and multi-module imports) |
| Implementation state | Implemented across `src/generics.lisp`, `src/traits.lisp`, `src/lower/lower.lisp`, and `src/modules/loader.lisp`, with tests in `tests/generics-tests.lisp` and `tests/generics-ext-tests.lisp`. Supports generic `def-fn`, `def-struct`, `def-enum` (including exhaustive `match` and nested instantiation mangling), generic closures and higher-order generic functions (preserving captures and explicit effects), trait implementations and bounds for generic structs/enums (`#173`), cross-module generic exports/imports and single-specialization deduplication (`#69`), and diagnostics `DRG-E3011` through `DRG-E3015` and `DRG-E3017`. |
| Depends on | `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/ABI.md`, `docs/DIAGNOSTICS.md`, `docs/ARCHITECTURE.md`, `docs/TRAITS.md`, `docs/DYN_TRAITS.md`, `docs/ASSOCIATED_FUNCTIONS.md`, `docs/COMPTIME.md`, `docs/CLEANROOM.md` |

This document specifies the extension of the parametric generics of `docs/SPEC.md` section
4.9 from two declaration forms in one module to every declaration form that can carry a type
parameter, and across the module boundary of issue #69. It fixes the surface spelling, the
type rules, the monomorphization algorithm with its bounds, the cross-module mangling and
its canonical ordering, the diagnostics, the emission rules of both backends, and the
conformance plan.

The extension features of this document are implemented for issue #177 across
`src/generics.lisp`, `src/traits.lisp`, `src/lower/lower.lisp`, and
`src/modules/loader.lisp`, and verified by `tests/generics-tests.lisp` and
`tests/generics-ext-tests.lisp`. Modules that declare no extended generics and perform no
cross-module generic instantiation pass through unchanged (`eq` in `monomorphize-module`,
byte-identical artifacts). Note that dynamic trait objects (`#174`) and aggregate values
passed by value across ABI boundaries (`docs/ABI.md` section 6.5) remain separate from
this implementation.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Motivation

The parametric generics of `docs/SPEC.md` section 4.9 are deliberately narrow. A
specialization is chosen by the caller, no type argument is inferred, the mangled name of a
specialization is the declared name plus the type arguments, and the whole pass runs over
one module. That covers `identity`, `double-id`, `pick-first`, and `pair`, and it stops
there for four separate reasons:

- A generic `def-enum` cannot be declared at all. `def-enum` is a head reserved by
  `docs/SPEC.md` section 4.1 and is excluded from the generic template table of
  `src/generics.lisp`, so `opt` and `res`-shaped containers have to be written out by hand
  once per payload type.
- A closure has no type parameter. The closure type is
  `(closure [U ...] -> R ! (eff ...))` and its type parameters are parameter types, not
  quantified type variables, so a closure cannot abstract over a type it only passes through.
  A closure also cannot capture a generic binding, because a capture must name a binding of
  the enclosing function and after monomorphization no generic binding of the enclosing
  function survives under its declared name.
- A trait method, an `impl` member, and an associated function have no type parameter of
  their own. `docs/TRAITS.md` (#173) and `docs/ASSOCIATED_FUNCTIONS.md` (#175) each define a
  parameter list in square brackets on a declaration, and neither document may assume that
  the monomorphizer understands a declaration form other than `def-fn` and `def-struct`.
  This document is the shared contract those two documents instantiate.
- A generic is invisible outside its defining module. The pass runs inside `lower-module`
  over one module, before cross-module linking, and the linker of `src/modules/loader.lisp`
  collects only `def-fn` records and no type records. An imported generic therefore cannot
  be instantiated by the importing module, and the module interface carries no type
  parameter count to check.

The extension is additive in one strong sense that every section below preserves: a module
that declares no type parameter on an enum or a closure, writes no bound, and instantiates
no generic across a module boundary MUST compile to the byte-identical artifact it compiled
to before this facility existed. The pass of `src/generics.lisp` already has this property
for a module with no generic, and the extension MUST NOT weaken it.

Three further properties hold for every construct of this document, exactly as they hold for
the generics of `docs/SPEC.md` section 4.9: no type argument is ever inferred; the reachable
set of specializations of a program is finite and is checked to be finite before any
specialization is emitted; and the emitted specializations of a program are a pure function
of its source text, its target, and its build profile, with no dependence on declaration
order, call-site order, hash-table iteration order, locale, time, or host path.

## 2. Goals and Non-Goals

### 2.1 Goals

1. Extend the type parameter list of `docs/SPEC.md` section 4.9 to `def-enum`, to a
   `def-struct` that carries methods, to a closure, to a trait declaration and its `impl`
   of `docs/TRAITS.md` (#173), and to an associated function of
   `docs/ASSOCIATED_FUNCTIONS.md` (#175), using one spelling and one binding rule.
2. Make a type argument list legal wherever a type name is expected, including a `match`
   arm against a generic enum, a capture entry of a closure, and a qualified cross-module
   call.
3. Specify one monomorphization algorithm over a whole program rather than over one module,
   with an explicit depth bound and an explicit instance budget, so that a generic that
   instantiates another generic terminates by a stated argument and not by accident.
4. Specify a deterministic cross-module mangling that composes with the
   `<module>__<name>` mangling of issue #69 without ambiguity, and state the invariant that
   makes the composition injective.
5. Specify the canonical ordering of a type-argument vector, the deduplication key of a
   specialization, and the properties that make a specialization name stable across builds
   and a build cache reproducible.
6. Specify the diagnostics of the extension, reusing the registered codes of
   `docs/DIAGNOSTICS.md` section 4.6.1 wherever they already express the condition, and
   reserving new codes for the conditions that do not exist today.
7. Specify the emission rules on WebAssembly MVP and strict C99 and the parity invariants
   that both backends MUST satisfy, so that the same program yields the same values and the
   same trap behaviour on both.

### 2.2 Non-Goals

- **Type inference.** No unification, no constraint solving, no default type argument. A
  generic name in a value or type position without a type argument list is
  `DRG-E3003`, unchanged from `docs/SPEC.md` section 4.9.
- **Higher-kinded parameters.** A type parameter ranges over a concrete type name of the
  program. It does not range over a type constructor, and a partially applied generic name
  is not a type.
- **Runtime generic values.** A specialization is chosen at compile time. There is no
  runtime type tag, no reification, no reflection, and no boxing of a type argument. A
  value of type `(box [i32])` and a value of type `(box [i64])` are values of two unrelated
  types.
- **Dynamic dispatch.** Dispatch through a trait object is `docs/DYN_TRAITS.md` (#174) and
  is out of scope here. The `dyn` wrapper of #174 is opaque to the monomorphizer: a type
  argument that is a `(dyn Trait)` is a concrete type name for the purposes of
  section 5 and requires no special case.
- **Compile-time evaluation.** Folding, `(comptime expr)`, and `(static-assert ...)` are
  `docs/COMPTIME.md` (#176). The phase order of section 4.5 states where #176 sits
  relative to monomorphization; no folding rule is defined here.
- **Generic effects, generic regions, and generic memory layout.** Effects, regions, and
  layouts of a specialization are those of its substituted declaration. Nothing in this
  document quantifies over an effect set or a lifetime.
- **Variadic type parameter lists and type-level functions.** A type parameter list has a
  fixed length known from the declaration. There is no spread, no pack, and no match on a
  type parameter list.
- **Cross-module cross-module type references in general.** Cross-module use of a named
  non-generic type stays outside the multi-module subset of `docs/SPEC.md` section 4.6.
  The one exception this document introduces is the importing of a generic declaration in
  order to instantiate it, under the interface rule of section 4.7.
- **Changes to `docs/SPEC.md` section 4.9 for the forms it already covers.** `def-fn` and
  `def-struct` keep their spelling, their mangling, their emission order, and their
  no-inference rule byte for byte. Section 4 restates them only to fix them as the base
  case of the extension.

## 3. Relation to the Sibling Specifications

| Issue | Specification | What it owns | What #177 owns |
| --- | --- | --- | --- |
| #63 | `docs/SPEC.md` section 4.4, `docs/CORE_IR.md`, `docs/ABI.md` section 4.3 | Tagged union layout, `enum-set`, `enum-is`, `enum-payload`, `enum-tag`, `enum-size`, exhaustive `match` | The type parameter list of `def-enum`, the instantiation of a generic enum in a type position of a variant payload, a parameter list, or a `match` arm |
| #69 | `docs/SPEC.md` section 4.6, `src/modules/loader.lisp`, `docs/ABI.md` section 6.3 | `imports`, the `<module>__<name>` mangling, the topological link order, `DRG-E6001` to `DRG-E6006` | The generic section of a module interface, the request of an imported instantiation, the composition of the two manglings, and the program-level instantiation table |
| #88 | `docs/SPEC.md` section 4.4, `docs/CORE_IR.md` | The `closure` form, the capture list, the environment record, `closure-call`, the `(closure [U ...] -> R ! (eff ...))` type | A type parameter list on a closure, a capture whose type mentions a type parameter of the enclosing declaration, and the capture of a generic binding by a closure |
| #173 | `docs/TRAITS.md` | Trait declarations, `def-impl`, coherence, orphan and overlap rules, effect bounds on method signatures, static dispatch through a bound | The monomorphization of a bounded declaration, the substitution of a type argument into a bound, and the way a bound is resolved at a call site |
| #174 | `docs/DYN_TRAITS.md` | `(dyn Trait)`, object safety, the fat pointer, the vtable layout, coercion and dynamic dispatch | Nothing beyond treating a `(dyn Trait)` type argument as an ordinary concrete type name in the mangling and the deduplication key |
| #175 | `docs/ASSOCIATED_FUNCTIONS.md` | `(impl Type (def-fn ...))`, the qualified `Type/method` spelling, the `self` receiver convention, the export of `Type/name` | The type parameter list of an `impl`, of its members, and of an associated function reached by the qualified spelling; the mangling of a qualified specialization |
| #176 | `docs/COMPTIME.md` | `(const-fn ...)`, `(comptime expr)`, `(static-assert ...)`, the phase between checking and lowering, the compile-time fuel budget | The ordering rule that monomorphization precedes the #176 phase, and the rule that a specialization is a candidate for compile-time evaluation only after it is emitted |
| #87 | `docs/SPEC.md` section 4.9, `src/generics.lisp` | The implemented generic pass: `def-fn` and `def-struct`, explicit type arguments, `name__T` mangling, lexicographic emission, the 1024 instance cap | The generalization of that pass, which MUST keep its observable behaviour for the forms it already supports |

Two precedence rules follow and MUST hold. A rule of `docs/TRAITS.md` about coherence, of
`docs/DYN_TRAITS.md` about object safety, or of `docs/ASSOCIATED_FUNCTIONS.md` about the
qualified spelling is not restated and cannot be overridden here. A rule of this document
about monomorphization, mangling, or the instantiation bounds applies to every declaration
form those documents add, including a form this document names but does not fully specify.

## 4. Surface Syntax and Type Rules

### 4.1 The type parameter list (unchanged)

A type parameter list is a square bracket list of `symbol` names written immediately after
the declared name. It is the spelling of `docs/SPEC.md` section 4.9 and it is used without
change on every declaration form this document extends.

- The parameter names are lowercase, following `docs/SPEC.md` section 2.3. A parameter name
  that is not lowercase is `DRG-E3003`.
- The list MUST be non-empty and MUST hold symbols only. An empty list, or a list holding a
  non-symbol, is `DRG-E3003`.
- Every parameter name MUST be distinct within one list. A repeated parameter is
  `DRG-E3003`.
- A parameter name MUST NOT be a reserved symbol of `docs/SPEC.md` section 4.1, a scalar
  type name of `docs/SPEC.md` section 3.1, or the name of a declaration of the same module.
  Each is `DRG-E3003`.
- A type parameter is in scope in the whole declaration that introduces it: the return type,
  the effect set, the contract clauses, and the body of a `def-fn`; every field type of a
  `def-struct`; every payload type of a variant of a `def-enum`; the captures, parameter
  types, return type, and body of a `closure`; the method signatures of a `def-trait`; the
  target type and every member of an `impl`; and the signature of an associated function. It
  is not in scope anywhere else, and a use outside that region is `DRG-E3014` (section 7).

A declaration form MAY carry the list, and nothing else about the declaration changes. The
bracket list stays in third position for `def-fn`, `def-struct`, `def-enum`, and `def-trait`,
so the classification test of `src/generics.lisp` (`generics-generic-decl-p`, which tests
whether the third element of a declaration list is a bracket list) generalizes without a new
shape rule.

### 4.2 `def-enum` with type parameters (implemented, extends #63)

    (def-enum maybe [t]
      (nothing)
      (just t))

    (def-enum result-of [ok err]
      (ok ok)
      (err err))

    (def-fn unwrap-or [t] ((m (maybe [t])) (fallback t)) -> t ! (pure)
      (match m
        [(nothing) fallback]
        [(just v) v]))

The rules are:

- A variant MUST carry zero or one payload type, as in `docs/SPEC.md` section 4.4. A payload
  type MAY be a type parameter of the enum, a concrete type name, or a type that mentions a
  type parameter (for example `(slice t)`).
- The layout of a specialization is the layout `docs/ABI.md` section 4.3 computes for the
  substituted variants. The tag width, the payload offset, the total size, and the alignment
  of `(maybe [i32])` MUST equal those of the equivalent non-generic enum with the same
  variant shapes. There is no extra tag, no padding change, and no argument-order dependence.
- An instantiation `(name [T1 ... Tn])` is legal wherever a type name is expected: as a
  parameter type, a return type, a `let` binding type, a field type of a `def-struct`, a
  payload type of another `def-enum`, a capture type of a `closure`, and a type argument of
  another instantiation.
- A `match` arm against an instantiated enum MUST name the instantiation. The scrutinee type
  determines the instantiation, so an arm pattern MAY omit the type arguments when the
  scrutinee has exactly one instantiation in scope; this is the single relaxation of the
  explicit-argument rule, it is limited to patterns, and it never applies to a value or type
  position. Two arms of one `match` that name different instantiations of the enumerated
  type are `DRG-E3003`.
- Coverage is checked on the specialization, exactly as for a non-generic enum, and a
  missing variant is `DRG-E3005` (`non-exhaustive-match`) unchanged.
- A variant that carries a payload of the enum's own instantiation at the same type-argument
  vector is `DRG-E3017`, because the layout does not terminate. A recursion through a
  different vector is legal and is bounded by section 5.4.

### 4.3 `def-struct` with methods (extends #61 and #175)

    (def-struct box [t]
      (value t))

    (impl (box [t])
      (def-fn box/unwrap ((b (box [t]))) -> t ! (pure)
        (field-get b value)))

The rules are:

- The type parameter list of a generic `def-struct` is unchanged from
  `docs/SPEC.md` section 4.9. A field type MAY mention any parameter of that list.
- An `impl` target MAY be an instantiation, written `(box [t])`, and the `impl` MAY declare
  its own type parameter list. A parameter of the `impl` is in scope in the target and in
  every member. A parameter name of the `impl` that repeats a parameter of the target is
  `DRG-E3003`, and a target that mentions a parameter the `impl` does not declare is
  `DRG-E3014`.
- A member of an `impl` is a `def-fn` as `docs/ASSOCIATED_FUNCTIONS.md` section 2.4
  requires. It MAY declare its own type parameter list, which is in scope in its own
  signature and body and MUST NOT repeat a parameter of the enclosing `impl` or of the
  target (`DRG-E3003`).
- A qualified call `(box/unwrap [i32] b)` of a generic member follows the same argument
  conventions as a `def-fn` call: the type argument list of the member follows the qualified
  name, and the type argument list of the target is carried by the qualified type when the
  call names one. A qualified call that omits a required type argument list is
  `DRG-E8005`, the code `docs/ASSOCIATED_FUNCTIONS.md` section 5 already reserves for a
  qualified call of a generic member.
- `self` is an ordinary first parameter of the receiver type
  (`docs/ASSOCIATED_FUNCTIONS.md` section 3.4). Substitution treats `self` like any other
  parameter binding, so a specialization of a method on `(box [i32])` receives `(box [i32])`.

### 4.4 Closures (implemented, extends #88)

    (def-fn apply-twice [t] ((f (closure [t] -> t ! (pure))) (x t)) -> t ! (pure)
      (closure-call f (closure-call f x)))

    (def-fn wrap-const [t] ((x t)) -> (closure [i32] -> t ! (pure)) ! (alloc)
      (closure (captures (x t)) ((n i32)) -> t ! (pure)
        x))

The rules are:

- A `closure` form MAY declare a type parameter list in square brackets after the `closure`
  head, in the position the closure type of `docs/SPEC.md` section 4.4 already uses:
  `(closure [t] (captures (x t)) ((p t)) -> t ! (pure) body)`. The list quantifies the type
  variables of the closure, and a `(closure [U ...] -> R ! (eff ...))` type is the type of a
  closure that declares exactly those type parameters in that order.
- A capture entry is `(name type)` and MUST repeat the declared type of the enclosing
  binding exactly, as today. When the declared type of the enclosing binding mentions a type
  parameter of the enclosing declaration, the capture entry MUST mention the same type
  parameter in the same position. A capture entry that spells the parameter under another
  name, or that spells a concrete type where the binding has a parameter, is `DRG-E3003`.
- A closure MUST NOT capture a generic declaration by name. Before monomorphization there is
  no value to capture, and after monomorphization there is no binding under the generic name.
  A capture whose name is a generic `def-fn` of the module is `DRG-E3003`. A closure MAY call
  an instantiation in its body, including one that mentions a parameter of the enclosing
  declaration, and the pass reaches it because `generics-scan` already recurses through the
  whole declaration tree.
- A closure that mentions a parameter of its enclosing declaration and is returned from it is
  emitted inside the enclosing specialization. Such a closure is not a separate
  specialization: the enclosing declaration is monomorphized, and the closure body is
  substituted with it. A closure that declares a type parameter list of its own and is
  applied at more than one type argument vector produces one closure value and one trampoline
  per vector, at the closure declaration site.
- The environment record of a closure is allocated out of the arena, so the instantiated
  closure keeps the `alloc` effect of `docs/SPEC.md` section 4.4. Substitution does not
  change an effect set; a body that requires an effect the declared set does not name stays
  `DRG-E3004` after substitution.

### 4.5 Trait declarations and `impl` (implemented for generic struct/enum targets, extends #173)

- A `def-trait` MAY declare a type parameter list, which is the backing-type list of
  `docs/TRAITS.md` section 2.1. Each method signature MAY additionally declare its own
  parameter list. A method signature MUST name every parameter of the trait in its parameter
  or return types; a method that names none is `DRG-E3003`.
- A `def-impl` MAY declare a type parameter list, and its target type MAY be an instantiation.
  The rules of section 4.3 for a parameter of an `impl`, for a repeated parameter, and for a
  parameter used out of scope apply to a `def-impl` without change.
- A bounded parameter of `docs/TRAITS.md` section 2.3 carries its bound into
  monomorphization. For a specialization of a declaration at a concrete vector, every bound
  of every parameter MUST be satisfiable by a checked `def-impl` of the program for the
  corresponding concrete type. An unsatisfiable bound is `DRG-E3003`, reported before any
  specialization is emitted, exactly as `docs/TRAITS.md` section 5 requires.
- The monomorphizer resolves a call through a bound to the concrete member of the concrete
  type. There is no search, no candidate ranking, and no runtime probe: a specialization
  names one concrete member, and that name is the name the emitted program uses. The
  resolution result of a bound MUST be a pure function of the type-argument vector and the
  impl set of the program.
- Monomorphizing a bounded declaration MUST NOT change its effect checking. An effect the
  bound's method signature does not declare stays `DRG-E3004`.

### 4.6 Cross-module instantiation (implemented, extends #69)

    (module geolib (version "0.1") (exports pair pair/first box) (imports)
      (def-struct pair [a b] (first a) (second b))
      (def-fn pair/first [a b] ((p (pair [a b]))) -> a ! (pure) (field-get p first)))

    (module main (version "0.1") (exports run) (imports (geo "geolib.drg"))
      (def-fn run () -> i32 ! (pure)
        (geo/pair/first [i32 i64] (geo/pair [i32 i64] 1i32 2i64))))

The rules are:

- A module interface MUST carry, for every exported declaration, its type parameter list:
  the declared name, the number of parameters, and the parameter names in declared order.
  The interface is derived from the source of the defining module by the loader of
  `src/modules/loader.lisp`, in the same deterministic topological order the loader already
  uses. It carries no specialization and no type argument.
- An importing module instantiates an exported generic with the type arguments written at its
  own call site or type position. The importing module MUST NOT rely on a specialization the
  defining module happened to emit for its own use: the request is by declared name and type
  argument vector, and the emitted specialization is the one the program-level table of
  section 5.4 produces.
- The type argument count at the boundary MUST equal the parameter count in the interface.
  A mismatch is `DRG-E3015`. This code is distinct from `DRG-E3002`, which stays the code of
  a same-module arity mismatch, because the count at a boundary comes from the interface and
  not from the declaration node.
- A generic declaration that the defining module does not export is `DRG-E6003`
  (`unexported-call`) unchanged. An unqualified instantiation that matches the exports of
  several imported modules is `DRG-E6004` (`ambiguous-import`) unchanged.
- The type argument domain of an imported instantiation is the set of concrete type names
  visible to the importing module plus the names of the declarations of the defining module
  that its interface lists as exported. A type argument that is not in that set is
  `DRG-E3003`, with the message of `docs/DIAGNOSTICS.md` section 4.6.1 and the repair hint
  naming the visible set.
- Cross-module use of a non-generic type name stays outside the multi-module subset of
  `docs/SPEC.md` section 4.6. A type argument that names a declaration is legal only when
  that declaration is a generic declaration exported by an imported module, and the
  instantiation of that declaration is the only cross-module type reference this document
  introduces.
- An `(exports ...)` entry that names a generic declaration is replaced, as today, by the
  sorted list of its concrete specializations in the linked program. The extension of
  `generics-rewrite-exports` to a struct, enum, and associated-function entry is part of this
  issue: the entry MUST become the sorted list of the instantiations the program actually
  uses, and MUST NOT list an instantiation no module requests.

### 4.7 Type argument rules, canonical ordering, and the no-inference rule

- A type argument is a concrete type name: a scalar name of `docs/SPEC.md` section 3.1, the
  name of a `def-struct`, `def-enum`, or `def-array` of the program, an instantiation, or a
  compound type whose parts are those names. Anything else is `DRG-E3003`.
- A type argument MUST NOT be a type parameter of a declaration that is not enclosing the
  instantiation. A bare use of an out-of-scope parameter is `DRG-E3014`.
- Nothing is inferred. A generic name in a value position or a type position without a type
  argument list is `DRG-E3003`, with one exception: the arm pattern of a `match` whose
  scrutinee type determines the instantiation (section 4.2).
- The canonical vector of an instantiation is its written argument list, in written order,
  with each argument in the canonical spelling of `docs/SPEC.md` section 2.3 and every
  compound argument in its canonical parenthesized form. Two vectors that name the same
  instantiation are equal only when they are equal as vectors of canonical type names.
  There is no permutation rule: `(pair [i32 i64])` and `(pair [i64 i32])` are two
  different instantiations, and the canonical ordering of section 6.2 orders the set of
  vectors, never the elements of one vector.
- A type argument list MUST NOT be empty. An empty list is `DRG-E3003`, unchanged.

### 4.8 Phase order

The pass keeps its place in the pipeline. Monomorphization of the whole program runs after
the expander and before the #176 compile-time evaluation phase, before lowering:

    reader -> expander -> monomorphize-program (#177) -> comptime (#176) -> lower
           -> checker -> opt/fuel -> backend

The reasons are the ones the pass already has. The pass is a surface-to-surface rewrite, so
its output is the surface program the lowerer expects, and the lowerer, the checker, and both
backends only ever see concrete monomorphic declarations. A specialization is therefore a
candidate for compile-time evaluation in #176 exactly like a hand-written declaration, and
`docs/COMPTIME.md` needs no rule about generic forms.

Monomorphization of a single module MUST remain expressible as a special case of this order,
so that `monomorphize-module` keeps its current contract for a module nothing imports and
that imports nothing: the output MUST be byte identical to today's output for a module whose
declarations and instantiations are all of the forms `docs/SPEC.md` section 4.9 covers.

## 5. Monomorphization Algorithm

### 5.1 Terminology

- A **generic declaration** is a `def-fn`, `def-struct`, `def-enum`, `def-trait`, `def-impl`,
  `impl` member, or associated function that carries a type parameter list.
- A **request** is a pair of an instantiation site and a type-argument vector. Every request
  names a generic declaration and a vector of the length that declaration declares.
- A **specialization** is the concrete declaration obtained by substituting a vector into a
  generic declaration. It is identified by the triple of its defining module, its declared
  name, and its canonical vector.
- A **program instantiation table** is the map from that triple to the emitted specialization
  name. It is built once per compilation of a linked program and is shared by every module
  of the program.

### 5.2 The algorithm

The pass is a deterministic worklist over requests, in five steps. The algorithm is stated
over a whole program; the single-module case of section 4.8 is the same algorithm with a
table of one module.

1. **Collect.** Walk the whole program in source order and collect every generic declaration,
   every instantiation site, and every bound. Build the program instantiation table as an
   empty map. Check the declaration-level rules of section 4.1 and section 4.2 (repeated
   parameter, reserved name, lowercase spelling, a variant referencing its own
   instantiation). A violation stops the pass before anything is emitted.
2. **Seed.** Enqueue one request per instantiation site, in the order of the walk. Enqueue a
   request for the exported instantiation of each `(exports ...)` entry of a generic
   declaration only when a module of the program requests it, per section 4.6.
3. **Expand.** Take the next request from the worklist in the order defined by section 6.2.
   Substitute the vector into the generic declaration to obtain the specialization. While
   substituting, record every instantiation the substituted body performs at one of the
   declaration's own parameters, and every bound that must be satisfied. Each of those is a
   new request at the vector the substitution gives it. A request whose triple is already in
   the table adds nothing: the specialization is emitted once however many requests name it.
4. **Resolve.** For each accumulated request, check that every bound of every parameter is
   satisfied by a checked `def-impl` of the program, and that every type argument is still a
   concrete type name after substitution. A failure stops the pass before anything is emitted.
   A resolved request makes one entry in the table. The value of the entry is the mangled
   name of section 6.1.
5. **Emit.** Emit every specialization the table holds, once each, in the order of
   section 6.3. Remove the generic declarations themselves. Rewrite each `(exports ...)`
   entry of a generic declaration to the sorted list of the specialization names the table
   holds for it. When the program declares no generic and requests nothing, return the input
   node for node, byte identical.

The pass MUST NOT emit a partial program. A diagnostic at any step discards the whole
specialization set of the affected module, exactly as the pass of today returns no tree on a
diagnostic. A generic declaration that is never requested is not emitted and is not reported.

### 5.3 Deduplication

- The deduplication key is the triple of the defining module, the declared name, and the
  canonical type-argument vector of section 4.7. It is not the mangled name, because two
  different triples could produce one name (section 6.4).
- Two requests with equal keys produce one specialization. The first request in the worklist
  order fixes the position of the specialization in the table; later requests add nothing and
  do not move it.
- The key is structural. Whitespace, comments, the order of the declaration's members, and
  the order of the requests MUST NOT affect it.
- An instantiation written in module `a` of a declaration of module `b` and an instantiation
  written in module `c` of the same declaration at the same vector are one specialization,
  emitted once, in the defining module's section of the linked program.

### 5.4 Termination and bounds

The pass MUST be bounded on every input, and the bound MUST be checked rather than observed.
Three bounds apply, and each has a stated diagnostic.

- **Depth bound.** The depth of a request is one plus the depth of the request that produced
  it, and a seeded request has depth one. The pass MUST reject a request whose depth exceeds
  a fixed implementation limit of 32. The limit is a documented constant of the compiler, it
  does not vary with the input or with the machine, and a program within the limit compiles
  identically on every host. A request beyond it is `DRG-E3011`
  (`generic-instantiation-depth-limit`), and the diagnostic MUST name the chain of
  declarations that forms the path.
- **Instance budget.** The number of entries the program instantiation table may hold is
  bounded by a fixed limit of 1024, the limit the pass already applies per module
  (`*generics-max-specializations*`). A request that would exceed it is `DRG-E3012`
  (`generic-instantiation-budget`). This replaces the current reuse of `DRG-E3003` for the
  condition `"The generic instantiations of this module do not converge to a bounded set."`,
  which is a type-mismatch code and does not name the condition it reports. The old message
  text MUST NOT be reused under the new code without naming the limit it exceeded.
- **Structural recursion.** A generic declaration that produces a request with a type
  argument vector strictly larger than its own is a non-terminating instantiation. Since the
  set of concrete type names of a program is finite, a request cycle that never decreases a
  vector cannot be reached without exceeding one of the two bounds, so the bounds are the
  primary guarantee. A cycle detected before either bound is reached MUST be reported as
  `DRG-E3012` with the cycle named, and MUST NOT be reported as a depth failure.

The three bounds are sufficient for termination. The reachable set of vectors is a subset of
the finite set of vectors over the concrete type names of the program, the depth bound
bounds the length of every request chain, and the instance budget bounds the size of the
table. A conforming compiler MUST therefore terminate on every input, and it MUST report one
of the codes above rather than exhaust memory or loop.

### 5.5 Interaction with the build cache and with module linking

- The pass runs on the whole linked program, so the program instantiation table is not a
  per-module artifact and MUST NOT be serialized into a per-module cache entry. A module
  cached alone would hold a set of specializations that is stale as soon as another module
  requests a new vector from the same declaration.
- The content-addressed key of `src/cache.lisp` (`cache-key`, SHA-256 over the compiler
  version, the target, the memory and fuel limits, the contract mode, and the whole source
  text) already covers the inputs the pass reads. The cache stays disabled for a
  multi-module source, as it is today, because the entry file alone does not determine the
  program. A single-module program with generics keeps its cache entry, and the specialization
  set of that program MUST be a pure function of the source text the key covers.
- The pass MUST NOT read the clock, the file system beyond the imported sources the loader
  already reads, the environment, or any hash-table iteration order. The set of
  specializations and the order they are emitted in MUST be identical for two runs on two
  hosts with two different directory layouts.


## 6. Mangling, Canonical Ordering, and Stability

### 6.1 The mangling

The specialization mangling of `docs/SPEC.md` section 4.9 is kept: the declared name, two
underscores, and the type arguments joined by single underscores (`generics-mangle`):

    generics-mangle "identity" ("i32")       =>  identity__i32
    generics-mangle "pair" ("i32" "i64")     =>  pair__i32_i64
    generics-mangle "maybe" ("i32")          =>  maybe__i32

The extension adds two cases and one escape rule.

- **An instantiation as a type argument.** When a type argument is itself an instantiation,
  it is spelled in full, in the same mangling. `(box [(pair [i32 i64])])` therefore mangles
  to `box__pair__i32_i64`. The inner double underscore is unambiguous because a type argument
  is always a type name and never a declaration that carries a vector of its own at that
  level.
- **A cross-module specialization.** The linker of issue #69 mangles every imported
  declaration to `<module>__<name>` (`module-mangle`), with `/` in the module name replaced
  by `_`. The specialization name is composed in one fixed order: the generic mangling is
  applied first, and the module mangling is applied to its result. A specialization of
  `pair/first` at `[i32 i64]` in module `geo` is therefore `geo__pair/first__i32_i64` before
  the identifier escaping, and is escaped to a C symbol by the table of `docs/ABI.md`
  section 6.1. The composition order is fixed and is part of this specification: applying the
  two manglings in the other order would give a different, non-interoperable name.
- **Reserved separator.** Because both manglings use the two-character separator `__`, a
  declared name MUST NOT contain `__` in a program that contains at least one generic
  declaration. Such a name is `DRG-E3013` (`generic-name-collision`), reported at the
  declaration, because no injective composition exists for it. This is the one new
  restriction the extension puts on an identifier, and a program without generics is
  unaffected by it.

### 6.2 Canonical ordering of type arguments and of requests

- The type arguments of one instantiation keep their written order. Substitution is
  positional: the i-th parameter of the declaration takes the i-th type argument of the
  vector. There is no sorting, no reordering, and no deduplication of equal arguments.
  `(pair [i64 i32])` is not `(pair [i32 i64])`.
- A compound type argument is spelled in its canonical parenthesized form as it appears in
  the source, with the scalar names of `docs/SPEC.md` section 3.1 in their canonical
  lowercase spelling. No other normalization is applied.
- The order of the worklist is the lexicographic order (`string<`) of the specialization
  names of the table, the order the pass already uses for pending requests. Two names are
  compared as byte strings. The order does not depend on the order of the call sites, on the
  order of the declarations, or on the order the modules are visited in.

### 6.3 Emission and the emitted set

- Every specialization of the table is emitted exactly once. For a single-module program it
  sits at the position of the first generic declaration of the module, and the
  specializations are emitted in the lexicographic order of their mangled names, which is the
  behaviour of today's pass (`generics-sorted-specializations`).
- For a linked program the module order is the deterministic topological order the loader
  already computes: dependencies first, with a lexicographic tie break on the module name.
  The specialization of a declaration sits in the block of its defining module.
- The emitted set is a pure function of the source text of the program and of the set of type
  names it declares. The build is reproducible: two compilations of the same program on the
  same target produce the same linked module, the same WebAssembly bytes, and the same C99
  source bytes.
- A specialization that no module requests is not emitted. A generic declaration that is
  never requested leaves no trace in the emitted program.

### 6.4 ABI and symbol stability

- The specialization name IS the Core IR name of the declaration. It is exported verbatim by
  the WebAssembly backend (`docs/ABI.md` section 6.3: exports are never escaped or
  lower-cased) and is escaped by the table of `docs/ABI.md` section 6.1 under the `drg_fn_`
  prefix on the C99 backend. No backend re-mangles a specialization name.
- A specialization name is stable: it is a pure function of the defining module name, the
  declared name, and the canonical type-argument vector. It MUST NOT depend on the position
  of the instantiation in the file, on the position of the declaration in the module, on the
  number of other specializations, or on the compiler version. A later compiler version emits
  the same name for the same declaration and the same vector.
- A name, once emitted, is never reused for a different declaration. Where a collision is
  possible, the compiler reports `DRG-E3013` instead of picking a winner. This is the rule
  `docs/DIAGNOSTICS.md` section 4.7 applies to a diagnostic code, applied here to an emitted
  symbol.
- The link step MUST check that the emitted declaration names of the linked program are
  distinct. A duplicate is `DRG-E6006` (`link-collision`) when two different modules declare
  it, and `DRG-E3013` when the duplicate is produced by the mangling of a specialization.

## 7. Diagnostics

The generics stage keeps its stage name (`generics`) and reuses the codes of
`docs/DIAGNOSTICS.md` section 4.6.1 wherever they already express the condition. No
registered code changes its meaning (`docs/DIAGNOSTICS.md` section 4.7).

### 7.1 Codes reused without change

| Code | Condition of this document |
| --- | --- |
| `DRG-E3002` | A same-module instantiation names a number of type arguments other than the number of type parameters of the declaration. |
| `DRG-E3003` | A generic declaration is malformed, declares a repeated type parameter, or redeclares a name; a parameter name is reserved, is a scalar type name, or is not lowercase; a type-argument list is empty or holds a non-symbol; a type argument is not a concrete type name visible to the module; an instantiation names a declaration that is not generic; a generic name is written without its type arguments outside a `match` pattern; a capture of a closure does not repeat the declared type of its binding; a closure captures a generic declaration; a variant of a generic enum is matched at another instantiation; two arms of one `match` name different instantiations; a bound of a bounded parameter has no checked `def-impl` for the concrete type. |
| `DRG-E3004` | An instantiated body requires an effect its declared effect set does not name. |
| `DRG-E3005` | A `match` over an instantiated enum does not cover every variant. |
| `DRG-E6003` | An importing module names an instantiation of a declaration the defining module does not export. |
| `DRG-E6004` | An unqualified instantiation matches the exports of several imported modules. |
| `DRG-E6006` | The linked program would hold two declaration names that collide across modules. |
| `DRG-E8005` | A qualified call of a generic associated function omits its type-argument list. |

### 7.2 Codes added by this document (implemented, #177)

| Code | Name | Condition | Fields |
| --- | --- | --- | --- |
| `DRG-E3011` | `generic-instantiation-depth-limit` | A chain of generic instantiations exceeds the fixed depth bound of section 5.4. | `expected`: the depth bound; `found`: the observed depth; the message MUST name the chain of declarations in source order. |
| `DRG-E3012` | `generic-instantiation-budget` | The reachable specialization set of the program exceeds the fixed instance budget of section 5.4, or a request cycle is detected before either bound is reached. | `expected`: the instance budget; `found`: the observed count; for a cycle the message MUST name the cycle. |
| `DRG-E3013` | `generic-name-collision` | Two specializations of one program, or one specialization and one declared name, map to one Core IR name; or a declaration whose name contains the reserved `__` separator appears in a program that contains a generic declaration. | `expected`: `"unique emitted name"`; `found`: the colliding source names, in source order. |
| `DRG-E3014` | `generic-type-variable-unbound` | A type parameter of a declaration is used outside the region it is in scope in (section 4.1), or an `impl` target names a parameter the `impl` does not declare. | `expected`: the parameter list in scope; `found`: the parameter name observed. |
| `DRG-E3015` | `generic-boundary-arity` | An instantiation across a module boundary supplies a number of type arguments other than the number the exported declaration's interface declares. | `expected`: the interface count and parameter names; `found`: the list supplied. The diagnostic MUST name the module and the declaration. |
| `DRG-E3017` | `generic-recursive-layout` | A `def-enum` or `def-struct` carries a payload or a field of its own instantiation at the identical type-argument vector, so its layout does not terminate. | `expected`: `"finite layout"`; `found`: the recursive type, spelled in the mangling of section 6.1. |

Numbering note: `DRG-E3011` starts after the last code another planned specification claims.
`DRG-E3007` through `DRG-E3009` are claimed by `docs/CONCURRENCY.md`, `DRG-E3010` by
`docs/PATTERNS.md`, and `DRG-E3016` is left unallocated as a margin for the trait work of
#173. A code reserved here MUST be registered in `docs/DIAGNOSTICS.md` section 4.3 with this
name and this condition when #177 lands, and MUST be listed as `Reserved` in the coverage
matrix of section 4.8 until an emitter site and a test both exist.

### 7.3 Diagnostic invariants

- Every diagnostic of the extension is emitted at the stage that detects it: `generics` for a
  condition the pass detects, and `lower`, `backend-wasm`, or `backend-native` for a
  condition a later stage detects. No diagnostic is emitted twice for one cause.
- A diagnostic that names a specialization MUST name it in the mangling of section 6.1, so
  that the name the user sees is the name the symbol table holds.
- A diagnostic on a chain, a cycle, or a collision MUST name every declaration of the chain,
  the cycle, or the collision, in source order, so that the report never depends on traversal
  order.
- The message and the `repair_hint` of a reserved code MUST NOT be produced by a compiler
  that has not implemented the condition. On `main`, the surface forms that would raise them
  are refused earlier as `DRG-E3003` or `DRG-E4001`, which is the behaviour a conforming
  pre-#177 compiler is required to keep.

## 8. Backend Emission and Parity Invariants

Monomorphization is a surface-to-surface rewrite that runs before lowering, so the lowerer,
the checker, and both backends see only concrete declarations. No backend learns a new
concept from this issue. What follows is the part both backends MUST agree on.

### 8.1 WebAssembly MVP

- A specialization is an ordinary function, struct, or enum of the module. It receives an
  index from the deterministic index assignment of `docs/BACKEND_WASM.md` section 3 in the
  order the specializations are emitted (section 6.3), so the index of a specialization is
  as deterministic as its name.
- The specialization name is exported verbatim under the `(exports ...)` entry it belongs
  to, and no export, import, or host shim is added by this issue. Cross-module
  specialization calls are direct calls inside one flat module: the loader already flattens
  the import graph, so no Wasm import exists for a specialization.
- A monotonic aggregate (a specialization of a generic `def-struct` or `def-enum`) keeps the
  layout of `docs/ABI.md` sections 4.1 and 4.3. Aggregate **values** as function operands
  stay planned for both backends (`docs/ABI.md` section 6.5), so a specialization that
  passes an aggregate by value is out of scope here and is refused as `DRG-E4001` exactly as
  a hand-written declaration of the same shape is refused.

### 8.2 Strict C99

- A specialization is emitted as one C function with the `drg_fn_` prefix and the identifier
  escaping of `docs/ABI.md` section 6.1, which maps `__` to nothing special but escapes any
  character that is not alphanumeric. `geo__pair/first__i32_i64` therefore becomes
  `drg_fn_geo__pair_x002f_first__i32_i64`, and two distinct specialization names remain two
  distinct C symbols, because the escaping of section 6.1 is total and injective.
- The generated unit MUST compile with `-Wall -Wextra -Werror`. A specialization emits no
  warning, no unused helper, and no symbol that the runtime header does not declare.
- The C99 emitter MUST NOT reorder the specializations relative to the order of section 6.3,
  so the emitted C source is byte stable across runs.

### 8.3 Parity invariants

For a program that uses the constructs of this document, the two backends MUST satisfy the
following. Where a backend disagrees with a rule below, the backend that disagrees is
defective, in the sense of `docs/ABI.md` section 0.3.

1. **Same value.** A specialization of the same declaration at the same vector computes the
   same value on both backends for the same inputs, including at the boundary values of the
   substituted type.
2. **Same trap.** The same input reaches the same trap point with the same trap kind. A
   bounds failure inside an instantiated body traps through the same runtime path as the
   equivalent hand-written declaration.
3. **Same tag order.** A generic enum instantiated at any vector keeps the variant order of
   its declaration, and the tag value of a variant is its declaration order on both backends.
4. **Same exhaustive check.** A `match` over an instantiated enum is exhaustive by the
   variants of the declaration, and the two backends accept and refuse the same programs.
5. **Same escaping effect.** A specialization whose name contains `/`, `?`, `!`, `.`, or `-`
   is exported verbatim on WebAssembly and escaped on C99, and the C symbol is a pure
   function of the Core IR name on both (thread the same name through both emitters in one
   test).
6. **Byte identical for no generics.** A module that declares no generic and requests none
   produces the same WebAssembly, WAT, and C99 bytes as before the feature existed. This is
   the invariant the current pass already guarantees and that this issue MUST extend to
   only the programs it actually changes.
7. **Deterministic across hosts.** Two runs on two hosts with different directory layouts
   and different file-system enumeration orders produce the same specializations in the same
   order.

## 9. Conformance and Verification Plan

### 9.1 Positive fixtures

Each fixture is one module (or one linked multi-module program) plus one expected output
record, added to `tests/conformance/fixtures/` under the naming convention already used there
(`pos-<area>-<subject>.drg`).

| Fixture | What it proves |
| --- | --- |
| `pos-generics-enum-instantiate.drg` | A generic `def-enum` instantiated at two scalars, matched exhaustively, value printed identically on both backends. |
| `pos-generics-enum-nested.drg` | A generic enum whose payload is another instantiation (`(maybe [(pair [i32 i64])])`), exercising the nested mangling of section 6.1. |
| `pos-generics-closure-capture.drg` | A closure that captures a binding whose type mentions a parameter of the enclosing declaration (section 4.4). |
| `pos-generics-closure-abstract.drg` | A closure with its own type parameter list, applied at two vectors, and a `(closure [t] -> t ! (pure))` parameter type. |
| `pos-generics-struct-method.drg` | A generic `def-struct`, an `impl` at an instantiation, and a qualified `Type/method` call of it (planned together with #175). |
| `pos-generics-trait-bound.drg` | A bounded parameter whose bound has one checked `def-impl`, dispatched statically (planned together with #173). |
| `pos-generics-cross-module.drg` | One library module that exports a generic `def-fn` and a generic `def-struct`, and an entry module that instantiates each at a vector the library itself does not use. |
| `pos-generics-cross-module-two-requesters.drg` | Two importing modules that request the same declaration at the same vector: one specialization is emitted, once. |
| `pos-generics-no-inference.drg` | Every instantiation supplies its explicit list; the fixture confirms that no inference path exists by pairing with the negative case below. |

A positive fixture MUST carry the same expected stdout on the WebAssembly and the C99 run,
and the harness MUST compare both.

### 9.2 Negative fixtures

| Fixture | Expected code |
| --- | --- |
| `neg-generics-enum-arity.drg` | `DRG-E3002` |
| `neg-generics-repeated-param.drg` | `DRG-E3003` |
| `neg-generics-missing-type-args.drg` | `DRG-E3003` |
| `neg-generics-closure-inner-capture.drg` | `DRG-E3003` |
| `neg-generics-capture-generic-decl.drg` | `DRG-E3003` |
| `neg-generics-enum-match-mismatch.drg` | `DRG-E3005` |
| `neg-generics-depth-limit.drg` | `DRG-E3011` |
| `neg-generics-instance-budget.drg` | `DRG-E3012` |
| `neg-generics-name-collision.drg` | `DRG-E3013` |
| `neg-generics-param-out-of-scope.drg` | `DRG-E3014` |
| `neg-generics-boundary-arity.drg` | `DRG-E3015` |
| `neg-generics-recursive-layout.drg` | `DRG-E3017` |
| `neg-generics-unexported-generic.drg` | `DRG-E6003` |
| `neg-generics-ambiguous-import.drg` | `DRG-E6004` |

### 9.3 Multi-module verification

1. A linked program whose library module exports a generic `def-fn` and whose entry module
   instantiates it at a vector the library never uses compiles, and the emitted program
   contains one specialization named by the composition of section 6.1.
2. An importing module that names an instantiation at a wrong number of type arguments fails
   with `DRG-E3015`, and the diagnostic names the module and the declaration.
3. Two importing modules that request the same declaration at the same vector produce one
   emitted specialization and no duplicate declaration.
4. Two modules that would emit one declaration name fail with `DRG-E6006`, or with
   `DRG-E3013` when the duplicate comes from the mangling.
5. An import cycle among modules that both declare generics still fails with `DRG-E6002`
   before monomorphization runs, so a cycle inside the instantiation graph can never be
   confused with a cycle in the import graph.
6. The link order and therefore the emitted order are the topological order of the loader,
   and reordering the `(imports ...)` entries of a module does not change the emitted
   program.


### 9.4 Wasm and C99 parity verification

1. Every positive fixture of section 9.1 is compiled for both targets by one test, and the
   captured output of the two runs MUST be equal byte for byte.
2. The one-level and two-level specialization names of section 6.1 are threaded through both
   emitters in one test, which asserts the WebAssembly export name and the escaped C symbol
   for the same Core IR name, in the style of the `ABI-8` check of `docs/ABI.md`.
3. A fixture whose specialization name contains an escaped character proves that the C
   symbol is `drg_fn_` plus the escaped name and that the Wasm export is the name verbatim.
4. The no-generics byte identity of section 8.3 item 6 is checked by compiling one module
   that declares no generic before and after the change and comparing the artifacts.

### 9.5 Determinism verification

1. Compile the same multi-module program twice in one process and in two processes; the
   emitted artifacts MUST be byte identical.
2. Shuffle the declaration order in a harness and confirm the emitted specialization order is
   unchanged, since it is the lexicographic order of the mangled names and not of the
   sources.
3. Instantiate the same declaration from ten call sites and confirm one emitted
   specialization.
4. Confirm that the specialization set is unchanged when the `(imports ...)` entries and the
   module file enumeration order are permuted.

### 9.6 Test placement and the level reached

The core generic tests live in `tests/generics-tests.lisp` and the extended generic tests
for issue #177 (generic enums, nested instantiations, generic closures, trait-generic
integration, cross-module generic instantiation and deduplication, bounds/collision/scoping
diagnostics `DRG-E3011` through `DRG-E3015` and `DRG-E3017`, and deterministic Wasm/C99
emission with Node.js Wasm execution parity) live in `tests/generics-ext-tests.lisp`,
registered in `drogen.asd` and `tests/suite.lisp`.

## 10. Open Questions

1. **Depth bound value.** Section 5.4 states a depth of 32. The implemented pass has no depth
   bound at all and only an instance cap, so the value is a design choice and not a
   measurement. Should it be a documented compiler constant that a build profile may raise,
   or be fixed forever so that two compilers agree on which programs are accepted?
2. **The instance budget and the pass unit.** The current cap of 1024 applies per module.
   Section 5.4 keeps the number and applies it per program, so a linked program of ten
   modules loses budget it used to have per module. Is a per-module budget under a
   program-wide ceiling the better rule?
3. **A fat-pointer type as a type argument.** The scalar set of `docs/SPEC.md` section 3.1
   includes `str` and `bytes`, so both are legal type arguments on paper. Whether that stays
   true before the aggregate passing of `docs/ABI.md` section 6.5 lands, given that both are
   fat-pointer views, is undecided.
4. **Cross-module specialization visibility.** Section 4.6 says the specialization is the one
   the program table produces. Should a request from another module extend the defining
   module's set (the rule stated here), or should the importing module emit its own copy
   under a distinguishing name? The first keeps one function per vector per program; the
   second keeps a module's object file self-contained.
5. **Whether a match pattern may omit the type arguments at all.** Section 4.2 permits it
   because the scrutinee type determines the instantiation. The strict reading of
   `docs/SPEC.md` section 4.9 never allows an omitted list. The strict reading is simpler and
   costs one spelling per arm.
6. **Reserved `__` in identifiers.** Section 6.1 forbids `__` in a declared name once a
   program contains a generic. That is a source-level restriction introduced for a mangling
   reason. Is it acceptable, or should the composition of the two manglings be reworked, for
   example to a fixed-width prefix or an escaped separator, so that no identifier is
   forbidden?
7. **The unallocated `DRG-E3016` slot.** It is left free here as a margin for the trait work
   of #173. If #173 needs no code of its own, the slot should be retired rather than left in
   the registry.
8. **Whether a specialization can be named by a test block.** A generic declaration has no
   `def-test`, since `def-test` names a concrete `def-fn`. How a test names one
   specialization of a generic is not answered here and may belong to the `def-test` work of
   issue #80.

## 11. Provenance and License

This document is original cleanroom work for `xydrogen-z/drogen`, released under
`AGPL-3.0-or-later`, in the sense of `docs/CLEANROOM.md`. It contains no third-party source,
no third-party compiler table, and no third-party emitter table. The syntax, the mangling,
the ordering rule, the bounds, and the reserved codes are Drogen-specific and were derived
from `docs/SPEC.md`, `docs/ABI.md`, `docs/DIAGNOSTICS.md`, `docs/TRAITS.md`,
`docs/DYN_TRAITS.md`, `docs/ASSOCIATED_FUNCTIONS.md`, and `docs/COMPTIME.md` of this
repository, and from a read-only reading of `src/generics.lisp`, `src/modules/loader.lisp`,
`src/cache.lisp`, `src/lower/lower.lisp`, and `tests/generics-tests.lisp`.

The core capabilities of this document (generic `def-enum`, generic closures and
higher-order generic functions, trait integration for generic structs/enums, cross-module
generic exports/imports with deterministic deduplication, and diagnostics `DRG-E3011`
through `DRG-E3015` and `DRG-E3017`) are implemented for issue #177 and tested in
`tests/generics-tests.lisp` and `tests/generics-ext-tests.lisp`. Non-extended modules
remain byte-identical.
