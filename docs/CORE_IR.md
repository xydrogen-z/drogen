# Drogen Typed Core IR Specification v0.1

| Field | Value |
| --- | --- |
| Status | Specification and implementation (v0.1) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #7 (Specify Typed Core IR and explicit effect/capability tags) |
| Implementation state | Implemented. The surface to Core IR lowering pass is `src/lower/lower.lisp`, the validator and static type and effect checker is `src/checker/ir-checker.lisp`, the optional Core IR passes are `src/opt/optimize.lisp` and `src/opt/fuel.lisp`, and both backends of `src/backend/wasm/` and `src/backend/native/` consume the IR. The Core IR is represented by the generic s-expression node of `src/reader/ast.lisp`, so the reader, the lowerer, the checker, and both backends share one node type. Everything is covered by the SBCL test suite (`tests/checker-tests.lisp`, `tests/lower-tests.lisp`, `tests/opt-tests.lisp`, `tests/fuel-tests.lisp`, and both backend test files). |

This document is the normative specification of the Drogen Typed Core IR. The Core IR is
the single intermediate representation that every Drogen frontend stage produces and that
every backend consumes. It is defined independently of any backend, any host language, and
any implementation strategy.

The key words MUST, MUST NOT, SHOULD, and MAY are normative.

## Abstract

Drogen source is a fully parenthesized, explicitly typed S-expression language. The Core
IR preserves both properties and adds three more that a machine consumer needs: every
non-atomic operation is named by an explicit temporary, every operation carries its exact
type, and every function and module carries an explicit effect set. The result is a flat
form that can be validated mechanically before any byte is emitted, and that lowers to
WebAssembly MVP and to native targets without a second inference pass.

All Core IR is written as canonical S-expressions. There is exactly one valid surface form
for every construct. The reader of the Core IR needs no reader macros, no read-time
evaluation, and no knowledge of Drogen source syntax.

## 1. Goals and Invariants

### 1.1 Flat, explicit, unambiguous A-normal form

The Core IR is in A-normal form (ANF). Every instruction either binds exactly one
temporary, performs a non-returning side effect, or terminates a block.

- A non-atomic expression MUST NOT appear as an operand of another expression. Operands of
  every instruction MUST be atoms (section 4.1).
- The result of every non-atomic operation MUST be bound to an explicitly typed temporary.
- Nested calls, nested operators, and nested loads MUST be flattened into a sequence of
  instructions.
- Temporaries are named `%t0`, `%t1`, `%t2`, and so on. Numbering is monotonic per
  function and follows instruction emission order exactly. A temporary MUST be bound
  before it is used, and MUST be bound at most once.
- Source-level bindings keep their Drogen names. A source name MUST NOT begin with `%`, so
  source names and temporaries live in disjoint namespaces.

### 1.2 Fully typed

Every parameter, local, temporary, instruction, and instruction operand carries an explicit
v0.1 type from the type set of `docs/SPEC.md`. The Core IR contains no untyped nodes and
no implicit conversions:

- No instruction accepts operands of mixed numeric width or signedness.
- No conversion is inserted implicitly. A conversion is an explicit instruction, so the
  emitted program shows it.
- Two Core IR types are equal if and only if their canonical forms are identical, exactly
  as in `docs/SPEC.md` section 3.2.

### 1.3 Explicit effects and capabilities

Every `ir-fn` declares its effect set. Every `ir-module` import declares its effect set and
its required capability token. The effect set is checked statically: a caller MUST declare
a superset of the union of the effects of the instructions it contains and the declared
effects of the functions it calls. A violation produces `DRG-E3004`.

No effect is ever inferred silently. If a lowering step introduces an instruction that
allocates or performs I/O, the enclosing declaration MUST already carry the matching tag,
or the module is rejected.

### 1.4 Target neutral, lowering direct

The Core IR names operations by their machine-level meaning, so both a WebAssembly MVP
backend and a native backend read the same node with the same operands:

- Scalars map one to one onto machine and WebAssembly primitives.
- Aggregates live in a single linear memory with explicit alignment and explicit byte
  offsets.
- Control flow is structured: `if`, `block`, `loop`, `br`, `br-if`, `return`, and
  `unreachable`, which is a strict subset of the WebAssembly MVP control flow.
- No construct requires a garbage collector, a runtime, or a virtual machine.

### 1.5 Deterministic serialization

Identical inputs MUST produce byte-identical Core IR text.

- The serialized form has no timestamps, host names, process ids, absolute paths, random
  identifiers, or hash-map iteration order.
- The order of `types`, `globals`, `fns`, and `exports` is the declaration order of the
  source module, and never a sorted or implementation-defined order.
- Temporary numbering is a deterministic function of emission order.
- Aggregate layout is a deterministic function of field or element types and their
  declaration order (section 3.3).
- Whitespace and indentation follow `docs/SPEC.md` section 2.7: two spaces per nesting
  level, no tabs, no trailing whitespace, one trailing LF.

### 1.6 Scope

This document specifies the Core IR module and function structure, the type and memory
model, the instruction set, the effect and capability lattice, the static validation
invariants that MUST hold before backend emission, and worked lowering examples. It does
not specify the surface grammar, the diagnostic record encoding, or either backend.

## 2. Core IR Module Structure

### 2.1 Module

A Core IR module is one top-level form:

```
(ir-module name
  (version "0.1")
  (imports ...)
  (globals ...)
  (types ...)
  (fns ...)
  (exports ...))
```

The member order is fixed and MUST be exactly as shown. All six members MUST be present;
an empty member is written `()`.

| Member | Content |
| --- | --- |
| `name` | The qualified module name, for example `drogen-example/choice`. |
| `(version "0.1")` | The Core IR version string. The only version defined by this document is `"0.1"`. |
| `(imports ...)` | Zero or more import declarations (section 2.3). |
| `(globals ...)` | Zero or more module-level constants (section 2.2). |
| `(types ...)` | Zero or more nominal type declarations with explicit layout (section 3.3). |
| `(fns ...)` | Zero or more function declarations (section 2.4). |
| `(exports ...)` | Zero or more exported names, each bound to one declared function. |

`ir-module`, `version`, `imports`, `globals`, `types`, `fns`, `exports`, `ir-fn`, and every
instruction head named in section 4 are reserved Core IR symbols. A source module name or
function name colliding with one of them MUST be rejected with `DRG-E3001`.

### 2.2 Globals

A global is a module-level constant, and an optional trailing `(mut)` marker makes it a
mutable module-level global:

```
(global Limit i32 (init i32 42i32))
(global counter i32 (init i32 0i32) (mut))
```

The form is `(global Name T (init ...))` or `(global Name T (init ...) (mut))`. The
initializer MUST be a literal or a `binop` or `unop` over literals, so it is evaluable at
module construction time. A global initializer MUST NOT read a mutable location, perform
I/O, or call a function. A `Name` MUST be unique among the globals of the module, and a
declared type that disagrees with the initializer is `DRG-E3003`.

Reading a global is the explicit instruction `(let %t (global-get Name))` and reports no
effect, whether the global is mutable or not. Writing one is the explicit instruction
`(global-set Name value)`, which has type `unit`, requires the `alloc` effect, and:

- names a global that has the `(mut)` marker; a write to a global without the marker is
  `DRG-E3003` and the message names it as an immutable constant;
- names a declared global; an undeclared name is `DRG-E3001`;
- carries a value of exactly the declared type; a value of another type is `DRG-E3003`.

The surface spelling of the two declarations is `(def-const name T value)` and
`(def-global name T value)` of `docs/SPEC.md` section 4.3, which lower to the two forms
above.

### 2.3 Imports and capability tokens

An import declares a function that lives outside the module:

```
(import drogen/read-port
  (params (x i32))
  (ret i32)
  (effects io)
  (capability io))
```

- The import name is qualified and MUST be unique within the module.
- `params`, `ret`, and `effects` are mandatory and MUST match the callee declaration,
  as soon as one is available.
- `capability` is mandatory whenever the declared effect set contains `io` or `ffi`, and
  its value MUST be `io` or `ffi` matching the import. An import that declares `io` or
  `ffi` without its capability token is invalid.
- An import that declares no `io` and no `ffi` writes `(capability none)`.

A capability token is a static permission, not a value. It has no representation at
runtime. Its only role is to make privileged entry points explicit at the module
boundary.

### 2.4 Function declaration

```
(ir-fn name
  (params ...)
  (ret T)
  (effects ...)
  (locals ...)
  (body ...))
```

The member order is fixed. All six members MUST be present.

| Member | Content |
| --- | --- |
| `name` | Unqualified function name. MUST be unique within the module. |
| `(params (n T) ...)` | Ordered parameters. Names MUST be distinct. Types MAY be any Core IR type. |
| `(ret T)` | The single return type. `unit` is written `(ret unit)`. |
| `(effects ...)` | The declared effect set (section 5). At least one tag is mandatory. |
| `(locals (n T) ...)` | Every source local and every temporary in the function, in declaration order, with its type. |
| `(body ...)` | An instruction sequence that MUST end in a terminator (section 4.6). |

Rules:

- `locals` MUST list every name used in the body that is not a parameter, and MUST NOT
  list a parameter name or a name twice.
- A `locals` entry whose name begins `%` is a temporary and MUST also satisfy the
  monotonic numbering rule of section 1.1. The temporaries MUST appear in `locals` in
  ascending numeric order.
- A function whose declared return type is `unit` MUST still end with an explicit
  `(return #unit)` or `(return %t)` of type `unit`, or with `unreachable`.
- An exported function carries its capability requirement in the `exports` member, not in
  the `ir-fn` form, so that a re-exported import cannot claim a permission the module
  does not hold.

### 2.5 Exports

```
(exports (choose) (drain (capability io)))
```

- An export names a declared function of the same module.
- An export whose function declares `io` or `ffi` MUST carry the matching capability
  token, written `(capability io)` or `(capability ffi)`.
- An export whose function declares neither `io` nor `ffi` MUST NOT carry a capability
  token.
- Export order is declaration order and is preserved in the serialized form.

## 3. Primitive Types, Aggregates, and the Memory Model

### 3.1 Scalars

Core IR scalar types are exactly the v0.1 primitives of `docs/SPEC.md` section 3.1:

| Core IR type | Runtime carrier | Alignment | Size (bytes) |
| --- | --- | --- | --- |
| `unit` | none, zero-width | 1 | 0 |
| `bool` | `i32`, `0` or `1` | 4 | 4 |
| `i32` | `i32` | 4 | 4 |
| `i64` | `i64` | 8 | 8 |
| `u32` | `i32`, unsigned interpretation | 4 | 4 |
| `u64` | `i64`, unsigned interpretation | 8 | 8 |
| `f32` | `f32` | 4 | 4 |
| `f64` | `f64` | 8 | 8 |

`bool` MUST be materialized as `0` or `1`. Any instruction that produces a `bool`
produces exactly those two values. A `bool` literal other than `#t` and `#f` does not
exist.

Signed and unsigned integers share a carrier but never share an opcode (section 4.4), so
the interpretation is always explicit in the text.

### 3.2 Aggregate and view types

Compound types follow `docs/SPEC.md` section 3.2 without change: `(tuple ...)`,
`(struct (label T) ...)`, `(enum (variant T) ...)`, `(slice T)`, `(array T N)`, `(opt T)`,
and `(res T E)`. `str` and `bytes` are immutable sequences carried in linear memory.

A view type is a two-field value:

| View | Fields | Layout |
| --- | --- | --- |
| `str` | `ptr i32`, `len i32` | size 8, align 4, offsets 0 and 4 |
| `(slice T)` | `ptr i32`, `len i32` | size 8, align 4, offsets 0 and 4 |
| `bytes` | `ptr i32`, `len i32` | size 8, align 4, offsets 0 and 4 |

The length is a byte count for `str` and `bytes`, and an element count for `(slice T)`.
Views are non-owning: they borrow memory and carry no lifetime in v0.1. A view MUST NOT
outlive the region it points into (section 3.5).

### 3.2.1 Function types (issue #70)

A function type names a signature and its effect set:

```
(fn (i32 i32) i32 (effects pure))
```

That is the canonical text of the type. The surface writes the same type as
`(fn [i32 i32] -> i32 ! (pure))`, the short `(fn (T...) R)` spelling is accepted for a
pure function, and all spellings normalize to the one canonical text above, so two
function types are equal exactly when their canonical texts are equal. The effect tags are
canonicalized to the fixed order `pure`, `alloc`, `io`, `ffi`, `panic`, `fs`, `env`, and an empty set is
written `(effects pure)`. A function type is a value type: its runtime carrier is one
i32 slot of the module function reference table, so it is never a numeric value.

### 3.2.2 Closure types (issue #88)

A closure type names the same signature and effect set a function type names, and adds a
second kind of callable value:

```
(closure (i32) i32 (effects pure))
```

That is the canonical text of the type. The surface writes the same type as
`(closure [i32] -> i32 ! (pure))`, the short `(closure (i32) i32)` spelling is accepted
for an effect set of `pure`, and every spelling normalizes to the canonical text, so two
closure types are equal exactly when their canonical texts are equal.

The two callable types are never interchangeable. A function type is one `i32` slot of the
module function reference table, and a closure type is one `i32` byte offset of a closure
environment record in linear memory, so a value of one type is `DRG-E3003` where the other
is expected.

The surface spelling of one closure declares its whole environment:

```
(closure (captures (k i32)) ((x i32)) -> i32 ! (alloc)
  (i32.add x k))
```

Nothing is captured implicitly. A body that reads a binding of the enclosing function
which the `(captures ...)` list does not name is `DRG-E3001`.

### 3.3 Deterministic layout

Layout is a deterministic function of the type alone. There is no target-dependent padding
choice, and no packing attribute exists.

For a `struct`, `tuple`, or `array`, fields or elements are laid out in declaration order:

1. Start with `offset = 0` and `align = 1`.
2. For each field `i` with type `T_i`: set `offset = align-up(offset, align-of(T_i))`,
   record `offset_i = offset`, then set `offset = offset + size-of(T_i)` and
   `align = max(align, align-of(T_i))`.
3. Set the total `size = align-up(offset, align)` and the struct `align` as computed.

For an `enum` with variants carrying at most one payload, the layout is:

1. Byte offset 0: an `i32` tag, equal to the zero-based variant index in declaration
   order.
2. Byte offset `align-up(4, max_align)`, where `max_align` is the maximum alignment over
   all variant payload types and never less than 4: the payload area, sized like a
   `struct` of the payload types.
3. Total size `align-up(payload_offset + payload_size, max_align)`, and the enum
   alignment is `max_align`.

Example layout, written directly in the Core IR `types` member:

```
(types
  (ir-type point
    (struct (x i32) (y i32))
    (layout (size 8) (align 4) (fields (x 0) (y 4))))
  (ir-type shape
    (enum (circle i32) (rect i32) (empty))
    (layout (size 8) (align 4) (tag 0) (payload 4))))
```

A declared layout that disagrees with the deterministic computation above is invalid.

### 3.4 Explicit instructions carry type, alignment, and offset

Memory access is never implicit in a type. Every `load` and `store` states the accessed
type, the alignment, and the byte offset:

```
(let %t0 (load i32 (align 4) (offset 4) %p))
(store i64 (align 8) (offset 0) %p %v)
```

The alignment MUST be a power of two, MUST NOT exceed the natural alignment of the accessed
type, and MUST NOT exceed the effective address alignment guaranteed by the offset and the
pointer origin. A violation produces `DRG-E4002` at backend emission time.

### 3.5 Ownership and allocation rule (v0.1)

The v0.1 model is deliberately small. There is no garbage collector and no implicit
allocation anywhere in the pipeline.

- Scalars and views live on the stack as function locals. They are zero-initialized
  unless a `let` overwrites them.
- Aggregates live in linear memory. They are created only by an explicit `alloc`
  instruction, which names a region.
- A region is an explicit, statically declared arena: either a module-level static region
  `(region name (size N) (align A))` or a per-call bump region opened by
  `(region-push name (size N))` and closed by `(region-pop name)` in the same function.
- An `alloc` returns a pointer at the current bump position of the region and advances it
  by `align-up(size-of(T), align-of(T))`. Allocation order inside one region is
  deterministic because it follows instruction order.
- A function that contains an `alloc`, `region-push`, or `region-pop` instruction MUST
  declare the `alloc` effect.
- No instruction frees individual memory. Reclamation happens only when the whole region
  is released, at function return for a per-call region, or at program end for a static
  region.
- A pointer is an `i32` byte offset into linear memory. Linear memory is the only memory
  the IR addresses. Accessing beyond the region that produced a pointer is undefined
  behaviour and is rejected by the region discipline where it can be detected statically.

The byte level carriers, padding rule, calling convention, and name mangling that this
memory model lowers to are specified in [ABI.md](ABI.md).

## 4. Core IR Instructions (ANF)

### 4.1 Atoms

An atom is one of:

| Atom | Shape | Type |
| --- | --- | --- |
| Literal | `#unit`, `#t`, `#f`, `42i32`, `-7i64`, `9u32`, `4u64`, `1.5f32`, `2.25f64`, `"text"`, `#b[0a ff]` | The type of the literal, exactly as `docs/SPEC.md` section 2.6. |
| Parameter | `port` | The declared parameter type. |
| Local | `acc` | The declared local type. |
| Temporary | `%t0` | The type recorded in `locals`. |

No compound expression is an atom. `(i32.add a b)` is never an operand of another
instruction.

### 4.2 Binding instructions

```
(let %t0 (i32.add %t1 %t2))
(const %t0 i32 42i32)
(let %t0 (global-get Limit))
```

- `let` binds one temporary to the result of one instruction. The temporary name MUST be
  the next number in the function's monotonic sequence.
- `const` binds one temporary to a literal. It is the only binding form that carries a
  type annotation on the literal, and it MAY be omitted when the literal is used directly.
- Every `let` and `const` temporary MUST appear in `locals`.

### 4.3 Calls

```
(let %t0 (call drogen-example/choice/choose %c %n))
(let %t1 (call-indirect %fp %a %b))
```

- `call` names a declared function of this module or an imported function, and supplies
  exactly as many atoms as the callee declares parameters.
- `fn-ref name` is the instruction of issue #70 that turns a declared function into a
  first-class value. Its type is the function type of `name` built from the declared
  parameter types, return type, and effect set, and it reports no effect of its own.
  Naming an undeclared function is `DRG-E3001`.
- `call-indirect` supplies a function pointer atom first, then the arguments. The
  signature MUST be known statically from the context that produced the pointer: the atom
  carries a function type, so the argument count is `DRG-E3002` and the argument types are
  `DRG-E3003` against that type. The effects of the call are the effect set of the
  function type, so a pure caller that calls a function type declaring `io` is `DRG-E3004`.
  A callee atom that is not of function type is `DRG-E3003`.
- Calling convention: arguments are evaluated strictly left to right and are already
  atoms in ANF, so evaluation order is fixed by the instruction sequence. The return type
  is the declared return type of the callee. There are no varargs, no default arguments,
  no keyword arguments, and no multiple return values. A function returning nothing
  returns `unit`.
- A callee whose return type is `unit` MAY be called as a bare instruction
  `(call drain %p)`, because its result is never needed.
- `call-indirect` accepts a callee atom of function type or of closure type. The two
  shapes are distinct at run time and in the emitted code: the atom of function type is
  the table slot itself, while the atom of closure type is the byte offset of one
  environment record, so the call reads the slot from offset `0` of the record and passes
  the record offset as the extra leading argument of the lifted trampoline. Both shapes
  check the argument count as `DRG-E3002`, the argument types as `DRG-E3003`, and the
  effect set of the callee type against the enclosing function as `DRG-E3004`.
- `closure-make` is the instruction of issue #88 that builds one environment record (section
  4.5.5). It reports the `alloc` effect.

### 4.4 Operators

Operators are named `type.opname`. The name carries the width and the interpretation, so a
mismatch between `i32.add` and `u32.add` is a static type error, not a silent
reinterpretation.

| Class | Opcodes |
| --- | --- |
| Integer arithmetic and bitwise | `i32.add`, `i32.sub`, `i32.mul`, `i32.div-s`, `i32.div-u`, `i32.rem-s`, `i32.rem-u`, `i32.and`, `i32.or`, `i32.xor`, `i32.shl`, `i32.shr-s`, `i32.shr-u`, and the `u32` equivalents; `i64.add`, `i64.sub`, `i64.mul`, `i64.div-s`, and the `u64` and `i64` equivalents |
| Integer comparison | `i32.eq`, `i32.ne`, `i32.lt-s`, `i32.le-s`, `i32.gt-s`, `i32.ge-s`, `i32.lt-u`, `i32.le-u`, `i32.gt-u`, `i32.ge-u`, and the `u32`, `i64`, `u64` equivalents; result type `bool` |
| Float arithmetic | `f32.add`, `f32.sub`, `f32.mul`, `f32.div`, `f64.add`, `f64.sub`, `f64.mul`, `f64.div` |
| Float comparison | `f32.eq`, `f32.ne`, `f32.lt`, `f32.le`, `f32.gt`, `f32.ge`, and the `f64` equivalents; result type `bool` |
| Unary | `i32.eqz`, `i32.clz`, `i32.ctz`, `i64.eqz`, `f32.neg`, `f32.abs`, `f64.neg`, `f64.abs`, `bool.not` |
| Conversion | `i32.to-i64-s`, `i32.to-i64-u`, `u32.to-u64`, `i64.to-i32-wrap`, `u64.to-u32-wrap`, `i32.to-u32`, `u32.to-i32`, `i64.to-u64`, `u64.to-i64`, `i32.to-f32-s`, `u32.to-f32-u`, `i32.to-f64-s`, `u32.to-f64-u`, `i64.to-f32-s`, `u64.to-f32-u`, `i64.to-f64-s`, `u64.to-f64-u`, `f32.to-f64`, `f64.to-f32`, `f32.to-i32-trunc-s`, `f32.to-u32-trunc-u`, `f32.to-i64-trunc-s`, `f32.to-u64-trunc-u`, `f64.to-i32-trunc-s`, `f64.to-u32-trunc-u`, `f64.to-i64-trunc-s`, `f64.to-u64-trunc-u` |

Every conversion is explicit and unary. The opcode is spelled `(source).to-(destination)`,
so the prefix names the type its single operand MUST have and the rest of the name names
the result type. There is no implicit coercion between numeric types.

The eight `-trunc-` opcodes truncate a float toward zero and trap when the truncated value
does not fit the destination type, so each of them reports the `panic` effect. Every other
conversion, including every widening, wrapping, and reinterpretation opcode, is total and
reports no effect. A same width reinterpretation such as `i32.to-u32` reinterprets the bit
pattern and is the identity in WebAssembly, so the WebAssembly backend emits no byte for it.

Dividing or taking a remainder by zero is a checked failure. A function that contains a
`div`, `rem`, or trapping conversion MUST declare the `panic` effect (section 5.2).

### 4.5 Memory, aggregates, and allocation

```
(let %p  (alloc point (align 4)))
(let %v  (field-get %p point x))
(field-set %p point y %v)
(let %tg (tag-get %s shape))
(let %t2 (load i32 (align 4) (offset 0) %p))
(store i32 (align 4) (offset 4) %p %v)
(region-push scratch (size 64))
(region-pop scratch)
```

- `alloc` names a type and returns an `i32` pointer into the current region. The region
  and the alignment MUST be statically known.
- `field-get` and `field-set` name the owning type and the field label. The byte offset is
  resolved from the deterministic layout of section 3.3 and is not repeated in the text.
- `tag-get` reads the enum tag of an enum value. Its result type is `i32`.
- `load` and `store` are the only raw memory operations. They are required for views and
  arrays, whose offsets are computed at run time.
- `region-push` and `region-pop` open and close a per-call bump region. Every push MUST be
  matched by exactly one pop in the same function, and the pop MUST dominate no use of a
  pointer allocated in that region.

#### 4.5.1 Struct declarations and field access (issue #61)

A struct type is declared once in the `(types ...)` member, with its layout stated next to
it (section 3.3):

```
(ir-type point
  (struct (x i32) (y i32))
  (layout (size 8) (align 4) (fields (x 0) (y 4))))
```

On the surface the same declaration is one module member, and the layout member it
lowers to is the deterministic one, never a number read back out of the source:

```
(def-struct point (x i32) (y i32))
```

Three instructions address a struct in linear memory. A field access reads or writes
linear memory, so it requires the `alloc` effect on the caller exactly like a `mem-load`
or a `mem-store` primitive; `struct-size` reads no memory and is pure.

| Instruction | Result | Effect | Notes |
| --- | --- | --- | --- |
| `(field-get ptr Type field)` | the declared type of `field` | `alloc` | `ptr` MUST be `i32`, `Type` MUST name a declared struct, and `field` MUST be one of its declared fields. |
| `(field-set ptr Type field value)` | `unit` | `alloc` | `value` MUST have the declared type of `field`. |
| `(struct-size Type)` | `i32` | none | The byte size of `Type`, trailing padding included, as a constant. |

The byte offset of a field is the one the layout algorithm of section 3.3 computes from
declaration order, and it is never repeated in the text. A field type MUST be one of the
scalar carriers of section 3.1 in the v0.1 subset. An unknown field label is `DRG-E3001`,
a pointer, type, or value of the wrong type is `DRG-E3003`, and a caller that does not
declare `alloc` is `DRG-E3004`.

The byte level consequences, including the padding bytes of the padding case
`(struct (a i32) (b i64) (c i32))`, are specified in [ABI.md](ABI.md) section 4.1.

#### 4.5.2 Array declarations and bounds-checked indexing (issue #62)

A fixed-size array type is declared once in the `(types ...)` member, with its layout
stated next to it (section 3.3):

```
(ir-type vec4
  (array i32 4)
  (layout (size 16) (align 4) (stride 4)))
```

On the surface the same declaration is one module member, and the layout member it
lowers to is the deterministic one, never a number read back out of the source:

```
(def-array vec4 i32 4)
```

The element stride is `align-up(size-of(T), align-of(T))` and the total size is `N *
stride`. Four instructions address an array in linear memory. A read or a write requires
the `alloc` effect on the caller exactly like a `mem-load` or a `mem-store` primitive, and
both trap when the index is outside `0 <= idx < N`; the two constants read no memory and
are pure.

| Instruction | Result | Effect | Notes |
| --- | --- | --- | --- |
| `(array-get ptr Type idx)` | the element type `T` | `alloc` | `ptr` and `idx` MUST be `i32`, and `Type` MUST name a declared array. Traps when `idx < 0` or `idx >= N`. |
| `(array-set ptr Type idx value)` | `unit` | `alloc` | `value` MUST have the element type `T`. Traps when `idx < 0` or `idx >= N`. |
| `(array-size Type)` | `i32` | none | The total byte size `N * stride` of `Type` as a constant. |
| `(array-len Type)` | `i32` | none | The element count `N` of `Type` as a constant. |

Element `i` lives at byte offset `i * stride` from the array base. An undeclared array
type is `DRG-E3001`, a wrong operand count is `DRG-E3002`, a pointer, index, or value of
the wrong type is `DRG-E3003`, and a caller that does not declare `alloc` is `DRG-E3004`.
In the v0.1 subset the element type MUST be one of the scalar carriers of section 3.1.

The byte level consequences are specified in [ABI.md](ABI.md) section 4.2.

#### 4.5.3 Tagged unions and exhaustive match (issue #63)

An enum type is declared once in the `(types ...)` member, with its layout stated next to
it (section 3.3):

```
(ir-type shape
  (enum (empty) (square i32) (rectwide i64))
  (layout (size 16) (align 8)))
```

On the surface the same declaration is one module member, and the layout member it
lowers to is the deterministic one, never a number read back out of the source:

```
(def-enum shape (empty) (square i32) (rectwide i64))
```

A variant written `(Name)` carries no payload and a variant written `(Name T)` carries one
scalar payload of type `T`. The tag is the zero-based declaration index, so the first
declared variant has tag `0`. A memory instruction requires the `alloc` effect on the
caller exactly like a `mem-load` or a `mem-store` primitive, and the two constants read no
memory and are pure.

| Instruction | Result | Effect | Notes |
| --- | --- | --- | --- |
| `(enum-set ptr Type Variant [val])` | `unit` | `alloc` | Writes the tag at offset 0 and, when the variant carries a payload, the payload at the payload offset. `val` MUST have the payload type and MUST be present exactly when the variant carries a payload. |
| `(enum-is ptr Type Variant)` | `bool` | `alloc` | Compares the tag at offset 0 with the discriminant of `Variant`. |
| `(enum-payload ptr Type Variant)` | the payload type of `Variant` | `alloc` | Traps when the tag at offset 0 disagrees with the discriminant of `Variant`, else reads the payload at the payload offset. |
| `(enum-size Type)` | `i32` | none | The total byte size of `Type` as a constant. |
| `(enum-tag Type Variant)` | `i32` | none | The zero-based discriminant of `Variant` as a constant. |
| `(match ptr Type (Variant bind body ...) ...)` | the shared arm type | `alloc` | Exhaustive over the declared variants. |

Each `match` arm names one variant, the symbol its payload binds to (`_` when the arm
binds nothing), and one or more instructions. A wildcard arm names `_` as its variant and
covers every remaining variant at once. On the surface an arm written `(Variant body)`
binds nothing and an arm written `(Variant bind body)` binds the payload of the variant.

A `match` that does not cover every declared variant and has no wildcard arm is
`DRG-E3005`, and the diagnostic names the missing variants. An unknown variant, an
unknown type name, and a duplicated arm are `DRG-E3001`, arms that disagree on their type
are `DRG-E3003`, and a caller that does not declare `alloc` is `DRG-E3004`. A
`match` lowers to a chain of tag comparisons over the same `mem-load-i32` opcode or helper
a struct or an array reaches, so neither backend needs a new opcode or runtime helper.

The byte level consequences are specified in [ABI.md](ABI.md) section 4.3.

#### 4.5.4 Optional and result types, and explicit propagation (issue #64)

An `(opt T)` type and a `(res T E)` type are the tagged unions of
[ABI.md](ABI.md) section 4.4. Their variants are fixed, and so are their discriminants:

| Type | Tag `0` | Tag `1` |
| --- | --- | --- |
| `(opt T)` | `none`, no payload | `some`, payload of type `T` |
| `(res T E)` | `err`, payload of type `E` | `ok`, payload of type `T` |

A payload type `T` or `E` MUST be a scalar type of `docs/ABI.md` section 2, so the payload
area always has a deterministic size, and the type name MAY be written inline wherever a
type is expected. The six enum instructions of section 4.5.3 accept an `(opt T)` or a
`(res T E)` type node in place of a declared enum type name, so `(enum-size (opt i32))` is
`8` and `(enum-tag (res i32 i32) ok)` is `1`.

| Instruction | Result | Effect | Notes |
| --- | --- | --- | --- |
| `(opt/none T)` | `(opt T)` | `alloc` | Allocates one value and writes the `none` tag. |
| `(opt/some T val)` | `(opt T)` | `alloc` | `val` MUST have type `T`. |
| `(res/err T E val)` | `(res T E)` | `alloc` | `val` MUST have type `E`. |
| `(res/ok T E val)` | `(res T E)` | `alloc` | `val` MUST have type `T`. |
| `(try expr (x T) (er E) body ...)` | the type of `body` | `alloc` | Explicit propagation. |

A constructor allocates one value and hands back its `i32` address, so it composes with
every atom position a pointer already occupies. A value whose payload is `unit` writes the
tag alone.

Deconstruction is the exhaustive `(match ptr (opt T) (none _ body ...) (some v body ...))`
and `(match ptr (res T E) (err e body ...) (ok v body ...))` of section 4.5.3, so a match
that misses the `none`, `some`, `err`, or `ok` arm is the very same `DRG-E3005`.

`(try expr (x T) (er E) body ...)` evaluates `expr` exactly once. When its tag is the
failing discriminant `0` of the enclosing function return type the whole value is returned
out of the enclosing function unchanged, and otherwise the payload of the carrying variant
is bound to `x`, the error to `er`, and the instruction sequence `body ...` runs. The rule
is checked statically:

1. `expr` MUST evaluate to an `(opt T)` or a `(res T E)` value.
2. The enclosing function MUST return an `(opt R)` or a `(res R E')` of the same kind, and
   for a `res` the error type `E'` MUST be identical to `E`.
3. The `x` binding MUST declare the payload type `T`, and the `er` binding MUST declare the
   error type `E`, which is `unit` for an `opt`.

A try lowers to one tag load, one comparison against `0`, and one early return of the `i32`
address the caller handed in, so no exception, no unwinding, and no opaque control flow
exists in either backend.

Every rejection is `DRG-E3003` with a repair hint that names the
enclosing return type the form needs, and a caller that does not declare `alloc` is
`DRG-E3004`. The surface language writes the same feature as `(opt T)`, `(res T E)`,
`(opt/none T)`, `(opt/some T v)`, `(res/ok T E v)`, `(res/err T E v)`, and
`(try e (x T) (er E) body)`, which lower onto exactly these instructions.

The failing branch of the try leaves every lexical scope the try sits in (section 4.8), so
the form MAY carry one `flush` section of the deferred cleanup of those scopes, placed after
the two bindings and before the body:

    (try expr (x T) (er E) (flush instruction ...) body ...)

Both backends emit the instructions of the `flush` section inside the failing branch, in the
order given, before the early return, and the checker checks them in the scope of the try
itself, so their effects join `N(f)` of the enclosing function. The section is absent when no
lexical scope of the try holds a deferred expression, so a module that uses no defer lowers
exactly as it did before issue #179.

#### 4.5.5 Stack aggregates with value semantics (issue #170)

A stack aggregate is a struct of section 4.5.1 or a fixed-size array of section 4.5.2 that
lives in the shadow stack frame of the function that created it instead of in the bump
arena. Its layout is the declared one of [ABI.md](ABI.md) sections 4.1 and 4.2, so a stack
aggregate and an arena aggregate of the same type have the same size, the same alignment,
and the same field offsets. What changes is where the bytes live: a stack aggregate is
reserved by one instruction at the head of the enclosing function body and released when
that function returns, so no arena byte and no `alloc` effect is involved anywhere.

| Instruction | Result | Effect | Notes |
| --- | --- | --- | --- |
| `(stack-alloc Type)` | `i32` | none | Reserves one zero-filled frame slot of the declared struct or fixed-size array type and yields its address. |
| `(stack-field-get ptr Type field)` | the declared type of `field` | none | The offset of `field` in `Type` of section 4.5.1. |
| `(stack-field-set ptr Type field value)` | `unit` | none | `value` MUST have the declared type of `field`. |
| `(stack-array-get ptr Type idx)` | the element type of `Type` | none | Traps when `idx < 0` or `idx >= N`. |
| `(stack-array-set ptr Type idx value)` | `unit` | none | Traps when `idx < 0` or `idx >= N`. |
| `(stack-copy dst src Type)` | `unit` | none | Copies the whole value of `Type` from `src` to `dst`. |

The frame layout is a pure function of the body text: the `(stack-alloc Type)` sites of one
function are laid out in source order, each one aligned up from the cursor to the natural
alignment of its type, and the frame size is the total rounded up to eight. So the address a
`stack-alloc` yields is `frame-base + offset`, where the offset is fixed at check time and
the frame base is reserved once per call. A site therefore has the same address for the
whole call, and two sites of one function never overlap.

Value semantics follow from the frame:

- The copy of `(stack-copy dst src Type)` transfers the layout of `Type`: one transfer per
  field of a struct and one per element of a fixed-size array. Both slots start zero filled,
  so the padding bytes of the source are zero and the destination keeps the same padding,
  which means two equal values always have identical byte ranges.
- A parameter of an aggregate type carries the `i32` address of a frame slot holding the
  value, exactly like any other aggregate of section 6.5. Passing a value by copy means
  passing a fresh slot the caller filled with `stack-copy`, so a callee that writes its
  parameter never changes the value of its caller.
- A return by value follows the sret rule of section 6.5: the caller reserves the
  destination slot with `(stack-alloc Type)`, passes its address as the leading `i32`
  parameter, and the callee writes the value into it with `stack-copy` of its own frame
  slot. The call then returns `unit` and the caller reads its own slot.
- The `i32` address MUST NOT escape the call that created it. A frame is released on every
  return of the frame owner, so a value stored somewhere a callee can still read after that
  return is a dangling address. No static check enforces the rule in the v0.1 subset; the
  lowering of the frame itself is deterministic, so a program that respects the rule
  behaves identically on both backends.

Every instruction of the table needs no effect, so a function that only builds, reads,
writes, copies, and passes stack aggregates stays `pure`. An operand count error is
`DRG-E3002`, an operand that is not `i32` where an address is required is `DRG-E3003`, and
a type name that is neither a declared struct nor a declared fixed-size array is
`DRG-E3001`. The byte level consequences, including the frame region and the stack pointer,
are specified in [ABI.md](ABI.md) section 5.2.

### 4.6 Structured control flow and terminators

Control flow is structured and matches WebAssembly block semantics, so a backend can copy
the nesting without building a control flow graph first.

```
(if %c (then (return 1i32)) (else (return 2i32)))
(block $b0
  (br-if $b0 %c)
  (br $b0))
(loop $l0
  (let %t0 (i32.add %acc %n))
  (br-if $l0 %t0)
  (return %t0))
(return %t0)
(unreachable)
```

- `if` has exactly one condition atom, one `then` arm, and one `else` arm. Both arms are
  instruction sequences that end in a terminator. There is no one-armed `if`.
- `block` and `loop` carry an explicit label of the form `$name`. The label MUST be unique
  within the function and MUST NOT begin with `%`.
- `br` transfers to a label. `br-if` transfers to a label when its atom has type `bool`.
  Transferring to a `block` label exits the block; transferring to a `loop` label restarts
  the loop. A `br` or `br-if` whose label is not an enclosing `block` or `loop` is invalid
  (`DRG-E3006`).
- Because the IR is in ANF, a branch carries no values: a value that must reach the join
  point is written to a local before the branch. This keeps every jump target a single
  instruction index with no phi nodes and no stack-shape bookkeeping.
- Terminators are `return`, `br`, `br-if`, `unreachable`, and `call` when the callee has
  return type `unit`. Every instruction sequence in a function body, `then` arm, `else`
  arm, `block`, or `loop` MUST end in a terminator. Instructions after a terminator in the
  same sequence are invalid.
- `return` carries exactly one atom whose type MUST equal the declared return type.
- `unreachable` marks a point the type checker proved unreachable and reports the `panic`
  effect.
- Executable contracts of `docs/SPEC.md` section 4.8 lower onto these same instructions
  with no new Core IR form: a `pre`, `post`, or `invariant` check becomes an `if` whose
  taken arm is an `i32` binding of `0i32` and whose trap arm is an `i32.div-s 1i32 0i32`
  binding. Both arms have type `i32`, so the check is an expression statement before the
  body, before every `return`, or at the loop header. Because `i32.div-s` traps, the
  enclosing function declares the `panic` effect; `--contracts strip` removes the clauses
  before lowering, so the emitted module is byte identical to the contract free one.

### 4.5.5 Closure environment records (issue #88)

```
(let %slot (fn (i32 i32) i32 (effects alloc)) (fn-ref %clos-fn-0))
(let %c (closure (i32) i32 (effects pure))
  (closure-make %clos-env-0 (closure (i32) i32 (effects pure)) %slot %k))
```

- The first operand names the declared struct type of the environment record. Its first
  field is the function slot of the lifted trampoline and its remaining fields are the
  captured bindings in declaration order, laid out by the rules of section 3.3.
- The second operand is the canonical closure type text of the value the instruction
  produces. It MUST be the signature of the trampoline without the leading environment
  `i32`, or the instruction is `DRG-E3003`.
- The third operand is the atom that carries the table slot of the trampoline; its type
  MUST be the function type of the slot field of the record.
- Every remaining operand is one captured value, in the order the record declares them, and
  its type MUST be the declared field type (`DRG-E3003`).
- A `closure-make` allocates the record out of the bump arena of section 3.5 and writes the
  slot at offset `0` and every capture at its own offset, so it requires the `alloc` effect
  of the enclosing function (`DRG-E3004`). No other instruction can write a record field,
  so an environment record is immutable once it exists.
- The emitted bytes are the ones of `docs/ABI.md` section 6.7 on both backends.

### 4.7 Complete instruction list

| Instruction | Binds | Effects |
| --- | --- | --- |
| `let`, `const` | one temporary | none |
| `global-get` | one temporary | none |
| `global-set` | none | `alloc` |
| `binop`, `unop` | one temporary | none, except trapping `div`, `rem`, and trapping conversions which report `panic` |
| `call`, `call-indirect` | one temporary | the declared effect set of the callee |
| `fn-ref` | one temporary | none |
| `closure-make` | one temporary | `alloc` |
| `load`, `store` | `load` binds one, `store` none | none |
| `alloc`, `region-push`, `region-pop` | `alloc` binds one | `alloc` |
| `field-get`, `field-set`, `tag-get` | `field-get` and `tag-get` bind one, `field-set` none | `field-get` and `field-set` report `alloc` (section 4.5.1); `tag-get` reports none |
| `array-get`, `array-set` | `array-get` binds one, `array-set` none | `array-get` and `array-set` report `alloc` (section 4.5.2) |
| `struct-size`, `array-size`, `array-len` | one temporary | none |
| `stack-alloc` | one temporary | none |
| `stack-field-get`, `stack-field-set`, `stack-array-get`, `stack-array-set`, `stack-copy` | `stack-field-get` and `stack-array-get` bind one, the others none | none (section 4.5.5) |
| `if`, `block`, `loop` | none | union of the effects of their arms |
| `return` | none | union of the effects of the returned expression that produced the atom |
| `br`, `br-if`, `unreachable` | none | `unreachable` reports `panic`; the others report none |

### 4.8 Defer scope cleanup lowering (#179)

This section is the normative lowering rule, and the lowerer of `src/lower/lower.lisp`
implements it. No new Core IR instruction and no new runtime machinery are added: `defer`
exists only while lowering, and the complete instruction list of section 4.7 is unchanged. A
backend that consumes the Core IR never sees a `defer` form; the only refinement of the
instruction set is the optional `flush` section of the `try` form of section 4.5.4, which
carries the deferred cleanup of the early return edge.

- **Lexical defer stack.** While lowering a function body, the lowerer maintains an explicit stack of deferred expressions per lexical scope, mirroring the scoping rules of `docs/SPEC.md` section 4.10. Each `(defer expr)` encountered pushes the lowered instruction sequence of `expr` onto the stack of the current scope. The stack is fixed at check time and is not a runtime object.
- **Expansion at every exit edge.** At every exit edge of a scope, the lowerer emits the accumulated deferred sequences inline in deterministic LIFO order, before the edge transfers control. The exit edges are normal fallthrough, every `return`, and every early return edge produced by `try` propagation (section 4.5.4). Each deferred sequence is emitted as sequential `let` bindings whose result is discarded as a `unit` statement; the deferred expression MUST have type `unit` (`DRG-E3003` otherwise), and lowering MUST NOT repair a rejected program.
- **Return value preservation.** Lowering evaluates the returned expression first and saves it in a `let` result local of the declared return type. It then expands the deferred sequences of every exited scope, and the edge terminates with `(return <result-local>)`. The deferred bindings never overwrite the saved result local, so cleanup cannot alter the returned value.
- **Loop and `try` edges.** A `try` whose failing tag returns early expands the deferred sequences of all scopes it exits before the early `return` of the failing value. A `defer` inside a `loop` body belongs to that loop body scope and is expanded at every exit edge of that body, including the edge that leaves the loop. `recur` re-enters the body without leaving the function, and the deferred sequences of the body scope are expanded on the body exit edge before the branch to the loop header.
- **Effect checking.** The required set `N(f)` of section 5.3 is computed over the fully expanded body, so it includes the effects of every deferred expression's instructions and calls. `N(f) subset-of D(f)` therefore rejects a declaration whose effect set does not cover the union of all deferred expressions with `DRG-E3004` (section 5.5). No hidden call, allocation, or trap is introduced: the emitted instructions carry the effects they already have, and a trapping instruction in a deferred sequence propagates through the ordinary trap semantics without any catching instruction.

Worked target shape, Core IR only. A function with two deferred calls in one lexical scope saves its return value first, then expands the deferred calls in reverse registration order and returns the saved local:

```
(ir-module drogen-example/defer
  (version "0.1")
  (imports
    (import drogen/read-int
      (params (h i32))
      (ret i32)
      (effects io)
      (capability io))
    (import drogen/release
      (params (h i32))
      (ret unit)
      (effects io)
      (capability io))
    (import drogen/close
      (params (h i32))
      (ret unit)
      (effects io)
      (capability io)))
  (globals)
  (types)
  (fns
    (ir-fn load-and-close
      (params (h i32))
      (ret i32)
      (effects io)
      (locals (%t0 i32) (%t1 unit) (%t2 unit))
      (body
        (let %t0 (call drogen/read-int h))
        (let %t1 (call drogen/release h))
        (let %t2 (call drogen/close h))
        (return %t0))))
  (exports (load-and-close (capability io))))
```

- Source registration order was `(defer (close h))` then `(defer (release h))`, so the expanded order is `release` then `close`.
- `%t0` holds the saved return value and is the atom of the final `return`; `%t1` and `%t2` are the `unit` results of the deferred calls and are discarded after their side effects.
- `N(load-and-close)` is `{io}`, the union of the call effects, and equals `D(load-and-close)`; a declaration missing `io` is rejected with `DRG-E3004`.

## 5. Effect and Capability Lattice

### 5.1 Tags

The Core IR uses exactly the five effect tags of `docs/SPEC.md` section 3.3:

| Tag | Meaning in the Core IR |
| --- | --- |
| `pure` | No allocation, no I/O, no foreign call, no checked failure. |
| `alloc` | Contains `alloc`, `region-push`, or `region-pop`, or calls a function that does. |
| `io` | Reads or writes state outside the function, through an imported or exported `io` capability. |
| `ffi` | Calls across a foreign boundary. |
| `panic` | May abort through a checked failure, including `unreachable` and trapping arithmetic. |

### 5.2 Well-formedness of one effect set

- A set MUST contain at least one tag. The empty set is invalid; write `pure` instead.
- `pure` is exclusive. If `pure` is present it MUST be the only tag.
- Tags MUST be distinct. Sets are unordered; the canonical serialization writes tags in the
  fixed order `pure`, `alloc`, `io`, `ffi`, `panic`, `fs`, `env`, restricted to the tags present.

### 5.3 Subset rule

Let `D(f)` be the effect set declared on function `f`, and let `N(f)` be the required set
computed as follows:

1. Start with `N(f) = empty`.
2. For every instruction in `f`, add its own effect from the table in section 4.7.
3. For every `call` or `call-indirect` instruction, add `D(g)` for the callee `g`.
4. Recurse through `if` arms, `block` bodies, and `loop` bodies.

Soundness requires `N(f) subset-of D(f)`. A function whose required set is not a subset of
its declared set is rejected with `DRG-E3004`. Because step 3 uses the callee declared set,
the rule is compositional and no whole-program call graph is needed.

If `N(f)` is empty, `D(f)` MUST be exactly `{pure}`.

### 5.4 Capability tokens at module boundaries

Capabilities gate the two boundary-crossing effects:

| Boundary | Declaration | Requirement |
| --- | --- | --- |
| Import with `io` | `(import name (params ...) (ret T) (effects io) (capability io))` | Token mandatory. |
| Import with `ffi` | `(import name (params ...) (ret T) (effects ffi) (capability ffi))` | Token mandatory. |
| Import with neither | `(capability none)` | No token. |
| Exported function with `io` | `(exports (name (capability io)))` | Token mandatory. |
| Exported function with `ffi` | `(exports (name (capability ffi)))` | Token mandatory. |
| Exported function with neither | `(exports (name))` | No token. |

- A capability token never satisfies the subset rule by itself. A function that calls an
  `io` import still MUST declare `io` in its own effect set, so the permission is visible
  at every level it passes through.
- A module MUST NOT claim a capability token that no declaration in the module uses. An
  unused token is rejected so the permission surface stays exact.

### 5.5 Effect propagation in lowering

Lowering is effect preserving. A lowering step that introduces an allocation must record
`alloc` on the enclosing unit, and the module is then either accepted because the
declaration already carries the tag, or rejected with `DRG-E3004` because the surface
source was wrong. Lowering never edits a declared effect set. The tag a consumer sees in
the Core IR is always the tag the author wrote.

Contract lowering is either total or absent. In `--contracts check` mode a checked
contract introduces the trapping division of section 4.6, so an enclosing declaration
that omits `panic` is rejected with `DRG-E3004`. In `--contracts strip` mode the lowerer
drops every clause before any instruction is emitted, so no effect is introduced and the
emitted artifact is byte identical to the artifact of the same module without clauses.

## 6. Static Validation Invariants (Before Backend Emission)

The validator runs on the canonical Core IR before any backend reads it. A module that
fails validation MUST NOT reach backend emission. Each check names the diagnostic code it
emits, using the registry in `docs/DIAGNOSTICS.md`.

| Check | Rule | Code | Stage |
| --- | --- | --- | --- |
| Unbound symbol | Every atom, call target, global, type name, field label, variant name, and label resolves to a declaration in scope. | `DRG-E3001` | `ir` |
| Arity match | Every `call` supplies exactly the declared parameter count. Exported and imported signatures match. | `DRG-E3002` | `ir` |
| Type match | Every instruction operand, `return` atom, `field-get` and `field-set` access, and `load` and `store` access has the type its position requires. Operator width and signedness mixing is a type mismatch. | `DRG-E3003` | `checker` |
| Effect soundness | `N(f) subset-of D(f)` holds for every function, and capability tokens match section 5.4. | `DRG-E3004` | `checker` |
| Structure validity | Every sequence ends in a terminator, no instruction follows a terminator, every `br` and `br-if` targets an enclosing `block` or `loop`, labels are unique, and `region-push` and `region-pop` are balanced. | `DRG-E3006` | `ir` |
| A-normal form | No compound expression is an operand of another instruction. | `DRG-E3003` | `ir` |
| Deterministic temporaries | Temporaries are named `%t0`, `%t1`, ... with no gaps, in emission order, each bound exactly once and used only after its binding. | `DRG-E3001` | `ir` |
| Layout agreement | Every declared `layout` equals the deterministic computation of section 3.3, and every `load` and `store` alignment is a legal power of two no greater than the accessed type alignment. | `DRG-E4002` | `ir` |
| Effect set form | No empty effect set, no duplicate tag, and `pure` never appears with another tag. | `DRG-E3004` | `checker` |
| Version | `(version "0.1")` is present and recognized. An unrecognized version is refused rather than guessed. | `DRG-E3001` | `ir` |

Validation order is fixed so that diagnostics are deterministic: the validator walks the
module in declaration order, and within a function walks the body in instruction order.
Diagnostics are sorted by the rule in `docs/DIAGNOSTICS.md` section 1.2 before
serialization, so a consumer sees the same output on every run.

## 7. Worked Lowering Examples

Every example below is a specification artefact. No compiler stage exists yet, so the Core
IR shown was written by hand to demonstrate the form a conforming lowering must produce.
Arithmetic and comparison surface forms are deferred by `docs/SPEC.md` section 7, so the
opcodes named here (`i32.add`, `u32.lt`, `f64.mul`, and their siblings) are the machine
meaning a future arithmetic core will lower to; they are not Drogen surface syntax today.

### 7.1 Example 1: pure branching function

Source, `drogen-example/choice`, the canonical example of `docs/SPEC.md` section 6:

```
(module drogen-example/choice
  (version "0.1")
  (exports choose)
  (imports)
  (def-const Limit i32 42i32)
  (def-fn choose ((pick-big bool) (n i32)) -> i32 ! (pure)
    (let [(base i32 Limit) (small i32 1i32)]
      (if pick-big base small))))
```

Typed Core IR:

```
(ir-module drogen-example/choice
  (version "0.1")
  (imports)
  (globals
    (global Limit i32 (init i32 42i32)))
  (types)
  (fns
    (ir-fn choose
      (params (pick-big bool) (n i32))
      (ret i32)
      (effects pure)
      (locals (base i32) (small i32) (%t0 i32) (%t1 i32))
      (body
        (let %t0 (global-get Limit))
        (const %t1 i32 1i32)
        (if pick-big
          (then (return %t1))
          (else (return %t0))))))
  (exports (choose)))
```

Walkthrough:

- `base` and `small` are source bindings. Because neither branch computes on them, the
  lowering folds the `let` into two temporaries `%t0` and `%t1`, numbered in emission
  order with no gaps.
- The condition `pick-big` is already an atom, so `if` takes it directly.
- Both arms terminate, so the `if` itself is the terminator of the body.
- `N(choose)` is empty: `global-get`, `const`, and `if` report no effect. Therefore
  `D(choose)` is `{pure}` and the subset rule holds.
- The module declares no capability token, because `choose` declares neither `io` nor
  `ffi`.

### 7.2 Example 2: io effect propagation and its violation

Source, `drogen-example/probe`, a function that conditionally calls an imported reader:

```
(module drogen-example/probe
  (version "0.1")
  (exports poll)
  (imports (import drogen/read-port "drogen/ports.drg"))
  (def-fn poll ((enabled bool) (port i32)) -> i32 ! (io)
    (if enabled
      (read-port port)
      0i32)))
```

Typed Core IR:

```
(ir-module drogen-example/probe
  (version "0.1")
  (imports
    (import drogen/read-port
      (params (x i32))
      (ret i32)
      (effects io)
      (capability io)))
  (globals)
  (types)
  (fns
    (ir-fn poll
      (params (enabled bool) (port i32))
      (ret i32)
      (effects io)
      (locals (%t0 i32))
      (body
        (if enabled
          (then
            (let %t0 (call drogen/read-port port))
            (return %t0))
          (else
            (return 0i32))))))
  (exports (poll (capability io))))
```

Walkthrough:

- The import carries both the `io` effect and the `io` capability token, which is
  mandatory for any boundary that may read or write outside the module.
- `N(poll)` is `{io}`, contributed by `call drogen/read-port`. `D(poll)` is `{io}`, so the
  subset rule holds.
- The exported function carries `(capability io)` because its declared effect set contains
  `io`. Without the token the export would be invalid even though the subset rule passed.
- The `else` arm returns the literal `0i32` directly. Literals are atoms and need no
  temporary.
- The whole module holds exactly one privilege: the `io` token on its single import and
  its single export. A reader can enumerate the module authority by scanning the
  `imports` and `exports` members alone.

Counterexample: the same module with the declaration changed to `(effects pure)` on `poll`
is rejected. `N(poll)` is `{io}` and `D(poll)` is `{pure}`, so `{io}` is not a subset of
`{pure}`, and validation emits `DRG-E3004` at stage `checker` with `expected` `("io")`,
`found` `()` and `context.callee` set to `drogen/read-port`, exactly as recorded in
`docs/DIAGNOSTICS.md` section 5.3. Lowering MUST NOT repair the declaration silently.

### 7.3 Example 3: alloc effect with an explicit region

This example is Core IR only, because v0.1 surface syntax has no allocation form yet. It
shows the shape a future allocation lowering must produce.

```
(ir-module drogen-example/accumulate
  (version "0.1")
  (imports)
  (globals (global Zero i32 (init i32 0i32)))
  (types
    (ir-type cell
      (struct (value i32) (tag i32))
      (layout (size 8) (align 4) (fields (value 0) (tag 4)))))
  (fns
    (ir-fn bump
      (params (n i32))
      (ret i32)
      (effects alloc)
      (locals (scratch region) (%t0 i32) (%t1 i32))
      (body
        (region-push scratch (size 64))
        (let %t0 (alloc cell (align 4)))
        (field-set %t0 cell value n)
        (field-set %t0 cell tag 1i32)
        (let %t1 (field-get %t0 cell value))
        (region-pop scratch)
        (return %t1))))
  (exports (bump)))
```

Walkthrough:

- `region-push` and `region-pop` bracket the allocation, so the region is released before
  the function returns and no pointer escapes it.
- `N(bump)` is `{alloc}`, from `alloc`, `region-push`, and `region-pop`. `D(bump)` is
  `{alloc}`, so the subset rule holds and no capability token is needed, because `alloc`
  is not a boundary-crossing effect.
- `field-get` and `field-set` name the owning type and the field label. The byte offsets
  `0` and `4` come from the declared layout, which matches the deterministic computation of
  section 3.3.
- The two field stores fix the memory contents in deterministic order, so two runs of the
  same lowering produce byte-identical IR and byte-identical linear memory traffic.

## 8. Non-Goals in v0.1

Deferred to other issues:

- `#4`: the structured diagnostic catalog and its encodings (`docs/DIAGNOSTICS.md`).
- `#6`: hygienic macros and expansion rules (`docs/MACROS.md`).
- `#9`: the WebAssembly MVP backend that consumes this IR.
- `#10`: the native backend.

Not in v0.1:

- Garbage collection, reference counting, or any implicit allocation.
- Phi nodes, SSA form, or a general control flow graph.
- Exceptions, unwinding, and stack traces.
- Multiple return values and varargs.
- Concurrency, atomics, and shared memory.
- Any source-level allocation syntax.

## 9. Conformance

A conforming Drogen v0.1 tool:

1. MUST accept every Core IR module that satisfies this specification.
2. MUST reject every Core IR module that violates it, with a structured diagnostic carrying
   a stable code from `docs/DIAGNOSTICS.md` and a source span.
3. MUST serialize Core IR deterministically, so identical inputs produce byte-identical
   output.
4. MUST NOT insert an effect, a capability token, or a conversion that the declaration does
   not state.
5. MUST NOT describe the constructs of this document as implemented until a lowering pass
   and a validator exist and are covered by the test suite.
