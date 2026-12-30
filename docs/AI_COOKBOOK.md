# Drogen AI Agent Cookbook

Compact reference for AI agents that write or repair Drogen source. **Scope:** only what this
tree implements today: the surface language, the Core IR, and the CLI. Anything outside that
subset is refused with `DRG-E4001`. Determinism and explicit types and effects are invariants:
never rely on inference.

Implemented and accepted: `struct`, `array`, `enum` with an exhaustive `match`, `(opt T)` and
`(res T E)` with the `opt/none`, `opt/some`, `res/ok`, `res/err` constructors and an explicit
`(try e (x T) (er E) body)` propagation, `str` and byte `slice` views, `def-const` and
`def-global`, `def-extern` FFI declarations, `def-test` blocks, `pre`/`post`/`invariant`
contracts, parametric generics, multi-module `imports`, first-class function references
with `call-indirect`, and the explicit closures of issue #88.

Still specified but **not** implemented, and refused with `DRG-E4001` or `DRG-E3003`: `do`,
views other than `str`/`slice`, `(tuple ...)`, `i8`, recursive types, the
`region`/`region-push`/`region-pop` arenas, and the concurrency constructs of
[CONCURRENCY.md](CONCURRENCY.md).

## 1. Grammar and Surface Cheat-Sheet

```lisp
(module <name> (version "0.1") (exports f1 f2) (imports)
  (def-fn <name> ((<p> <T>) ...) -> <T> ! (<effects>) <expr>))
```

- Exports may be empty: `(exports)`. `(imports)` is required; write `(imports)` for a single-module
  program, or `(imports (alias "relative/path.drg") ...)` to import another file.
- Effects: `! (pure)`, `! (io)`, `! (alloc)`, `! (panic)`, `! (ffi)`, `! (fs)`, `! (env)`; a set
  is `! (io panic)`.
- Types: `i32 i64 u32 u64 f32 f64 bool unit`, `(opt T)`, `(res T E)`, `(array T N)`, `(slice T)`,
  `(str)`, a declared `def-struct` or `def-enum` name, and the generic type parameters of the
  enclosing declaration.
- Literals always carry a type: `42i32`, `0i64`, `1.5f64`, `#t`, `#f`, `#unit`; a bare `42`
  is `DRG-E1005`.
- `(let [(x i32 expr) (y bool expr)] body)`; every binding names its type.
- `(if cond then else)`; both arms share one type.
- `(loop [(acc i32 init) (i i32 init)] body)` with `(recur e1 e2)`, only inside a `loop`
  body, arity equal to the header, all variables re-bound at once.
- Operators are prefix, dotted, canonical: `i32.add`, `i32.mul`, `i32.lt`, `f64.mul`,
  `bool.and`, `bool.not`, `i32.shr-s`, `i32.rem-s`.
- Any `div*` or `rem*` and every float to integer truncation need `! (panic)`.
- Casts are `(source).to-(dest)`: `i32.to-i64-s`, `i64.to-i32-wrap`, `i32.to-f64-s`,
  `f64.to-i32-trunc-s`.
- `(mem-load-i32 addr)` -> `i32` and `(mem-store-i32 addr value)` -> `unit` need `! (alloc)`.
- `(mem-pages)` -> `i32` is the page count of linear memory and `(mem-grow delta)` -> `i32`
  grows it by `delta` pages and returns the previous count, or `-1i32` past the ceiling;
  both need `! (alloc)`. `(alloc-bytes n)` grows the memory by itself, so a caller never
  has to grow it before an allocation.
- Calls are `(f arg ...)` for a `def-fn` of the same module, `(alias/f arg ...)` for an imported
  module, or `(call-indirect (fn (...) -> ...) index arg ...)` for a first-class function
  reference taken with `(fn-ref f)`.
- A function is a value of type `(fn [T...] -> R ! (eff...))`: a bare `def-fn` name used
  as an expression becomes a function reference, and a binding of function type is called
  with `(f arg ...)`.
- A closure declares every binding it captures:
  `(closure (captures (k i32)) ((x i32)) -> i32 ! (pure) body)`. Creating one needs
  `! (alloc)`, every capture must be a binding of the enclosing function, and the body
  may not read any other binding of it. Call it with `(closure-call c arg ...)`, or with
  `(c arg ...)` when `c` is a binding of closure type.
- `(def-const name T literal)` declares an immutable module constant and `(def-global name T
  literal)` a mutable module global. A module constant is read with a bare symbol and needs
  no effect. Writing a mutable global is `(global-set name value)`, which has type `unit`
  and needs `! (alloc)`. Writing a `def-const` is rejected.

## 2. Core IR vs Surface Quick Rules

- `(module ...)` is the surface and is auto-lowered by `lower-module` to `(ir-module ...)`.
- `(ir-module ...)` is Core IR and the CLI keeps it on the Core IR path unchanged.
- Core IR effect sets are bare: `(effects pure)` / `(effects panic)`, never `! (...)`.
- Core IR declares `(params ...)`, `(ret T)`, `(locals ...)`, `(globals)`, `(types)`, `(fns ...)`
  explicitly, and every body ends with `(return <atom>)`.
- The io primitives `print-str`, `print-i64`, `print-f64`, and `proc-exit` are spellable in
  surface and Core IR; `print-i32` exists only in Core IR, and the surface lowerer rejects
  it with `DRG-E4001`.

## 3. CLI Cheat-Sheet

| Command | Effect |
| --- | --- |
| `drogen version` | Print the compiler version. |
| `drogen format <file>` | Print the canonically re-printed source. |
| `drogen check <file> [--diag-format json\|sexp]` | Read, expand, lower, check. |
| `drogen fix <file> [--apply] [--format json\|sexp\|text]` | Propose the safe repairs (bare literals, missing effect tags, formatting drift) and write them with `--apply`. |
| `drogen expand <file> [--trace] [--trace-format json\|sexp]` | Print the expanded surface, with the expansion trace when `--trace` is given. |
| `drogen build <file> --target wasm\|c\|wat -o <out> [--max-mem <pages>] [--max-fuel <ticks>] [--diag-format json\|sexp] [--contracts check\|strip] [--emit-sourcemap <path>] [--no-cache] [--cache-dir <dir>]` | Emit a backend artifact. `--max-fuel` meters the program so it traps instead of hanging; `--contracts strip` drops contract clauses; `--emit-sourcemap` writes a deterministic map and bypasses the cache. |
| `drogen run <file> [--target wasm\|c] [--fn <name>] [--args <v1,v2,...>] [--max-mem <pages>] [--max-fuel <ticks>] [--contracts check\|strip]` | Compile, call one export, print the value. |
| `drogen test <file> [--target wasm\|c] [--format json\|sexp\|text] [--max-mem <pages>] [--contracts check\|strip]` | Run every `(def-test name expr)` block and report one line per block. |
| `drogen query <file> [--format json\|sexp]` | Print the deterministic AST digest and metadata of a module. |
| `drogen pkg verify [<dir>] [--format json\|sexp]` | Check a package root against its manifest and lockfile. |
| `drogen mcp` | Serve the Model Context Protocol tool server on stdin and stdout. |

Exit codes: `0` success, `1` diagnostics, `2` invalid usage. The JSON envelope is
`{"schema_version","status","diagnostics"}` with `status` `"ok"` or `"error"`.

## 4. Diagnostic Repair Table

| Code | Cause | Exact fix |
| --- | --- | --- |
| `DRG-E1001` | Source is not valid UTF-8. | Re-save as UTF-8. |
| `DRG-E1002` | Input ended inside a form or literal. | Close every `(` / `[` and string. |
| `DRG-E1003` | Delimiter does not match its opener. | Pair `(` with `)` and `[` with `]`. |
| `DRG-E1004` | Disallowed reader macro or character. | Plain S-expressions only; no `'` or `#|`. |
| `DRG-E1005` | Integer literal has no width suffix. | Append it: `42i32`, `0i64`. |
| `DRG-E1006` | Unknown string escape sequence. | Use a documented escape. |
| `DRG-E2001` | Macro call with no `def-macro` in scope. | Define the macro or drop the call. |
| `DRG-E2002` | Macro expansion depth or step limit hit. | Simplify or split the macro. |
| `DRG-E2003` | Macro template captured a caller name. | Drop `(unhygienic ...)`; use `(gensym)`. |
| `DRG-E3001` | Symbol not bound in this scope. | Use a param, `let` name, fn, or builtin. |
| `DRG-E3002` | Wrong number of arguments. | Pass the declared arity. |
| `DRG-E3003` | Type mismatch or malformed form. | Match the required type; add a cast. |
| `DRG-E3004` | A used effect is not declared. | Add `! (panic)`, `! (alloc)`, or `! (io)`. |
| `DRG-E3006` | Bad label, or `recur` outside a loop. | Move `recur` into a `loop` body. |
| `DRG-E4001` | Node outside the implemented subset. | Use only the implemented surface of section 5; drop `do`, `tuple`, `region` forms, and concurrency forms. |

`DRG-E0000` is the unspecified default. `DRG-E4002` and `DRG-E4003` are reserved and never
emitted today.

`DRG-E3005` is the non-exhaustive `match` of `docs/CORE_IR.md` section 4.5.3: it names the
missing `enum`, `opt`, or `res` variant in the message and in the repair hint.

## 5. Minimal Valid Patterns

`i32` arithmetic, `if`, and `let`:

```lisp
(module arith (version "0.1") (exports square clamp-positive sum-of-squares) (imports)
  (def-fn square ((x i32)) -> i32 ! (pure) (i32.mul x x))
  (def-fn clamp-positive ((x i32)) -> i32 ! (pure) (if (i32.lt x 0i32) 0i32 x))
  (def-fn sum-of-squares ((a i32) (b i32)) -> i32 ! (pure)
    (let [(sa i32 (square a)) (sb i32 (square b))] (i32.add sa sb))))
```

`loop` with `recur`, bitwise ops, and a trapping `rem-s`:

```lisp
(module iter (version "0.1") (exports sum-to bit-mix rem-signed bool-combo) (imports)
  (def-fn sum-to ((n i32)) -> i32 ! (pure)
    (loop [(acc i32 0i32) (i i32 n)]
      (if (i32.lt 0i32 i) (recur (i32.add acc i) (i32.sub i 1i32)) acc)))
  (def-fn bit-mix ((a i32) (b i32)) -> i32 ! (pure)
    (i32.xor (i32.or (i32.and a 255i32) (i32.shl b 4i32)) 90i32))
  (def-fn rem-signed ((a i32) (b i32)) -> i32 ! (panic) (i32.rem-s a b))
  (def-fn bool-combo ((a bool) (b bool)) -> bool ! (pure)
    (bool.and (bool.or a b) (bool.not (bool.and a b)))))
```

Casts (`pure` when widening, `panic` when truncating) and `f64` math:

```lisp
(module nums (version "0.1") (exports widen-s int-to-f64 trunc-f64-i32 fma-f64) (imports)
  (def-fn widen-s ((x i32)) -> i64 ! (pure) (i32.to-i64-s x))
  (def-fn int-to-f64 ((x i32)) -> f64 ! (pure) (i32.to-f64-s x))
  (def-fn trunc-f64-i32 ((x f64)) -> i32 ! (panic) (f64.to-i32-trunc-s x))
  (def-fn fma-f64 ((a f64) (b f64) (c f64)) -> f64 ! (pure) (f64.add (f64.mul a b) c)))
```

Linear memory needs `! (alloc)`. A surface `let` binding of a `unit` value compiles in both
backends, because a `unit` binding declares no variable and only the side effects of its
initializer are emitted:

Module constants need no effect to read, and a mutable global needs `! (alloc)` to write:

```lisp
(module globals (version "0.1") (exports limit-value counter-add) (imports)
  (def-const limit-const i32 42i32)
  (def-global counter i32 0i32)
  (def-fn limit-value ((base i32)) -> i32 ! (pure) (i32.add base limit-const))
  (def-fn counter-add ((n i32)) -> i32 ! (alloc)
    (let [(old i32 counter)
          (ignored unit (global-set counter (i32.add old n)))]
      counter)))
```

```lisp
(ir-module example/memory (version "0.1") (imports) (globals) (types)
  (fns (ir-fn roundtrip-i32 (params (addr i32) (v i32)) (ret i32) (effects alloc)
         (locals (tmp i32))
         (body (mem-store-i32 addr v) (let tmp i32 (mem-load-i32 addr)) (return tmp))))
  (exports))
```

Every io primitive needs `! (io)`. The surface spells `print-str`, `print-i64`,
`print-f64`, and `proc-exit` directly; `print-i32` is spellable in Core IR only:

```lisp
(ir-module example/io-print (version "0.1") (imports) (globals) (types)
  (fns (ir-fn shout (params (n i32)) (ret unit) (effects io) (locals)
         (body (print-i32 n) (return #unit))))
  (exports (shout (capability io))))
```

The five `fs` and `env` host shims of [CAPABILITIES.md](CAPABILITIES.md) are spellable in
surface and Core IR. Every one returns the i32 byte count it transferred, or `-1i32` when
the host operation failed or the resource does not exist, and a buffer argument is one
`(offset, capacity)` pair of i32 word offsets into the linear memory the caller allocated:

```lisp
(fs-read-file path-ptr path-len out-ptr out-cap)     ;; -> i32 ! (fs alloc)
(fs-write-file path-ptr path-len data-ptr data-len)  ;; -> i32 ! (fs alloc)
(env-argc)                                          ;; -> i32 ! (env)
(env-get-arg index out-ptr out-cap)                 ;; -> i32 ! (env alloc)
(env-get-var name-ptr name-len out-ptr out-cap)     ;; -> i32 ! (env alloc)
```

A caller that does not declare `fs` or `env` is rejected with `DRG-E3004`, and an export of
such a function carries `(capability fs)` or `(capability env)`. See
`examples/fs_env_demo.drg`.

Aggregate types, `match`, and `str` views:

```lisp
(module agg (version "0.1") (exports point-bytes) (imports)
  (def-struct point (x i32) (y i32))
  (def-enum shape (dot) (line i32))
  (def-fn point-bytes () -> i32 ! (pure) (struct-size point)))
```

- `(struct-size T)` is `pure`. `(field-get ptr T field)` and `(field-set ptr T field v)`
  address the value `ptr` in linear memory and need `! (alloc)`; so do `array-get`,
  `array-set`, `enum-set`, `enum-is`, `enum-payload`, `enum-size`, `enum-tag`, and `match`.
- `match` is exhaustive: a missing variant is `DRG-E3005`. `(opt T)` and `(res T E)` are
  ordinary tagged unions whose discriminants are fixed by declaration order, so `match`,
  `enum-set`, `enum-is`, `enum-payload`, `enum-size`, and `enum-tag` accept an `(opt T)` or a
  `(res T E)` type node in place of a declared enum name.
- See `examples/structs_demo.drg`, `examples/arrays_demo.drg`, `examples/enums_demo.drg`,
  `examples/errors_demo.drg`, and `examples/strings_demo.drg` for the complete Core IR
  spellings.

Contracts, generics, `def-test`, and imports:

```lisp
(module demo (version "0.1") (exports safe-sub identity pair-size) (imports)
  (def-struct pair [a b] (first a) (second b))
  (def-fn safe-sub ((a i32) (b i32)) -> i32 ! (panic)
    (pre (i32.ge a b))
    (post (i32.ge result 0i32))
    (i32.sub a b))
  (def-fn identity [t] ((x t)) -> t ! (pure) x)
  (def-fn square ((n i32)) -> i32 ! (pure) (i32.mul n n))
  (def-fn pair-size () -> i32 ! (pure)
    (struct-size (pair [i32 i64])))
  (def-test test-square-positive (i32.eq (square 5i32) 25i32)))
```

- A contract predicate has type `bool`; `result` is bound inside a `post`, and a loop body may
  carry leading `(invariant expr)` clauses. `--contracts check` (the default) lowers every
  clause to a trap and requires `! (panic)`; `--contracts strip` removes them so the artifact
  matches the contract-free function byte for byte.
- A generic declaration takes its type parameters in a square bracket list after its name
  (`(def-fn identity [t] ...)`), and every instantiation spells its type arguments the same
  way (`(identity [i32] 42i32)`). There is no inference. A wrong type argument count is
  `DRG-E3002`; an unknown generic, an unknown type argument, or a repeated type parameter is
  `DRG-E3003`. A specialization's mangled name is the name, two underscores, and the type
  arguments joined by underscores.
- `(def-test name expr)` declares a `bool` expression over the module's own functions. Normal
  lowering strips every block, so `check`, `build`, and `run` never see test code. A repeated
  test name is `DRG-E3003`.
- `(imports (alias "relative/path.drg") ...)` loads each reachable file once, orders the graph
  deterministically, mangles imported declarations to `<module>__<name>`, and reports
  `DRG-E6001` for a missing file, `DRG-E6002` for a cycle, `DRG-E6003` for a call of an
  unexported name, `DRG-E6004` for an ambiguous call, `DRG-E6005` for a malformed entry, and
  `DRG-E6006` for a link collision.
- `(def-extern name ((p T) ...) -> R ! (ffi) "c_symbol")` declares a foreign function. Every
  call site must declare the `ffi` effect. See [FFI.md](FFI.md).

## 6. Common Agent Pitfalls

- A bare integer literal fails with `DRG-E1005`; every numeric literal carries its width.
- `div*`, `rem*`, and float to integer truncation fail with `DRG-E3004` unless the function
  declares `! (panic)`.
- `mem-load-i32` and `mem-store-i32` fail with `DRG-E3004` unless it declares `! (alloc)`.
- The io primitives fail with `DRG-E3004` without `! (io)`; `print-i32` also fails with
  `DRG-E4001` outside Core IR.
- The failing JSON status is `"error"`, never `"failed"`; parse `code` and `repair_hint`.
- `(global-set name value)` fails with `DRG-E3004` without `! (alloc)`, with `DRG-E3003`
  when `name` is an immutable `def-const`, and with `DRG-E3001` when no such global exists.
- A `def-const` or `def-global` initializer must be a literal of the declared type, and a
  name may only be declared once across `def-fn`, `def-const`, and `def-global`.
