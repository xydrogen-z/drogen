# Ownership and Move Checking (Implemented, #180)

> **Status: Implemented (#180).**
>
> The ownership constructors `(own T)`, `(borrow T)`, `(borrow-mut T)`, the borrow formation expressions `(borrow expr)` and `(borrow-mut expr)`, and the static ownership/move/provenance/XOR/escape/control-flow checker are implemented in `src/checker/ir-checker.lisp`, `src/lower/lower.lisp`, `src/generics.lisp`, and both backends (`src/backend/wasm/wasm-emitter.lisp` and `src/backend/native/c99-emitter.lisp`), with zero runtime overhead. Modules without ownership types or expressions stay byte-identical / `eq`. Violations emit the existing diagnostic codes `DRG-E3003` (move/borrow/escape/partial-move/defer-move conflicts) and `DRG-E3004` (missing disposal/defer effect).

## Status at a glance

| Section | Status | Implementation on `main` |
| --- | --- | --- |
| 1. Motivation | Implemented (#180) | Zero-overhead static ownership, no GC or refcounting |
| 2. Surface types | Implemented (#180) | `src/lower/lower.lisp`, `src/checker/ir-checker.lisp`, `src/generics.lisp` |
| 3. Move and borrow rules | Implemented (#180) | `src/checker/ir-checker.lisp` (`ir-own-*`) |
| 4. Interaction with `loop`, `match`, `try`, and `(defer expr)` | Implemented (#180) | `src/checker/ir-checker.lisp`, `src/lower/lower.lisp` |
| 5. Verification and conformance plan | Implemented (#180) | `tests/ownership-tests.lisp` |

The normative words "MUST" and "MUST NOT" state requirements of the implemented design. A program that violates them is rejected by the checker with `DRG-E3003` or `DRG-E3004`.

## 1. Motivation (Planned, #180)

Drogen today has no runtime garbage collector and no hidden destructors. Resources such as handles, buffers, and arena slots are therefore governed by explicit ownership and by deterministic disposal at a defined point. This document specifies a linear ownership and borrowing surface that makes those rules checkable without a runtime and without a reference count.

The design has four goals:

1. **Single owner.** Every resource value has one owner at every point in a program. Ownership moves explicitly, and a source binding is dead after a move.
2. **Deterministic disposal.** A resource is released at a lexical scope exit, by an explicit move, or by an explicit deferred cleanup. The order is fixed by the specification and does not depend on the machine, the allocator, or the heap.
3. **Static aliasing control.** A shared borrow and an exclusive borrow of the same owner are mutually exclusive while their live ranges overlap. The checker rejects the conflict at compile time.
4. **No hidden cleanup.** Disposal is not a finalizer, a reference count, or an implicit destructor hidden behind a copy. The disposal point and the required effects are part of the type and effect rules, and a deferred expression is the explicit way to attach extra cleanup.

The ownership surface is complementary to two other planned features:

- `(defer expr)` from issue #179 gives deterministic scope-exit cleanup. The ownership rules compose with it: deferred expressions run before the implicit drops of the same scope, in last-in-first-out order, and a deferred expression may consume an owner by moving it.
- `(ptr T)` and `(mut-ptr T)` from issue #169 are non-owning typed addresses. They are not a substitute for `(own T)`. An `(own T)` owns and disposes its payload; a pointer only names storage. The ownership checker does not track aliasing through a typed pointer, so a typed pointer is not a way to smuggle a second owner or to bypass a borrow conflict.

This document does not introduce a garbage collector, a reference count, a runtime borrow checker, or a general alias analysis through pointers. It also does not specify sharing an owned value across concurrent tasks; that is the subject of the concurrency specification.

## 2. Surface Types (Planned, #180)

### 2.1 Grammar

The three ownership constructors are added to the type grammar of [SPEC.md](SPEC.md) section 5:

```
type = ... | "(" "own" type ")" | "(" "borrow" type ")" | "(" "borrow-mut" type ")" ;
```

Borrow formation is an explicit expression form:

```
expr = ... | "(" "borrow" expr ")" | "(" "borrow-mut" expr ")" ;
```

The spellings above are the spellings of this specification. A conforming compiler MUST accept these forms and MUST NOT accept an undocumented synonym.

### 2.2 The three constructors

| Form | Owns? | Read or write | Copyable? | Lifetime |
| --- | --- | --- | --- | --- |
| `(own T)` | Yes, exactly one owner | Depends on the payload | No, linear | From creation until a move or the end of the owning scope |
| `(borrow T)` | No | Read-only through the borrow | Yes, as another shared borrow | No longer than the owner and the lexical use |
| `(borrow-mut T)` | No | Read or write through the borrow | No, exclusive | No longer than the owner and the lexical use |

`T` is the payload type. The constructor is part of the type, so `(own i32)` and `i32` are different types. There is no implicit coercion among `own`, `borrow`, `borrow-mut`, and a plain value. A function signature MUST spell the ownership constructor on every parameter and every return type that participates in ownership. There is no lifetime elision and no implicit "infer the borrow" rule: the author writes `(borrow T)` or `(borrow-mut T)` in the signature.

### 2.3 Payload and copyability

- `(own T)` may wrap any type, including a scalar, a struct, an array, an enum, an `opt`, a `res`, or a tuple. An owned value is linear when its type contains an owned payload, either directly or through a struct, array, enum, tuple, `opt`, or `res` field. A scalar alone inside `(own i32)` is still linear: `(own i32)` cannot be copied, even though `i32` alone can.
- A borrow is non-owning. A type whose only ownership is a borrow is not an owner. A value of a borrow type may be copied when the borrow is shared, because the copy is another shared borrow of the same owner. An exclusive borrow is not copyable.
- A borrow may wrap an owned type; that is a borrow of an owned value. An owned value may wrap a borrow; that owned value owns the non-borrow payloads and carries the borrow as a non-owning view. The escape rule of section 3.3 still applies to the carried borrow.
- A type that contains an owned payload is linear even if it also contains borrows. Moving the outer value moves the owned payloads and carries the borrows according to their own rules. A borrow inside an owned aggregate does not give the aggregate ownership of the owner the borrow points to.
- This specification does not add partial moves. An owned aggregate is moved as a whole or disposed as a whole. Extracting a subvalue requires borrowing the aggregate or moving the whole aggregate and rebuilding the desired value.

### 2.4 Function signatures

An ownership-aware signature spells every ownership boundary explicitly:

```
(def-fn acquire ((p i32)) -> (own handle) ! (alloc)
  ...)

(def-fn use-handle ((h (borrow handle))) -> i32 ! (pure)
  ...)

(def-fn mutate-handle ((h (borrow-mut handle))) -> unit ! (alloc)
  ...)
```

The return type of `acquire` is an owned value, so the caller receives a new owner. The parameter of `use-handle` is a shared borrow, so the callee may read but not mutate and may not retain the borrow. The parameter of `mutate-handle` is an exclusive borrow, so the callee may read and write for the duration of the call and the caller's owner is frozen during the call.

A generic declaration and its instantiations preserve these rules. Monomorphization does not erase an ownership constructor, and a specialization cannot turn a borrow into an owner or an owner into a borrow.

## 3. Move and Borrow Rules (Planned, #180)

### 3.1 Single-owner linear semantics

An `(own T)` value is linear. At every program point it has at most one live owner binding. The owner is created by an initialization, a return, a function argument, a loop binding, a `match` payload binding, or a global initialization. Ownership transfers only by an explicit move. There is no implicit copy of an owned value.

A move is one of the following:

- Binding an owned value to a new `let` or loop binding.
- Passing an owned value as an argument to a call.
- Returning an owned value from a function.
- Moving an owned value into another owned value or into an aggregate field.
- Moving an owned value into a module global with `global-set`.
- Consuming an owned value by a deferred expression that moves it, or by the normative scope-exit disposal.

After a move, the source binding is dead. Any use of the source binding, any second move, and any attempt to dispose it again is rejected. The proposed diagnostic is `DRG-E3003`; the message names the moved binding and the use site. This is a planned use of the existing code, not a new code.

The model is linear for live resources and affine for unused resources. An owned value has one owner and is consumed once. A value that is never read may be disposed at scope exit without a use, which is the affine relaxation. The specification does not require a read before disposal.

An owned value that is not moved before its scope exits is disposed at that scope exit. The disposal is normative and deterministic. Section 4.4 fixes the order relative to deferred expressions and nested scopes. The disposal is not a hidden runtime finalizer and it is not a garbage collection. If the disposal requires an effect, the enclosing function MUST declare that effect; otherwise the program is rejected with `DRG-E3004`.

A type is copyable only when it contains no owned payload. A scalar, a plain struct of scalars, an array of scalars, and an enum of scalars are copyable. A struct, array, enum, tuple, `opt`, or `res` that contains an owned payload is linear. A borrow type is non-owning: a shared borrow may be duplicated, an exclusive borrow may not.

### 3.2 Borrow formation and the XOR rule

A borrow is created by `(borrow expr)` or `(borrow-mut expr)`. The operand MUST denote a live place or an owned value. The result has type `(borrow T)` or `(borrow-mut T)`, where `T` is the type of the operand. A borrow is non-owning and does not extend the life of its owner.

The XOR rule:

- Any number of shared `(borrow T)` values may be live at the same time.
- At most one `(borrow-mut T)` value may be live at a time.
- A `(borrow-mut T)` and a `(borrow T)` of the same owner MAY NOT be live at the same time.
- The rule applies whenever the live ranges overlap, including nested lexical scopes. A borrow in an enclosing scope and a borrow in an inner scope overlap while the inner scope is alive.
- A move, a drop, or a replacement of the owner while any borrow of it is live is rejected. The borrow MUST end before the owner moves or is disposed.

The checker tracks the provenance of each owned value and the provenance of each live borrow. Two values have the same provenance when they denote the same owner storage. A conflict is a program point where a mutable or shared access and an incompatible access have the same provenance and overlapping live ranges. The proposed diagnostic is `DRG-E3003` with a message that names both provenances and the overlapping scopes.

A borrow may be passed to a call. The call is part of the borrow's live range. The callee MAY use the borrow but MUST NOT store it in a location that outlives the call, return it, or place it in a global or in an owned value that outlives the owner. A borrow parameter ends when the call returns unless the callee has retained it, which is rejected.

Borrowing a borrow produces a reborrow. A shared borrow can be reborrowed as shared. An exclusive borrow can be reborrowed as exclusive for a shorter scope, and the original is suspended. An exclusive borrow cannot be reborrowed as shared while the original exclusive borrow is live. Reborrowing does not change provenance and does not create a second owner.

### 3.3 Escape rule

A borrow MUST NOT outlive its owner. The owner must be live in a scope that encloses the borrow's live range. A borrow MAY be used inside the owner's scope and inside nested scopes that the owner encloses. A borrow MUST NOT be:

- returned from a function;
- stored in a module global;
- stored in an owned value that outlives the owner of the borrowed value;
- captured by a closure that outlives the owner of the borrowed value;
- stored in a heap or arena allocation that outlives the owner;
- returned indirectly through a `res`, `opt`, struct, array, enum, tuple, or closure result.

The escape rule applies to the borrow's provenance, not to the syntactic name. A copy of a shared borrow has the same provenance and the same restriction. An owned value may escape freely because it owns its resource. A function may return an owned value, and the caller receives a new owner; the returned value is not a borrow and does not carry a borrow of another value.

A function whose signature returns a borrow type is rejected, even when the borrow is returned unchanged. A function may accept a borrow and use it for the duration of the call. A function may accept an owned value and return it, which transfers ownership back to the caller.

### 3.4 Check summary and diagnostics

The checker performs the following checks. All are static and happen before code generation.

| Check | Rule | Proposed result |
| --- | --- | --- |
| Use after move | A use of a binding after its owner was moved or consumed | `DRG-E3003` |
| Double move | A second move of an already moved binding | `DRG-E3003` |
| Use after disposal | A use after the normative scope-exit disposal or a deferred move | `DRG-E3003` |
| Shared and mutable conflict | A shared and an exclusive borrow with overlapping live ranges and the same provenance | `DRG-E3003` |
| Exclusive and exclusive conflict | Two exclusive borrows with overlapping live ranges and the same provenance | `DRG-E3003` |
| Move while borrowed | A move, drop, or replacement of an owner while a borrow of it is live | `DRG-E3003` |
| Borrow escape | A borrow returned, stored in a global, captured by a long-lived closure, or placed in a value that outlives its owner | `DRG-E3003` |
| Borrow in a return type | A function returns `(borrow ...)` or `(borrow-mut ...)` | `DRG-E3003` |
| Effect coverage | A disposal or deferred call requires an effect the enclosing function does not declare | `DRG-E3004` |
| Unsupported form on `main` | Any ownership form before #180 lands | `DRG-E4001` |

The checker MUST report the first conflict in a deterministic order: scope nesting, then source position, then declaration order. The exact message text is not normative; the code, the moved or borrowed binding, and the conflicting use are normative. If the project later adds dedicated codes, they MUST be documented here and in [DIAGNOSTICS.md](DIAGNOSTICS.md) before use.

### 3.5 Planned examples

The following snippets are proposed conformance inputs. They are not accepted by the compiler on `main`; every form is unknown there and must be rejected with `DRG-E4001` until #180 lands. The comments state the intended check.

```
;; Planned positive: move and then use the new owner.
(let [(h (own handle) (acquire-handle))]
  (let [(h2 (own handle) h)]
    (use h2)))

;; Planned negative: use after move.
(let [(h (own handle) (acquire-handle))]
  (let [(h2 (own handle) h)]
    (use h)))

;; Planned positive: shared and exclusive borrows in separate scopes.
(let [(h (own handle) (acquire-handle))]
  (let [(r (borrow h))]
    (use r))
  (let [(w (borrow-mut h))]
    (write-mut w))
  (use h))

;; Planned negative: shared and exclusive borrow overlap.
(let [(h (own handle) (acquire-handle))]
  (let [(r (borrow h))]
    (let [(w (borrow-mut h))]
      (write-mut w))))

;; Planned negative: return a borrow.
(def-fn peek ((h (own handle))) -> (borrow handle) ! (pure)
  (borrow h))
```

`handle`, `acquire-handle`, `use`, `write-mut`, and `peek` are placeholders for concrete declarations. The snippets are type-level illustrations, not runnable programs on `main`.

## 4. Interaction with `loop`/`recur`, `match`, `try`, and `(defer expr)` (Planned, #180)

### 4.1 `loop` and `recur`

A loop binding of an owned type is linear. Each iteration has its own live range. The rules are:

- The initializer of an owned loop binding moves the value into the binding. The source, if any, is dead after the initialization.
- A `recur` must provide exactly one value for every loop binding, in order. An argument of an owned type is moved into the corresponding new binding. The old binding is not copied.
- After the `recur` arguments are evaluated, the old values that are not consumed by those arguments are disposed at the end of the current iteration, in reverse declaration order, before the branch to the loop header. This order is deterministic.
- The body may move an owned loop binding into a return, a call, or a `recur` argument. After that move the binding is dead for the rest of the body. If the body does not consume it and the loop continues, the old value is disposed before the next iteration. If the loop exits, the value is disposed at the exit edge after the deferred expressions.
- A `recur` is legal only in tail position, as in [SPEC.md](SPEC.md) section 4.4. The ownership rules do not change that restriction. A `recur` that moves a value and a `recur` that does not are both legal when the types match.
- A borrow loop binding is non-owning. It must be ended or replaced before the loop iteration ends if it is used after the owner's scope ends; the checker applies the same live-range rules. A `recur` may rebind a borrow to a new borrow of the same or a different owner, subject to the XOR rule and the escape rule.

Example (planned schematic):

```
(loop [(h (own handle) (acquire-handle))
       (i i32 0i32)]
  (if (i32.lt i 3i32)
      (recur (advance h) (i32.add i 1i32))
      #unit))
```

Here `advance` must consume `h` and return a new `(own handle)`. The old handle is moved into `advance`, so it is not disposed again. If a path exits the loop without consuming `h`, the normative scope-exit disposal runs.

### 4.2 `match`

Matching an owned scrutinee consumes it. The scrutinee is dead after the `match`, even if no arm moves it; the runtime selects one arm and the other payloads are disposed as part of the match. The rules are:

- Matching an owned enum, `res`, `opt`, tuple, struct, or array moves the selected payload into the arm bindings. A binding of an owned type is linear and is moved or disposed in the arm.
- Matching a borrow reads through the borrow. It cannot move an owned payload out of the borrow, and it cannot mutate through a shared borrow. An exclusive borrow can be read and written for the duration of the match, but the match does not extend the borrow beyond its live range.
- An arm that binds an owned value and does not use it disposes it at the end of the arm. The disposal is normative and deterministic.
- The arms are mutually exclusive, so a scrutinee is not consumed twice. The exhaustiveness and type rules of [SPEC.md](SPEC.md) section 4.4 are unchanged.
- Matching an owned scrutinee while a borrow of it is live is rejected. The borrow must end before the match moves the scrutinee. Matching a borrow while the owner is alive is allowed; the match does not move the owner.

Example (planned schematic):

```
(match (get-handle h)
  [(res/ok (own handle) h2) (use h2)]
  [(res/err (borrow handle) e) (report e)])
```

The first arm moves the successful handle into `h2`. The second arm binds the error through a shared borrow and only reads it. If the scrutinee is owned and the second arm's error payload is an owned type, the arm moves it into `e` instead. Matching an owned aggregate moves the whole aggregate; this specification does not add partial moves.

### 4.3 `try`

`try` operates on a `(res T E)` value. The ownership rules apply to `T` and `E` exactly as they apply to any value:

- The success payload `T` is moved into the `x` binding when the result is `res/ok`. The error payload `E` is moved into the `er` binding when the result is `res/err`.
- If the `try` body propagates an error, the error payload is moved to the enclosing function's error return. The enclosing function MUST have the identical error type, as in [SPEC.md](SPEC.md) section 4.4. The move is part of the propagation edge.
- Owned locals that are live when the error propagates are disposed at the propagation edge, after the deferred expressions of the scopes being exited. The error value itself is not disposed; it is moved out.
- A `try` body may move `x` or `er` at most once, like any other owned binding. If the body does not use a bound payload, it is disposed at the end of the corresponding path.
- An error payload of borrow type cannot be propagated out of the function. That would let a borrow outlive its owner, so the program is rejected with `DRG-E3003`. An owned error payload may be propagated; the caller receives ownership of it.
- The effect rules of [SPEC.md](SPEC.md) section 4.10 and of this document apply: a deferred expression or disposal that requires an effect must be covered by the enclosing function's declared effects, otherwise the program is rejected with `DRG-E3004`.

The `er` binding is available to the body, but the automatic propagation edge moves the real error value. A program MUST NOT rely on `er` as the value that is propagated on the failure path. The checker models the propagation edge separately from the success body.

This separation is deliberate: the body runs on the success path, while the failure path returns the `res` value out of the enclosing function. The two paths must be checked for ownership separately, and a move on one path does not consume a value on the other.

### 4.4 `(defer expr)`

The `(defer expr)` form from issue #179 registers cleanup for the innermost lexical scope that contains it. The ownership rules add the following constraints:

- The operand of `(defer expr)` is evaluated at scope exit, not at registration. The checker therefore treats the operand as a use at the exit edge, in last-in-first-out order with the other deferred expressions of the same scope.
- A deferred expression may read or borrow an owner that is live in the same scope or in an enclosing scope. A borrow of an enclosing owner ends at the deferred expression's scope exit and does not extend the owner's life.
- A deferred expression may move an owner that is owned by the same lexical scope or by an inner lexical scope. The move is performed when the deferred expression runs. The owner is consumed at that exit edge, and the normative scope-exit disposal does not run for it.
- A deferred expression MUST NOT move an owner owned by an enclosing scope. The deferred expression runs before the enclosing scope exits, and the enclosing scope may still use the owner afterward. To move an enclosing owner, the program must perform an explicit move before the scope exit.
- If a deferred expression moves an owner, a later-registered deferred expression that runs earlier and uses the same owner is invalid, because the owner is already consumed. The checker models the LIFO order and the moves at the exit edge.
- After all deferred expressions of a scope and its nested scopes have run, the remaining owned values of that scope are disposed in reverse declaration order. A disposed value is not disposed twice.
- The disposal or deferred move of an owner may require an effect. The enclosing function MUST declare that effect; otherwise the program is rejected with `DRG-E3004`. A deferred expression that requires an effect not covered by the enclosing function is rejected with `DRG-E3004`, as in [SPEC.md](SPEC.md) section 4.10.

The relative order is:

1. Inner scopes exit before their enclosing scopes.
2. Inside one scope, deferred expressions run in reverse registration order.
3. After the deferred expressions of a scope run, the remaining owned values of that scope are disposed in reverse declaration order.

Example (planned schematic):

```
(let [(a (own resource) (acquire-a))
      (b (own resource) (acquire-b))]
  (defer (close-b b))
  (defer (close-a a))
  (use a)
  (use b))
```

The deferred expressions are registered as `close-b` then `close-a`, so they run as `close-a` then `close-b`. Both calls move their argument, so no implicit disposal remains. If `c` were an additional owned binding that was not moved by a deferred expression, it would be disposed after the two deferred calls, in reverse declaration order.

The example is a plan for the implementation. On `main`, the `defer` form itself is rejected with `DRG-E4001` until #179 lands, and the ownership forms are rejected with `DRG-E4001` until #180 lands.

## 5. Verification and Conformance Plan (Planned, #180)

### 5.1 Harness and fixtures

The conformance plan uses the existing fixture layout: a `.drg` source file and a `.expected` file containing the required diagnostic code. Positive fixtures are accepted by the checker and, where the feature has a backend, compiled and executed by the existing conformance harness. Negative fixtures must fail with the proposed code and a stable diagnostic.

The suite has three layers:

1. **Checker layer.** The checker accepts or rejects each fixture. A positive fixture must produce no diagnostic. A negative fixture must produce exactly one proposed ownership code, and the diagnostic must name the moved or borrowed binding and the conflicting use.
2. **Lowering and backend layer.** Once the forms lower, the same positive fixtures must produce deterministic Core IR and must compile and run on the Wasm and C99 backends. Negative fixtures must be rejected before code generation. A backend that accepts a program the checker rejects is a failure.
3. **Effect and disposal layer.** The suite checks that disposal and deferred moves are included in the required effect set, that the declared effects cover them, and that the disposal order is observable through a logging fixture.

The planned fixtures live under `tests/conformance/fixtures/`. They are marked planned until #180 lands. On `main`, a fixture that uses an ownership form is expected to fail with `DRG-E4001`, not with an ownership code, because the type is unknown. The conformance runner must distinguish the planned unsupported case from the implemented negative case.

### 5.2 Positive cases

| ID | Scenario | Expected |
| --- | --- | --- |
| P01 | Acquire an owner, move it into a new binding, use the new binding | Accepted; the source is dead |
| P02 | Pass an owner to a callee, return an owner from the callee, use it in the caller | Accepted; ownership transfers |
| P03 | Create two shared borrows of one owner, read through both, end the borrows, use the owner | Accepted; shared XOR is satisfied |
| P04 | Create one exclusive borrow, read and write through it, end the borrow, use the owner | Accepted |
| P05 | Loop with an owned binding, supply a new owned value through `recur`, consume the old value in the callee | Accepted; old value is moved, not disposed twice |
| P06 | Match an owned `res`, move the success payload in one arm, move or dispose the error payload in the other | Accepted; the scrutinee is consumed once |
| P07 | `try` with an owned success payload and an owned error payload, return the success payload, propagate the error in a separate function | Accepted; the propagation moves the error |
| P08 | Two deferred moves in one scope, check the LIFO order with a logging fixture | Accepted; the last registered runs first |
| P09 | A deferred borrow of an enclosing owner, then an explicit move of the owner after the inner scope exits | Accepted; the borrow ends before the move |
| P10 | Generic function instantiated with an owned type and with a borrow type | Accepted; monomorphization preserves the constructors |
| P11 | Move an owner into a module global with `global-set`, replace it, check that the old value is disposed once | Accepted; replacement moves the new value and disposes the old |
| P12 | An owned aggregate with an owned field, move the aggregate, use the new aggregate | Accepted; the aggregate is moved as a whole |

### 5.3 Negative cases

| ID | Scenario | Expected |
| --- | --- | --- |
| N01 | Use a binding after moving it | `DRG-E3003` use-after-move |
| N02 | Move a binding twice | `DRG-E3003` double move |
| N03 | Use a binding after its scope-exit disposal | `DRG-E3003` use after disposal |
| N04 | Hold a shared borrow and an exclusive borrow of the same owner in overlapping scopes | `DRG-E3003` shared and mutable conflict |
| N05 | Hold two exclusive borrows of the same owner in overlapping scopes | `DRG-E3003` exclusive conflict |
| N06 | Move an owner while a shared or exclusive borrow of it is live | `DRG-E3003` move while borrowed |
| N07 | Return a borrow from a function | `DRG-E3003` borrow escape |
| N08 | Store a borrow in a module global | `DRG-E3003` borrow escape |
| N09 | Capture a borrow in a closure that outlives the owner | `DRG-E3003` borrow escape |
| N10 | Move an owner owned by an enclosing scope from a deferred expression in an inner scope | `DRG-E3003` deferred move across scopes |
| N11 | Use an owner after a deferred expression moved it, in a later-registered deferred expression that runs earlier | `DRG-E3003` use after deferred move |
| N12 | Propagate an error payload of borrow type out of the function | `DRG-E3003` borrow escape |
| N13 | Match an owned scrutinee while a borrow of it is live | `DRG-E3003` move while borrowed |
| N14 | Use a binding after a deferred expression moved it in the same scope | `DRG-E3003` use after deferred move |
| N15 | Declare a disposal or deferred effect that the enclosing function does not declare | `DRG-E3004` effect coverage |
| N16 | Use an ownership form on `main` before #180 lands | `DRG-E4001` unsupported form |

### 5.4 Disposal order fixture

The disposal order is normative, so the suite includes a logging fixture. The fixture acquires two owned resources, registers two deferred moves in a known order, and logs the order of the close calls. The expected log is the reverse registration order. A third owned resource that is not moved by a deferred expression is disposed after the deferred calls. The fixture asserts the exact log, not a set of possible orders. The same fixture runs on the Wasm and C99 backends, and the logs must be byte identical.

The fixture must also cover a nested scope: an inner deferred expression runs before the enclosing deferred expressions, and the inner owned disposal runs before the enclosing disposal. The expected log is derived from the scope exit order in section 4.4.

### 5.5 Gate and maintenance

The merge gate for #180 is:

- Every positive fixture is accepted and, where applicable, executes on both backends with the same observable result.
- Every negative fixture is rejected with the proposed code and names the conflicting binding or use.
- The disposal order fixture passes on both backends and is byte identical.
- The effect coverage cases pass with `DRG-E3004` when an effect is missing.
- The checker and both backends agree on every fixture. A backend-only acceptance is a failure.
- The diagnostic matrix in [DIAGNOSTICS.md](DIAGNOSTICS.md) is updated before the codes are used.
- The planned fixtures are removed or converted to implemented fixtures when #180 lands. A planned fixture must not remain silent on `main` as if it were supported.

The ownership design is normative only after #180 lands. Until then this document is a plan, and a reviewer MUST treat a disagreement between this document and the current compiler as an expected `DRG-E4001`, not as a compiler bug.