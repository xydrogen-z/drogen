# Drogen Associated Functions and Qualified Type/Method Syntax Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Implemented (#175)** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, grammar table, or emitter table. |
| Issue | #175 (Add explicit associated functions and qualified Type/method syntax) |
| Implementation state | Implemented in `src/assoc-fn.lisp`, a surface to surface pass that `src/lower/lower.lisp` runs right after the monomorphization of `src/generics.lisp` and right before lowering. `(impl Type (def-fn ...))`, the qualified call `(Type/method ...)`, the module-qualified call `(mod/Type/method ...)`, the explicit `self` receiver, the export of `Type/name`, generic members, and the five `DRG-E8xxx` diagnostics of section 5 are accepted and reported. The reader of `src/reader/reader.lisp` accepts the two-segment and three-segment qualified names of section 2.5, and the loader of `src/modules/loader.lisp` elaborates a loaded module before it collects its exports and function records. Verified by `tests/assoc-fn-tests.lisp`, and exercised by `examples/associated_functions_demo.drg`. |
| Depends on | `docs/SPEC.md`, `docs/ARCHITECTURE.md`, `docs/CORE_IR.md`, `docs/ABI.md`, `docs/DIAGNOSTICS.md`, `docs/TRAITS.md`, `docs/CLEANROOM.md` |

This document specifies *associated functions*: functions attached to one named type by an
`impl` declaration, reached by the qualified spelling `Type/method`. The facility is purely
lexical and static. Nothing in this document describes shipped behaviour: every form, rule,
name, and diagnostic named below is a target an implementation MUST satisfy.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`. The rule of `docs/ABI.md` section 0.3 applies: no sentence of this
document MAY be read as a claim that a feature exists unless the implementation state above
names it as implemented.

## 0. Status, Scope, and Non-Goals

| Item | State |
| --- | --- |
| `(impl Type (def-fn ...))` declaration | Implemented (#175) |
| Qualified call `(Type/method args ...)` | Implemented (#175) |
| Module-qualified call `(mod/Type/method args ...)` | Implemented (#175) |
| Explicit `self` receiver convention | Implemented (#175) |
| Export of an associated function `Type/name` | Implemented (#175) |
| Generic associated function `Type/name__t1_t2` | Implemented (#175) |
| Module-level `def-fn` and the unqualified call of `docs/SPEC.md` section 4.4 | Implemented, unchanged |
| Qualified `module/name` call of issue #69 | Implemented (`src/modules/loader.lisp`), unchanged |
| Generic monomorphization of issue #87 | Implemented (`src/generics.lisp`), unchanged |

A module that declares no `impl` and writes no qualified type call MUST compile to the exact
bytes it compiled to before this facility existed (section 8).

### 0.1 No argument-dependent lookup

Resolution is **not** argument-dependent. An unqualified call `(m a1 ... an)` MUST NOT resolve
to an associated function, not even when exactly one type in the program declares a member
named `m`. The resolution result of a call is a function of the call's own spelling and of
the declarations visible in the calling module, and of nothing else. There is no search over
types, no "unique candidate" rule, and no implicit qualification anywhere in this document.

### 0.2 No overloading and no overload ambiguity

One name denotes at most one member per target type. Two declarations of the same member name
for the same type are a definition error (proposed `DRG-E8002`, section 5); they are never
resolved by comparing parameter types, arity, or effects. There is no overload set, no
candidate ranking, and no partial-order rule.

### 0.3 No dynamic dispatch

Every `(Type/method ...)` call has one statically known target whenever the module type
checks. Trait objects, fat pointers, vtables, `call-indirect` on method slots, and any
runtime method lookup belong to issue #174 and are not part of this document. A qualified call
lowers to one direct `call` instruction of `docs/CORE_IR.md` section 4.3 (section 4.2).

### 0.4 No implicit receiver and no sugar

- There is no dot-call syntax. `x.m` is a valid `name` of `docs/SPEC.md` section 2.3 and stays
  an ordinary symbol reference; it is never a method call.
- There is no implicit `self`: the receiver is always passed as an explicit first argument.
- There is no automatic borrow, dereference, or coercion of the receiver.
- There is no operator overloading through `impl`, no `impl` inheritance, no associated
  constants, and no associated types.

### 0.5 Out of scope for v0.1

- An `impl` on a generic declaration (`(def-struct pair [a b])`), on a compound type
  expression such as `(array T 4)` or `(res T E)`, or on a type of another module.
- An associated function passed as a first-class value (a `fn-ref` of
  `docs/CORE_IR.md` section 4.3 stays reachable for module-level functions only).
- Aggregate value receivers. The receiver of a struct or enum target is the `i32` pointer that
  addresses storage of that type (section 3.4), because aggregate value passing is the planned
  work of `docs/ABI.md` section 6.5.
- Cross-module type names beyond what the loader of issue #69 exports today (section 3.6).

## 1. Terminology

| Term | Meaning |
| --- | --- |
| `impl` declaration | The top-level form `(impl Type (def-fn ...) ...)` of section 2.2. |
| Target type | The `Type` named by the head of an `impl` declaration. |
| Associated function | A member of an `impl` declaration. |
| Method | An associated function whose first parameter is named `self`. |
| Impl set | The set of member names of one target type in one module, merged over every `impl` declaration of that type (section 2.3). |
| Qualifier namespace | The one namespace a `/` qualifier resolves in (section 3.1). |

The `/` separator is already the qualifier separator of the language: `opt/none`, `opt/some`,
`res/ok`, and `res/err` of `docs/SPEC.md` section 3.2 name a constructor with a
type-qualified spelling, and `mod/fn` of `docs/SPEC.md` section 4.6 names a function with a
module-qualified spelling. This document generalizes that spelling. It adds no new separator
character, and it keeps the single meaning of `/` that the specification already gives it.

## 2. Surface Syntax

Symbols obey the canonical lowercase spelling of `docs/SPEC.md` section 2.3. Every form below
has exactly one spelling. No alias keyword, shorthand, or optional delimiter MAY exist.

### 2.1 Reserved heads and the `self` binding

This document reserves two new symbols. An implementation MUST add them to the reserved table
of `docs/SPEC.md` section 4.1:

- `impl`, a top-level declaration head. A module MUST NOT bind it.
- `self`, a binding name. `self` MUST NOT be bound by a `def-fn` parameter, by a `let`
  binding, by a `loop` binding, by a `def-const`, or by a `def-global`. It MAY be bound only
  as the first parameter of a member of an `impl` declaration (section 3.3). A `self` binding
  in any other position is rejected with the proposed `DRG-E8004`.

### 2.2 The `impl` declaration

    (impl Type
      (def-fn name ((p1 T1) (p2 T2) ...) -> R ! (eff ...) clause ... body)
      ...)

- `impl` is a top-level declaration, placed in the module body beside `def-fn` and `def-struct`
  (section 2.3).
- The first element after the head is the target type, a bare `name` (section 2.4).
- Every remaining element MUST be a `def-fn` declaration of the shape of `docs/SPEC.md`
  section 4.3. A member that is not a `def-fn` is rejected with the proposed `DRG-E8003`.
- A member MAY carry any number of leading `(pre ...)` and `(post ...)` contract clauses, MAY
  declare type parameters under `docs/SPEC.md` section 4.9, and MUST take part in the
  ordinary effect checks. Nothing else about a member differs from a `def-fn`.
- A member MUST NOT be named by a reserved symbol of `docs/SPEC.md` section 4.1
  (`DRG-E8003`).
- An `impl` declaration carries no other member kind: no `def-const`, no `def-global`, no
  `def-type`, no `def-test`, no `def-extern`, no nested `impl`.
- An `impl` declaration itself carries no effect, allocates nothing, and constitutes no
  declaration in any namespace of `docs/SPEC.md` section 4.3.

### 2.3 Placement

- `impl` is legal only in the body of a `module` form. It MUST NOT appear inside a `def-fn`
  body, a `let`, a `do`, a `loop`, a `match` arm, a `def-test`, or a `def-impl` of
  `docs/TRAITS.md` (`DRG-E8003`).
- One type MAY have several `impl` declarations in one module, written in any order. They are
  merged into one impl set in source order. The order of the declarations and the order of
  their members MUST NOT change the emitted artifact (section 4.5).
- Two members with the same name in one impl set, whether written in one declaration or in
  two, are rejected with the proposed `DRG-E8002`.
- The `impl` declaration creates no lexical scope. Inside a member, every name of the
  enclosing module resolves exactly as it does inside a top-level `def-fn`, and `let` and
  parameter scoping is unchanged.

### 2.4 Allowed target types

The target type MUST be a bare `name`, and it MUST be one of:

- a primitive type name of `docs/SPEC.md` section 3.1 other than `unit`;
- a `def-type` name declared by this module whose body resolves to such a primitive;
- a `def-struct` or `def-enum` name this module declares, with no type parameter list.

Any other target is rejected with the proposed `DRG-E8003`. That includes a compound type
expression, a type parameter of an enclosing generic, a name the module declares nowhere, a
type of another module, an import alias, a generic `def-struct` name, and a reserved symbol
of `docs/SPEC.md` section 4.1 that is not a primitive type name.

A type MAY be targeted only by the module that declares it, so an `impl` block is never
written for a foreign type. A primitive target is not owned by any module, and each module
that declares one gets its own independent impl set.

### 2.5 Qualified name forms

This document extends the qualified name of `docs/SPEC.md` section 2.3 to at most two `/`
separators. The rest of the symbol grammar is unchanged, and every segment is a `name`.

    qualified-name = name "/" name [ "/" name ] ;

| Form | Meaning |
| --- | --- |
| `name` | An ordinary reference or call of `docs/SPEC.md` section 4.4. Unchanged. |
| `head/name` | Either the module-qualified reference of `docs/SPEC.md` section 4.6, or the associated function `name` of the target type `head`. |
| `mod/Type/method` | The associated function `method` of the type `Type` exported by the imported module `mod`. |

The two meanings of the two-segment form are distinguished by the qualifier namespace of
section 3.1, never by the argument expressions and never by the order of declarations.

A qualified name is a **call head only**. It MUST appear as the head of a call expression
`(T/m a1 ... an)`. It MUST NOT appear as a value, as a type, in the declared type of a
binding, in a `def-test` name, or as the operand of `fn-ref` (`docs/CORE_IR.md` section 4.3);
a qualified spelling in any of those positions is rejected with the proposed `DRG-E8001` and a
`repair_hint` naming the module-level wrapper that makes the function reachable.

A type-argument list of a generic member follows the qualified name, exactly as it follows a
generic function name:

    (list/map [i32 i64] xs f)

### 2.6 Exports

- An `(exports ...)` entry of `docs/SPEC.md` section 4.2 MAY be a two-segment qualified name
  `Type/name`, which exports that member of that target type. The target type MUST also be
  exported by the same module (`DRG-E8003`).
- The entry MUST name a member of the impl set of that type (`DRG-E8001`).
- The exported spelling is the member's declared spelling. The compiler MUST NOT rewrite an
  export entry of the surface language.
- A member that is not exported is reachable inside its own module only; a call from another
  module is rejected as section 3.2 describes.

## 3. Deterministic Lexical Lookup

### 3.1 The qualifier namespace

The qualifier of a `/` form resolves in one namespace, whose members are, in this fixed
order of consideration:

1. the primitive type names of `docs/SPEC.md` section 3.1;
2. the type names this module declares with `def-type`, `def-struct`, or `def-enum`;
3. the import aliases of this module's `(imports ...)` member.

A name may be at most one of the three. A name that is both a type name this module declares
and an import alias of the same module is rejected with the proposed `DRG-E8002`, reported at
the span of the alias entry of the `(imports ...)` member, with a message naming both
declarations. Primitive type names can never be import aliases, because
`docs/SPEC.md` section 4.1 forbids a module name equal to a reserved symbol.

The type constructor heads of `docs/SPEC.md` section 3.2, and in particular the `opt` and
`res` of the constructor spellings `opt/some`, `opt/none`, `res/ok`, and `res/err`, are not
members of the qualifier namespace. Those spellings name a built-in constructor, so a call
headed by one of them is never an associated function and passes through this document
unchanged.

### 3.2 The lookup algorithm

For one call head `h`, an implementation MUST apply these steps in this order and MUST stop at
the first step that applies:

1. `h` has no `/`. The rules of `docs/SPEC.md` section 4.4 and section 4.6 apply unchanged: a
   `let` or parameter binding, a module-level declaration of this module, or the single-export
   rule of the import set (`DRG-E6004` when several imported modules export the name). No
   binding at all is `DRG-E3001`. **No step of this case MAY consult an impl set**, so an
   unqualified name never denotes an associated function. A `repair_hint` MAY name the
   qualified spellings, but the diagnostics of this case stay the registered ones.
2. `h` is `a/b`, and `a` resolves to an import alias. The module-qualified rules of
   `docs/SPEC.md` section 4.6 apply unchanged, including `DRG-E6003` for a name the target
   module does not export.
3. `h` is `a/b`, and `a` resolves to a type name. `b` MUST be a member of the impl set of `a`
   in this module. A missing member is rejected with the proposed `DRG-E8001`; the diagnostic
   `message` MUST name the type, the member, and the member names that do exist, listed
   lexicographically.
4. `h` is `a/b`, and `a` resolves to nothing. `DRG-E3001`.
5. `h` is `a/b/c`, and `a` does not resolve to an import alias of this module. `DRG-E3001`,
   with `a` named.
6. `h` is `a/b/c`, and `b` is not a type exported by the module `a` names.
   `DRG-E8003`, with `b` and `a` named.
7. `h` is `a/b/c`, and `b` is an exported type of that module whose impl set has no member
   `c`. `DRG-E8001`.
8. `h` is `a/b/c`, and `c` is a member of that impl set that the target module does not
   export. `DRG-E6003`, the unexported-call code of `docs/DIAGNOSTICS.md` section 4.6.
9. Otherwise `h` resolves to the one member the last step found.

Consequences that MUST hold:

- The resolution result depends only on the spelling of `h` and on the declarations visible in
  the calling module. It MUST NOT depend on the types of the arguments, on the order of the
  `impl` declarations, on how many other types happen to declare the same member name, or on
  the impl sets of modules the program does not import.
- Resolution is a single pass. The insertion of an `impl` declaration never changes the
  resolution of a call that is written with another spelling, and never changes the
  resolution of an unqualified call.
- A qualified call that resolves is type checked against the declared signature of the one
  member it resolved to, by the ordinary rules of `docs/SPEC.md` section 4.4, including the
  arity rule `DRG-E3002` and the argument type rule `DRG-E3003`.

### 3.3 The explicit self convention

Inside the impl set of a target type `T`, each member is one of two kinds:

- **method**: the first parameter is named `self`. `self` MUST be the first parameter of the
  member, MUST be declared with the receiver type of `T` (section 3.4), and MUST appear
  exactly once.
- **associated function**: the member has no parameter named `self`.

A member that names `self` in any other position, more than once, or with any other declared
type is rejected with the proposed `DRG-E8004`. So is any other parameter of the member named
`self`.

`self` is an ordinary immutable binding of the receiver type. There is no implicit
dereference, no automatic borrow, no implicit receiver, and no shorthand that reads it. In a
`(post ...)` clause of `docs/SPEC.md` section 4.8 the name `result` keeps its meaning and
`self` keeps the meaning given here.

Both kinds are called with the same spelling. For a method, the first argument is the
receiver:

    (point/distance p q)          ;; a method of point with receiver p
    (i64/zero)                    ;; an associated function of i64 with no receiver

### 3.4 The receiver type

The receiver type of a target type `T` is fixed by the memory model the language already has:

| Target `T` | Receiver type |
| --- | --- |
| A primitive type name of `docs/SPEC.md` section 3.1 | That primitive. |
| A `def-type` name whose body is a primitive | That primitive. |
| A `def-struct` or `def-enum` name | `i32`, the pointer that addresses storage of that type. |

The third row follows the convention the field operations already use: `field-get`, `field-set`,
and `struct-size` of `docs/SPEC.md` section 4.4 name the struct type explicitly and address it
through an `i32` pointer. A receiver that is a value of an aggregate type is the planned
aggregate passing of `docs/ABI.md` section 6.5 and is not part of v0.1; a member that declares
such a receiver is rejected with the proposed `DRG-E8004` and a `repair_hint` that names the
pointer receiver.

### 3.5 Type and effect rules

- A member is type checked and effect checked exactly as a top-level `def-fn` of the same
  signature. Its parameter types and return type MUST be well-formed, and its body MUST have
  the declared return type (`DRG-E3003`).
- `recur` MUST target an enclosing `loop` of the same member body and MUST NOT reach a loop of
  another member (`DRG-E3006`), exactly as for a `def-fn`.
- The effect set of a qualified call is the declared effect set of the member it resolved to.
  A caller that does not declare one of those tags is rejected with `DRG-E3004`. The `impl`
  declaration adds no effect of its own, so a `pure` member of a `pure` module stays `pure`
  and an `alloc` member of an `i32`-pointer receiver reports `alloc` exactly as a
  module-level function that reads linear memory does.
- A member MAY read the `def-const` and `def-global` declarations of its own module, MAY call
  any module-level function of its module, MAY call another member of its own impl set, and
  MAY call a member of another type of the same module with the fully qualified spelling.
  Mutual recursion between two members, and between a member and a module-level function, is
  permitted and is bounded by nothing in this document beyond the ordinary rules of the
  language.
- A member MUST NOT be reached from a `def-const` or `def-global` initializer, because those
  initializers must be constant literals of `docs/SPEC.md` section 4.3.
- A `(def-test name expr)` block MAY call a member of its module.

### 3.6 Interaction with traits (#173)

- A method of a `(def-impl trait T ...)` declaration of `docs/TRAITS.md` is **not** a member
  of the impl set of this document. A qualified spelling never resolves to a trait method. A
  call whose name exists only as a trait method for that type is rejected with the proposed
  `DRG-E8001`, whose `repair_hint` names the trait and the bound-parameter spelling that
  reaches the method.
- An `impl` declaration of this document and a `def-impl` declaration of `docs/TRAITS.md` may
  both exist for one type. They are distinct declaration heads with disjoint member
  namespaces and disjoint mangled names (section 4.3).
- The self convention of section 3.3 applies to a `def-impl` member in the same way, and a
  violation is reported with the proposed `DRG-E8004`.
- A bounded generic `[t: eq]` still calls its trait methods through the bound, and this
  document does not change that path.
- Associated functions do not satisfy a trait method requirement and a trait method does not
  satisfy an associated function call. There is no bridge, no defaulting, and no fallback
  between the two namespaces.

### 3.7 Interaction with the module system (#69)

- A member of a module other than its own is reachable only through the three-segment form of
  section 3.2 and only when both the target type and the member are exported.
- The loader keeps its deterministic topological order and its `<module>__<name>` mangling of
  `docs/SPEC.md` section 4.6. Linking MUST NOT merge the impl sets of two modules: a member of
  an imported module is reached only through a qualified call, and its mangled name is built by
  section 4.3.
- Exporting type names across a module boundary is the planned extension this document
  requires of the loader: a module's `(exports ...)` member exports its type names, and a
  three-segment call resolves against them. Until that extension lands, the three-segment form
  is rejected with the proposed `DRG-E8003` and a `repair_hint` naming the rule. The
  implementing pull request for issue #175 MUST land the extension together with the tests of
  section 7.3.
- Two linked modules that would emit the same Core IR name for two members are rejected with
  the proposed `DRG-E8002`, with both source declarations named.

### 3.8 Collision rules

| Situation | Result |
| --- | --- |
| Two members with one name for one type, in one `impl` declaration or across merged ones | `DRG-E8002` (proposed) |
| A qualifier that is both a type name of this module and an import alias | `DRG-E8002` (proposed) |
| Two declarations that would emit one Core IR name after elaboration | `DRG-E8002` (proposed) |
| A member name equal to a module-level `def-fn` name of the same module | Allowed. The spellings `name` and `Type/name` differ, and the emitted names differ (section 4.3). |
| A member name equal to a reserved symbol of `docs/SPEC.md` section 4.1 | `DRG-E8003` (proposed) |
| A type name equal to an import alias of another module | No rule of this document; the existing loader rules of `docs/SPEC.md` section 4.6 apply. |

## 4. Lowering Rules

### 4.1 Phase position

Associated functions are resolved by one new, deterministic surface pass that the pipeline of
`docs/ARCHITECTURE.md` places immediately after generic monomorphization and immediately
before surface to Core IR lowering:

1. reader;
2. macro expander;
3. multi-module loader and linker;
4. generic monomorphization;
5. **associated function elaboration (this document)**;
6. surface to Core IR lowering;
7. static type and effect checker;
8. optional Core IR passes;
9. backend emission.

The pass of step 5 performs the lookup of section 3, the collision checks of section 3.8, the
self convention check of section 3.3, the receiver type check of section 3.4, and the generic
instantiation of a generic member. It records, for every qualified call, the one Core IR name
of section 4.3 that the call resolves to. A module that declares no `impl` and writes no
qualified type call MUST pass through step 5 unchanged, node for node.

### 4.2 No new Core IR node

This document adds no Core IR instruction, no Core IR node, and no Core IR type, so
`docs/CORE_IR.md` needs no amendment. An associated function lowers to one ordinary `ir-fn`
record with the parameter list, return type, effect set, and body it declares. A qualified
call lowers to exactly one ordinary `call` instruction:

    (let %t0 (call <associated core name> a1 a2))

The argument atoms, the left-to-right order, the arity check, the type check, and the effect
set of that instruction are the ordinary rules of `docs/CORE_IR.md` section 4.3, so the
checker of step 7 sees nothing it does not already accept today.

### 4.3 Deterministic mangling

Let `Q` be the Core IR name the declaring module gives to an ordinary module-level function
named `m` (the `<module>/<name>` form for the entry module, and the `<module>__<name>` form
of `docs/SPEC.md` section 4.6 for an imported declaration). Let `p` be `Q` with its final name
segment and the `/` or `__` separator that precedes it removed, so `p` is the module prefix.
Let `T` be the target type name exactly as written in the `impl` head. The Core IR name of the
associated function `m` of `T` is:

    p + T + "::" + m

Worked examples:

| Module | Target | Member | Core IR name |
| --- | --- | --- | --- |
| `choice` in the entry module | `point` | `distance` | `choice/point::distance` |
| `choice` linked as an imported module | `point` | `distance` | `choice__point::distance` |
| `choice` in the entry module | `i64` | `zero` | `choice/i64::zero` |

Why `::`: the character `:` is not a `name-char` of `docs/SPEC.md` section 2.3 and cannot
appear in any surface symbol, so no module-level function name, no module name, and no
generic specialization of `docs/SPEC.md` section 4.9 can ever spell `T::m`. The association
is therefore unrepresentable in the existing surface-derived name space, and this scheme
cannot collide with any name either existing mangling scheme produces.

A generic member is instantiated by the rule of `docs/SPEC.md` section 4.9, which appends the
type arguments to the whole name:

    (list/map [i32 i64] xs f)   ->   p + "list" + "::map__i32_i64"

Two instantiation orders, one emitted record per mangled name, lexicographic emission order,
and the transitive fixpoint all carry over unchanged.

Uniqueness is verified rather than assumed: after elaboration, every Core IR name in the
linked program MUST be unique. A duplicate is rejected with the proposed `DRG-E8002`, naming
both source declarations in source order.

The names are opaque byte strings for both backends. The C99 emitter applies its existing
pure byte mapping of `docs/ABI.md` section 6.1, so a `:` is emitted as `_x003a` and the
identifier of the first example above is `drg_fn_choice_x002fpoint_x003a_x003adistance` under
the `drg_fn_` prefix. A WebAssembly export keeps the name verbatim per `docs/ABI.md` section
6.3. No new escape rule and no new table entry is introduced anywhere.

### 4.4 Zero runtime overhead and backend parity

- A qualified call MUST emit no helper function, no wrapper, no trampoline, no function table
  slot, no environment record, and no check on the receiver. The instruction sequence of
  `(T/m a1 ... an)` MUST be identical to the sequence of a call to a module-level function
  with the same parameter types, return type, and effect set.
- Both backends receive the same `call` instruction naming the same callee in the same
  function order, so the differential execution oracle of issue #98 MUST observe identical
  results and identical traps on WebAssembly and C99. The emitted WebAssembly, WAT, and C99
  of a module that uses an associated function differ from those of the equivalent
  hand-written module only in the callee identifier.
- The source mapping of issue #104 is preserved: the emitted `ir-fn` record carries the span
  of the member's declared name, so `resolve-trap-location` reports the member and the source
  map bytes follow the existing layout.

### 4.5 Deterministic emission order

Elaborated `ir-fn` records are emitted in lexicographic order of their Core IR names, at the
position of the first `impl` declaration of the module, mirroring the specialization order of
`docs/SPEC.md` section 4.9. Consequently:

- the order of `impl` declarations, and the order of members inside one declaration, MUST NOT
  change the emitted artifact;
- two builds of one source, in two directories, MUST produce byte-identical artifacts and
  byte-identical diagnostics;
- the emitted artifact of a module that declares no `impl` and writes no qualified type call
  MUST be byte-identical to the artifact of the same module compiled before this facility
  existed, and its build cache key in `src/cache.lisp` MUST NOT change.

## 5. Proposed Diagnostics

The codes below are **proposed** for issue #175 and are not registered in
`docs/DIAGNOSTICS.md` section 4 today. The range `DRG-E8xxx` is unused by every other
specification in this repository. An implementation that lands this facility MUST register
the five codes there with the names given here, following the stability rule of
`docs/DIAGNOSTICS.md` section 4.7, and MUST propose the new `stage` value `assoc` for the
field of `docs/DIAGNOSTICS.md` section 2.2. Until that stage value is registered, the records
are reported at stage `generics`, the stage of the pass of section 4.1.

| Code (proposed) | Name (proposed) | Condition | `expected` / `found` |
| --- | --- | --- | --- |
| `DRG-E8001` | `missing-associated-function` | A qualified call or an export entry names a type that exists in the qualifier namespace and a member name that its impl set does not declare; includes a trait method that is only reachable through a `def-impl` of `docs/TRAITS.md`. | `expected`: the sorted list of member names of that type; `found`: the requested member name. |
| `DRG-E8002` | `ambiguous-associated-function` | Two members of one type share a name; a qualifier is both a type name of this module and an import alias; or two declarations of the linked program produce one Core IR name. | `expected`: `"unique declaration"`; `found`: the two colliding source names. The `message` MUST name both, in source order. |
| `DRG-E8003` | `invalid-impl-target` | An `impl` target is not one of the three allowed kinds of section 2.4, an `impl` appears outside a module body, a member is not a `def-fn`, a member is named by a reserved symbol, an export entry names a type the module does not export, or a three-segment call names a type the target module does not export. | `expected`: the allowed target kinds; `found`: the shape or name observed. |
| `DRG-E8004` | `impl-self-convention` | A member binds `self` in a position other than the first parameter, binds it twice, declares it with a type other than the receiver type of section 3.4, or a `self` binding appears anywhere outside such a parameter. | `expected`: `"(self <receiver type>)"`; `found`: the declaration observed. |
| `DRG-E8005` | `associated-generic-mismatch` | A qualified call of a generic member omits its type-argument list or supplies the wrong number of type arguments, a type-argument list is applied to a member that declares no type parameter, or a type argument is not a concrete type name of the module. | `expected`: the number and names of the type parameters; `found`: the list supplied. |

- Every record MUST carry the `span` of the offending form and MUST carry a `repair_hint`
  when the repair is known: the nearest existing member name, the pointer receiver of
  section 3.4, the exported spelling, or the type-argument list.
- The implementation MUST NOT report these five conditions as the generic `DRG-E4001`, as a
  bare `DRG-E3001`, or as a bare `DRG-E3003`. The two conditions of section 3.2 that name an
  unbound qualifier or an unexported imported member keep their registered codes
  `DRG-E3001` and `DRG-E6003`.
- The diagnostic list MUST be sorted by the rule of `docs/DIAGNOSTICS.md` section 1.2, so two
  runs over the same input produce byte-identical diagnostics.
- On `main` today the whole construct is unknown surface syntax and is rejected with
  `DRG-E4001` at stage `lower`, by the rule `docs/ARCHITECTURE.md` states for every surface
  construct the lowering pass does not implement.

## 6. Refactor Example

The refactor below lives in this document only. The shipped dogfood example of the whole
facility is `examples/associated_functions_demo.drg`, which organizes one struct type and
two primitive targets into impl sets and exports a `main` that builds, fills, clamps, and
reads one bucket back.

### 6.1 Before: free functions with a naming convention

The module below has one struct type and three free functions whose names carry the type as a
prefix, which is the spelling an author writes today.

    (module acc
      (version "0.1")
      (exports bucket-empty bucket-add bucket-total)
      (imports)
      (def-struct bucket (total i64) (slots i64))
      (def-fn bucket-empty () -> i64 ! (pure)
        0i64)
      (def-fn bucket-add ((p i32) (v i64)) -> unit ! (alloc)
        (field-set p bucket total (i64.add (field-get p bucket total) v)))
      (def-fn bucket-total ((p i32)) -> i64 ! (alloc)
        (field-get p bucket total)))

Nothing in that module stops another type from declaring a `bucket-add` of its own, and
nothing records which type a function belongs to except the prefix of its name.

### 6.2 After: the same code organized by type

The same program, with the type named once in an `impl` head:

    (module acc
      (version "0.1")
      (exports bucket/add bucket/total i64/zero)
      (imports)
      (def-struct bucket (total i64) (slots i64))
      (impl bucket
        (def-fn add ((self i32) (v i64)) -> unit ! (alloc)
          (field-set self bucket total (i64.add (field-get self bucket total) v)))
        (def-fn total ((self i32)) -> i64 ! (alloc)
          (field-get self bucket total))
        (def-fn empty () -> i64 ! (pure)
          0i64))
      (impl i64
        (def-fn zero () -> i64 ! (pure)
          0i64)))

### 6.3 What changed, and what did not

- `bucket-add` and `bucket-total` became members of `impl bucket` with the same bodies. The
  receiver has type `i32`, the pointer type the memory model of section 3.4 gives a struct
  target, and it is bound to `self`.
- `bucket-empty` became `bucket/empty`, an associated function with no receiver, because the
  empty total does not depend on a bucket. `i64/zero` is the same idea on a primitive target,
  and the two members do not collide: their impl sets are different.
- The effect sets did not change. `add` and `total` still report `alloc`, because reading or
  writing a field is a linear memory access, and `empty` and `zero` are still `pure`.
- Call sites change spelling only: `(bucket-add p v)` becomes `(bucket/add p v)`. That is the
  whole cost of the refactor, and it is a mechanical, reviewable edit.
- An unqualified `(add p v)` is still an unbound symbol (`DRG-E3001`). No lookup over types
  ever happens, so the refactor cannot silently make a name resolve differently.
- The export list changes from three free-function names to three qualified entries. The
  exported artifact stays one flat Core IR module with three functions.

## 7. Verification Plan

An implementation MUST add automated tests that are deterministic and free of host state, in
the SBCL suites and in the conformance directory of `docs/DIAGNOSTICS.md` section 5.

### 7.1 Resolution

1. A method of a struct target and an associated function of the same impl set are both
   reachable by the qualified spelling and run on both backends.
2. An unqualified call of a member name that no module-level declaration binds fails with
   `DRG-E3001`, including when exactly one type declares that member name.
3. A member call inside another member of the same impl set, and a call of a member of a
   second type of the same module, both resolve as section 3.5 states.
4. A module-level declaration named `dist` and a member `point/dist` coexist, and the two
   calls reach different `ir-fn` records.

### 7.2 Diagnostics

1. One negative fixture per proposed code, each asserting the code, the stage, the `span`,
   and the `message` content required by section 5.
2. A negative fixture where the name exists only as a trait method of `docs/TRAITS.md`,
   asserting `DRG-E8001` and the trait named in the `repair_hint`.
3. Two runs of one rejected module produce byte-identical diagnostic output.

### 7.3 Cross-module

1. A two-module program where the entry module calls an exported member of an exported type
   through `mod/Type/method`, asserting the linked Core IR name `mod__Type::method`.
2. A call of a member that the target module does not export fails with `DRG-E6003`.
3. A call of a type the target module does not export fails with `DRG-E8003`.
4. A linked program whose two modules would emit one Core IR name fails with `DRG-E8002`.

### 7.4 Generics

1. A generic member instantiated at two type arguments emits the two mangled names of section
   4.3 and calls each from its own call site.
2. A generic member called without a type-argument list, and one called with the wrong number
   of type arguments, each fail with `DRG-E8005`.
3. A member of a bounded generic of `docs/TRAITS.md` still calls its trait methods through the
   bound, unchanged by this document.

### 7.5 IR parity and zero cost

1. A member call lowers to exactly one `call` instruction, with no `call-indirect`, no table
   entry, and no helper, asserted on the lowered module.
2. The differential oracle of issue #98 prints identical output for the Wasm and the C99
   artifact of one program that uses members.
3. The C99 identifier of a member contains the `_x003a_x003a` escape of section 4.3, and the
   emitted WebAssembly validates with Node's `WebAssembly.validate`.
4. `resolve-trap-location` on an artifact whose member traps reports the span of the member.

### 7.6 Determinism

1. Two builds of one module in two temporary directories produce byte-identical artifacts and
   byte-identical diagnostics.
2. Reordering two `impl` declarations, and reordering the members of one declaration,
   produces a byte-identical artifact.
3. The artifact of a module that uses an associated function is byte-identical to the artifact
   of the hand-written module that declares a module-level function with the same Core IR
   name, the same signature, and the same body.
4. A module that declares no `impl` and writes no qualified type call produces the same bytes
   and the same build cache key as before the feature landed.

A failure of any check is a test failure reported with the case name and the expected and
actual values.

## 8. Compatibility

- A module that uses no `impl` declaration and no qualified type call compiles to the exact
  bytes it compiled to before this facility existed, and the build cache key of
  `src/cache.lisp` MUST NOT change for it.
- The symbol grammar extension of section 2.5 is additive: every symbol of
  `docs/SPEC.md` section 2.3 stays valid with the meaning it has today. A two-segment form
  whose qualifier is an import alias keeps the module-qualified meaning of issue #69.
- The `impl` head and the `self` binding are new reserved symbols, so a module that used
  either as an ordinary name was already outside the language and is unaffected by this
  document.
- The two backends keep their observable parity of `docs/BACKEND_WASM.md` and
  `docs/BACKEND_NATIVE.md`. No new instruction, no new runtime helper, and no new memory
  region is introduced.

## 9. Cleanroom and License

All text, identifiers, and rules in this document and in the code that implements it are
original cleanroom work written for Drogen under `AGPL-3.0-or-later`. See `docs/CLEANROOM.md`.
No third party source, compiler table, grammar table, or emitter table was consulted or
copied. New source files MUST carry the SPDX header
`;;;; SPDX-License-Identifier: AGPL-3.0-or-later` on line 1.
