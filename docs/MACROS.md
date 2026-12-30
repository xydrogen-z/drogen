# Drogen Hygienic Macro Expansion Specification

**Version:** 0.1
**Status:** Implemented (v0.1) in `src/expander/expander.lisp` for the subset listed in
section 9; the remaining rules of this document are still planned. Section 9 is the
normative record of what the shipped expander actually does.
**License:** `AGPL-3.0-or-later` (SPDX identifier). This document is an original
cleanroom work product written for the Drogen project and is distributed under the same
license as the rest of the repository. See `LICENSE`.
**Issue:** #6 (Specify deterministic hygienic macro expansion model), implemented for the
v0.1 subset by issue #24.

## Abstract

This document defines the Drogen macro expansion model: the declaration form, the
hygiene mechanism, the expansion order and limits, the machine-readable expansion trace,
and the determinism contract. The model is designed for automated consumers. An AI agent
must be able to read a macro declaration, predict its exact expansion, and dump the
expansion trace as structured data without parsing prose.

The model is deliberately small. It uses lexical marks and scope sets rather than
symbol renaming heuristics, it forbids implicit variable capture outright, and it makes
every expansion step observable. Related documents: `docs/SPEC.md` for the surface
syntax and `docs/DIAGNOSTICS.md` for the diagnostic envelope and error code registry.

## 1. Goals and Invariants

### 1.1 Zero hidden variable capture

Hygiene is lexical and is the default. A binding introduced by a macro template never
captures a reference written by the caller, and a caller binding never captures a
reference introduced by a macro template. There is no unhygienic `defmacro` form and no
flag that turns hygiene off by default.

Intentional capture is expressed by naming the captured identifier as a macro parameter
and passing it explicitly from the call site. Capture is therefore visible in the source
at the call site, never an accident of the template. Any expansion that would produce a
capture the source did not ask for is rejected with `DRG-E2003` (see section 4.3).

### 1.2 Fully deterministic expansion

Expansion is a pure compile-time function of the validated module AST and the imported
macro signatures. During expansion a macro may not:

- perform I/O of any kind,
- read the clock, the environment, or the file system,
- consume randomness or an unreseeded counter,
- depend on hash-table iteration order, locale, or process identity,
- read or write mutable state shared between expansions.

The only state the expander carries is the deterministic invocation counter of section
3.1 and the deterministic step and depth counters of section 4.2.

### 1.3 Bounded termination

Expansion is bounded by two fixed limits that live in the specification, not in host
configuration:

| Limit | Default | Meaning |
| --- | --- | --- |
| `max_depth` | `64` | Maximum nesting depth of recursive expansion below one top-level form. |
| `max_steps` | `4096` | Maximum total expansion steps for one module. |

Exceeding either limit aborts expansion and emits `DRG-E2002`. The values are fixed for
version `0.1` of this specification so that two runs of the same compiler agree. A
future version that changes them must bump the schema version of the trace (section 7).

### 1.4 Inspectable expansion output

Every expansion produces two artifacts: the expanded AST and a trace (section 5). Both
are always available. An agent can request the expanded module, the trace, or both, and
the answer is the same bytes every time. The expander has no hidden intermediate state
that is not reachable from the trace.

### 1.5 Scope

This document specifies macro declarations, the hygiene model, expansion order, limits,
the trace format, and the determinism contract. It does not specify the grammar of the
surface syntax (owned by `docs/SPEC.md`), the diagnostic envelope (owned by
`docs/DIAGNOSTICS.md`), or the type and effect checking that runs after expansion.

## 2. Macro Declaration Form (v0.1)

### 2.1 Surface form

```
(def-macro name (param ...)
  (rule (pattern template) ...))
```

- `name` is a symbol in the `macro` namespace, written in kebab-case lowercase ASCII.
- `(param ...)` lists the macro parameters. A parameter is a bare symbol. Parameters are
  the only positions from which caller identifiers may reach a template, which is what
  makes intentional capture explicit (section 3.6).
- Each `rule` is a list of one or more `(pattern template)` pairs, tried in written
  order. The first pattern that matches the invocation wins; if none matches, the form is
  reported as `DRG-E2001` with `context.reason` set to `no-matching-rule`.

Every `def-macro` is a top-level declaration of a module and MUST appear before the first
use of the macro in that module.

### 2.2 Input and output are AST, never text

A macro operates strictly on validated canonical AST nodes produced by the reader and the
validator. It never receives raw bytes, characters, tokens, or source strings, and it
never returns them. A template is an AST node with holes occupied by pattern variables.

Consequences that are part of the contract:

- A macro cannot inspect whitespace, comments, or line layout, so formatting of the
  source can never change the meaning of an expansion.
- Positions are preserved as `span` values attached to AST nodes. The expander
  re-anchors template nodes to the invocation `span` (section 5.2) and never synthesizes
  a path or a filename.
- A macro cannot read the rest of the module, other modules, or the file system. Its
  whole input is the invocation form plus the values bound by its own pattern.

### 2.3 Rule shape

A pattern is a canonical S-expression pattern over AST nodes with three kinds of slot:

| Slot | Form | Binds |
| --- | --- | --- |
| Literal | any AST node written as itself | nothing; must match structurally |
| Pattern variable | a symbol listed in `(param ...)` | the matched AST node, unmarked |
| Nested pattern | a list | recursively matched element by element |

A template is a canonical S-expression in which pattern variables are replaced by the
AST nodes captured by the pattern and every other symbol is a template identifier
(section 3.2).

### 2.4 Reserved namespace

`docs/SPEC.md` reserves the `macro` and `mac` head namespaces for this issue. `def-macro`
binds a name in the `macro` namespace. A module MUST NOT bind the same name as both a
macro and a `def-fn`, `def-const`, or `def-type`. Duplicate macro names in one module are
an error, as are duplicate declaration names generally.

## 3. Hygiene Model

### 3.1 Marks

Every macro invocation introduces exactly one fresh mark. A mark is written `m#N` where
`N` is a positive decimal integer taken from a monotonic counter maintained per module by
the expander.

- The counter starts at `1` for every module and is incremented once per macro invocation.
- Marks are never derived from time, the process, the host, a random number generator, or
  a memory address. Two runs over the same module produce the same marks in the same
  order.
- The tuple `(mark, invocation)` is unique within a module, so the trace of section 5
  identifies an invocation unambiguously.

### 3.2 Scope sets

Every identifier in the expanded AST is an identifier plus a set of marks, called its
scope set. The scope set starts empty for every identifier written directly in the
module source.

- Identifiers inserted by a template receive the mark of the invocation that produced
  them, added to whatever scope set they already carry.
- A pattern variable that stands for a caller AST node is substituted unchanged; the
  marks of the caller node are not modified. Caller identifiers therefore never inherit
  the macro's mark.
- Mark sets are maintained as byte-wise ascending sorted lists of mark strings with no
  duplicates, so equality and serialization are total and order-independent.

### 3.3 Resolution rule

Let `F` be a reference identifier and `B` a candidate binding identifier in the same
lexical scope chain. `F` resolves to `B` if and only if the two scope sets are equal:

```
resolve(F, B)  <=>  marks(F) == marks(B)  and  name(F) == name(B)  and  B is nearest
```

The nearest enclosing candidate with equal name and equal mark set wins. If no candidate
has an equal mark set, the reference is unbound and is reported later by `DRG-E3001`
(section 4.3 of `docs/DIAGNOSTICS.md`). The expander never "fixes up" a reference by
guessing a binding.

The rule governs lexical bindings only: `def-fn` parameters, `let` bindings, `match`
pattern bindings, and the bindings a template creates. Top-level names of the module and
of imported modules resolve by name alone, ignoring marks, because they are not subject
to capture and a macro template must be able to call them. Marks are still recorded on
template identifiers that name top-level symbols, so the trace shows them.

Because a template binding carries the invocation mark and a caller reference does not,
the two can never resolve to each other. This is the whole of the hygiene guarantee: no
renaming tables, no symbol-mangling heuristics, no post-pass capture search.

### 3.4 Rendering of marked identifiers

For readable traces a marked identifier is rendered as:

```
name@m#A,m#B
```

with the marks in ascending order and no spaces. An identifier whose scope set is empty
is rendered as its bare name. This rendering is a trace notation only; it is never
accepted as source and never emitted as source.

### 3.5 Deterministic gensym

When a macro needs a fresh binding identifier it MAY use the explicit form:

```
(gensym)
```

`(gensym)` is a built-in of the template language, not a reader syntax. It returns a
synthetic identifier derived only from the current invocation: the name is `g$N` with `N`
equal to the number of `(gensym)` calls already made in that invocation, counted from
`0`, and its scope set contains the invocation mark. The result is unique within the
module because marks are unique, and it is reproducible byte for byte.

`(gensym)` never accepts a prefix argument and never consults a global counter, so two
expansions of the same invocation always yield the same synthetic name.

### 3.6 No implicit capture, and the explicit opt-out

The following are forbidden and are reported as `DRG-E2003`:

- A template identifier that would resolve to a caller binding it does not legitimately
  own.
- A template binding that would capture a caller reference.
- A template that reuses a `(gensym)` identifier across invocations.
- A macro that binds a name equal to a caller-supplied pattern variable without that
  variable being substituted.

The supported way to capture is to declare a parameter and pass the identifier from the
call site. If a macro declares `(def-macro twice (target) ...)` and the caller writes
`(twice counter)`, then `target` is substituted with the caller's `counter` AST node,
marks included, and any binding the template creates around that node applies to the
caller's own binding. That is the explicit, visible opt-out. Nothing else is permitted.

## 4. Expansion Order and Limits

### 4.1 Order

Expansion is outer-first and strict left-to-right:

1. Walk the module's declarations in source order.
2. For each form, if the head symbol names a macro in scope, expand it first, recording a
   step. Only then walk the result, left to right, expanding any macro call produced by
   that step. This means macros are expanded before their generated subforms are visited.
3. If the head symbol names a `def-fn`, `def-const`, `def-type`, or a core special form
   from `docs/SPEC.md`, the form is not expanded; its children are walked left to right.
4. Walking order over a list is index order. No parallelism, no work queue, and no
   reordering by name or hash.

This order is part of the contract. The step number in the trace is the position of the
step in exactly this traversal.

### 4.2 Limits

- `depth` is the number of enclosing recursive expansions below the current top-level
  form. When a step would raise `depth` above `max_depth` (`64`), expansion stops and
  `DRG-E2002` is emitted.
- `steps` is the total number of recorded expansion steps for the module. When a step
  would raise `steps` above `max_steps` (`4096`), expansion stops and `DRG-E2002` is
  emitted.
- The counters are deterministic and appear in the trace as `steps[].step_id` and
  `steps[].depth`. A limit violation is reported once, with the offending step's `span`.

### 4.3 Diagnostics

Expansion-time failures use the codes registered in `docs/DIAGNOSTICS.md` section 4.2,
with `stage` set to `"expander"`.

| Code | Name | Condition in this model |
| --- | --- | --- |
| `DRG-E2001` | `unknown-macro` | The head symbol names no macro, function, or special form in scope, or no rule of the named macro matches. |
| `DRG-E2002` | `expansion-depth-limit` | `max_depth` or `max_steps` would be exceeded. |
| `DRG-E2003` | `hygiene-scope-violation` | An expansion would introduce or remove a binding in a way forbidden by section 3.6. |

`context` carries the machine-readable detail. For `DRG-E2001`: `macro` (the head
symbol), `reason` (`unknown-head` or `no-matching-rule`). For `DRG-E2002`: `limit`
(`max_depth` or `max_steps`), `limit_value`, `observed`. For `DRG-E2003`: `macro`,
`invocation_id`, `identifier`, `kind` (`template-binds-caller-name`,
`template-reference-escapes`, `reused-gensym`, or `unsubstituted-parameter`).

## 5. Inspectable Expansion Trace Format

### 5.1 JSON envelope

An expansion trace is a document with this envelope. Every step of section 4.1 adds one
element to `steps`, in order.

```json
{
  "schema_version": "0.1",
  "module": "demo",
  "status": "ok",
  "steps": []
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `schema_version` | string | Always `"0.1"` for this document. A consumer that does not recognize the major version refuses the document. |
| `module` | string | Module name from the `module` form. Never a path. |
| `status` | `"ok"` or `"error"` | `"error"` when any expander diagnostic was emitted, matching `docs/DIAGNOSTICS.md`. |
| `steps` | array | Expansion steps in traversal order. |

Each element of `steps` has exactly these members, in this order:

| Field | Type | Meaning |
| --- | --- | --- |
| `step_id` | integer | 1-based position of the step in traversal order. |
| `macro` | string | Macro name that produced the step. |
| `invocation_id` | integer | Value of the per-module invocation counter, equal to the `N` of the step's mark `m#N`. |
| `depth` | integer | Expansion depth of the step, counted from 1. |
| `span` | object | Location of the invocation form in the source, in the `span` shape of `docs/DIAGNOSTICS.md` section 2.3. |
| `before` | string | Canonical S-expression rendering of the invocation form. |
| `after` | string | Canonical S-expression rendering of the replacement, after marks are applied. |
| `marks_added` | array of string | Marks introduced by this step, ascending. |

Serialization rules follow `docs/DIAGNOSTICS.md` section 2.6: member order as listed,
two-space indentation, `\n` line endings, one trailing newline, no trailing whitespace.

### 5.2 Canonical S-expression mirror

The S-expression image of the trace is the lossless mirror of section 5.1, using the
mapping of `docs/DIAGNOSTICS.md` section 3.1: JSON member names become kebab-case symbols,
`null` becomes `nil`, and an empty array becomes `()`.

```
(macro-trace
  (schema-version "0.1")
  (module "demo")
  (status ok)
  (steps ((step-id 1) ...)))
```

### 5.2.1 Requesting a trace from the command line

The driver writes the trace document of section 5.1 or 5.2 on demand:

```
drogen expand <file> --trace --trace-format json
drogen expand <file> --trace --trace-format sexp
```

- `--trace` writes the trace first, then the expanded program. Without `--trace` the
  expanded program is written alone, with no trace of any kind.
- `--trace-format json` selects the JSON envelope of section 5.1, `--trace-format sexp`
  selects its S-expression mirror of section 5.2. Any other value is a usage error and
  exits with code `2`.
- When `--trace-format` is omitted the trace is written as S-expressions.
- The status of the emitted trace is `error` when the expansion reported a diagnostic and
  `ok` otherwise. A source that fails expansion still reports its diagnostics on stderr
  and exits with code `1`.
- The emitters are the pure functions `format-expansion-trace-json` and
  `format-expansion-trace-sexp`, so two runs over the same source produce identical
  bytes.

`before` and `after` are strings in both encodings, so the S-expression mirror never
re-parses expansion output and the trace stays readable by the standard Drogen reader.

### 5.3 Marked identifier rendering in trace text

Rendering inside `before` and `after` uses the notation of section 3.4: a template
identifier with mark set `{m#1}` named `tmp` is written `tmp@m#1`; a caller identifier
with an empty scope set named `tmp` is written `tmp`. Canonical rendering prints lists
with single spaces between elements, no space after `(`, and no space before `)`.

### 5.4 Worked example: `when-opt` with a caller variable named `tmp`

Macro declaration and call site, `src/demo.drg`:

```
(module demo
  (version "0.1")
  (exports main)
  (imports)
  (def-macro when-opt (scrut then)
    (rule
      ((when-opt scrut then)
       (match scrut
         ((some value) (let ((tmp value)) (+ tmp then)))
         (none 0)))))
  (def-fn main ((tmp i32)) -> i32 ! (pure)
    (when-opt (some 10) (+ tmp 1))))
```

The macro introduces a binding named `tmp`. The caller also has a binding named `tmp`,
the parameter of `main`, and its `then` argument mentions it. After expansion the two
never touch: the caller's `tmp` keeps the empty scope set and still resolves to the
`def-fn` parameter, and the macro's `tmp` carries `m#1` and resolves to the `let` it
belongs to. No renaming of the caller's source is needed and none happens.

Expansion trace, JSON:

```json
{
  "schema_version": "0.1",
  "module": "demo",
  "status": "ok",
  "steps": [
    {
      "step_id": 1,
      "macro": "when-opt",
      "invocation_id": 1,
      "depth": 1,
      "span": {
        "file": "src/demo.drg",
        "byte_start": 280,
        "byte_end": 310,
        "line_start": 12,
        "col_start": 5,
        "line_end": 12,
        "col_end": 35
      },
      "before": "(when-opt (some 10) (+ tmp 1))",
      "after": "(match@m#1 (some 10) ((some@m#1 value@m#1) (let@m#1 ((tmp@m#1 value@m#1)) (+@m#1 tmp@m#1 (+ tmp 1)))) (none@m#1 0))",
      "marks_added": ["m#1"]
    }
  ]
}
```

The same trace as canonical S-expressions:

```
(macro-trace
  (schema-version "0.1")
  (module "demo")
  (status ok)
  (steps
    ((step-id 1)
     (macro "when-opt")
     (invocation-id 1)
     (depth 1)
     (span (file "src/demo.drg")
           (byte-start 280)
           (byte-end 310)
           (line-start 12)
           (col-start 5)
           (line-end 12)
           (col-end 35))
     (before "(when-opt (some 10) (+ tmp 1))")
     (after "(match@m#1 (some 10) ((some@m#1 value@m#1) (let@m#1 ((tmp@m#1 value@m#1)) (+@m#1 tmp@m#1 (+ tmp 1)))) (none@m#1 0))")
     (marks-added ("m#1")))))
```

Reading of the step:

- `(some 10)` and `(+ tmp 1)` were substituted unchanged. They are caller AST and carry
  no mark.
- Every identifier written in the template carries `m#1`, including the binding
  `tmp@m#1`.
- `tmp@m#1` and `tmp` differ in scope set, so `resolve(tmp, tmp@m#1)` is false. The
  reference `tmp` inside `(+ tmp 1)` keeps resolving to the `main` parameter, and the
  reference `tmp@m#1` resolves to the `let` binding. Zero capture, and no
  `DRG-E2003` is emitted.
- `(def-macro ...)` itself produces no step. Only invocations do.

### 5.5 Trace invariants

- `steps` is empty for a module with no macro invocation, and `status` is `"ok"`.
- `step_id` values are `1..n` with no gaps, in traversal order.
- `invocation_id` values are strictly increasing in traversal order.
- `marks_added` is `["m#N"]` with `N == invocation_id`, or `[]` when a step introduces no
  new mark. A step never removes a mark.
- `before` is exactly the rendering of the AST node as it stood before the step, and
  `after` is exactly the rendering of the replacement. Both parse under the standard
  Drogen reader after the `@m#N` suffixes are removed.
- Re-running the expander on the same module, with the same imported macro signatures,
  produces the byte-identical document.

## 6. Determinism and Caching

### 6.1 Determinism guarantee

Identical module source plus identical imported macro signatures always produce
byte-identical expanded AST and byte-identical trace output. This holds across machines,
runs, locales, file system layouts, and parallel schedules. The guarantee covers:

- The order of declarations and of expansion steps, fixed by section 4.1.
- The assigned marks and synthetic gensym names, fixed by sections 3.1 and 3.5.
- `span` values, which are UTF-8 byte offsets into the module source and never absolute
  paths.
- Serialization, fixed by section 5.1 and `docs/DIAGNOSTICS.md` section 2.6.

### 6.2 Cache key

An expansion result MAY be cached. The cache key is the tuple:

```
(schema_version, module_name, canonical_module_ast_digest, imported_macro_signatures)
```

where `canonical_module_ast_digest` is the digest of the canonical serialization of the
validated module AST and `imported_macro_signatures` is the ascending-sorted list of
imported macro declarations the module resolves against. Two things are excluded from
the key on purpose: wall-clock time and the environment. A cache hit must be
indistinguishable from a fresh expansion, including the trace.

### 6.3 No cross-module state

Marks and the step counter are per module and reset at each module boundary. Expansion
of one module never depends on the order in which other modules were expanded, so a
module's trace is stable whether it is compiled alone or as part of a larger build.

## 7. Compatibility and Versioning

- `schema_version` follows `MAJOR.MINOR`. This document specifies `0.1`.
- A minor bump may add optional members to a step or the envelope. Consumers ignore
  unknown members.
- A major bump is required if `max_depth`, `max_steps`, the resolution rule of section
  3.3, the mark format, the traversal order, or the serialization order changes.
- Error codes `DRG-E2001`, `DRG-E2002`, and `DRG-E2003` keep their meanings forever, per
  `docs/DIAGNOSTICS.md` section 6.1.

## 8. Non-goals for v0.1

- Reader macros, backquote-style templates, and any read-time sugar. The surface form has
  none of these, and the expander does not read them.
- Procedural macros that execute arbitrary code at compile time. The template-plus-rules
  language of section 2 is the whole macro language for this version.
- Macro-generated type declarations, effect annotations, or new declarations of any kind.
  v0.1 expands expression and declaration bodies only.
- Partial or incremental expansion exposed as a user-facing mode. The trace of section 5
  gives the same information.

## 9. Implementation status (v0.1)

The expander of issue #24 lives in `src/expander/expander.lisp` and is covered by
`tests/expander-tests.lisp`. It implements the v0.1 subset below; everything else in this
document stays planned.

Implemented:

- Public entry points `expand-module` and `expand-source`. Both return three values: the
expanded nodes, the expansion trace as a list of `expansion-step` records, and the
diagnostics of the expansion stage.
- `expansion-step` with the readers `expansion-step-step-id`, `expansion-step-macro`,
`expansion-step-invocation-id`, `expansion-step-span`, `expansion-step-before`,
`expansion-step-after`, and `expansion-step-marks-added`.
- The default limits of section 1.3, as `*default-max-macro-depth*` (64) and
`*default-max-macro-steps*` (4096).
- Declaration form `(def-macro name (param ...) body)`. Declarations are registered in the
module macro table and stripped from the expanded output.
- Invocation forms `(name arg ...)`, `(call-macro name arg ...)`, and
`(expand-macro name arg ...)`. The two explicit forms report `DRG-E2001` for a name with
no declaration in scope.
- Expansion order of section 4.1: outer first, strict left to right, before descending
into generated subforms.
- Hygiene by deterministic rename. Every identifier written in a template that names a
binding the template introduces through `(let ...)` is renamed to `name__m INVOCATION`,
where `INVOCATION` comes from the per module counter of section 3.1. Caller arguments are
substituted unchanged, so a caller variable of the same name is never captured.
- Deterministic `(gensym)` built-in of section 3.5, named `gINDEX__m INVOCATION`.
- Diagnostics `DRG-E2001`, `DRG-E2002`, and `DRG-E2003`, all with stage `"expander"`.
`DRG-E2002` stops all further expansion of the module.
- Byte identical output for the same module source: the trace, the expanded AST, and the
diagnostics of two runs are identical.

Implemented by issue #71:

- The `(rule (pattern template) ...)` clause language of section 2.1. A declaration is
`(def-macro name (param ...) (rule (pattern template) ...))` and carries one or more
clauses, tried in written order. The first pattern that matches the whole invocation form
`(name arg ...)` wins. A pattern symbol listed in `(param ...)` binds the matched node,
and every other pattern node is a literal that must match structurally. A pattern
variable that occurs twice must bind structurally equal nodes. A declaration whose
clauses all fail reports `DRG-E2001`. The legacy single body template
`(def-macro name (param ...) body)` keeps its positional substitution and its
`DRG-E2003` report for a missing argument.
- `expansion-step-depth`, the expansion depth of a step, counted from 1.
- The trace document of sections 5.1 and 5.2, written by `format-expansion-trace-json`
and `format-expansion-trace-sexp`, with the status wording of `docs/DIAGNOSTICS.md`
(`ok` or `error`), and the `--trace` / `--trace-format` options of `drogen expand`.

Planned, not implemented:

- Scope sets and the resolution rule of sections 3.2 and 3.3, and the `name@m#N` rendering
of section 3.4. The shipped expander renames introduced bindings instead of marking every
identifier, so traces show renamed identifiers, not marked ones.
- `context.reason` and the other `context` members of section 4.3. Diagnostics carry the
stable code, stage, span, expected, found, and message fields only.
- The expansion cache of section 6.2.

## 10. References

- [SPEC.md](SPEC.md): surface syntax, reserved symbols, and the macro namespace.
- [DIAGNOSTICS.md](DIAGNOSTICS.md): diagnostic envelope, span shape, and the error code
  registry used in section 4.3.
- [CLEANROOM.md](CLEANROOM.md): cleanroom rules this document follows.
- [ROADMAP.md](ROADMAP.md): issue sequence for the expander stage.
