SPDX-License-Identifier: AGPL-3.0-or-later

# Drogen Language Specification v0.1

| Field | Value |
| --- | --- |
| Status | Implemented (v0.1 surface, plus the v0.2 extensions listed in sections 4 and 8) |
| Version | 0.2 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, grammar tables, or emitter tables. |
| Implementation state | Implemented. `src/reader/`, `src/printer/`, `src/expander/`, `src/generics.lisp`, `src/lower/lower.lisp`, `src/checker/ir-checker.lisp`, `src/backend/wasm/`, and `src/backend/native/` implement this specification on `main` and are covered by the SBCL test suite. Constructs of section 7 that are specified but not implemented are refused with `DRG-E4001`. |

This document is the normative surface-language specification for Drogen. It defines what a
conforming source file must look like and what a conforming compiler must accept or reject. The
implementation section of the table above names the code that implements it; the specification
itself is written so that a second implementation can be checked against it.

The key words MUST, MUST NOT, SHOULD, and MAY are normative.

## 1. AI-Native Design Invariants

Every construct in Drogen v0.1 exists to serve one goal: a machine reader (in particular a
self-repairing AI agent) must never have to guess. The seven invariants below are normative and
apply to the whole language, the specification, and any future IR.

### 1.1 Zero syntactic ambiguity

- There MUST be exactly one canonical S-expression grammar.
- Operator precedence MUST NOT exist. All compound constructs are fully parenthesized.
- Implicit statement terminators (semicolons, newline sensitivity) MUST NOT exist.
- Optional or elidable delimiters MUST NOT exist. Every delimiter is mandatory.
- A reader MUST be able to decide, from the leading symbol of a form and a fixed reserved-symbol
  table (Section 4.1), which production applies without lookahead beyond that symbol.

### 1.2 Single canonical representation per construct

- Each construct has exactly one syntactic form.
- Alias keywords MUST NOT exist in core syntax. `define` and `defun` are not synonyms of `def-fn`;
  they are unknown symbols.
- Redundant sugar forms (dotted pairs, quote shortcuts, shorthand lambdas, infix blocks) MUST NOT
  exist.
- If two spellings would mean the same thing, exactly one of them is legal and the other is a
  lexical or parse error.

### 1.3 Deterministic formatting

- Every legal module has exactly one canonical formatted layout (Section 2.7).
- Formatting MUST be derivable from the parsed tree alone, so that a formatter and a parser can
  never disagree.

### 1.4 Strict left-to-right evaluation order

- Subexpressions MUST be evaluated left to right, innermost first, in the order they appear in the
  source.
- Argument evaluation order for a call MUST be left to right. Unspecified or
  implementation-defined evaluation order MUST NOT exist.
- A side effect visible in one subexpression MUST be visible to every later subexpression in the
  same form.

### 1.5 Explicit types and zero implicit coercions

- Every value in the language has exactly one type.
- Every binding, parameter, return type, and struct field MUST be written in the source.
- Arithmetic and comparison MUST NOT implicitly widen, narrow, or mix integer widths, signedness,
  or float widths. `i32` and `i64` do not mix without an explicit conversion function.
- There MUST NOT be truthiness. A condition MUST have type `bool`.

### 1.6 Explicit effects and capabilities

- Every function signature MUST declare its effect set.
- A function MUST NOT perform an effect that is absent from its declared effect set. Effect
  checking is static.
- An effect tag that is not listed in Section 3.3 is an error.

### 1.7 Stable, versioned diagnostics and canonical spans

- Every rejection MUST produce a diagnostic with a stable machine-readable code and structured
  fields, never prose only.
- Every diagnostic MUST carry the canonical AST span (byte offset, line, column, and the canonical
  text of the node) of the offending node.
- Diagnostic codes MUST be stable across releases; a code MUST NOT be reused with a new meaning.
- The full diagnostic catalog is the registry and coverage matrix of `docs/DIAGNOSTICS.md`
  section 4, with section 4.8 as the per-code implementation audit.
  Codes are spelled `DRG-E<stage><nnn>`, where the stage digit is `1` for the reader, `2` for the
  expander, `3` for lowering and checking, `4` for the backends, `5` for packaging, and `6` for the
  multi-module loader. This document only references those families and reserves them for that
  catalog.

## 2. Source Encoding and Lexical Rules

### 2.1 Encoding

- Source files MUST be valid UTF-8.
- A UTF-8 byte order mark MUST NOT be present. Bytes that are not well-formed UTF-8 are
  `DRG-E1001`.
- Line endings MUST be LF (`U+000A`) in committed source. The reader treats `U+000D` as
  whitespace, so a CRLF file reads identically to its LF form.
- A source file is a sequence of tokens separated by optional whitespace and comments.

### 2.2 Token categories

| Category | Syntax | Notes |
| --- | --- | --- |
| Delimiter | `(` `)` `[` `]` | Round brackets delimit forms and types. Square brackets delimit binding lists, match arm lists, and byte payloads. |
| Symbol | Section 2.3 | Identifiers and form heads. No case folding. |
| Keyword | `:` followed by a symbol name | Section 2.4. |
| Boolean | `#t` `#f` | Type `bool`. |
| Unit | `#unit` | Type `unit`. The only value of `unit`. |
| Integer | Section 2.5 | Explicit width and signedness, mandatory suffix. |
| Float | Section 2.6 | Explicit width, mandatory suffix. |
| String | `"..."` | UTF-8, minimal escapes. |
| Byte vector | `#b[...]` | Lowercase hex byte pairs separated by whitespace. |
| Punctuation | `->` `!` | Reserved, used only in type and signature syntax. |
| Comment | `;; ...` to end of line | Stripped before canonical AST hashing. |

### 2.3 Symbols

    symbol         = name | qualified-name ;
    qualified-name = name "/" name [ "/" name ] ;
    name           = name-start { name-char } ;
    name-start     = lower | "_" ;
    name-char      = lower | digit | "-" | "_" | "." ;

- `lower` is `a` to `z`, `digit` is `0` to `9`.
- Uppercase ASCII letters and non-ASCII characters MUST NOT appear in symbols.
- `-` MUST NOT start or end a `name`, and two `-` MUST NOT be adjacent.
- `.` MAY appear inside a `name` to join segments, so `i32.add`, `i32.mul`, `u32.lt`,
  `f64.sub`, and `a.b.c` are valid canonical symbols.
- `.` MUST NOT start a `name` (`.foo`), MUST NOT end a `name` (`foo.`), and MUST NOT be
  adjacent to another `.` (`a..b`). Each of those forms is a lexical error.
- `/` appears at most twice per symbol and only as a qualifier separator. A two-segment
  symbol is the module-qualified reference `mod/fn` of section 4.6 or the type-qualified
  reference `Type/member` of section 4.11 and section 3.1 of
  [ASSOCIATED_FUNCTIONS.md](ASSOCIATED_FUNCTIONS.md). A three-segment symbol is the
  module-qualified associated function `mod/Type/member` of section 4.11. A symbol with
  three or more `/` separators is a lexical error.
- No case folding is applied anywhere. `Foo` is a lexical error, not the symbol `foo`.
- Reserved symbols are listed in Section 4.1 and MUST NOT be used as user-defined function,
  function parameter, or module names.

### 2.4 Keywords

    keyword = ":" name ;

Keywords are never evaluated and never bound. In v0.1 their only legal use is as field labels in
`struct` type declarations and as variant labels in `enum` type declarations. Any other position is
an error (`DRG-E4001` from the surface lowerer, which rejects a keyword outside those two
labels).

### 2.5 Integers

    int-literal   = digit-run, int-suffix ;
    digit-run     = "0" | non-zero-digit, { digit } ;
    int-suffix    = "i32" | "i64" | "u32" | "u64" ;

- The suffix is mandatory. A bare numeral such as `42` is an error (`DRG-E1005`).
- Leading zeros are errors (`DRG-E1005`). Octal literals MUST NOT exist.
- A literal whose value does not fit its declared width is an error (`DRG-E1005`). For example
  `-1u32` does not exist as a literal; negation is a function, not a sign on the literal.
- Hex and binary integer literals MUST NOT exist in v0.1.

### 2.6 Floats

    float-literal = digit-run, ".", digit-run, [ exponent ], float-suffix ;
    exponent      = ("e" | "E"), [ "+" | "-" ], digit-run ;
    float-suffix  = "f32" | "f64" ;

- The suffix is mandatory. `3.14` is an error (`DRG-E1005`).
- Both sides of the decimal point MUST be present. `.5f64` and `5.f64` are errors.

### 2.7 Canonical formatting

Formatting is normative so that any two tools agree on the canonical text of a module.

1. Indentation is two spaces per nesting level. Tabs MUST NOT appear.
2. Between sibling elements inside a form there is exactly one space.
3. There is no space after `(`, `[`, before `)`, or before `]`.
4. A form that fits within 100 columns MUST be written on one line.
5. A form that does not fit MUST break after its head symbol and after each element of its body,
   with each element on its own line at one additional indent level, and closing delimiters attached
   to the last element.
6. Trailing whitespace MUST NOT appear on any line.
7. Exactly one blank line separates top-level forms. Blank lines inside a form MUST NOT appear.
8. The file ends with exactly one LF.

The canonical AST hash is computed over the canonically formatted text of the module with all
`;;` comments removed.

### 2.8 Disallowed lexical constructs

The following MUST NOT exist and MUST each produce a lexical or parse error:

| Construct | Example | Reason |
| --- | --- | --- |
| Quote, quasiquote, unquote | `'x`, `` `x ``, `,x` | Multiple surface forms, reader-time code construction. |
| `#` dispatch other than `#t`, `#f`, `#unit`, `#b` | `#(1)`, `#\a`, `#;` | Reader macros are forbidden. |
| Implicit numeric conversion | mixing `i32` with `i64` in one form | Invariant 1.5. |
| Octal literals | `0o17` | Ambiguous between readers. |
| Case folding | `Foo` meaning `foo` | Invariant 1.2. |
| Semicolon terminators | `(let ...) ;` | Invariant 1.1. |
| Bare literals without a type | `42`, `3.14` | Invariant 1.5. |
| Block comments | `#| ... |#` | Invariant 1.2. |

## 3. Primitive and Compound Type System (v0.1)

### 3.1 Primitives

| Type | Values | Notes |
| --- | --- | --- |
| `unit` | `#unit` | Single value, zero size. |
| `bool` | `#t`, `#f` | No truthiness. |
| `i32` | signed 32-bit integer | Suffix `i32`. |
| `i64` | signed 64-bit integer | Suffix `i64`. |
| `u32` | unsigned 32-bit integer | Suffix `u32`. |
| `u64` | unsigned 64-bit integer | Suffix `u64`. |
| `f32` | IEEE 754 binary32 | Suffix `f32`. |
| `f64` | IEEE 754 binary64 | Suffix `f64`. |
| `str` | immutable UTF-8 string | Literal form `"..."`. |
| `bytes` | immutable byte sequence | Literal form `#b[...]`. |

### 3.2 Compound types

    type      = primitive | "(" compound ")" ;
    compound  = "fn" "[" { type } "]" "->" type effects
              | "closure" "[" { type } "]" "->" type effects
              | "tuple" { type }
              | "struct" { field }
              | "enum" { variant }
              | "slice" type
              | "array" type int-literal
              | "opt" type
              | "res" type type ;
    field     = "(" keyword type ")" ;
    variant   = "(" name [ type ] ")" ;

- `(fn [T1 T2 ...] -> R ! (eff ...))` is the function type. `R` is the return type, `eff` is the
  effect set. An empty parameter list is written `[]`.
- `(closure [T1 T2 ...] -> R ! (eff ...))` is the closure type of issue #88. It names the same
  signature and effect set a function type names, and its value is the environment record of
  `docs/ABI.md` section 6.7, never a bare function reference. The two callable types are not
  interchangeable.
- `(tuple T1 T2 ...)` has at least two elements. A one-element tuple is an error
  (`DRG-E3003`).
- `(struct (field1 T1) ...)` declares a product type. Field labels are keywords. Field labels MUST
  be distinct within a struct.
- `(enum (variant1) (variant2 T1) ...)` declares a sum type. A variant carries zero or one payload
  type. Variant names MUST be distinct within an enum.
- `(slice T)` is a length-carrying view of `T`. `(array T N)` has a statically known length, and `N`
  MUST be a `u32`-range integer literal.
- `(opt T)` has exactly two constructors, `opt/none` and `opt/some`.
- `(res T E)` has exactly two constructors, `res/ok` and `res/err`.
- Types are structural. Two types are equal if and only if their canonical forms are identical after
  replacing field and variant labels with their declaration order. No nominative subtyping exists.
- Recursive types MUST NOT exist in v0.1. A type referring to itself directly or indirectly is an
  error (`DRG-E3003`).

### 3.3 Effect tags

    effects = "!" "(" { effect } ")" ;
    effect  = "pure" | "alloc" | "io" | "ffi" | "panic" | "fs" | "env" ;

| Tag | Meaning |
| --- | --- |
| `pure` | No observable effect: no allocation, no I/O, no foreign call, no panic. |
| `alloc` | May allocate. |
| `io` | May read or write outside the closure. |
| `ffi` | May call across a foreign boundary. |
| `panic` | May abort execution through a checked failure. |
| `fs` | May read or write a host file through the `fs` host shim. |
| `env` | May read the host argument vector or environment through the `env` host shim. |

- `pure` is exclusive. If `pure` is present it MUST be the only tag in the set.
- The empty effect set `! ()` is an error (`DRG-E4001` from the surface lowerer,
  `DRG-E3004` from the checker). Write `! (pure)` instead.
- Effect tags MUST be distinct within one set.
- The effect set of a call is a subset of the declared effect set of the enclosing function. A
  function that calls an `io` function MUST declare `io`.
- The `fs` and `env` tags are the file system and environment capabilities of
  [CAPABILITIES.md](CAPABILITIES.md), which also lists every host primitive of v0.1, the
  `(capability ...)` token an export of such a function carries, and the host import each
  backend emits for it.

### 3.4 Typed Pointers (#169)

**Implemented (issue #169, MVP).** The type constructors below are checked by the Core IR
checker of `src/checker/ir-checker.lisp`, lowered by the surface lowerer of
`src/lower/lower.lisp`, and emitted by both the Wasm and the C99 backend. Raw pointer
arithmetic over a typed pointer is still planned (issue #172) and stays `DRG-E4001`.

The pointer type constructors are added to the compound types of section 3.2:

    compound  = ... | "ptr" type | "mut-ptr" type ;

- `(ptr T)` is an immutable typed pointer to a value of type `T`. `(ptr T)` is not assignable
  to `(mut-ptr T)` and `(mut-ptr T)` is not assignable to `(ptr T)` without an explicit
  conversion; no implicit coercion exists between them.
- `(mut-ptr T)` is a mutable typed pointer to a value of type `T`.
- Both pointer types are non-null by default. A nullable pointer MUST be spelled
  `(opt (ptr T))` or `(opt (mut-ptr T))`. No other spelling of a nullable pointer is legal.
- `(addr-of place)` produces a pointer to the storage of `place`, typed `(ptr T)` or
  `(mut-ptr T)` according to the mutability of `place`, where `T` is the type of `place`.
- `(ptr-read p)` reads the value of type `T` through the pointer `p`.
- `(ptr-write p val)` writes `val` of type `T` through the pointer `p`. It requires `p` to have
  type `(mut-ptr T)`; writing through `(ptr T)` is `DRG-E3003`.
- Dereferencing an `(opt (ptr T))` or `(opt (mut-ptr T))` directly without first eliminating
  the `opt` through `match` or `try` is `DRG-E3003`. The elimination form binds a non-null
  pointer of the payload type, and that binding may be passed to `ptr-read` or `ptr-write`.
- `ptr-read` and `ptr-write` carry the `alloc` effect. They also carry `panic` whenever the
  operation may trap on a misaligned address or an out-of-bounds extent, which the default
  checked form does, so the surface effect set is `! (alloc panic)`. A `pure` function MUST NOT
  call either primitive and a function MUST declare every tag its pointer operations require.

## 4. Module Structure and Core Special Forms

### 4.1 Reserved symbols

The following symbols are reserved and MUST NOT be defined by a module, used as a parameter name, or
used as a module name:

- Top-level heads: `module`, `version`, `exports`, `imports`, `def-type`, `def-const`,
  `def-global`, `def-fn`, `def-test`, `impl`.
- Binding names reserved by the associated function syntax of section 4.11: `self`. It MAY
  be bound only as the first parameter of an `impl` member.
- Expression heads: `let`, `if`, `match`, `loop`, `recur`, `do`, `try`, `defer`, `global-set`.
- Contract clause heads: `pre`, `post`, `invariant`.
- Type heads: `fn`, `tuple`, `struct`, `enum`, `slice`, `array`, `opt`, `res`.
- Primitive type names: `unit`, `bool`, `i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `str`, `bytes`.
- Macro head namespace: `macro` and `mac`. The `macro` form itself is not part of v0.1 and is
  reserved for issue #6.

Because these symbols are reserved, every form is unambiguously classified by its head symbol.

### 4.2 Module form

    (module name
      (version "0.1")
      (exports name ...)
      (imports (name "relative/path.drg") ...)
      decl ...)

- The file contains exactly one `module` form and nothing else. Any other top-level form is an error
  (`DRG-E4001`).
- `name` is a `symbol`. It does not need to match the file name in v0.1.
- `(version "0.1")` is mandatory and MUST be the first element after the module name. The string
  MUST be `"0.1"` for this version of the specification.
- `(exports ...)` and `(imports ...)` are mandatory, in that order, and appear exactly once. An
  empty list is written `(exports)` or `(imports)`.
- Every exported name MUST be declared by a `def-type`, `def-const`, or `def-fn` in this module.
- Every imported module name MUST be distinct and MUST NOT equal this module's own name.
- Declarations follow in any order. Duplicate declaration names in one module are an error
  (`DRG-E3003`).

### 4.3 Declarations

    (def-type Name type)
    (def-const name type expr)
    (def-global name type expr)
    (def-fn name ((p1 T1) (p2 T2)) -> R ! (eff ...) clause ... body)
    (def-extern name ((p1 T1) (p2 T2)) -> R ! (ffi) ["c_symbol_name"])
    clause = (pre expr) | (post expr)

- `def-type` binds a name in the type namespace. A `def-type` body is either a `primitive` or a
  single parenthesized compound type.
- `def-const` binds a value of the declared type. The initializer MUST be type-correct and its
  effects MUST be empty, except `pure`. A `def-const` whose initializer has `io`, `ffi`, `alloc`,
  or `panic` is an error (`DRG-E3004`).
- `def-global` binds a mutable module-level global of the declared type, with the same
  initializer rules as a `def-const`, so the initializer MUST be a constant literal of that
  type. A `def-const` and a `def-global` share one module-level namespace: two declarations
  with the same name are an error, and so is a name already bound by a `def-fn`. Reading
  either binding is a plain symbol reference with no effect, so a `pure` function may read
  one. Writing a `def-global` is the explicit form `(global-set name value)`: its type is
  `unit` and it requires the `alloc` effect. A write to a `def-const` is an error, because
  the binding is immutable, and a write whose value has another type than the declared
  one is an error as well.
- `def-fn` binds a function. Parameter names MUST be distinct. The parameter list MUST be a single
  parenthesized list of `(name type)` pairs. The return type and the effect set are mandatory.
- `def-extern` binds a foreign C ABI function. Its parameter and return types MUST be one of the
  C ABI scalar types of [FFI.md](FFI.md), its effect set MUST contain `ffi` (`DRG-E3004`), and every
  caller MUST declare the `ffi` effect as well. The optional trailing string is the exact C symbol;
  when it is omitted the symbol is `drg_ext_<sanitized name>`. See [FFI.md](FFI.md) for the C ABI
  table, ownership rules, Core IR lowering, and the prototypes and imports both backends emit.
- The body of a `def-fn` is a single expression. There is no implicit `do`, no implicit `let`, and
  no implicit return. The type of the body MUST equal the declared return type
  (`DRG-E3003`).
- A `def-fn` may carry any number of leading `(pre expr)` and `(post expr)` contract clauses
  before its body (section 4.8). Every predicate MUST have type `bool`; a non-bool predicate
  is rejected as `DRG-E3003`. In `(post expr)` the name `result` is bound to the returned
  value with the declared return type.

### 4.4 Expressions

Every expression has exactly one type. The table below is normative.

| Form | Type rule |
| --- | --- |
| literal | `#unit` is `unit`, `#t`/`#f` are `bool`, `42i32` is `i32`, `3.0f64` is `f64`, `"s"` is `str`, `#b[7f]` is `bytes`. |
| `symbol` | A reference. It MUST resolve to a `let` binding, a parameter, or a module-level constant. Unbound names are an error (`DRG-E3001`). There is no implicit global scope. |
| `(let [(x T e) ...] body)` | Bindings are sequential: binding `i` may refer to bindings `1 .. i-1`. `e` MUST have type `T`. `x` MUST be distinct within the same `let`. The type is the type of `body`. |
| `(if c t e)` | Exactly three arms. `c` MUST have type `bool`. `t` and `e` MUST have the same type, which is the type of the form. There is no one-armed `if`. |
| `(match s Name (p b) ...)` | The scrutinee MUST be a declared `enum`, a `def-struct`, a `def-array`, an `(opt T)`, a `(res T E)`, a `bool`, or an integer type, and the type position names the one it is (`DRG-E3003` otherwise). Arms are checked in source order, the first match wins, and the unguarded arms MUST cover every value of the scrutinee (`DRG-E3005`); a guarded arm covers nothing, because its guard can fail at run time. An unguarded arm that no value can reach is `DRG-E3010`. Every arm body MUST have the same type. A `match` reads the tag of its scrutinee through the same primitive a struct or array read uses, so it requires the `alloc` effect (`DRG-E3004`). |
| `(loop [(x T init) ...] body)` | Loop bindings MUST be distinct. `init` MUST have type `T`. The type of the form is the type of `body`, and `recur` is legal only in tail position of `body`. Leading `(invariant expr)` clauses (section 4.8) MUST have type `bool`. |
| `(recur e1 ...)` | Legal only in tail position inside `loop`. Arity MUST equal the number of loop bindings and each argument MUST have the binding's type. The type of `recur` is the type of its enclosing `loop`. |
| `(do e1 ... en)` | At least one subexpression. `e1 .. e(n-1)` MUST have type `unit`, so that sequencing is always explicit. The type is the type of `en`. The effect set is the union of the effect sets of every subexpression. |
| `(try e (x T) (er E) body)` | `e` MUST have type `(res T E)`. `x` is bound to `T` and `er` to `E` inside `body`. On `res/err`, the error is propagated to the enclosing function, which MUST have return type `(res R E)` with the identical `E`. Otherwise the enclosing function MUST NOT use `try` (`DRG-E3003`). The type of the form is the type of `body`. |
| `(f a1 ... an)` | A call. `f` MUST be a symbol naming a `def-fn`, an imported function, or a `let`/parameter binding of function type. Arguments MUST be evaluated left to right. Effects of the call are the declared effects of `f`. |
| `(global-set name value)` | `name` MUST be a `def-global` of this module and `value` MUST have the declared type. The type of the form is `unit` and its effect set is `alloc`. A write to a `def-const` is an error, because a constant is immutable. |
| `(closure (captures (x T) ...) ((p U) ...) -> R ! (eff ...) body)` | Builds one closure. Every capture MUST name a binding of the enclosing function and repeat its type exactly, and `body` MUST NOT read any other binding of the enclosing function (`DRG-E3001`). `body` MUST have type `R` and its effects MUST fit `eff`. The type of the form is `(closure [U ...] -> R ! (eff ...))` and its effect set is `alloc`, because the environment record is allocated out of the arena. |
| `(closure-call c a1 ... an)` | `c` MUST have type `(closure [U1 ... Un] -> R ! (eff ...))`, every `ai` MUST have type `Ui`, and the effect set `eff` MUST fit the effects of the enclosing function. The type of the form is `R`. |

Additional rules:

- The only module-level bindings are the explicit `def-const` and `def-global`
  declarations of section 4.3. There are no implicit globals of any kind.
- No implicit return exists. A `def-fn` body MUST be an expression of the declared return type; a
  body consisting only of side-effecting statements is an error (`DRG-E3003`).
- A `let` binding MUST NOT be self-referential.
- Shadowing an outer binding with a new `let` MUST use a distinct name; shadowing is an error
  (`DRG-E3001`) in v0.1.
- Pattern syntax. The arm list of a `match` writes round bracket arms as it always has, and
  the pattern each arm writes is one of the forms below.

    pattern   = "_"
              | name
              | literal
              | "(" "opt/some" pattern ")"
              | "(" "opt/none" ")"
              | "(" "res/ok" pattern ")"
              | "(" "res/err" pattern ")"
              | "(" Variant pattern ")"
              | "(" "struct" TypeName "(" { "(" field pattern ")" } ")" ")"
              | "(" "tuple" { pattern } ")"

    arm       = "(" pattern [ sub ] [ "(" "when" expr ")" ] body ... ")"

  An arm is `(pattern body)`, `(pattern sub body)`, `(pattern (when guard) body)`,
  `(pattern sub (when guard) body)`, and the tuple pattern is written in the pattern
  position with the brackets of the arm kept, as `((tuple a b) body)`. `sub` is the
  payload sub-pattern of a variant arm, written between the pattern and the body, and it
  is one of the four shapes a payload position accepts: the wildcard `_`, a binding name, a
  literal of the payload type, or nothing at all. A struct pattern and a tuple pattern
  carry their sub-patterns inside the pattern and take no `sub`. The four `opt` and `res`
  constructors MAY also be written without their prefix, as `(some p)`, `(none)`, `(ok p)`,
  and `(err p)`.

- `_` matches anything and binds nothing. A `name` pattern binds a new variable and MUST NOT repeat
  a name already bound earlier in the same pattern.
- A `(tuple p1 ... pn)` pattern destructures the fixed size aggregate a `def-array`
  declares, one `array-get` per element in index order, and its arity MUST equal the
  element count of that aggregate (`DRG-E3002`). v0.1 has no separate tuple type, so the
  `def-array` aggregate is the positional type a tuple pattern reads.
- A nested pattern in an aggregate payload position is not implemented in v0.1, because no
  payload type of an `enum`, an `opt`, a `res`, or a struct field has a scalar layout of
  its own. Such a program is `DRG-E3003` at stage `lower`. An array pattern `[p1 ... pn]`
  is not implemented, because the reader has no bracket form outside the binding list of a
  `let`.

### 4.5 Typed operators (v0.1)

A typed operator is a symbol of the form `T.op`, where `T` is a primitive numeric or boolean
type and `op` is one of the operation names below. The operator is written in prefix position
and its operands follow it, as in `(i32.rem-s a b)`. Every operator is binary except `T.eqz`
and `bool.not`, which are unary.

The canonical spelling of the signedness suffixed operations is hyphenated. `rem-s`, `rem-u`,
`shr-s`, and `shr-u` are the only accepted spellings; `rem_s` and `shr_u` are not operators.

| Operation | Types | Result |
| --- | --- | --- |
| `add`, `sub`, `mul` | `i32`, `i64`, `u32`, `u64`, `f32`, `f64` | Operand type, wrapping for the integer types. |
| `div`, `div-s`, `div-u` | `i32`, `i64`, `u32`, `u64`, `f32`, `f64` | Operand type. An unsuffixed `div` is signed on an integer type. A zero divisor traps. |
| `rem`, `rem-s`, `rem-u` | `i32`, `i64`, `u32`, `u64` | Operand type. An unsuffixed `rem` is signed on an integer type. A zero divisor traps. |
| `and`, `or`, `xor` | `i32`, `i64`, `u32`, `u64` | Operand type. Bitwise, never short circuiting. |
| `shl`, `shr`, `shr-s`, `shr-u` | `i32`, `i64`, `u32`, `u64` | Operand type. An unsuffixed `shr` is arithmetic on a signed integer type and logical on an unsigned one. |
| `lt`, `le`, `gt`, `ge`, `eq`, `ne` | `i32`, `i64`, `u32`, `u64`, `f32`, `f64` | `bool`. The `-s` and `-u` suffixed forms select the signed or unsigned comparison. |
| `eqz` | `i32`, `i64`, `u32`, `u64` | `bool`, true when the operand is zero. |
| `neg`, `abs` | `f32`, `f64` | Operand type. |
| `bool.and`, `bool.or`, `bool.xor` | `bool`, `bool` | `bool`. |
| `bool.not` | `bool` | `bool`. |

Operator semantics that every backend MUST match:

- A shift count is masked with `width - 1`, so the count of an `i32` shift is `count & 31` and the
  count of an `i64` shift is `count & 63`. A shift by a count that is not smaller than the width is
  therefore defined and never a trap.
- `shr-s`, and the unsuffixed `shr` on a signed type, replicate the sign bit, so the shift of a
  negative value stays negative. `shr-u`, and the unsuffixed `shr` on an unsigned type, fill with
  zeros.
- The signed remainder truncates toward zero and keeps the sign of the dividend, so
  `rem-s(-7, 3)` is `-1` and `rem-s(7, -3)` is `1`. The signed remainder of the most negative
  value by minus one is `0`, which is the WebAssembly rule and never a trap. Remainder by zero
  traps on every backend.
- The unsigned remainder and the unsigned division and comparison forms reinterpret the bit
  pattern of their operands as unsigned, so `rem-u(-1, 10)` is `5` on a 32 bit operand.

The operator table is normative for both the Core IR of `docs/CORE_IR.md` and the surface
language, so a surface program and a hand written Core IR module that use the same operator
name lower to the same behaviour.

#### 4.5.1 Explicit numeric conversions

There is no implicit coercion anywhere in the language. Every change of numeric
representation is written with one of the unary conversion operators below. The opcode is
spelled `(source).to-(destination)`, so the prefix of the opcode is always the type of its
single operand.

| Conversion opcode | From | To | Effect |
| --- | --- | --- | --- |
| `i32.to-i64-s`, `i32.to-i64-u` | `i32` | `i64` | none, sign extending or zero extending |
| `u32.to-u64` | `u32` | `u64` | none |
| `i64.to-i32-wrap`, `u64.to-u32-wrap` | `i64`, `u64` | `i32`, `u32` | none, keeps the low 32 bits |
| `i32.to-u32`, `u32.to-i32`, `i64.to-u64`, `u64.to-i64` | same width | same width | none, reinterprets the bit pattern |
| `i32.to-f32-s`, `u32.to-f32-u`, `i32.to-f64-s`, `u32.to-f64-u` | `i32`, `u32` | `f32`, `f64` | none |
| `i64.to-f32-s`, `u64.to-f32-u`, `i64.to-f64-s`, `u64.to-f64-u` | `i64`, `u64` | `f32`, `f64` | none |
| `f32.to-f64`, `f64.to-f32` | `f32`, `f64` | `f64`, `f32` | none |
| `f32.to-i32-trunc-s`, `f32.to-u32-trunc-u`, `f32.to-i64-trunc-s`, `f32.to-u64-trunc-u` | `f32` | `i32`, `u32`, `i64`, `u64` | `panic`, traps when the truncated value does not fit |
| `f64.to-i32-trunc-s`, `f64.to-u32-trunc-u`, `f64.to-i64-trunc-s`, `f64.to-u64-trunc-u` | `f64` | `i32`, `u32`, `i64`, `u64` | `panic`, traps when the truncated value does not fit |

Conversion semantics that every backend MUST match:

- A conversion always takes exactly one operand, and that operand MUST have the source type
  of the opcode. Any other type is a static error.
- An integer widening or wrapping conversion never traps and never saturates. A wrapping
  conversion keeps the low bits of the two's complement representation, so
  `i64.to-i32-wrap(4294967338)` is `42`.
- A conversion to a float rounds to nearest even, as WebAssembly does.
- A float to integer truncation truncates toward zero, so `f64.to-i32-trunc-s(-3.9)` is `-3`.
  It traps when the operand is NaN or when the truncated value does not fit the destination
  type, and it therefore carries the `panic` effect.

#### 4.5.2 IEEE-754 Floating-Point Edge Policy

`f32` and `f64` are IEEE 754 binary32 and binary64, and both backends MUST implement them
with round-to-nearest-even arithmetic, with fast-math disabled and with no reliance on
`long double` (`docs/ABI.md` section 2). The IEEE-754 edge rules below are normative for
every float opcode of the section 4.5 operator table.

- NaN propagation and comparison: any arithmetic operation with a NaN operand produces a
  NaN. Every ordered comparison (`lt`, `le`, `gt`, `ge`) with a NaN operand is `#f`,
  `eq` with a NaN operand is `#f`, and `ne` with a NaN operand is `#t`, so `NaN != NaN`
  holds and `(f64.ne x x)` is the canonical is-NaN test. The canonical quiet NaN (sign bit
  `0`, all exponent bits `1`, payload `1000...0`) is the cross-backend target for any NaN
  produced by an operation, so NaN results can be compared byte for byte between backends;
  comparisons and is-NaN helpers depend only on NaN-hood and never on the payload.
- Signed zero: `+0.0 == -0.0` is `#t` and no ordered comparison distinguishes the two
  zeros. `neg` flips the sign bit, so `neg(+0.0)` is `-0.0` and `neg(-0.0)` is `+0.0`;
  `abs` clears the sign bit, so `abs(-0.0)` is `+0.0`. Exact zero sums follow IEEE-754
  round-to-nearest-even: `(-0.0) + (-0.0)` is `-0.0` and `(-0.0) + (+0.0)` is `+0.0`.
- Infinities: `Inf` is greater than every finite value and `-Inf` is smaller. `Inf` plus a
  finite value is `Inf`, `Inf + (-Inf)` and `Inf - Inf` are NaN, `1.0 / 0.0` is `Inf`,
  `1.0 / -0.0` is `-Inf`, and `1.0 / Inf` is `0.0`. Because the v0.1 checker treats every
  `div` opcode as carrying the `panic` effect, a `pure` function cannot use float
  division today even though IEEE-754 float division by zero yields an infinity.
- Float to integer truncation: a truncating conversion truncates toward zero and traps when
  the operand is NaN or when the truncated value does not fit the destination type (issue
  #86). It therefore carries the `panic` effect of section 4.5.1 on both backends.
- Not yet implemented opcodes: `sqrt`, `floor`, `ceil`, `trunc`, and `copysign` are not
  opcodes of the Core IR operator table and MUST be rejected as unknown opcodes. They have no
  Core IR spelling, no backend mnemonic, and no helper until a later issue specifies them and
  covers them by conformance tests; no module, including `stdlib/math.drg`, may invent a
  spelling for them. `stdlib/math.drg` works around the gap with its own deterministic integer
  and fixed-point helpers.

### 4.6 Multi-module imports and cross-module references

The multi-module subset is implemented by the deterministic loader and linker of
`src/modules/loader.lisp` (issue #69). A module file imports another file with a path
entry in its mandatory `(imports ...)` member:

    (imports (mod-name "relative/path.drg") ...)

The path is resolved relative to the directory of the importing file, and the stated
alias is the name that module uses in qualified calls. The shorthand `(imports
"relative/path.drg" ...)` is also accepted and uses the declared module name of the
loaded file as its alias. A module with an empty `(imports)` member imports nothing and
is compiled by the unchanged single-module path, so its emitted bytes never change.

A call to a function of an imported module is written in one of two ways:

- `(mod-name/fn args ...)` is a qualified reference. `mod-name` MUST be an import alias
  of the calling module and `fn` MUST be a function that the imported module lists in
  its `(exports ...)` member.
- `(fn args ...)` is an unqualified reference. It resolves when exactly one imported
  module exports `fn`; it is `DRG-E6004` when several do.

A reference to a function a module declares but does not export is `DRG-E6003`. The
loader links the reachable modules into one flat program in a deterministic topological
order (dependencies first, lexicographic tie break on module name), rejects an import
cycle with `DRG-E6002`, and reports a missing import file as `DRG-E6001`. Imported
functions keep their declared effect set, so calling an imported `! (io)` function from a
`! (pure)` caller is rejected by the ordinary checker as `DRG-E3004`. The entry module
keeps its exported names, while the internal declarations of imported modules are
mangled to `<module>__<name>` inside the linked program. Cross-module type references are
outside this subset; a link that would produce two declarations with one name is
`DRG-E6006`.

### 4.7 Built-in test blocks

A module may carry one or more

    (def-test name expr)

members next to its declarations. `name` is a `symbol` and `expr` is a `bool`
expression over the functions of the same module, so a test needs no parameter and no
explicit return declaration. A test name MUST be distinct inside one module
(`DRG-E3003`), and a module may hold as many blocks as it needs.

    (def-test test-square-positive
      (i32.eq (square 5i32) 25i32))

A `def-test` member is never part of an artifact. `check`, `build`, and `run` strip every
block before lowering, so the wasm binary, the C translation unit, and the WebAssembly
text of a tested module are byte identical to the artifact of the same module with the
blocks removed. `drogen test <file>` is the command that runs the blocks: it synthesizes
a module that also exports one zero argument `bool` wrapper `__drg_test_<name>` per test,
checks and compiles that module, and executes every wrapper in declaration order. The
report is written in `text`, `json`, or `sexp` form with `--format`. The exit code is `0`
when every test passed, `1` when a test failed or the module was rejected, and `2` on
invalid usage. A test body whose type is not `bool` is rejected by the checker as
`DRG-E3003`.

### 4.8 Executable contract annotations

A function may carry any number of leading `(pre expr)` and `(post expr)` clauses, and a
loop body may carry any number of leading `(invariant expr)` clauses:

    (def-fn safe-sub ((a i32) (b i32)) -> i32 ! (panic)
      (pre (i32.ge a b))
      (post (i32.ge result 0i32))
      (i32.sub a b))

    (loop [(i i32 0i32) (acc i32 0i32)]
      (invariant (i32.ge acc 0i32))
      (if (i32.gt i n) acc (recur ...)))

Every contract predicate MUST have type `bool`. A clause with a missing or extra operand,
or a predicate of any other type, is `DRG-E3003`. A `pre` or `post` clause in a loop body,
and an `invariant` clause in a `def-fn` body, are rejected the same way. In a `post`
clause the name `result` is bound to the value being returned and has the declared return
type of the function.

Lowering owns the meaning of the clauses and is selected by `--contracts check|strip`
on `build`, `run`, and `test`, with `check` as the default:

- `check` lowers a `pre` clause to a trap check at function entry, a `post` clause to a
  trap check before every return with `result` bound to the returned value, and an
  `invariant` clause to a trap check at the loop header, so it runs on entry and on
  every `recur`. A failed check is a deterministic trap on both backends. The trap uses
  the trapping arithmetic of Core IR, so the enclosing function MUST declare the `panic`
  effect, exactly as for any other checked failure.
- `strip` removes every `pre`, `post`, and `invariant` clause during lowering. The
  emitted WebAssembly, WAT, and C99 of a stripped module are byte identical to the
  artifact of the same module with the clauses removed.

A module without contract clauses lowers identically in either mode. An invalid
`--contracts` value exits `2`.

### 4.9 Parametric generics (#87, #177)

A `def-fn`, a `def-struct`, or a `def-enum` MAY declare type parameters. The parameter
list is a square bracket list of `symbol` names written right after the declared name:

    (def-fn identity [t] ((x t)) -> t ! (pure)
      x)

    (def-struct pair [a b]
      (first a)
      (second b))

    (def-enum maybe [t]
      (nothing)
      (just t))

An instantiation names its type arguments with the same bracket list. A generic function
is instantiated at the call site, and a generic struct is instantiated where a type name
is expected:

    (identity [i32] 42i32)
    (identity [f64] 3.5f64)
    (struct-size (pair [i32 i64]))

Nothing is inferred. A call of a generic function without a type argument list, a type
argument list of the wrong length (`DRG-E3002`), a repeated type parameter, a type
argument that is not a concrete type name of the module, and an instantiation of a name
that is not a generic declaration are all `DRG-E3003`. The type argument names are the
scalar type names of Section 3.1 and the names of the structs the module declares.

Monomorphization is a surface to surface pass that runs before lowering, so the lowerer,
the checker, and both backends only ever see concrete monomorphic declarations. It is
deterministic in three ways:

- The mangled name of one specialization is the declared name, two underscores, and the
  type arguments joined by underscores: `identity__i32`, `identity__f64`,
  `pair__i32_i64`.
- Every mangled name is emitted once, however many call sites instantiate it.
- The specializations are emitted in lexicographic order of their mangled names, in the
  position of the first generic declaration, so the order of the call sites cannot
  reorder the emitted program.

A generic that instantiates another generic at one of its own type parameters is
resolved transitively, so `(def-fn double-id [t] ((x t)) -> t ! (pure) (identity [t] x))`
instantiated at `i64` emits `double-id__i64`, which calls `identity__i64`. Every type
argument is a concrete type name, so the reachable set of specializations is finite. The
generic declarations themselves are removed, and an `(exports ...)` entry that names a
generic function is replaced by the sorted list of its concrete specializations. A module that declares no generic and instantiates nothing passes through the pass
unchanged. Extended generics (`#177`, specified in `docs/GENERICS.md`) add generic
`def-enum` declarations with exhaustive `match`, nested generic instantiation mangling
(such as `(box [(pair [i32 i64])])` to `box__pair__i32_i64`), generic closures and
higher-order generic functions preserving captures and explicit effects, trait
implementations for instantiated generic structs and enums (`#173`), cross-module generic
exports/imports with single-specialization deduplication (`#69`), and diagnostics
`DRG-E3011` through `DRG-E3015` and `DRG-E3017`.

Canonical spelling note: the type parameter names follow Section 2.3 like every other
symbol, so they are lowercase (`[t]`, `[a b]`), not `[T]`.

### 4.10 Defer scope cleanup (#179)

A conforming compiler expands `(defer expr)` into the ordinary instructions of its scope exit
edges as `docs/CORE_IR.md` section 4.8 fixes, so the form adds no runtime machinery and no
opaque control flow. The checker rules, the lowering, and the conformance fixtures of issue
#179 are in place.

The single expression head is `(defer expr)`. `defer` is an expression head of the reserved
table of section 4.1, the grammar of section 5 carries the production `"(" "defer" expr ")"`,
and the form evaluates to `unit`.

- **Typing.** `expr` MUST have type `unit`. A deferred expression of any other type is rejected with `DRG-E3003`. The type of the `(defer expr)` form is `unit`.
- **Lexical scope and order.** A deferred expression belongs to the innermost lexical scope that contains the `defer` form: the body of the enclosing `def-fn`, `let`, `do`, `if` arm, `match` arm, `try` body, or `loop` body. Deferred expressions in one lexical scope run in deterministic last-in-first-out order. The most recently registered deferred expression runs first, each registered expression runs exactly once, and registration order alone determines execution order. Nested scopes contribute their deferred expressions before the deferred expressions of the scope that encloses them.
- **Every scope exit.** Deferred expressions run on every exit of their lexical scope: normal fallthrough of the scope body, an explicit `return` that leaves the scope, early propagation from `try` that leaves the scope, and loop or `break` exit when the `defer` form is inside the exited loop scope.
- **Return value preservation.** The expression of an explicit `return` is evaluated to a value before any deferred cleanup runs. That value is saved, the deferred expressions of every exited scope run in LIFO order, and the saved value is returned unchanged. A deferred expression produces no value: its type MUST be `unit`, and a non-`unit` deferred expression is rejected with `DRG-E3003` rather than discarding a value silently.
- **Effect soundness.** The declared effect set of the enclosing function MUST cover the union of the effect sets of every deferred expression lexically enclosed by that function, together with the effects of its ordinary body. When the declared set omits any tag required by a deferred expression, the program is rejected with `DRG-E3004`. A `pure` function therefore cannot defer an `io`, `alloc`, `ffi`, or `panic` expression.
- **No silent panic swallowing.** A trap inside a deferred expression propagates deterministically with the same semantics as a trap in ordinary code. It aborts at the defined trap point, no handler or unwinding frame catches or suppresses it, and deferred expressions registered after the trapping one do not run. The enclosing function MUST declare `panic` whenever any deferred expression may trap (`DRG-E3004` otherwise).

### 4.11 Explicit associated functions and qualified `Type/method` syntax (#175)

An `impl` declaration attaches functions to one named type of the declaring module, and a
member is reached by the qualified spelling `Type/member`. The facility is implemented by
the surface pass of `src/assoc-fn.lisp`, which runs immediately after the monomorphization
of section 4.9 and immediately before lowering. The full normative text, including the
non-goals and the verification plan, is [ASSOCIATED_FUNCTIONS.md](ASSOCIATED_FUNCTIONS.md).

    (impl Type
      (def-fn name ((self T1) (p2 T2)) -> R ! (eff ...) body)
      (def-fn plain ((p1 T1)) -> R ! (eff ...) body))

    (Type/name a1 ... an)
    (Type/plain a1 ... am)
    (mod/Type/name a1 ... an)

- **Placement.** `impl` is a top-level module member beside `def-fn` and `def-struct`. It
  is legal nowhere else, and every element after the target type MUST be a `def-fn`. A
  member of an `impl` carries the signature, the contract clauses, the type parameters,
  the effect set, and the body of an ordinary `def-fn`.
- **Target type.** The target is a bare name, and it MUST be one of: a primitive type name
  of section 3.1 other than `unit`; a `def-type` name of this module whose body is such a
  primitive; or a `def-struct` or `def-enum` name this module declares with no type
  parameter list. The receiver type of a primitive target is that primitive, and the
  receiver type of a struct or enum target is `i32`, the pointer that addresses storage of
  that type, exactly as `field-get` and `field-set` address it.
- **Methods and associated functions.** A member whose first parameter is named `self` is
  a method, and `self` MUST be the first parameter, MUST be declared with the receiver type
  of the target, and MUST appear once. A member with no `self` parameter is an associated
  function. There is no implicit receiver, no dot-call syntax, and no automatic borrow or
  dereference: a method is called with the receiver as its first argument.
- **Lookup.** Lookup is lexical and single pass, and the argument expressions are never
  consulted. For a call head `h`: with no `/`, the ordinary rules of section 4.4 and
  section 4.6 apply and no impl set is consulted, so an unqualified name never denotes a
  member; for `a/b` whose `a` is an imported alias, the module-qualified rule of
  section 4.6 applies; for `a/b` whose `a` is a type name of this module or a primitive,
  `b` MUST be a member of the impl set of `a` (`DRG-E8001` otherwise); for `a/b/c` whose
  `a` is an import alias, `b` MUST be a type exported by that module (`DRG-E8003`
  otherwise) and `c` MUST be a member of it that the module exports (`DRG-E8001` for a
  missing member, `DRG-E6003` for an unexported one). The qualifier `opt` and `res` of the
  constructor spellings `opt/some` and `res/ok` of section 3.2 are never associated
  functions.
- **Generics.** A member MAY declare type parameters, and a qualified call of a generic
  member carries the type-argument list of section 4.9 right after the qualified name:
  `(i32/same [i64] b)`. The specialization is named `Type::member__t1_t2`.
- **Diagnostics.** `DRG-E8001` for a missing member, `DRG-E8002` for a duplicated member or
  a qualifier that is both a type name and an import alias, `DRG-E8003` for an invalid
  target or a malformed `impl`, `DRG-E8004` for a `self` convention violation, and
  `DRG-E8005` for a type-argument list that does not match the member. They are reported at
  the stage `assoc` and are registered in [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.6.3.
- **Lowering and determinism.** Every member becomes one ordinary top-level `def-fn` whose
  Core IR name is `Type::member`, or `Type::member__t1_t2` for a specialization, and every
  qualified call becomes one ordinary `call` of that name, so no Core IR node, no backend
  rule, and no runtime helper is added. The imported form is `<module>__Type::member` after
  the mangling of section 4.6. The members are emitted in lexicographic order of their Core
  IR names at the position of the first `impl` declaration, so the order of the `impl`
  declarations and of their members never changes the emitted artifact, and a module that
  declares no `impl` and writes no qualified type call passes through the pass node for
  node.

### 4.12 Traits, implementations, and bounded generics (#173)

A `def-trait` declaration defines a named set of method signatures over zero, one, or
multiple type parameters, a `def-impl` declaration provides concrete `def-fn` definitions
for an owned target type (or bracketed tuple of target types for multi-parameter traits),
and a bounded generic parameter `[t: eq]` or `[t: eq hash]` constrains a generic type
parameter statically. The full specification is [TRAITS.md](TRAITS.md).

    (def-trait eq [t]
      (is-eq ((self t) (that t)) -> bool ! (pure))
      (is-neq ((self t) (that t)) -> bool ! (pure)))

    (def-impl eq i64
      (def-fn is-eq ((self i64) (that i64)) -> bool ! (pure)
        (i64.eq self that))
      (def-fn is-neq ((self i64) (that i64)) -> bool ! (pure)
        (i64.ne self that)))

    (def-fn max-of [t: eq] ((a t) (b t)) -> t ! (pure)
      (if (is-eq a b) a b))

- **Symbol naming.** Method and trait names follow Section 2.3 (lowercase ASCII letters,
  digits, hyphens, underscores, and non-leading interior dots). `?` is not permitted in
  surface symbol names, so predicate methods use valid names such as `is-eq` and `is-neq`.
- **Method signatures and implementations.** Each `def-trait` method signature MUST
  declare an explicit effect set `! (eff ...)`. Method parameter lists may be written
  either as `((self t) (that t))` or flat `(self t that t)`. A `def-trait` with more than
  one type parameter (e.g., `(def-trait conv [a b] ...)`) requires every method signature
  to name every type parameter, and its `def-impl` targets are written in brackets
  `(def-impl conv [i32 i64] ...)`. Every `def-impl` MUST implement all methods with
  matching arity, substituted parameter types, and return type (`DRG-E3003`), and its
  effect set MUST be a subset of the trait signature's effect set (`DRG-E3004`).
- **Bounded generic parameters and resolution.** Bounds are written inside a generic's
  bracket parameter list after a colon token (`t:`): `[t: eq]`, `[t: eq hash]`,
  `[a: eq b: ord]`, or mixed `[a b: eq]`. Inside a bounded generic body, unqualified
  calls `(is-eq a b)` resolve statically against the enclosing parameter bounds, and
  qualified calls `(trait/method t a b)` or `(mod/trait/method t a b)` are also accepted.
  Calling a method of an unbound trait, instantiating a bounded generic with a type
  missing a required impl, or passing an enclosing type parameter missing a required
  bound is `DRG-E3003`. Calling a trait method whose declared effect set exceeds the
  enclosing function's declared effect set is `DRG-E3004`.
- **Coherence, orphan rule, and cross-module visibility.** A trait is visible to an
  importing module only when listed in `(exports ...)` (referencing an unexported trait
  is `DRG-E3003`). An implementation is admissible only when the declaring module owns
  either the trait or at least one target type; implementing a foreign trait for a
  primitive type or a foreign type is rejected as an orphan (`DRG-E3003`). At most one
  `def-impl` for a given `(trait-owner, trait, target-types)` may exist across all linked
  modules; overlapping impls are rejected deterministically with `DRG-E3003` naming the
  trait, target type(s), and conflicting modules in sorted order.
- **Deterministic static monomorphization.** `src/traits.lisp` integrates with
  `src/generics.lisp` in two surface-to-surface passes around monomorphization:
  every `def-trait`, `def-impl`, and bound is checked and erased, impl methods are emitted
  as top-level `def-fn` records named `<trait>__<type>__<method>` (or
  `<trait>__<t1>_<t2>__<method>` for multi-parameter traits) sorted lexicographically,
  and every call resolves directly to the concrete mangled function with zero runtime
  overhead (no vtable, no fat pointer, no indirect dispatch). Modules without traits,
  impls, bounds, or imported trait references pass through unchanged (`eq`).

### 4.13 Linear ownership and borrowing (#180)

**Implemented (issue #180).** Explicit single-owner linear move checking and static
borrowing are implemented across `src/lower/lower.lisp`, `src/generics.lisp`,
`src/checker/ir-checker.lisp`, and both backends with zero runtime overhead (no GC, no
reference count, no runtime borrow checker). Modules without ownership types or borrow
expressions pass through unchanged (`eq` / byte-identical). The complete specification is
[OWNERSHIP.md](OWNERSHIP.md).

- **Surface types and expressions.** `(own T)`, `(borrow T)`, `(borrow-mut T)` are added
  to the type grammar, and `(borrow expr)` and `(borrow-mut expr)` are added to the
  expression grammar. No undocumented synonyms and no implicit coercions exist among
  `own`, `borrow`, `borrow-mut`, and plain `T`. Ownership wrappers are preserved through
  generics monomorphization, `let`, `loop`/`recur`, `match`, `try`, and `defer`.
- **Single-owner linear/affine semantics.** `(own T)` (and any aggregate, `opt`, or `res`
  containing `(own T)`) is linear and has at most one live owner binding. Assignment,
  call arguments, `return`, `global-set`, `closure-make`, `match`, `try`, and `recur`
  move the value and leave the source dead. Reuse or double move is `DRG-E3003`. Unused
  owners are disposed at lexical scope exit in reverse declaration order, after inner
  scopes and LIFO `defer`s. Partial moves out of owned aggregates are rejected with
  `DRG-E3003`.
- **Borrowing and the XOR rule.** `(borrow T)` is read-only and copyable with owner
  provenance. `(borrow-mut T)` is exclusive and non-copyable. Over overlapping live
  ranges (including nested lexical scopes and reborrows), any number of shared borrows
  may coexist, or at most one exclusive borrow, never both (`DRG-E3003`). Moving an
  owner while any borrow of it is live is `DRG-E3003`.
- **Escape rule.** A borrow MUST NOT outlive its owner. Returning a borrow (directly or
  wrapped in `res`, `opt`, `own`, aggregates, or closures), storing a borrow in a module
  global or heap/arena aggregate, capturing a borrow in a closure, or propagating a
  borrowed error via `try` is rejected with `DRG-E3003`.
- **Control flow and effects.** `loop`/`recur` moves owned bindings into the next
  iteration and rejects double moves of outer owners across `recur` (`DRG-E3003`).
  `match` consumes an owned scrutinee once and rejects matching while borrowed
  (`DRG-E3003`). `try` moves `ok`/`err` payloads and rejects propagating borrowed error
  types (`DRG-E3003`). `(defer expr)` may borrow an enclosing owner or move a same- or
  inner-scope owner, and MUST NOT move an enclosing-scope owner (`DRG-E3003`). Missing
  effects required by disposal or deferred cleanup are rejected with `DRG-E3004`.

## 5. Formal EBNF Grammar (v0.1)

Tokens are the categories of Section 2. `Digit`, `Lower` are ASCII classes. `{ x }` is repetition
zero or more times. `[ x ]` is optional. Literal keywords are double-quoted terminals and are
matched against whole tokens, not character prefixes.

    (* Top level *)

    module          = "(" "module" symbol version exports imports { decl } ")" ;
    version         = "(" "version" string ")" ;
    exports         = "(" "exports" { symbol } ")" ;
    imports         = "(" "imports" { import } ")" ;
    import          = "(" symbol string ")" | string ;

    decl            = def-type | def-const | def-global | def-fn | def-test | impl ;

    def-type        = "(" "def-type" symbol type ")" ;
    def-const       = "(" "def-const" symbol type expr ")" ;
    def-global      = "(" "def-global" symbol type expr ")" ;
    def-fn          = "(" "def-fn" symbol params "->" type effects { clause } expr ")" ;
    clause          = "(" "pre" expr ")" | "(" "post" expr ")" ;
    def-test        = "(" "def-test" symbol expr ")" ;
    impl            = "(" "impl" symbol { def-fn } ")" ;
    params          = "(" { param } ")" ;
    param           = "(" symbol type ")" ;

    (* Types *)

    type            = primitive
                    | "(" "fn" "[" { type } "]" "->" type effects ")"
                    | "(" "tuple" type type { type } ")"
                    | "(" "struct" { field } ")"
                    | "(" "enum" { variant } ")"
                    | "(" "slice" type ")"
                    | "(" "array" type int-literal ")"
                    | "(" "opt" type ")"
                    | "(" "res" type type ")"
                    | "(" "own" type ")"
                    | "(" "borrow" type ")"
                    | "(" "borrow-mut" type ")" ;

    primitive       = "unit" | "bool" | "i32" | "i64" | "u32" | "u64"
                    | "f32" | "f64" | "str" | "bytes" ;

    field           = "(" keyword type ")" ;
    variant         = "(" name [ type ] ")" ;

    invariant       = "(" "invariant" expr ")" ;
    effects         = "!" "(" { effect } ")" ;
    effect          = "pure" | "alloc" | "io" | "ffi" | "panic" | "fs" | "env" ;

    (* Expressions *)

    expr            = literal
                    | symbol
                    | "(" "let" binding-list expr ")"
                    | "(" "if" expr expr expr ")"
                    | "(" "match" expr arm-list ")"
                    | "(" "loop" binding-list { invariant } expr ")"
                    | "(" "recur" { expr } ")"
                    | "(" "do" expr { expr } ")"
                    | "(" "try" expr param param expr ")"
                    | "(" "defer" expr ")"
                    | "(" "borrow" expr ")"
                    | "(" "borrow-mut" expr ")"
                    | "(" symbol { expr } ")" ;

    binding-list    = "[" { binding } "]" ;
    binding         = "(" symbol type expr ")" ;
    arm-list        = "[" { arm } "]" ;
    arm             = "(" pattern expr ")" ;

    (* Patterns *)

    pattern         = "_"
                    | name
                    | literal
                    | "(" "tuple" { pattern } ")"
                    | "(" "struct" { "(" keyword pattern ")" } ")"
                    | "(" symbol { pattern } ")"
                    | "[" { pattern } "]"
                    | "(" "opt/some" pattern ")"
                    | "(" "opt/none" ")"
                    | "(" "res/ok" pattern ")"
                    | "(" "res/err" pattern ")" ;

    (* Literals and atoms *)

    literal         = int-literal | float-literal | string
                    | "#t" | "#f" | "#unit" | bytes-literal ;

    bytes-literal   = "#b[" { hex-pair } "]" ;
    hex-pair        = hex-digit, hex-digit ;
    hex-digit       = digit | "a" | "b" | "c" | "d" | "e" | "f" ;

    int-literal     = digit-run, int-suffix ;
    digit-run       = "0" | non-zero-digit, { digit } ;
    int-suffix      = "i32" | "i64" | "u32" | "u64" ;

    float-literal   = digit-run, ".", digit-run, [ exponent ], float-suffix ;
    exponent        = ( "e" | "E" ), [ "+" | "-" ], digit-run ;
    float-suffix    = "f32" | "f64" ;

    string          = '"', { string-char | escape }, '"' ;
    escape          = "\\" | '\"' | "\n" | "\t" | "\r" | unicode-escape ;
    unicode-escape  = "\u{", { hex-digit }, "}" ;

    symbol          = name | qualified-name ;
    qualified-name  = name "/" name [ "/" name ] ;
    name            = ( lower | "_" ), { lower | digit | "-" | "_" } ;
    keyword         = ":", name ;

    (* Whitespace and comments *)

    comment         = ";;", { any-char-except-LF }, [ LF ] ;

Unambiguity notes:

- The head symbol of every parenthesized form is drawn from the reserved table of Section 4.1, so
  the productions for `let`, `if`, `match`, `loop`, `recur`, `do`, `try`, and `symbol` never
  overlap.
- Inside a `type`, the first token after `(` is one of the reserved type heads, so type and
  expression productions never overlap.
- `->` and `!` are not `name` tokens, so they cannot be confused with symbols.
- `#` starts only `#t`, `#f`, `#unit`, or `#b`. No other dispatch is legal.

## 6. Canonical Example Program

The following is a small, complete, valid Drogen v0.1 module. It demonstrates the `module` form,
`def-const`, `def-fn`, the `pure` effect, `let`, `if`, and explicitly typed integer literals. It
uses only constructs defined in this document, contains no comments, and has one canonical layout.

    (module drogen-example/choice
      (version "0.1")
      (exports choose)
      (imports)
      (def-const Limit i32 42i32)
      (def-fn choose ((pick-big bool) (n i32)) -> i32 ! (pure)
        (let [(base i32 Limit) (small i32 1i32)]
          (if pick-big base small))))

Walkthrough:

- `(version "0.1")`, `(exports choose)`, and `(imports)` are the mandatory header elements.
- `Limit` is a module-level constant of type `i32` with a `pure` initializer.
- `choose` declares both parameter types, the return type `i32`, and the effect set `! (pure)`.
- The `let` is sequential and every binding writes its type. The `let` body is a single `if`.
- The `if` condition is the `bool` parameter, and both branches have type `i32`.

This example has not been executed by any tool, because no reader or type checker exists yet.

## 7. Non-Goals in v0.1 and Related Specifications

Specified in other documents:

- The stable diagnostic catalog, code list, and structured diagnostic encoding
  (`docs/DIAGNOSTICS.md`, issue #4).
- Hygienic macros (`macro`, `mac` namespaces) and expansion rules (`docs/MACROS.md`,
  issue #6).
- Typed Core IR, its invariants, and the lowering from surface syntax (`docs/CORE_IR.md`,
  issue #7).
- The WebAssembly backend (`docs/BACKEND_WASM.md`, issue #9).
- The native C99 backend (`docs/BACKEND_NATIVE.md`, issue #10).
- The deterministic memory layout and ABI (`docs/ABI.md`, issue #68).
- The effect lattice and the `fs` and `env` host shims (`docs/CAPABILITIES.md`,
  issues #74 and #75).
- Deterministic foreign declarations (`docs/FFI.md`, issue #76).
- Package manifests and lockfiles (`docs/PACKAGES.md`, issue #102).
- The self-hosting bootstrap (`docs/SELF_HOSTING.md`, issue #84).
- Deterministic structured concurrency (`docs/CONCURRENCY.md`, issue #95).

Not in this version at all:

- Recursive and mutually recursive types.
- Subtyping and inheritance hierarchies.
- Modules as first-class values, and module-private visibility beyond `exports`.
- Arithmetic, comparison, and conversion core functions. These are required by any real program and
  are specified separately; v0.1 defines only the surface grammar, the type and effect system, and
  the elimination forms above.
- Concurrency, closures, and reference types. Concurrency is specified in
  [CONCURRENCY.md](CONCURRENCY.md) and is not implemented; closures are tracked by issue #88
  and are not merged.
- Any incremental or streaming evaluation model.
- `i8` and `u8` as scalar types, and the `region`, `region-push`, and `region-pop` arenas of
  `docs/ABI.md` section 3.3.

Implemented beyond the v0.1 surface: parametric generics with deterministic monomorphization
(`src/generics.lisp`, issue #87), explicit traits, implementations, bounded generics, and
cross-module coherence (`src/traits.lisp`, issue #173, section 4.12), dynamic trait objects
and deterministic fat-pointer vtables (`(dyn Trait)`, `(to-dyn ...)`, `(dyn-call ...)`,
issue #174, `docs/DYN_TRAITS.md`), explicit associated
functions and the qualified `Type/method` syntax (`src/assoc-fn.lisp`, issue #175,
section 4.11), the aggregate types
`struct`, `array`, `enum`, `opt`, and `res`, the `str` and byte `slice` views, first-class
function references, `def-extern`, `def-const` and `def-global`, executable contract
clauses, and multi-module `imports`.

## 8. Conformance

A conforming Drogen v0.1 tool:

1. MUST accept every module that satisfies this specification.
2. MUST reject every module that violates it, with a structured diagnostic carrying a stable code
   and a canonical AST span.
3. MUST format every accepted module into the canonical layout of Section 2.7.
4. MUST compute the canonical AST hash of Section 2.7 deterministically, so that identical inputs
   produce byte-identical output.

### 8.1 Optional fuel metering

A conforming driver MAY offer an optional deterministic fuel budget, written `drogen build
--max-fuel <N>` and `drogen run --max-fuel <N>` (issue #96). A metered build declares one mutable
budget that starts at `N`, charges one unit of fuel at the entry of every function body and at
the head of every loop body, and traps deterministically through the trap of its backend,
WebAssembly `unreachable` and C99 `drg_trap`, when the budget is spent. A program that does not
terminate on its own therefore always stops instead of hanging, and the point where it stops
depends only on the source and on `N`.

Metering is required to be the only observable difference. A program that fits inside its budget
returns exactly the result the unmetered build returns, in the same order, on both backends, and
a build without `--max-fuel` MUST emit the byte-identical artifact the same build emitted before
metering existed. A budget MUST be a positive integer; `0` and any other value are a usage error.
