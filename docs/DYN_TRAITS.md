# Drogen Dynamic Trait Objects Specification v0.1

| Field | Value |
| --- | --- |
| Status | Planned / Design Proposal (v0.1 draft, #174) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #174 (Dynamic trait objects and fat-pointer vtables) |
| Depends on | `docs/TRAITS.md` (#173), `docs/ABI.md`, `docs/CORE_IR.md`, `docs/BACKEND_WASM.md`, `docs/BACKEND_NATIVE.md`, `docs/DIAGNOSTICS.md` |

**Dynamic trait objects are planned (#174) and are not implemented today on `main`.** This
document is the normative target for issue #174: the surface spelling, the object-safety
rules, the fat pointer and vtable layout, the coercion and dispatch lowering, the effect and
region rules, the diagnostics, and the conformance plan. It follows the static trait system
of `docs/TRAITS.md` (#173) and adds the runtime-dispatched half that section 4.1 of that
document defers to this issue.

Every surface form named here (`(dyn Trait)`, `(to-dyn ...)`, `(dyn-call ...)`, and the
`def-impl` that supplies a vtable) is rejected on `main` today. A trait object type in a
type position is not one of the type forms `lower-type-name` in `src/lower/lower.lisp`
recognizes, so the lowerer reports `DRG-E4001` (`unsupported-ir-node`) with the found type
"an unknown type" at stage `lower`, and the coercion and dispatch heads of sections 2 and 4
are rejected the same way. No `def-trait`, `def-impl`, vtable record, wrapper function,
`vtable-ref`, `dyn-make`, or `dyn-call` exists in the reader, the expander, the checker,
the lowerer, or either backend. Nothing in this document MAY be read as a claim that any
trait object, vtable, coercion, or dynamic dispatch rule is implemented. Each item becomes
real only when issue #174 lands with tests and updates the affected specification
documents.

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
`docs/CORE_IR.md`.

## 1. Motivation and Relation to Static Traits

A static trait of `docs/TRAITS.md` gives a value a checked interface, but every call
through that interface is resolved by the compiler: the type argument of the call is always
a concrete type name, and the monomorphizer emits one specialization per instantiation.
That covers generic containers and generic algorithms, and it stops there. A collection
built at run time out of values whose concrete types are decided by an `if` or a `match`
has no legal type today, and no specialization exists for a type that only becomes known
after the program starts.

A dynamic trait object supplies exactly that missing case and nothing more:

- A trait object is the value that answers "some value of some type that implements this
  trait", so a collection, a parameter, or a return type can name one interface instead of
  one type.
- Dispatch happens through a vtable that the compiler builds, so no inheritance hierarchy,
  no type scan, and no runtime search exists.
- The vtable is a static record and the fat pointer is a two word pair, so both are laid
  out once, deterministically, and identically on WebAssembly MVP and C99.

The division of labour between the two documents is exact. `docs/TRAITS.md` owns trait
declarations, implementations, coherence, orphan and overlap rules, effect bounds on method
signatures, and static monomorphization; this document owns the type `(dyn Trait)`, the
object-safety rules, the fat pointer, the vtable layout, coercion, dispatch, and the object
tests. A rule stated in `docs/TRAITS.md` is not restated and cannot be overridden here. A
type that implements a trait through a checked `def-impl` is the only source of vtable
entries, and nothing in this document relaxes the orphan rule, the no-overlap rule, or the
subset rule for effect sets of `docs/TRAITS.md` section 3.

Three properties follow and MUST hold for every trait object construct: an object-safety
error, a coercion error, or a dispatch error is reported at compile time with a registered
diagnostic of `docs/DIAGNOSTICS.md`; the set of vtable records, wrapper functions, table
slots, and allocation sites a module needs is finite and emitted in a fixed order; and a
module that declares no `(dyn Trait)`, no `to-dyn`, and no `dyn-call` is compiled exactly
as it is today, byte for byte.

## 2. Surface Syntax and Object Safety

All spellings follow the bracket conventions and the canonical lowercase symbol spelling of
`docs/SPEC.md` section 2.3 and section 4.9.

### 2.1 The object type

    (dyn shape)

A `(dyn T)` type names one `def-trait` declaration `T` of the module or of an imported
module, spelled exactly as the trait's own name. That is the canonical type text, and two
object types are equal exactly when their canonical texts are equal, so `(dyn shape)` and
`(dyn other)` are different types and never interchangeable.

- A `(dyn T)` is a value type and MAY appear wherever a type appears in v0.1: parameter
  type, return type, `def-let` binding type, struct field type, array element type, and
  view element type.
- A `(dyn T)` MUST NOT appear as the implementing type of a `def-impl` (section 4.2), as a
  type argument of a generic instantiation, or in a `def-extern` declaration; each is
  `DRG-E3003`.
- An unknown name, a name that is declared as a struct, enum, scalar, or function rather
  than by `def-trait`, and a `(dyn T)` whose `T` has no object-safe method set (section 2.3)
  are each `DRG-E3003`.

### 2.2 Coercion and dispatch forms

    (to-dyn (dyn shape) (circle-new 3i32))

    (dyn-call shape area s)

A `(to-dyn (dyn T) expr)` is the only spelling that produces a `(dyn T)`. The target type
MUST be written out in full, followed by exactly one expression, whose type MUST be a
concrete type that has a `def-impl T` in scope; a wrong arity is `DRG-E3002`, and a source
type that is not such a concrete type is `DRG-E3003`. Nothing is inferred and there is no
implicit coercion anywhere: a value of a concrete type where `(dyn T)` is expected, or a
`(dyn T)` where a concrete type is expected, is `DRG-E3003`.

A `(dyn-call T method obj arg ...)` is the only spelling that dispatches a method through
an object. `T` names the trait, `method` names one method of that trait, `obj` is an atom
of type `(dyn T)`, and the remaining arguments are the method's declared parameters after
its receiver. The argument count is checked as `DRG-E3002` against the method signature,
the argument types as `DRG-E3003`, and the effect set of the method signature against the
enclosing function as `DRG-E3004`. The result type is the declared return type of the
method signature.

A receiver that is not of the named trait's object type, a `method` that the named trait
does not declare, and a `T` that is not a declared trait are each `DRG-E3003`. This
document adds no `Trait/method` sugar: a qualified method spelling is the subject of issue
#175 and is not used by the forms of this section.

### 2.3 Object safety

A trait is usable as a `(dyn T)` type when every one of the following holds. A violation is
`DRG-E3003` at the coercion site and at any `dyn-call` on the offending object, and the
diagnostic MUST name the trait, the offending method, and the rule violated. Nothing of
this section changes whether a trait of `docs/TRAITS.md` may be used as a static bound.

1. **One type parameter.** The trait declares exactly one type parameter, which is the
   backing type of its methods. A trait with no type parameter (a property trait) and a
   trait with two or more type parameters are not object safe, because the vtable of
   section 3 assumes one concrete implementer type.
2. **No generic methods.** A method signature MUST NOT introduce a type parameter list of
   its own. A generic method needs one specialization per instantiation at compile time,
   which the vtable of a dynamized type cannot hold.
3. **No `Self` by value.** The backing type parameter MUST appear only as the type of the
   first parameter of a method signature, the receiver. A method signature that returns the
   backing type, or that takes it in any parameter position other than the first, is not
   object safe, because a caller who knows only the object type cannot supply or receive a
   value of an unknown size by value. This is why `(eq? (self t) (that t)) -> bool` of the
   example in `docs/TRAITS.md` section 2.1 is not object safe, while
   `(area (self t)) -> i64` is.
4. **Explicit receiver.** The first parameter of every method signature MUST be the
   receiver and MUST carry the backing type parameter. A method with no parameter of the
   backing type has no receiver and is not object safe.
5. **Explicit effects.** Every method signature carries an explicit effect set, as
   `docs/TRAITS.md` section 3.2 already requires. The vtable of section 3 stores one slot
   per method, so a method whose effect set is not declared has no contract to dispatch
   against and the trait is not object safe.

A trait that fails any of these rules is still a legal trait for static bounds and
monomorphization; only its use as `(dyn T)` is rejected.

## 3. Fat Pointer and Vtable Layout

The two backends share one layout, one carrier convention, and one slot numbering, so the
same module produces the same values at the same offsets on both.

### 3.1 Carrier

A `(dyn T)` value is the `i32` byte offset of one descriptor record in linear memory. The
record is a pair of 32-bit words, and this pair is the fat pointer:

| Offset | Field | Type | Meaning |
| --- | --- | --- | --- |
| 0 | `data_ptr` | `u32` | byte offset in linear memory of the concrete value |
| 4 | `vtable_ptr` | `u32` | byte offset of the vtable record of section 3.2 |

Size 8, natural alignment 4, little-endian words. The carrier rule is the one the
implemented view types and closure records already use: `docs/ABI.md` section 5 makes a
view value the `i32` byte offset of the descriptor holding its `ptr` and `len` words, and
`docs/ABI.md` section 6.7 makes a closure value the `i32` byte offset of its environment
record. A trait object follows both, so it crosses a call boundary exactly like an `i32`
and needs no multiple return values. When a later ABI revision lets a fat pointer cross a
boundary as two separate words, the words cross in the order of the table above, so the
two conventions stay interchangeable on the wire.

Invariants:

- `data_ptr` MUST be non-zero and MUST address the byte range `[data_ptr, data_ptr +
  size-of(T))` of a value of the concrete type recorded by the vtable, where `size-of(T)`
  is the deterministic size of `docs/ABI.md` section 3.3 and section 4.
- `vtable_ptr` MUST be non-zero and MUST address one complete vtable record of section 3.2.
  A vtable record lives in the static data region of `docs/ABI.md` section 3.3, so it is
  never overwritten by an arena allocation and is identical in every run of the program.
- Coercion produces the only legal value of a trait object type, and no instruction writes
  a descriptor word after the coercion has filled it, so a descriptor is immutable once it
  exists, exactly like a closure environment record.

### 3.2 Vtable record

Each `(trait, implementing type)` pair that a module coerces has one vtable record, named
`vtable__<trait>__<type>` by the escaped mangled name rule of `docs/ABI.md` section 6.1.

| Offset | Word | Contents |
| --- | --- | --- |
| 0 | `size` | `u32` byte size of the implementing type |
| 4 | `align` | `u32` natural alignment of the implementing type |
| `8 + 4 * i` | `slot_i` | the function reference table slot of the wrapper of method `i` |

Total byte size `8 + 4 * (number of methods of the trait)`, alignment 4, no padding bytes.
Method `i` is the `i`-th method of the `def-trait` in declaration order, so the vtable
layout is a pure function of the trait declaration and the two header words are the two
values `docs/ABI.md` section 4 fixes for the implementing type. The `size` and `align`
words exist so a backend never has to guess the width of a copy at run time; no instruction
of this document reads them other than through the expected offsets, and they are the same
on both backends.

### 3.3 Wrapper functions and table slots

A method of a trait object is not reached through the `def-fn` of the `def-impl` itself,
because a `dyn-call` holds a data pointer while the `def-fn` declares the concrete receiver
value as its first parameter. Each `(trait, implementing type, method)` triple instead has
one wrapper function named `dyn__<trait>__<type>__<method>`, with these properties:

- Its Core IR signature is `(i32 <declared parameters>) -> <declared return type>`, where
  the leading `i32` is the `data_ptr` of the object. That is the lifted trampoline
  convention of `docs/ABI.md` section 6.7 with the data pointer in place of the environment
  record offset.
- When the method's return type is a value the ABI returns through a caller slot
  (`docs/ABI.md` section 6.5), the wrapper signature is `(i32 <data_ptr> i32 <sret>
  <declared parameters>) -> unit`, and the wrapper writes the returned bytes into the slot.
  The data pointer stays the first parameter and the slot the second, so a backend never has
  to reorder the two conventions.
- The wrapper reads the concrete value of the implementing type from `data_ptr` at the
  offsets `docs/ABI.md` section 4 fixes for that type, and calls the concrete `def-fn` of
  the `def-impl` with the receiver in the position `docs/TRAITS.md` names. A scalar is
  loaded at its width; an aggregate is passed as the `data_ptr` address.
- The effect set of the wrapper MUST be a subset of the declared effect set of the trait
  method signature, which is the rule `docs/TRAITS.md` section 3.2 already enforces on the
  implementing `def-fn`; an implementation that exceeds the signature is `DRG-E3004`.
- Wrappers are top-level functions of the flattened module of `docs/ABI.md` section 6.3 and
  are emitted after the ordinary functions of the module, ordered lexicographically by
  wrapper name, so the order of the coercion sites cannot reorder the output.

Each wrapper is a function the module names with `fn-ref`, so it takes its function
reference table slot from the rule of issue #70: slots are numbered from zero in declaration
order of the functions `fn-ref` names, and the C99 dispatch group of
`docs/BACKEND_NATIVE.md` section 0.1 uses the same numbers. A vtable `slot_i` word is
therefore the same small integer in both artifacts. Where the module also uses `fn-ref` or
`call-indirect`, the wrapper slots join the same single table in the same deterministic
order, so slot numbering remains a function of the source alone.

The wrapper exists because a dispatch carries a table slot and a per object data pointer at
the same time, and `call-indirect` of `docs/CORE_IR.md` section 4.3 carries only one of the
two: a function type atom is the slot alone and a closure type atom is one record offset.
The wrapper is the single place where a slot and a data pointer are joined, which is why
both backends MUST lower a `dyn-call` with the exact sequence of section 4.4.

## 4. Coercion and Dispatch Lowering

### 4.1 When a coercion is legal

A `(to-dyn (dyn T) expr)` is accepted when all of the following hold, and is `DRG-E3003`
otherwise, with a message naming the source type and the trait:

- `expr` has a concrete type `S` that is a scalar type name, a `def-struct`, or a
  `def-enum` of the module or of an imported module.
- Exactly one `def-impl T S` is in scope, satisfying the orphan and no-overlap rules of
  `docs/TRAITS.md` section 3.1, and its effect sets fit the trait's signatures.
- `T` satisfies every object-safety rule of section 2.3.

A coercion of a `(dyn T)` into a `(dyn U)` is never legal, for `T` equal to `U` or not, so
there is no object-to-object coercion, no coercion chain, and no second vtable on one
object. A value that has to be used through two traits needs two coercions into two separate
objects, each with its own descriptor and its own vtable, and the program pays for both
copies explicitly.

A coercion copies the value. The wrapper of section 3.3 always reads the concrete value
from `data_ptr`, so the coercion site allocates `size-of(S)` bytes in the current region,
writes the value there, allocates the eight byte descriptor, writes `data_ptr` and
`vtable_ptr`, and yields the descriptor offset. Later writes to the original binding
therefore never change the object, and two coercions of the same binding produce two
independent objects. The allocation requires the `alloc` effect on the enclosing function
and is `DRG-E3004` without it, exactly like `closure-make` of `docs/CORE_IR.md` section
4.5.5.

### 4.2 Core IR additions

Three instructions carry trait objects, and no other node changes. They join the table of
`docs/CORE_IR.md` section 4.7 with the effects stated here.

| Instruction | Binds | Effects |
| --- | --- | --- |
| `(vtable-ref <vtable-name>)` | one temporary of type `i32` | none |
| `(dyn-make <dyn-type> %data %vtable)` | one temporary of the object type | `alloc` |
| `(dyn-call <trait> <method> %obj %arg ...)` | one temporary of the declared return type | the declared effect set of the trait method signature |

- `vtable-ref` is the static-address counterpart of `fn-ref`: it names one vtable record of
  section 3.2 and yields its byte offset in the static data region. It reports no effect,
  because the record is emitted into the artifact and no instruction builds it at run time.
  Naming a vtable the module does not emit is `DRG-E3001`.
- `dyn-make` allocates one eight byte descriptor in the current region and writes the two
  words of section 3.1. Its second operand MUST be an `i32` atom of a data pointer and its
  third an `i32` atom of a `vtable-ref` or another vtable address, or the instruction is
  `DRG-E3003`. The type of the instruction is the canonical text of its first operand.
- `dyn-call` takes the object atom first and the method arguments after it. The object atom
  MUST be of the named trait's object type, the argument count MUST be the method's declared
  count after its receiver (`DRG-E3002`), the argument types MUST be the declared ones
  (`DRG-E3003`), and the effect set of the enclosing function MUST cover the effect set
  recorded in the trait method signature (`DRG-E3004`). The concrete implementing type is
  never part of the checked signature, because the program does not know it.

`dyn-call` does not read a vtable word from a value the program could have forged: both
backends emit the sequence of section 4.4 in full, and no other instruction is allowed to
supply the slot or the data pointer.

### 4.3 Worked coercion

A module with a two method trait and one implementing struct lowers a coercion site to four
instructions that are already in the v0.1 Core IR plus the two new ones:

```
(let %t0 (alloc i64 (align 8)))                 ; the concrete value copy
(store i64 (align 8) (offset 0) %t0 %area)      ; coercion writes the value there
(let %t1 (vtable-ref vtable__shape__circle))    ; the static vtable record
(let %t2 (dyn-make (dyn shape) %t0 %t1))        ; the eight byte descriptor
```

`%t2` is the object. The value copy, the descriptor, and every later dispatch read the same
bytes on both backends, because the offsets are the ones `docs/ABI.md` section 3.3 and
section 4 fix and the allocator is the shared bump rule of `docs/CORE_IR.md` section 3.5.

### 4.4 Dispatch lowering and backend parity

A `(dyn-call T method %obj %arg ...)` of the `i`-th method of `T` lowers on both backends to
exactly the following five steps, in this order, and no other instruction may be emitted for
the dispatch:

1. Load `data_ptr` at offset `0` of the descriptor `%obj`.
2. Load `vtable_ptr` at offset `4` of the descriptor `%obj`.
3. Load the slot word at offset `8 + 4 * i` of the vtable record.
4. Push `data_ptr`, then the method arguments in declaration order.
5. Call the slot with `call_indirect` of the wrapper signature of section 3.3.

| Backend | Emission |
| --- | --- |
| WebAssembly (MVP) | three `i32.load` with alignment exponent `2` and static offsets `0`, `4`, `8 + 4 * i`, then `call_indirect` with the Type section index of the wrapper signature and the reserved zero table byte of `docs/BACKEND_WASM.md` section 3.1 |
| C99 | `drg_mem_load_i32` three times at the same offsets, then the typed dispatch function of the wrapper signature from the dispatch group of `docs/BACKEND_NATIVE.md` section 0.1, whose `default` arm traps through `drg_trap` |

The WebAssembly validator checks the wrapper signature at run time and traps on a slot that
holds a function of another signature, which is the same trap the C99 `default` arm
performs, so a corrupted slot fails the same way on both. A `dyn-call` whose method returns
through a caller slot follows `docs/ABI.md` section 6.5 and pushes the slot address between
`data_ptr` and the method arguments, matching the wrapper signature of section 3.3.

## 5. Effects, Capabilities, Arenas, Defer, and Ownership

**Effect and capability bound.** A `dyn-call` requires the effect set the trait method
signature declares, not the effect set of the concrete implementing function, which is the
same rule `docs/TRAITS.md` section 3.2 applies to a call through a bound parameter. An
implementation whose effect set exceeds its declared signature is rejected when the
`def-impl` is checked, so a vtable can never hold a wrapper that needs more than the
contract the caller was told about. A `pure` dyn call is therefore a genuine promise, and a
trait whose method declares `io` cannot be called from a `pure` function (`DRG-E3004`).
Host capability tokens of `docs/CAPABILITIES.md` are not weakened: a dyn call inside a
function that already holds the capability is checked exactly like any other call, and a
capability token is never carried in a vtable word, so no object can acquire an effect its
declaration does not have. A `(dyn T)` is not an FFI-safe type; a `def-extern` whose
signature names an object type is `DRG-E3003`, and an exported function may use an object
type only under the ordinary capability and effect rules.

**Arenas.** The value copy and the descriptor are two allocations in the current region of
`docs/CORE_IR.md` section 3.5, in this order, at the alignments `align-of(S)` and 4, so the
byte offsets of both are a deterministic function of instruction order. A coercion inside a
`(region-push r ...)` block allocates in `r`, and a coercion that happens before the push
allocates in whatever region was current. No instruction frees an object: reclamation
happens when the whole region is released, and a `(dyn T)` is never copied out of the
region that owns it. An object MUST NOT outlive its region, which is the rule
`docs/ABI.md` section 5 already states for views; an arena exhausted by object copies traps
with the ordinary arena failure of `docs/CORE_IR.md` section 3.5.

**Defer (#179).** `defer` is specified in `docs/CORE_IR.md` section 4.8 and in
`docs/SPEC.md` section 4.10, and it does not interact with trait objects in any special
way: the expansion happens at lowering, so a deferred `dyn-call` is emitted as the ordinary
five step sequence of section 4.4 plus its arguments, and the effect set of the enclosing
function MUST cover the effect set of the deferred call, or `DRG-E3004`. The required set
`N(f)` is computed over the expanded body, so a dyn call inside a deferred expression
contributes the effect set of the trait method signature. A `defer` that drops a
non-`unit` result is still `DRG-E3003`, and a deferred call never releases a region and
never frees an object.

**Ownership (#180).** Trait objects add no ownership rule of their own. They follow the
v0.1 model of `docs/CORE_IR.md` section 3.5 that this document and `docs/TRAITS.md` both
assume: no garbage collector, no reference counting, no individual free, and a region bound
that every object MUST respect. A coercion is a byte copy of the value, so an object never
aliases a binding for mutation purposes. When issue #180 lands its ownership and borrowing
rules in a `docs/OWNERSHIP.md` document, that document owns the lifetime and move rules for
objects; until then this section is the complete rule set for a `(dyn T)`.

## 6. Diagnostics

Every rejection below is deterministic: the same program yields the same code, the same
stage, and the same message text, and the message names the trait, the type, and the method
the rejection is about. Codes and names are the ones registered in `docs/DIAGNOSTICS.md`.

| Situation | Code |
| --- | --- |
| `(to-dyn (dyn T) expr)` where the source type has no `def-impl T` in scope | `DRG-E3003` |
| A second `def-impl T S` that makes coercion ambiguous, including one arriving from an import | `DRG-E3003` |
| An orphan `def-impl` used as a vtable source | `DRG-E3003` |
| A trait used as `(dyn T)` that is not object safe: two type parameters, a generic method, `Self` in a non-receiver position or in a return type, a missing receiver, a missing effect set | `DRG-E3003` |
| `(dyn T)` as the implementing type of a `def-impl`, as a generic type argument, or in a `def-extern` signature | `DRG-E3003` |
| A `(dyn T)` where a concrete type is expected, and a concrete value where `(dyn T)` is expected without `to-dyn` | `DRG-E3003` |
| `dyn-call` with a receiver of the wrong object type, an unknown method, or an unknown trait | `DRG-E3003` |
| `dyn-call` with the wrong number of arguments, and `to-dyn` with a number of operands other than two | `DRG-E3002` |
| `dyn-call` with an argument of the wrong type, and `dyn-make` with an operand that is not a data or vtable address | `DRG-E3003` |
| A coercion in a function that does not declare `alloc`, and a dyn call whose method signature needs an effect the caller does not declare | `DRG-E3004` |
| An implementing `def-fn` whose effect set exceeds its trait method signature | `DRG-E3004` |
| `vtable-ref` naming a vtable record the module does not emit | `DRG-E3001` |
| Any surface form of this document before #174 lands | `DRG-E4001` at stage `lower` |

A backend MUST NOT invent a diagnostic for a rejected object program: the checker rejects
the program before emission, high level forms as `DRG-E3003` or `DRG-E3004`, and each
backend keeps its own `DRG-E4001` refusal for a node it does not know. No rejection in this
table MAY depend on the order of declarations, on hash iteration order, or on which
coercion site the compiler visited first.

## 7. Verification and Conformance Plan

Conformance for issue #174 is a set of positive and negative cases in the existing SBCL test
suite plus fixtures in the conformance directory of `docs/DIAGNOSTICS.md`, in the arrangement
already used for traits and parametric generics. Every positive case MUST be run on both
backends, and the two runs MUST produce the same output for the same program, which is the
parity the issue asks for.

Positive cases that MUST pass on WebAssembly and C99 with identical output:

1. A trait with two methods, one implementation for a scalar type and one for a struct, one
   coercion of each, and one `dyn-call` on each. The two runs print the same values.
2. A heterogeneous collection: a fixed size array or a `loop` built list of objects coerced
   from three different implementing types, walked in order with one `dyn-call` per element.
   The order of the results follows the order the elements were placed, on both backends.
3. A dispatch through a parameter of type `(dyn shape)` and through the return type of a
   function, so an object crosses both a call boundary and a return.
4. Two objects in one array with the same implementing type but different data, whose
   methods return different values, proving the data pointer is per object and the vtable is
   shared.
5. A method whose return type is an aggregate and one whose return type is a view, so both
   the caller slot rule and the copy rule of `docs/ABI.md` section 6.5 are exercised through
   an object.
6. A coercion of a struct that contains a `(dyn other)` field, proving nesting of object
   types is legal, and a `dyn-call` on the nested object.
7. Two `def-impl` of one trait for two types in one module, in both source orders, producing
   the same artifact bytes, and a module that uses no object form passing through unchanged
   so its bytes stay identical.
8. A table slot parity check: the number in a vtable word is the same in the WebAssembly
   table and in the C99 dispatch group for the same module, and the two artifacts contain
   the same wrapper names and the same vtable names.

Negative cases that MUST be rejected with the stated code:

1. A trait with two type parameters, a generic method, a `Self` return, a `Self` in a second
   parameter position, a method with no receiver, and a method with no effect set: each
   `DRG-E3003` at the coercion site.
2. A coercion of a type with no `def-impl`, of a type whose impl was already duplicated, and
   of a type whose only impl is an orphan: each `DRG-E3003`.
3. `(dyn T)` as an implementing type, as a generic type argument, and in a `def-extern`
   signature: each `DRG-E3003`.
4. A missing `to-dyn`, a `to-dyn` of a `(dyn T)` into a `(dyn U)`, and a `dyn-call` on a
   receiver whose object type names another trait: each `DRG-E3003`.
5. A `dyn-call` with one argument too few and one argument of the wrong type: `DRG-E3002`
   and `DRG-E3003`.
6. A coercion in a `pure` function, and a `dyn-call` of an `io` method from a `pure`
   function: `DRG-E3004`. An implementation whose effect set exceeds its signature:
   `DRG-E3004`.
7. Every surface form of this document on the current `main`, which rejects them with
   `DRG-E4001` at stage `lower` until #174 lands.

Every negative case MUST assert the code and the stage, and each fixture MUST carry the
expected diagnostic text so the message text is versioned with the case.

## 8. Non-Goals

- No inheritance, no base class, no supertrait hierarchy, and no multiple vtables on one
  object. A type implements a trait through a `def-impl` of `docs/TRAITS.md` and nothing
  else.
- No downcasting, no type test, and no recovery of the concrete type from an object. The
  vtable records no type identity word and this document adds no instruction that reads one.
- No default method bodies, no optional vtable entries, and no dispatch that can fail to
  find a method: the vtable has exactly one word per declared method and every word is
  filled at coercion time.
- No object form in a foreign signature, no object form across the FFI boundary, and no
  object form as a generic type argument.
- No vtable of a generic trait instance and no object of a trait whose method set is not
  object safe.
- No implicit coercion in either direction, and no change to the implemented ABI of views,
  closures, function references, or arenas.

## 9. Related Documents

- `docs/TRAITS.md` (#173): trait declarations, implementations, coherence, effect bounds,
  static monomorphization, and the boundary that assigns this document the object form.
- `docs/CORE_IR.md`: instruction list, effect lattice, region and allocation discipline, and
  the closure record and defer sections this document builds on.
- `docs/ABI.md`: descriptor and fat pointer layout, region map, calling convention, name
  mangling, closure environment records, and sret rules.
- `docs/BACKEND_WASM.md`: the single funcref table, slot numbering, and `call_indirect`
  encoding of issue #70.
- `docs/BACKEND_NATIVE.md`: the C99 dispatch groups, wrapper constructors, and the strict
  C99 emission rules.
- `docs/DIAGNOSTICS.md`: the diagnostic codes and the conformance fixture arrangement.
- `docs/CAPABILITIES.md`: the effect lattice at the host boundary.
