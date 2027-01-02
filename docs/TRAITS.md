# Drogen Traits and Bounded Generics Specification v0.1

| Field | Value |
| --- | --- |
| Status | Implemented (#173) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #173 (Add traits / interfaces with bounded generic type parameters) |
| Depends on | `docs/SPEC.md`, `docs/CORE_IR.md`, `docs/DIAGNOSTICS.md`, `docs/ARCHITECTURE.md` |

This document specifies the trait system and bounded parametric generics of Drogen: named
sets of method signatures, explicit implementations of those signatures for concrete types,
and type parameters constrained by those traits. It is the direct continuation of the
parametric generics of `docs/SPEC.md` section 4.9 and of the monomorphization pass of
`src/generics.lisp`.

**Static traits and bounded generics (#173) are implemented** in `src/traits.lisp`,
`src/generics.lisp`, `src/reader/reader.lisp`, `src/lower/lower.lisp`, and
`src/modules/loader.lisp`, covered by `tests/traits-tests.lisp`. Implemented capabilities
include `def-trait` (zero, one, and multi-parameter `[a b]`), `def-impl` (single target or
bracketed multi-parameter targets), bounded generic parameters `[t: eq]`, multiple bounds
`[t: eq hash]`, independent bounded parameters `[a: eq b: ord]`, unqualified trait method
calls inside bounded generic bodies, qualified `trait/method` and `mod/trait/method` calls,
effect propagation (`DRG-E3004`), cross-module export visibility, orphan rule enforcement,
overlapping-impl coherence rejection across linked modules, and deterministic static
monomorphization with zero runtime overhead. Dynamic trait objects (#174) remain planned
and are not implemented.

Note on symbol naming: `src/reader/reader.lisp` forbids `?` in surface symbol names per
`docs/SPEC.md` section 2.3. Examples in section 2 below that show `eq?`/`neq?` are
illustrative shorthand; valid Drogen source uses lowercase symbol names such as `is-eq`
and `is-neq`.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Motivation

A parametric generic in Drogen today is fully open: the body of `(def-fn identity [t] ...)`
may use its type parameter only through operations that are valid for every concrete type
argument, which in practice means passing it around and returning it. Any richer body
would need a hidden assumption about `t` that the compiler never checks. Traits make that
assumption explicit and checkable:

- An interface is written down once, as a `def-trait`, and every requirement of every
  type claiming to satisfy it is spelled out in a `def-impl` that the compiler checks.
- A bounded generic parameter names the traits it requires, so the body may call exactly
  the methods those traits declare and nothing else.
- Dispatch is static. A bounded type parameter is resolved at the call site, and the
  monomorphizer emits a concrete specialization that calls the concrete method of the
  concrete type. There is no runtime probe and no search.
- No implicit conversion takes part in matching a bound. A type satisfies a trait because
  an implementation was written and checked, not because the types happen to be
  convertible.

Three properties follow and MUST hold for every trait construct: an error in an interface,
an implementation, or a bound is reported at compile time with a registered diagnostic;
the set of specializations a module needs is finite and emitted in a fixed order; and a
module that declares no trait, no impl, and no bound is compiled exactly as it is today.

## 2. Surface Syntax

Traits and bounds reuse the surface forms and bracket conventions already specified in
`docs/SPEC.md` section 4.9. Symbols follow the canonical lowercase spelling of
`docs/SPEC.md` section 2.3.

### 2.1 Trait declaration

    (def-trait eq [t]
      (eq? (self t that t) -> bool ! (pure))
      (neq? (self t that t) -> bool ! (pure)))

A `def-trait` names a trait and a list of type parameters in square brackets. In the
intended use that list has length one and names the backing type of the trait, which is
the receiver type `Self` in other notations; a trait whose parameter list is empty
describes a property of a type that has no receiver, and a trait with more than one
parameter is permitted but its method signatures MUST name every parameter. Each member of
the body is a method signature of the shape `(name (param type) ...) -> type ! effects`.
A method signature MUST declare its effect set explicitly; an omitted effect set is
`DRG-E3003`.

A trait declaration MUST NOT contain a method body. A method name repeated inside one
trait, or a trait whose name collides with another declaration of the module, is
`DRG-E3003`.

### 2.2 Trait implementation

    (def-impl eq i64
      (def-fn eq? ((self i64) (that i64)) -> bool ! (pure)
        (i64-eq self that))
      (def-fn neq? ((self i64) (that i64)) -> bool ! (pure)
        (i64-ne self that)))

A `def-impl` names a trait, a type expression, and the concrete `def-fn` definitions that
implement the trait's methods for that type. The implementer type MUST be a concrete type
of the module: a scalar type name of `docs/SPEC.md` section 3.1, or a `def-struct` or
`def-enum` name the module declares. `def-impl` on a type parameter, on an unknown type,
or on a type of another module that the module does not own is `DRG-E3003`; the ownership
rule is the orphan rule of section 3.1.

Every method signature of the trait MUST have exactly one matching `def-fn` in the impl,
with the same arity, the same parameter types after substituting the impl type, and the
same return type and effects. A missing method, an extra method, a mismatched signature,
or a mismatched effect set is `DRG-E3003`. An impl MAY include a `def-fn` that is not a
method of the trait only if the trait declares that name; there are no private helper
methods in an impl.

Impls are ordered by the compiler. The order in which impls appear in the source MUST NOT
affect the emitted program.

### 2.3 Bounded generic parameters

A bound is written inside the type parameter list, after a colon:

    (def-fn max-of [t: eq] ((a t) (b t)) -> t ! (pure)
      (if (eq? a b) a b))

    (def-fn dedupe [t: eq hash] ((xs (array t))) -> (array t) ! (pure)
      ...)

`[t: eq]` reads: `t` may be any concrete type for which an `def-impl eq` exists. Several
bounds on one parameter MAY be separated by whitespace inside the same bracket entry, and
each named trait MUST be implemented for the concrete type argument. Bounds on several
parameters are written independently, as in `[a: eq b: ord]`.

An unbounded parameter keeps its existing spelling `[t]`, so every generic module of
`docs/SPEC.md` section 4.9 remains valid without change. A bound MUST name a declared
trait; an unknown trait name, a bound on a parameter that the declaration does not
introduce, or a malformed bound entry is `DRG-E3003`. Within the body of a bounded
generic, a method of a bound trait MAY be called on a value of that parameter type with
the ordinary call syntax; a method of a trait that is not a bound of that parameter MUST
NOT be called, and doing so is `DRG-E3003`.

Nothing is inferred at the call site. A generic function with a bounded parameter keeps
the explicit instantiation of `docs/SPEC.md` section 4.9, so `(max-of [i64] 3i64 7i64)` is
the call spelling, and the bound is checked against the named type argument.

## 3. Coherence and Resolution Rules

### 3.1 No orphan and no overlapping implementations

An implementation is admissible only when the module that declares it owns the trait or
the type. A trait is owned by the module that declares the `def-trait`, and a type is
owned by the module that declares the `def-struct`, `def-enum`, or scalar declaration that
introduces it. An impl of a trait owned elsewhere for a type built from foreign parts is
rejected as an orphan.

Two impls of the same trait for the same type MUST NOT both be in scope, whether they
come from the same module or from two linked modules of the import graph. An orphan impl,
an overlapping impl, or a colliding impl after module linking MUST be rejected
deterministically with `DRG-E3003`, and the diagnostic MUST name the trait, the type, and
the modules that contribute the conflicting impls so the same program always produces the
same message.

Because at most one impl of a trait exists for a concrete type, method resolution is a
total function of `(trait, type, method)`. Resolution MUST NOT use a preference order, a
specificity ranking, or a search that can fail silently.

### 3.2 Effect bounds on trait methods

Every method signature of `def-trait` carries an explicit effect set drawn from the five
tag lattice of `docs/CORE_IR.md` section 5.1. The effect set of the implementing
`def-fn` MUST be a subset of the declared effect set of the signature, exactly as a call
through the trait is checked against a declared contract. An implementation that requires
an effect its signature does not declare is `DRG-E3004` (`undeclared-effect`).

Calling a trait method inside a bounded generic MUST require the declared effect set of
that method in the caller's own effect set. The checker therefore treats the bound's
signature, not the concrete implementing function, as the effect contract of the call,
and a bounded generic whose body performs an undeclared effect is `DRG-E3004` in the same
way as any other function.

### 3.3 Deterministic monomorphization

Trait resolution is a compile-time step that extends the pass of `src/generics.lisp`. It
runs on the surface AST before lowering, so the lowerer, the checker, and both backends
still see only monomorphic declarations. The pass MUST:

1. Resolve each bounded generic instantiation to the impls selected by its concrete type
   arguments before any code is emitted.
2. Emit one specialization per mangled name, using the naming rule of `docs/SPEC.md`
   section 4.9, so a bounded instantiation of `max-of` at `i64` emits `max-of__i64`. The
   bound check does not change the mangled name.
3. Order specializations lexicographically by mangled name, in the position of the first
   generic declaration, so the order of the call sites cannot reorder the output.
4. Remove every `def-trait` declaration and every `def-impl` declaration from the emitted
   program, since no runtime representation of either remains in the monomorphic program.
5. Leave a module that declares no trait, impl, or bound unchanged, node for node, so its
   emitted artifact stays byte identical.

An instantiation whose type argument has no impl of a bound trait, or has an impl that is
rejected by section 3.1, MUST be reported as `DRG-E3003` before monomorphization emits
anything. A generic that instantiates a bounded generic at one of its own parameters is
resolved transitively by the same fixpoint, and the hard specialization cap of
`src/generics.lisp` applies unchanged.

## 4. Related Work and Boundaries

### 4.1 Dynamic trait objects (Planned, #174)

This document specifies static dispatch only. Calling a trait method on a value whose
concrete type is known only at runtime, through a dynamic trait object, is the subject of
issue #174. A trait object is planned to be a fat pointer carrying a vtable, and that
representation is specified separately; issue #174 owns the surface syntax, the vtable
layout, and the ABI contract of a trait object. Nothing in this document defines a trait
object, and a type position that names a trait is `DRG-E3003` until #174 lands.

### 4.2 Qualified method syntax (Planned, #175)

This document specifies method calls through a bound parameter and calls on a name in
scope. The qualified spelling `Type/method`, which names the implementing type
explicitly to disambiguate a method of one type, is the subject of issue #175. Issue #175
owns that syntax and its resolution rules, including its interaction with the qualified
`module/name` form of `docs/SPEC.md`. This document does not add it.

## 5. Verification and Conformance Plan

Conformance for issue #173 is a set of positive and negative cases in the existing SBCL
test suite plus fixtures in the conformance directory of `docs/DIAGNOSTICS.md`, following
the arrangement already used for parametric generics.

Positive cases that MUST pass:

1. A trait with two methods and a single impl of that trait for `i64`, compiled and running
   with the expected results on both backends.
2. A bounded generic `(def-fn max-of [t: eq] ...)` instantiated at two concrete types,
   emitting two specializations with the mangled names of `docs/SPEC.md` section 4.9.
3. A generic carrying two bounds on one parameter, and a generic with bounds on two
   parameters, both type checked and monomorphized.
4. A module with no trait, impl, or bound, whose emitted artifact is byte identical to the
   artifact of the same module before the feature lands.
5. A bounded generic instantiated twice at the same type, emitting one shared specialization
   per mangled name, and emitting specializations in lexicographic order regardless of call
   site order.

Negative cases that MUST be rejected with the stated code:

1. A trait with a repeated method name, or a method signature with no effect set: `DRG-E3003`.
2. An impl that omits a method, adds an unknown method, or mismatches a signature: `DRG-E3003`.
3. An impl whose effect set exceeds the declared signature: `DRG-E3004`.
4. An orphan impl, and two impls of one trait for one type, including two impls that
   arrive from different modules through `imports`: `DRG-E3003`.
5. A bound naming an unknown trait, and an instantiation of a bounded generic at a type with
   no impl of a bound trait: `DRG-E3003`.
6. A bounded generic whose body calls a method of a trait that is not a bound of the
   parameter, and an undeclared effect in the body: `DRG-E3003` and `DRG-E3004`
   respectively.
7. A trait name used in a type position before #174 lands, and a qualified `Type/method`
   spelling before #175 lands: `DRG-E4001`.

Every negative case above MUST name the diagnostic code, and the diagnostic MUST be
produced deterministically: the same program yields the same code at the same stage with
the same message.
