# Drogen Structured Diagnostic Specification

**Version:** 0.2
**Status:** Implemented. Normative text plus the coverage matrix of section 4.8, which names
the `src/` emitter and the `tests/` assertion of every registered code. The serialization of
these records into the two canonical encodings is implemented in
`src/diagnostics-format.lisp`, see section 7, and every compiler stage of the pipeline
(`src/reader/`, `src/expander/`, `src/generics.lisp`, `src/lower/`, `src/checker/`,
`src/modules/loader.lisp`, both backends, `src/pkg.lisp`, `src/fix.lisp`, `src/cache.lisp`,
`src/sourcemap.lisp`) produces records in the one envelope of section 2.
**License:** `AGPL-3.0-or-later` (SPDX identifier). This document is an original
cleanroom work product written for the Drogen project and is distributed under the same
license as the rest of the repository. See `LICENSE`.
**Issue:** #4 (Define structured diagnostic and error schema for AI agents).

## Abstract

This document defines the canonical, machine-readable diagnostic format that every
Drogen compiler stage must emit. The format is designed so that an automated consumer
(AI agent, editor plugin, or CI job) can decide what to do without parsing English
prose. Two encodings are defined for the same logical record: canonical JSON and
canonical S-expressions. The mapping between them is exact and lossless.

## 1. Goals and Invariants

### 1.1 Machine-readable first

An automated consumer must never need to scrape or interpret prose to act on a
diagnostic. Everything an agent needs in order to repair a program is carried in typed
fields:

- `code` identifies the failure class unambiguously.
- `span` locates the source region that must change.
- `expected` and `found` describe the disagreement structurally.
- `repair_hint` carries an actionable, structured suggestion.
- `message` is a short factual summary for humans. It is never the only source of
  information, and no consumer may depend on its wording.

### 1.2 Determinism

The diagnostic list is sorted before it is serialized. The sort key is the tuple:

```
(file, byte_start, byte_end, code)
```

Comparison is byte-wise ascending on `file` and on `code`, and numeric ascending on
`byte_start` and `byte_end`. The sort is stable. Two runs of the compiler over
identical inputs, with identical flags, must produce byte-identical diagnostic output.
No timestamps, host names, process ids, absolute paths, or random identifiers appear
anywhere in the record.

`file` is always a repository-relative POSIX path using `/` separators. Absolute paths
are never emitted.

### 1.3 Versioned envelope

Every serialized diagnostic document is an envelope carrying `schema_version`. For this
document the value is the string `"0.1"`. A consumer that does not recognize the major
version (`0`) must refuse to interpret the document rather than guess.

### 1.4 Exact source spans

Every span carries both byte and line information so that no consumer needs to re-encode
the source:

- `byte_start` and `byte_end` are 0-based UTF-8 byte offsets into the file. `byte_start`
  is inclusive, `byte_end` is exclusive. An insertion point has
  `byte_start == byte_end`.
- `line_start`, `line_end` are 1-based line numbers.
- `col_start`, `col_end` are 1-based columns counted in Unicode scalar values from the
  first scalar value of the line.

### 1.5 Scope

This document specifies the diagnostic envelope, the per-diagnostic record, the two
canonical encodings, and the initial error code registry. It does not specify the
compiler pipeline, the language grammar, or the repair engine that consumes
`repair_hint`.

## 2. Canonical JSON Schema

### 2.1 Envelope shape

```json
{
  "schema_version": "0.1",
  "status": "error",
  "diagnostics": []
}
```

`status` is `"ok"` when `diagnostics` contains no record with `severity` equal to
`"error"`, and `"error"` otherwise. `status` is redundant with the record list by
design: it lets a consumer short-circuit without scanning. The computed status is
`error` exactly when section 1.2's sort over the record list has at least one record
of severity `error`; `src/diagnostics-format.lisp` implements this rule.

### 2.2 Diagnostic record fields

Each element of `diagnostics` is an object with exactly the following members.

| Field | Type | Required | Meaning |
| --- | --- | --- | --- |
| `severity` | `"error" \| "warning" \| "info"` | yes | Severity class. |
| `code` | string | yes | Stable identifier, see section 4. |
| `stage` | `"reader" \| "expander" \| "generics" \| "traits" \| "assoc" \| "ir" \| "checker" \| "backend-wasm" \| "backend-native" \| "bindgen"` | yes | Emitting stage. |
| `span` | object | yes | Source location, see 2.3. |
| `expected` | string \| array of string \| `null` | yes | What the compiler required, or `null` when not applicable. |
| `found` | string \| array of string \| `null` | yes | What the compiler observed, or `null` when not applicable. |
| `message` | string | yes | Concise factual summary. No conversational prose, no ellipsis, no apology, no suggested reading. |
| `context` | object | yes | Structured key/value map. Keys are snake_case ASCII symbols. Values are strings, numbers, booleans, or arrays of those. An empty object is legal. |
| `repair_hint` | object \| `null` | yes | Structured actionable hint, see 2.4. `null` when no repair is known. |

`expected` and `found` are arrays of strings when the disagreement involves an ordered
list of tokens or types (for example a declared effect set). They are strings when a
single description suffices, and `null` when the field is meaningless for the code.

### 2.3 `span`

`span` is an object with exactly these members: `file` (non-empty string),
`byte_start`, `byte_end`, `line_start`, `col_start`, `line_end`, `col_end` (integers,
with `byte_start >= 0`, `byte_end >= byte_start`, and line and column values `>= 1`).

### 2.4 `repair_hint`

`repair_hint` is an object with exactly these members:

| Field | Type | Required | Meaning |
| --- | --- | --- | --- |
| `kind` | `"insert" \| "replace" \| "rewrite" \| "add-declaration" \| "none"` | yes | Category of the suggested change. |
| `summary` | string | yes | One factual sentence describing the change. |
| `edits` | array of object | no | Concrete source edits. Omit or use an empty array when the hint is not mechanical. |

Each element of `edits` has exactly two members:

- `span`: a `span` object as defined in 2.3, using the same coordinate space.
- `replacement`: a string. Byte content to insert at `span` (which covers the text to be
  removed, so a pure insertion is expressed with `byte_start == byte_end`).

Edits within one `repair_hint` are non-overlapping and are applied simultaneously
against the original source, not sequentially.

#### 2.4.1 Edits populated in v0.1

The `edits` member is optional, and a stage fills it only when a mechanical repair is
known. Today three repairs carry concrete edits. The repair engine of `src/fix.lisp`
consumes them and is driven by the `drogen fix <file> [--apply] [--format json|sexp|text]`
subcommand, which prints the diagnostic envelope of section 2 in `json` mode and applies
the edits of one record only when they do not overlap any other edit.

- `DRG-E1005`, a numeric literal without a width suffix. The reader attaches one
  `insert` edit whose zero width span sits at the end of the literal and whose
  `replacement` is the suffix that makes it valid: `i32` for an integer body and `f64`
  for a float body. A literal that no single suffix repairs carries no edit.
- `DRG-E3004`, an effect that a function does not declare. The checker record carries a
  prose hint; `src/fix.lisp` computes the one edit that adds the missing tag to the
  effect set of the innermost function form covering the span of the record.
  `drogen fix` reports that record with a structured `insert` or `replace` hint whose
  `edits` member holds the computed edit. A `pure` clause is repaired by replacing the
  `pure` tag with the missing tags, since `pure` may not be combined with another tag;
  any other clause receives the tags after its last declared tag. The repairs of one
  effect set are merged into one edit, and the tags are written in the canonical order
  `alloc`, `io`, `ffi`, `panic`.
- Canonical formatting drift. When a unit reads and checks clean and the canonical
  printing of its AST differs from the source text, `drogen fix` offers one `rewrite`
  edit that replaces the whole unit with the canonical printing used by `drogen format`.
  The canonical printing drops comments, so the rewrite is offered only for a unit that
  is already clean.

A source is never partly rewritten. An edit whose span does not resolve, two edits whose
ranges intersect, and two zero width insertions at one point are all rejected, and the
input text is returned unchanged.

### 2.5 Formal JSON Schema (draft 2020-12)

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "urn:drogen:schema:diagnostics:0.1",
  "title": "Drogen Structured Diagnostic Envelope",
  "type": "object",
  "required": ["schema_version", "status", "diagnostics"],
  "additionalProperties": false,
  "properties": {
    "schema_version": {
      "const": "0.1"
    },
    "status": {
      "enum": ["ok", "error"]
    },
    "diagnostics": {
      "type": "array",
      "items": {
        "$ref": "#/$defs/diagnostic"
      }
    }
  },
  "$defs": {
    "span": {
      "type": "object",
      "required": [
        "file",
        "byte_start",
        "byte_end",
        "line_start",
        "col_start",
        "line_end",
        "col_end"
      ],
      "additionalProperties": false,
      "properties": {
        "file": {
          "type": "string",
          "minLength": 1,
          "description": "Repository-relative POSIX path."
        },
        "byte_start": {
          "type": "integer",
          "minimum": 0,
          "description": "0-based inclusive UTF-8 byte offset."
        },
        "byte_end": {
          "type": "integer",
          "minimum": 0,
          "description": "0-based exclusive UTF-8 byte offset."
        },
        "line_start": {
          "type": "integer",
          "minimum": 1
        },
        "col_start": {
          "type": "integer",
          "minimum": 1
        },
        "line_end": {
          "type": "integer",
          "minimum": 1
        },
        "col_end": {
          "type": "integer",
          "minimum": 1
        }
      }
    },
    "detail": {
      "oneOf": [
        {
          "type": "string"
        },
        {
          "type": "array",
          "items": {
            "type": "string"
          }
        },
        {
          "type": "null"
        }
      ]
    },
    "context_value": {
      "oneOf": [
        {
          "type": "string"
        },
        {
          "type": "number"
        },
        {
          "type": "boolean"
        },
        {
          "type": "array",
          "items": {
            "type": ["string", "number", "boolean"]
          }
        }
      ]
    },
    "edit": {
      "type": "object",
      "required": ["span", "replacement"],
      "additionalProperties": false,
      "properties": {
        "span": {
          "$ref": "#/$defs/span"
        },
        "replacement": {
          "type": "string"
        }
      }
    },
    "repair_hint": {
      "type": "object",
      "required": ["kind", "summary"],
      "additionalProperties": false,
      "properties": {
        "kind": {
          "enum": ["insert", "replace", "rewrite", "add-declaration", "none"]
        },
        "summary": {
          "type": "string",
          "minLength": 1
        },
        "edits": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/edit"
          }
        }
      }
    },
    "diagnostic": {
      "type": "object",
      "required": [
        "severity",
        "code",
        "stage",
        "span",
        "expected",
        "found",
        "message",
        "context",
        "repair_hint"
      ],
      "additionalProperties": false,
      "properties": {
        "severity": {
          "enum": ["error", "warning", "info"]
        },
        "code": {
          "type": "string",
          "pattern": "^DRG-(E|W)[0-9]{4}$"
        },
        "stage": {
          "enum": [
            "reader",
            "expander",
            "ir",
            "checker",
            "backend-wasm",
            "backend-native",
            "bindgen"
          ]
        },
        "span": {
          "$ref": "#/$defs/span"
        },
        "expected": {
          "$ref": "#/$defs/detail"
        },
        "found": {
          "$ref": "#/$defs/detail"
        },
        "message": {
          "type": "string",
          "minLength": 1
        },
        "context": {
          "type": "object",
          "additionalProperties": {
            "$ref": "#/$defs/context_value"
          }
        },
        "repair_hint": {
          "oneOf": [
            {
              "$ref": "#/$defs/repair_hint"
            },
            {
              "type": "null"
            }
          ]
        }
      }
    }
  }
}
```

### 2.6 Canonical serialization rules for JSON

- Member order is exactly the order given above (`schema_version`, `status`,
  `diagnostics`; and within a diagnostic: `severity`, `code`, `stage`, `span`,
  `expected`, `found`, `message`, `context`, `repair_hint`).
- `context` members are serialized in byte-wise ascending key order.
- Indentation is two spaces, line endings are `\n`, and the document ends with a single
  `\n`. No trailing whitespace.
- Non-ASCII characters are emitted as UTF-8, not as `\u` escapes, except where escaping
  is required by JSON.

## 3. Canonical S-Expression Schema

Drogen is a Lisp. Diagnostic-bearing tooling written in Drogen (and Lisp-based agents)
must be able to consume diagnostics directly, without embedding a JSON parser. Every
JSON document described in section 2 therefore has exactly one canonical S-expression
image, and the mapping is bijective.

### 3.1 Lexical conventions

- A JSON object becomes a parenthesized list of `(key value)` pairs. The key is a bare
  symbol derived from the JSON member name by replacing `_` with `-`.
- A JSON array becomes a parenthesized list of its elements, without keys.
- A JSON string becomes a double-quoted string using the escapes `\"`, `\`, `\n`,
  `\t`, `\r`, and `\uXXXX` for other control characters. Non-ASCII characters appear
  literally as UTF-8.
- A JSON number becomes a bare base-10 integer, or a decimal number when fractional.
- A JSON boolean becomes the bare symbol `true` or `false`.
- JSON `null` becomes the bare symbol `nil`.
- A JSON enum value that is a string is written as a string, with one exception: the
  `severity`, `stage`, and `repair_hint.kind` values are written as bare symbols,
  because they are drawn from a closed set of ASCII identifiers.

### 3.2 Envelope form

```
(diagnostics
  (schema-version "0.1")
  (status error)
  (diagnostic
    (severity error)
    (code "DRG-E1005")
    (stage reader)
    (span (file "src/main.drg")
          (byte-start 27)
          (byte-end 31)
          (line-start 2)
          (col-start 6)
          (line-end 2)
          (col-end 10))
    (expected ("integer" "width-suffix"))
    (found "integer-literal-without-suffix")
    (message "Integer literal requires an explicit width suffix.")
    (context (literal "1234"))
    (repair-hint
      (kind insert)
      (summary "Append an explicit width suffix such as i32 or u64.")
      (edits
        ((span (file "src/main.drg")
               (byte-start 31)
               (byte-end 31)
               (line-start 2)
               (col-start 10)
               (line-end 2)
               (col-end 10))
         (replacement "i32"))))))
```

### 3.3 Additional S-expression rules

- The member order inside every list is identical to the JSON member order of 2.6. The
  S-expression is a nameless mirror of the JSON, not a reordering.
- `status` and `severity` are symbols whose names match the JSON strings. `value` of an
  edit and every symbol in `context` are written the same way the JSON is written.
- `nil` is used wherever the JSON value is `null`, including `expected`, `found`, and
  `repair_hint`.
- An empty JSON array is written `()`. An empty JSON object is written `()`.
- The reader must accept the document with the standard Drogen reader; no reader
  extension, no `#.` evaluation, and no implementation-specific package prefixes appear.
- Whitespace between forms is not significant to the reader, but the canonical
  serializer indents two spaces per nesting level, exactly as shown.

## 4. Initial Stable Error Code Registry (v0.1)

Codes are ASCII strings matching `^DRG-(E|W)[0-9]{4}$`. The thousand digit identifies the
subsystem: `0` unspecified default, `1` reader, `2` expander, `3` IR and checker,
`4` backend, `5` packaging, `6` modules, `7` header bindgen. `E` codes are errors; `W`
codes are warnings, and `DRG-W7001` of section 4.6.2 is the only one registered.

### 4.0 Unspecified (`stage`: any)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E0000` | `unspecified-diagnostic` | No registered code was supplied for the record. |

`DRG-E0000` is the fallback code of the diagnostic record constructor in
`src/diagnostics.lisp`: both the `diagnostic` structure slot and the `make-diagnostic`
keyword default `:code` to `"DRG-E0000"`. The code exists so that a record built without
an explicit code is still a well formed record that satisfies the section 2.5 schema
pattern. Every compiler stage is expected to pass an explicit registered code; a record
that carries `DRG-E0000` marks a producer that did not name its failure class. It is a
registered code like any other and is never reassigned to a different meaning. The stage
of such a record is whatever stage the producer set, because `DRG-E0000` says nothing
about the subsystem.

### 4.1 Reader (`stage`: `reader`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E1001` | `invalid-utf8` | Source bytes are not well-formed UTF-8. |
| `DRG-E1002` | `unexpected-eof` | Input ends inside a form or literal. |
| `DRG-E1003` | `mismatched-delimiter` | A closing delimiter does not match the open one. |
| `DRG-E1004` | `disallowed-reader-macro` | A reader macro is not part of the accepted surface. |
| `DRG-E1005` | `invalid-numeric-literal` | Numeric literal is malformed or lacks a required width suffix. |
| `DRG-E1006` | `unknown-escape-sequence` | String literal contains an unsupported escape. |

### 4.2 Expander (`stage`: `expander`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E2001` | `unknown-macro` | Head symbol names no macro or function in scope. |
| `DRG-E2002` | `expansion-depth-limit` | Macro expansion exceeded the fixed depth limit. |
| `DRG-E2003` | `hygiene-scope-violation` | Expansion referenced or introduced a binding that violates hygiene. |

### 4.3 IR and checker (`stage`: `ir` or `checker`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E3001` | `unbound-symbol` | Reference to a symbol with no binding in scope. |
| `DRG-E3002` | `arity-mismatch` | Call supplies the wrong number of arguments. |
| `DRG-E3003` | `type-mismatch` | Value of one type is used where another is required. |
| `DRG-E3004` | `undeclared-effect` | Call requires an effect that the enclosing declaration does not declare. |
| `DRG-E3005` | `non-exhaustive-match` | `match` does not cover every value of the scrutinee type. |
| `DRG-E3006` | `invalid-recur-target` | `recur` does not target an enclosing recurrable loop or function. |
| `DRG-E3020` | `non-send-capture` | A value of class neither crosses the `thread-spawn` boundary or is captured by a closure reachable from a thread entry. |
| `DRG-E3021` | `non-send-address` | A value with linear-memory address provenance is passed as the `arg` operand of `thread-spawn`. |
| `DRG-E3022` | `unguarded-shared-global` | A thread-reachable function accesses a mutable global without holding its guard, or nests `with-lock` on an already-held mutex. |
| `DRG-E3023` | `non-shareable-guard` | A guarded global carries a non-shareable or owning payload, or names a guard that is not an `i32` mutex handle global. |
| `DRG-E3024` | `bad-thread-entry` | The entry operand of `thread-spawn` is not a literal `i32` index inside the module's `(thread-entries ...)` table. |
| `DRG-E3031` | `non-sendable-payload` | A channel payload or actor spawn argument has a non-sendable type, or an actor entry returns an address into its private arena. |
| `DRG-E3032` | `endpoint-misuse` | A channel endpoint is reused after close, used with the wrong endpoint kind, or created with a capacity outside `1..64`. |
| `DRG-E3033` | `endpoint-escape` | A channel endpoint or actor handle escapes its owning scope via return, global storage, or closure capture. |
| `DRG-E3034` | `self-reference` | An actor calls `actor-stop` or `actor-join` on its own handle. |
| `DRG-E3035` | `bad-actor-entry` | The entry operand of `actor-spawn` is not a literal `i32` index inside the module's `(actor-entries ...)` table. |
| `DRG-E3036` | `nondeterministic-source` | An actor-reachable function calls a clock/timer, OS thread primitive, or `addr-of`. |

### 4.4 Backend (`stage`: `backend-wasm` or `backend-native`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E4001` | `unsupported-ir-node` | Backend has no lowering for an IR node it received. |
| `DRG-E4002` | `linear-memory-error` | Linear memory overflow or alignment violation. |
| `DRG-E4003` | `determinism-verification-failure` | Post-lowering verification could not prove determinism. |

### 4.5 Packaging (`stage`: `pkg`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E5001` | `missing-manifest` | The package root holds no readable `drogen.pkg.drg`. |
| `DRG-E5002` | `malformed-manifest` | The manifest is not the canonical `(pkg ...)` form of `docs/PACKAGES.md` section 2. |
| `DRG-E5003` | `missing-lockfile` | The package root holds no readable `drogen.lock`. |
| `DRG-E5004` | `malformed-lockfile` | The lockfile is not the canonical `(lock ...)` form of `docs/PACKAGES.md` section 3. |
| `DRG-E5005` | `unsafe-package-path` | A declared path is absolute or escapes the package root. |
| `DRG-E5006` | `missing-package-file` | A declared entrypoint or dependency is absent from the package root. |
| `DRG-E5007` | `hash-mismatch` | A recomputed SHA-256 digest differs from the digest the lockfile records. |
| `DRG-E5008` | `stale-lockfile` | The lockfile does not describe the manifest: another name, version, kind, revision, or a record the manifest never declares. |

### 4.6 Modules (`stage`: `modules`)

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E6001` | `missing-import` | An imported file is missing or unreadable. |
| `DRG-E6002` | `import-cycle` | The import graph contains a cycle. |
| `DRG-E6003` | `unexported-call` | A call names a function the target module does not export. |
| `DRG-E6004` | `ambiguous-import` | An unqualified call matches exports of several imported modules. |
| `DRG-E6005` | `malformed-import` | A file is not one module, or an import entry is malformed. |
| `DRG-E6006` | `link-collision` | Two linked modules declare the same type, function, or global name. |

### 4.6.1 Generics (`stage`: `generics`)

The monomorphization pass of `src/generics.lisp` (and the cross-module generic pass of
`src/modules/loader.lisp`) emits its diagnostics with the stage `generics` (or `modules`
at the cross-module boundary):

| Code | Condition |
| --- | --- |
| `DRG-E3002` | A same-module generic instantiation names a number of type arguments other than the number of type parameters of the declaration. |
| `DRG-E3003` | A generic declaration is malformed, declares a repeated/non-lowercase/reserved type parameter, or redeclares a name; a type argument list is empty or holds a non symbol; a type argument is not a concrete type name of the module; an instantiation names a declaration that is not generic; a closure captures a generic declaration or mismatches its enclosing binding type; or match arms mix instantiations. |
| `DRG-E3011` | `generic-instantiation-depth-limit`: instantiation chain exceeds the fixed depth limit of 32. |
| `DRG-E3012` | `generic-instantiation-budget`: reachable specialization count exceeds 1024 or a growing recursive instantiation cycle is detected. |
| `DRG-E3013` | `generic-name-collision`: a specialization name collides with a declared name, or a declared name contains the reserved `__` separator in a module with generics. |
| `DRG-E3014` | `generic-type-variable-unbound`: a generic type parameter is used outside the declaration that binds it. |
| `DRG-E3015` | `generic-boundary-arity`: a cross-module generic instantiation supplies the wrong number of type arguments. |
| `DRG-E3017` | `generic-recursive-layout`: a generic `def-enum` or `def-struct` directly references its own instantiation at the same type-argument vector. |

### 4.6.2 Header bindgen (`stage`: `bindgen`)

The C header binding generator of `src/bindgen.lisp` emits its records with the stage
`bindgen` and the codes registered by #183 (docs/BINDGEN.md section 2.4):

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E7001` | `header-unreadable` | The header path is missing or unreadable. |
| `DRG-E7002` | `malformed-c-declaration` | A C token or declaration is malformed, including an unterminated comment or a mismatched brace. |
| `DRG-E7003` | `unsupported-c-construct` | A declaration uses a construct that docs/BINDGEN.md section 2.3 does not accept, so it is skipped. |
| `DRG-E7004` | `unsupported-boundary-type` | A declaration uses a type that no boundary type of docs/FFI.md section 2 can express. |
| `DRG-E7005` | `bindgen-name-collision` | Two declarations would generate the same Drogen name. |
| `DRG-W7001` | `narrow-width-widened` | A 16 bit signed C type is widened to `i32` by docs/BINDGEN.md section 3.2, with a note. |

The one warning code, `DRG-W7001`, is a note rather than a refusal: the declaration is
still emitted, and only a record of severity `error` makes the command exit 1.

### 4.6.3 Associated functions (`stage`: `assoc`)

The associated function elaboration pass of `src/assoc-fn.lisp` emits its records with the
stage `assoc` and the codes registered by #175 (docs/ASSOCIATED_FUNCTIONS.md section 5):

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E8001` | `missing-associated-function` | A qualified call or an export entry names a type that exists in the qualifier namespace and a member name its impl set does not declare. |
| `DRG-E8002` | `ambiguous-associated-function` | Two members of one type share a name, or a qualifier is both a type name of this module and an import alias. |
| `DRG-E8003` | `invalid-impl-target` | An `impl` target is not an allowed kind, a member is not a `def-fn`, a member is named by a reserved symbol, or a three-segment call names a type the target module does not export. |
| `DRG-E8004` | `impl-self-convention` | A member binds `self` in a position other than the first parameter, binds it twice, or declares it with a type other than the receiver type of the target. |
| `DRG-E8005` | `associated-generic-mismatch` | A qualified call of a generic member supplies the wrong number of type arguments, or applies a type-argument list to a member that declares no type parameter. |

A qualifier that names no type of this module and no import alias keeps the registered code
`DRG-E3001`, and a call of an associated function that the target module does not export
keeps the registered code `DRG-E6003`.

### 4.6.4 Traits (`stage`: `traits`)

The trait and bounded generic pass of `src/traits.lisp` (and the cross-module coherence
check in `src/modules/loader.lisp`) emits its diagnostics with the stage `traits` and the
shared checker codes:

| Code | Condition |
| --- | --- |
| `DRG-E3003` | A `def-trait` or `def-impl` is malformed, omits a method or effect set, declares a duplicate or reserved name, fails signature matching, targets an unknown or unowned type (orphan rule), overlaps another impl in the same or another linked module (coherence), references an unexported or ambiguous trait, declares an unknown or malformed bound on a generic parameter, calls an unbound or ambiguous trait method inside a bounded generic, or instantiates a bounded generic with a type or parameter missing a required impl or bound. |
| `DRG-E3004` | A `def-impl` method declares effects exceeding the trait method signature, or a function calls a trait method whose declared effect set exceeds the enclosing function's declared effect set. |

### 4.7 Stability rules

A registered code keeps its meaning forever. Reuse of a retired code for a different
meaning is forbidden.

### 4.8 Diagnostic Code Coverage Matrix

This matrix is the audit of every registered code against the tree. It is generated by
searching `src/` for the literal code and `tests/` for an assertion that names it, so a
code is listed as `Implemented` only when an emitter site and a test both exist, and
`Reserved` when only the registry entry exists. The emitter column names the enclosing
function of each occurrence. Reserved codes are tracked by issue.

| Code | Name | Status | Emitter site(s) in `src/` | Test coverage in `tests/` |
| --- | --- | --- | --- | --- |
| `DRG-E0000` | `unspecified-diagnostic` | Implemented | `src/diagnostics.lisp`: `make-diagnostic` (`:code` default), `diagnostic` slot initializer | `tests/diagnostics-format-tests.lisp`: `df-check-default-code` |
| `DRG-E1001` | `invalid-utf8` | Implemented | `src/reader/reader.lisp`: `decode-utf8` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics` |
| `DRG-E1002` | `unexpected-eof` | Implemented | `src/reader/reader.lisp`: `read-byte-vector`, `read-list-like`, `read-dispatch`, `read-string-literal`, `read-unicode-escape` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics` |
| `DRG-E1003` | `mismatched-delimiter` | Implemented | `src/reader/reader.lisp`: `read-list-like`, `read-node` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics` |
| `DRG-E1004` | `disallowed-reader-macro` | Implemented | `src/reader/reader.lisp`: `skip-trivia`, `read-atom`, `read-keyword`, `read-dispatch`, `read-node` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics`, `test-invalid-dotted-symbols` |
| `DRG-E1005` | `invalid-numeric-literal` | Implemented | `src/reader/reader.lisp`: `bad-int-literal`, `read-number`, `read-keyword`, `read-byte-vector` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics`; `tests/checker-tests.lisp`: `test-checker-memory-primitives`; `tests/cli-tests.lisp`: `cli-test-check-json`; fixture `tests/conformance/fixtures/neg-bare-int.expected` |
| `DRG-E1006` | `unknown-escape-sequence` | Implemented | `src/reader/reader.lisp`: `read-unicode-escape`, `read-string-literal` | `tests/reader-printer-tests.lisp`: `test-error-diagnostics` |
| `DRG-E2001` | `unknown-macro` | Implemented | `src/expander/expander.lisp`: `emit-unknown-macro-diagnostic`, `expand-explicit-invocation` | `tests/expander-tests.lisp`: `xp-check-unknown-macro` |
| `DRG-E2002` | `expansion-depth-limit` | Implemented | `src/expander/expander.lisp`: `emit-limit-diagnostic` | `tests/expander-tests.lisp`: `xp-check-depth-limit`, `xp-check-step-limit` |
| `DRG-E2003` | `hygiene-scope-violation` | Implemented | `src/expander/expander.lisp`: `emit-hygiene-diagnostic` | `tests/expander-tests.lisp`: `xp-check-hygiene-violation` |
| `DRG-E3001` | `unbound-symbol` | Implemented | `src/checker/ir-checker.lisp`: `ir-atom-type`, `ir-parse-bindings`, `ir-parse-fn`, `ir-parse-import`, `ir-check-export`, `ir-check-version`, `ir-check-module-members`, `ir-check-builtin-form`, `ir-check-call`, `ir-check-alloc`, `ir-check-global-get`, `ir-check-global-set`, `ir-check-field-access`, `ir-parse-loop-bindings`, `ir-check-vtable-ref` | `tests/checker-tests.lisp`: `test-checker-unbound-symbol`, `test-checker-diagnostic-order`, `test-checker-print-i32-effect`, `test-checker-globals`; `tests/dyn-traits-tests.lisp`: `dt-check-coercion-and-dispatch-rejections`; fixture `tests/conformance/fixtures/neg-unbound.expected` |
| `DRG-E3002` | `arity-mismatch` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-call-arguments`, `ir-check-binop`, `ir-check-conversion`, `ir-check-unop`, `ir-check-br-if`, `ir-check-recur`, `ir-check-global-set`, `ir-check-dyn-make`, `ir-check-dyn-call`; `src/lower/lower.lisp`: `lower-def-global-record`, `lower-global-set-expr`, `lower-to-dyn-expr`, `lower-dyn-call-expr`; `src/traits.lisp`: `traits-rewrite-expr` (`to-dyn`, `dyn-call`) | `tests/checker-tests.lisp`: `test-checker-arity-mismatch`, `test-checker-diagnostic-order`, `test-checker-loop-recur`, `test-checker-memory-primitives`, `test-checker-numeric-conversions`, `test-checker-print-i32-effect`, `test-checker-globals`; `tests/lower-tests.lisp`: `lt-check-globals`; `tests/dyn-traits-tests.lisp`: `dt-check-coercion-and-dispatch-rejections` |
| `DRG-E3003` | `type-mismatch` | Implemented | `src/checker/ir-checker.lisp`: `ir-diag` across the parse, type, check, dyn-trait (`ir-check-dyn-make`, `ir-check-dyn-call`), and #180 ownership passes (use-after-move, double move, use-after-disposal, XOR borrow conflicts, move while borrowed, borrow escape, partial move, deferred cross-scope move), including the `ir-type-fail` helper and the global rules of `ir-collect-global` and `ir-check-global-set`; `src/lower/lower.lisp`: `lower-def-global-record`, `lower-global-set-expr`, `lower-type-name`, `lower-defer-check-owner-move`, `lower-to-dyn-expr`, `lower-dyn-call-expr`; `src/generics.lisp`: `generics-register-template`, `generics-request`; `src/traits.lisp`: `traits-diag` sites across trait, impl, bound, orphan, coherence, object-safety, dyn-type, and call validation; `src/modules/loader.lisp`: `link-check-impl-coherence` | `tests/checker-tests.lisp`: `test-checker-argument-type-mismatch`, `test-checker-operator-type-mismatch`, `test-checker-return-type-mismatch`, `test-checker-diagnostic-order`, `test-checker-loop-recur`, `test-checker-memory-primitives`, `test-checker-numeric-conversions`, `test-checker-print-i32-effect`, `test-checker-globals`; `tests/cli-tests.lisp`: `cli-test-check-sexp`; `tests/wasm-backend-tests.lisp`: `test-wasm-rejects-invalid-ir`; `tests/traits-tests.lisp`: `run-traits-tests`; `tests/dyn-traits-tests.lisp`: `run-dyn-traits-tests`; `tests/ownership-tests.lisp`: `run-ownership-tests`; fixture `tests/conformance/fixtures/neg-type-mismatch.expected` |
| `DRG-E3004` | `undeclared-effect` | Implemented | `src/checker/ir-checker.lisp`: `ir-parse-effects`, `ir-require-effect`, `ir-parse-import`, `ir-check-export`, `ir-check-call-effects`, `ir-check-global-set`, `ir-check-dyn-make`, `ir-check-dyn-call`; `src/lower/lower.lisp`: `lower-unsafe-expr`, `lower-build-ir-fn`, `lower-to-dyn-expr`; `src/traits.lisp`: `traits-register-impl-member`, `traits-check-effect-call`, `traits-rewrite-expr` (`to-dyn`, `dyn-call`) | `tests/checker-tests.lisp`: `test-checker-undeclared-io-effect`, `test-checker-undeclared-alloc-effect`, `test-checker-memory-primitives`, `test-checker-numeric-conversions`, `test-checker-print-i32-effect`, `test-checker-globals`; `tests/lower-tests.lisp`: `lt-check-unsafe`; `tests/wasm-backend-tests.lisp`: `test-wasm-rejects-invalid-ir`; `tests/traits-tests.lisp`: `tr-check-mismatched-effects`, `tr-check-bounded-effect-mismatch`; `tests/dyn-traits-tests.lisp`: `dt-check-coercion-and-dispatch-rejections`; `tests/ownership-tests.lisp`: `own-check-missing-disposal-effect`; fixture `tests/conformance/fixtures/neg-pure-io.expected` |
| `DRG-E3005` | `non-exhaustive-match` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-match`, `ir-check-match-coverage` | `tests/checker-tests.lisp`: `test-checker-enum-access` |
| `DRG-E3006` | `invalid-recur-target` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-br`, `ir-check-labelled`, `ir-check-recur` | `tests/checker-tests.lisp`: `test-checker-loop-recur`, `test-checker-invalid-branch-label` |
| `DRG-E3011` | `generic-instantiation-depth-limit` | Implemented | `src/generics.lisp`: `generics-check-depth`; `src/modules/loader.lisp`: `link-handle-generic-site` | `tests/generics-ext-tests.lisp`: `gext-check-bounds-and-collisions` |
| `DRG-E3012` | `generic-instantiation-budget` | Implemented | `src/generics.lisp`: `generics-check-cycle`, `generics-request`; `src/modules/loader.lisp`: `link-handle-generic-site` | `tests/generics-ext-tests.lisp`: `gext-check-bounds-and-collisions` |
| `DRG-E3013` | `generic-name-collision` | Implemented | `src/generics.lisp`: `generics-check-collisions` | `tests/generics-ext-tests.lisp`: `gext-check-bounds-and-collisions` |
| `DRG-E3014` | `generic-type-variable-unbound` | Implemented | `src/generics.lisp`: `generics-validate-type-arg`, `generics-check-unbound-type-param-use` | `tests/generics-ext-tests.lisp`: `gext-check-bounds-and-collisions` |
| `DRG-E3015` | `generic-boundary-arity` | Implemented | `src/generics.lisp`: `generics-request`; `src/modules/loader.lisp`: `link-handle-generic-site` | `tests/generics-ext-tests.lisp`: `gext-check-cross-module-negatives` |
| `DRG-E3017` | `generic-recursive-layout` | Implemented | `src/generics.lisp`: `generics-check-template-recursive-layout`, `generics-check-specialized-recursive-layout` | `tests/generics-ext-tests.lisp`: `gext-check-enum-negatives` |
| `DRG-E3020` | `non-send-capture` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-thread-spawn-safety`, `ir-check-closure-make` | `tests/threads-tests.lisp`: `threads-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-threads-non-send-capture.expected` |
| `DRG-E3021` | `non-send-address` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-thread-spawn-safety` | `tests/threads-tests.lisp`: `threads-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-threads-non-send-address.expected` |
| `DRG-E3022` | `unguarded-shared-global` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-global-guard`, `ir-check-with-lock` | `tests/threads-tests.lisp`: `threads-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-threads-unguarded-global.expected` |
| `DRG-E3023` | `non-shareable-guard` | Implemented | `src/checker/ir-checker.lisp`: `ir-validate-guarded-globals` | `tests/threads-tests.lisp`: `threads-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-threads-non-shareable-guard.expected` |
| `DRG-E3024` | `bad-thread-entry` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-thread-spawn-safety` | `tests/threads-tests.lisp`: `threads-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-threads-bad-entry.expected` |
| `DRG-E3031` | `non-sendable-payload` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-actor-builtin-safety`, `ir-check-return` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-non-sendable.expected` |
| `DRG-E3032` | `endpoint-misuse` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-actor-builtin-safety` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-endpoint-misuse.expected` |
| `DRG-E3033` | `endpoint-escape` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-return`, `ir-check-global-set`, `ir-check-closure-make` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-endpoint-escape.expected` |
| `DRG-E3034` | `self-reference` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-actor-builtin-safety` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-self-ref.expected` |
| `DRG-E3035` | `bad-actor-entry` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-actor-builtin-safety` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-bad-entry.expected` |
| `DRG-E3036` | `nondeterministic-source` | Implemented | `src/checker/ir-checker.lisp`: `ir-check-actor-nondet` | `tests/actors-tests.lisp`: `actors-test-safety-diagnostics`; fixture `tests/conformance/fixtures/neg-actors-nondet.expected` |
| `DRG-E4001` | `unsupported-ir-node` | Implemented | `src/backend/wasm/wasm-emitter.lisp`: `wasm-fail`, `wasm-type-fail`, `wasm-compile-module` and lowering helpers; `src/backend/native/c99-emitter.lisp`: `c99-fail`, `c99-type-fail`, `emit-c99-source` and lowering helpers; `src/lower/lower.lisp`: `lower-diag`; `src/cli.lisp`: `cli-form-count-diagnostic` | `tests/lower-tests.lisp`: `lt-check-unsupported`, `lt-check-recur-outside-loop`; `tests/wasm-backend-tests.lisp`: `test-wasm-rejects-invalid-ir` |
| `DRG-E4002` | `linear-memory-error` | Reserved | None yet (a linear memory overflow traps at runtime through `drg_trap` or Wasm `unreachable`, it does not raise this code) | None yet |
| `DRG-E4003` | `determinism-verification-failure` | Reserved | None yet (reproducible builds of #99 are verified by the CI job, which exits non-zero rather than emitting this code) | None yet |
| `DRG-E5001` | `missing-manifest` | Implemented | `src/pkg.lisp`: `pkg-load-manifest` | `tests/pkg-tests.lisp`: `pkg-test-missing-files` |
| `DRG-E5002` | `malformed-manifest` | Implemented | `src/pkg.lisp`: `pkg-shape-error`, `pkg-member-string`, `pkg-member-pairs`, `pkg-parse-dep-form`, `pkg-parse-manifest-members`, `pkg-parse-manifest` | `tests/pkg-tests.lisp`: `pkg-test-malformed-manifest` |
| `DRG-E5003` | `missing-lockfile` | Implemented | `src/pkg.lisp`: `pkg-load-lock` | `tests/pkg-tests.lisp`: `pkg-test-missing-files` |
| `DRG-E5004` | `malformed-lockfile` | Implemented | `src/pkg.lisp`: `pkg-shape-error`, `pkg-member-pairs`, `pkg-require-string`, `pkg-parse-lock-package`, `pkg-parse-lock-file-form`, `pkg-parse-lock-members`, `pkg-parse-lock` | `tests/pkg-tests.lisp`: `pkg-test-malformed-lock` |
| `DRG-E5005` | `unsafe-package-path` | Implemented | `src/pkg.lisp`: `pkg-parse-dep-form`, `pkg-parse-manifest-members` | `tests/pkg-tests.lisp`: `pkg-test-path-traversal` |
| `DRG-E5006` | `missing-package-file` | Implemented | `src/pkg.lisp`: `pkg-verify-documents` | `tests/pkg-tests.lisp`: `pkg-test-missing-files` |
| `DRG-E5007` | `hash-mismatch` | Implemented | `src/pkg.lisp`: `pkg-verify-documents` | `tests/pkg-tests.lisp`: `pkg-test-tampered-dependency`, `pkg-test-tampered-entrypoint`, `pkg-test-cli-verify` |
| `DRG-E5008` | `stale-lockfile` | Implemented | `src/pkg.lisp`: `pkg-verify-documents` | `tests/pkg-tests.lisp`: `pkg-test-stale-lockfile` |
| `DRG-E6001` | `missing-import` | Implemented | `src/modules/loader.lisp`: `module-load-file`, `module-read-file`, `load-program-modules` | `tests/modules-tests.lisp`: `modules-test-missing-import` |
| `DRG-E6002` | `import-cycle` | Implemented | `src/modules/loader.lisp`: `module-cycle-diagnostic`, `module-load-file`, `load-program-modules` | `tests/modules-tests.lisp`: `modules-test-cycles` |
| `DRG-E6003` | `unexported-call` | Implemented | `src/lower/lower.lisp`: `lower-call` | `tests/modules-tests.lisp`: `modules-test-unexported-call` |
| `DRG-E6004` | `ambiguous-import` | Implemented | `src/lower/lower.lisp`: `lower-call` | `tests/modules-tests.lisp`: `modules-test-ambiguous-call` |
| `DRG-E6005` | `malformed-import` | Implemented | `src/modules/loader.lisp`: `module-parse-imports`, `module-read-file` | `tests/modules-tests.lisp`: `modules-test-malformed-import` |
| `DRG-E6006` | `link-collision` | Implemented | `src/modules/loader.lisp`: `module-link-collision-diagnostic`, `module-load-file` | `tests/modules-tests.lisp`: `modules-test-link-collision` |
| `DRG-E7001` | `header-unreadable` | Implemented | `src/bindgen.lisp`: `bindgen-file`, `bindgen-source` | `tests/bindgen-tests.lisp`: `bindgen-test-cli-usage` |
| `DRG-E7002` | `malformed-c-declaration` | Implemented | `src/bindgen.lisp`: `bindgen-lex`, `bindgen-parse`, `bindgen-parse-params`, `bindgen-analyze-enum`, `bindgen-analyze-typedef`, `bindgen-analyze-prototype` | `tests/bindgen-tests.lisp`: `bindgen-test-malformed` |
| `DRG-E7003` | `unsupported-c-construct` | Implemented | `src/bindgen.lisp`: `bindgen-analyze-declaration`, `bindgen-analyze-typedef`, `bindgen-analyze-prototype`, `bindgen-parse-params`, `bindgen-analyze-enum`, `bindgen-handle-directive` | `tests/bindgen-tests.lisp`: `bindgen-test-unsupported` |
| `DRG-E7004` | `unsupported-boundary-type` | Implemented | `src/bindgen.lisp`: `bindgen-resolve-type`, `bindgen-analyze-declaration`, `bindgen-analyze-enum`, `bindgen-parse-params` | `tests/bindgen-tests.lisp`: `bindgen-test-scalar-table`, `bindgen-test-enum` |
| `DRG-E7005` | `bindgen-name-collision` | Implemented | `src/bindgen.lisp`: `bindgen-name-declarations` | `tests/bindgen-tests.lisp`: `bindgen-test-names` |
| `DRG-W7001` | `narrow-width-widened` | Implemented | `src/bindgen.lisp`: `bindgen-resolve-type` | `tests/bindgen-tests.lisp`: `bindgen-test-scalar-table` |
| `DRG-E8001` | `missing-associated-function` | Implemented | `src/assoc-fn.lisp`: `assoc-missing-member-diag`, `assoc-resolve-qualified` | `tests/assoc-fn-tests.lisp`: `af-check-missing-member` |
| `DRG-E8002` | `ambiguous-associated-function` | Implemented | `src/assoc-fn.lisp`: `assoc-register-member`, `assoc-check-qualifier-collisions` | `tests/assoc-fn-tests.lisp`: `af-check-duplicate-member` |
| `DRG-E8003` | `invalid-impl-target` | Implemented | `src/assoc-fn.lisp`: `assoc-register-impl`, `assoc-register-member`, `assoc-resolve-qualified` | `tests/assoc-fn-tests.lisp`: `af-check-invalid-target`, `af-check-cross-module` |
| `DRG-E8004` | `impl-self-convention` | Implemented | `src/assoc-fn.lisp`: `assoc-check-self-convention` | `tests/assoc-fn-tests.lisp`: `af-check-self-convention` |
| `DRG-E8005` | `associated-generic-mismatch` | Implemented | `src/assoc-fn.lisp`: `assoc-instance-mismatch`, `assoc-request-instantiation` | `tests/assoc-fn-tests.lisp`: `af-check-generic-mismatch` |

Fifty five codes are registered: one unspecified default, six reader, three expander, seventeen
IR and checker, three backend, eight packaging, six multi-module loader, six header
bindgen, and five associated function. Fifty three are implemented and covered; two
(`DRG-E4002` and `DRG-E4003`) are
reserved. The one registered warning code, `DRG-W7001`, is a note of the header bindgen
stage and never fails a command on its own. The coverage audit is checked in both directions: every code literal that
appears in `src/` appears in this matrix, and every row marked `Implemented` names an
emitter site that exists in `src/` and a test that exists in `tests/`.

## 5. Worked Examples

Each example shows a source file, the canonical JSON output, and the equivalent
canonical S-expression. In every case the S-expression is the exact mirror of the JSON.

### 5.1 `DRG-E1005` invalid numeric literal (missing width suffix)

Source, `src/main.drg`:

```
(define (main) -> i32
  (+ 1234 1))
```

JSON:

```json
{
  "schema_version": "0.1",
  "status": "error",
  "diagnostics": [
    {
      "severity": "error",
      "code": "DRG-E1005",
      "stage": "reader",
      "span": {
        "file": "src/main.drg",
        "byte_start": 27,
        "byte_end": 31,
        "line_start": 2,
        "col_start": 6,
        "line_end": 2,
        "col_end": 10
      },
      "expected": ["integer", "width-suffix"],
      "found": "integer-literal-without-suffix",
      "message": "Integer literal requires an explicit width suffix.",
      "context": {
        "literal": "1234"
      },
      "repair_hint": {
        "kind": "insert",
        "summary": "Append an explicit width suffix such as i32 or u64.",
        "edits": [
          {
            "span": {
              "file": "src/main.drg",
              "byte_start": 31,
              "byte_end": 31,
              "line_start": 2,
              "col_start": 10,
              "line_end": 2,
              "col_end": 10
            },
            "replacement": "i32"
          }
        ]
      }
    }
  ]
}
```

S-expression:

```
(diagnostics
  (schema-version "0.1")
  (status error)
  (diagnostic
    (severity error)
    (code "DRG-E1005")
    (stage reader)
    (span (file "src/main.drg")
          (byte-start 27)
          (byte-end 31)
          (line-start 2)
          (col-start 6)
          (line-end 2)
          (col-end 10))
    (expected ("integer" "width-suffix"))
    (found "integer-literal-without-suffix")
    (message "Integer literal requires an explicit width suffix.")
    (context (literal "1234"))
    (repair-hint
      (kind insert)
      (summary "Append an explicit width suffix such as i32 or u64.")
      (edits
        ((span (file "src/main.drg")
               (byte-start 31)
               (byte-end 31)
               (line-start 2)
               (col-start 10)
               (line-end 2)
               (col-end 10))
         (replacement "i32"))))))
```

### 5.2 `DRG-E3003` type mismatch

Source, `src/math.drg`:

```
(define (double (x i32)) -> i32
  (* x 2.5))
```

JSON:

```json
{
  "schema_version": "0.1",
  "status": "error",
  "diagnostics": [
    {
      "severity": "error",
      "code": "DRG-E3003",
      "stage": "checker",
      "span": {
        "file": "src/math.drg",
        "byte_start": 39,
        "byte_end": 42,
        "line_start": 2,
        "col_start": 8,
        "line_end": 2,
        "col_end": 11
      },
      "expected": "i32",
      "found": "f64",
      "message": "Argument has type f64 where i32 is required.",
      "context": {
        "enclosing_fn": "double",
        "operator": "*",
        "expected_type": "i32",
        "found_type": "f64"
      },
      "repair_hint": {
        "kind": "replace",
        "summary": "Replace the f64 literal with an i32 literal.",
        "edits": [
          {
            "span": {
              "file": "src/math.drg",
              "byte_start": 39,
              "byte_end": 42,
              "line_start": 2,
              "col_start": 8,
              "line_end": 2,
              "col_end": 11
            },
            "replacement": "2i32"
          }
        ]
      }
    }
  ]
}
```

S-expression:

```
(diagnostics
  (schema-version "0.1")
  (status error)
  (diagnostic
    (severity error)
    (code "DRG-E3003")
    (stage checker)
    (span (file "src/math.drg")
          (byte-start 39)
          (byte-end 42)
          (line-start 2)
          (col-start 8)
          (line-end 2)
          (col-end 11))
    (expected "i32")
    (found "f64")
    (message "Argument has type f64 where i32 is required.")
    (context (enclosing-fn "double")
             (operator "*")
             (expected-type "i32")
             (found-type "f64"))
    (repair-hint
      (kind replace)
      (summary "Replace the f64 literal with an i32 literal.")
      (edits
        ((span (file "src/math.drg")
               (byte-start 39)
               (byte-end 42)
               (line-start 2)
               (col-start 8)
               (line-end 2)
               (col-end 11))
         (replacement "2i32"))))))
```

### 5.3 `DRG-E3004` undeclared effect (pure function calling an `io` function)

Source, `src/io.drg`:

```
(define (pure-fn (x i32)) -> i32
  (read-port x))
```

JSON:

```json
{
  "schema_version": "0.1",
  "status": "error",
  "diagnostics": [
    {
      "severity": "error",
      "code": "DRG-E3004",
      "stage": "checker",
      "span": {
        "file": "src/io.drg",
        "byte_start": 35,
        "byte_end": 48,
        "line_start": 2,
        "col_start": 3,
        "line_end": 2,
        "col_end": 16
      },
      "expected": ["io"],
      "found": [],
      "message": "Call to read-port requires effect io, which pure-fn does not declare.",
      "context": {
        "callee": "read-port",
        "declared_effects": [],
        "enclosing_fn": "pure-fn",
        "required_effects": ["io"]
      },
      "repair_hint": {
        "kind": "add-declaration",
        "summary": "Declare the io effect on pure-fn.",
        "edits": [
          {
            "span": {
              "file": "src/io.drg",
              "byte_start": 32,
              "byte_end": 32,
              "line_start": 1,
              "col_start": 33,
              "line_end": 1,
              "col_end": 33
            },
            "replacement": " (effects io)"
          }
        ]
      }
    }
  ]
}
```

S-expression:

```
(diagnostics
  (schema-version "0.1")
  (status error)
  (diagnostic
    (severity error)
    (code "DRG-E3004")
    (stage checker)
    (span (file "src/io.drg")
          (byte-start 35)
          (byte-end 48)
          (line-start 2)
          (col-start 3)
          (line-end 2)
          (col-end 16))
    (expected ("io"))
    (found ())
    (message "Call to read-port requires effect io, which pure-fn does not declare.")
    (context (callee "read-port")
             (declared-effects ())
             (enclosing-fn "pure-fn")
             (required-effects ("io")))
    (repair-hint
      (kind add-declaration)
      (summary "Declare the io effect on pure-fn.")
      (edits
        ((span (file "src/io.drg")
               (byte-start 32)
               (byte-end 32)
               (line-start 1)
               (col-start 33)
               (line-end 1)
               (col-end 33))
         (replacement " (effects io)"))))))
```

Note on 5.3: the surface form `(effects io)` in the replacement text is illustrative.
The normative surface syntax for effect annotations is owned by the language
specification; the diagnostic record itself is unaffected by that choice. What the
record guarantees is the `kind`, the exact insertion point, and the effect name in
`context.required_effects`.

## 6. Compatibility and Versioning Rules

### 6.1 Error codes

- A registered code is never reused for a different meaning. Once published, a code
  means exactly one failure class in every future version.
- When a code becomes obsolete it is retained in this registry and marked deprecated.
  Deprecation is explicit: the registry entry gains a `Deprecated: <version>` marker and
  a pointer to the replacing code. A deprecated code is never silently removed, and
  never repurposed.
- New failure classes take the next unused number in their subsystem block. Numbers are
  not packed, and gaps are legal.
- The subsystem map (0 unspecified default, 1 reader, 2 expander, 3 IR and checker,
  4 backend) is fixed. A new subsystem takes the next unused thousand digit.
- `message` wording may change at any time and is not part of the compatibility
  contract. `code` is.

### 6.2 Envelope and record schema

- `schema_version` follows `MAJOR.MINOR`. This document specifies `0.1`.
- A minor bump adds optional fields or new enum members. Consumers must ignore unknown
  members rather than fail, except when they encounter an unrecognized `schema_version`
  major number, in which case they must refuse the document.
- A major bump may remove or rename fields, change the sort key, or change the
  S-expression encoding. A major bump requires a new document in this series.
- Required members listed in 2.2 are never dropped within a major version.

### 6.3 Determinism guarantee

The ordering rule of 1.2 and the canonical serialization rules of 2.6 and 3.3 are part
of the compatibility contract. A change that makes diagnostic output depend on
environment, locale, parallel scheduling, or file system iteration order is a breaking
change and requires a major version bump.

### 6.4 Licensing note

This document, and any implementation of the schema it defines, is part of Drogen and
is licensed `AGPL-3.0-or-later`. Files carrying this specification or the schemas
derived from it must carry the SPDX identifier `AGPL-3.0-or-later` in their header.

## 7. Implementation status (v0.1)

`src/diagnostics-format.lisp` implements the two canonical encodings of this document
for v0.1. It exposes three public functions in the `drogen` package:

- `sort-diagnostics` returns a fresh list sorted by the key of section 1.2. The sort is
  stable, and the input list is never modified.
- `format-diagnostics-json` returns the JSON envelope of section 2 as a string.
- `format-diagnostics-sexp` returns the S-expression mirror of section 3 as a string.

Both formatters accept an optional `:status` argument that overrides the computed
envelope status. The computed status is `error` when any record has severity `error`
and `ok` otherwise. Both documents end with a single trailing newline and never depend
on the order of the input list. `tests/diagnostics-format-tests.lisp` covers the empty
list, the member set of one error record, string escaping, the sort order, and the
stability of both encodings.

The `context` member is emitted as an empty object, because the v0.1 diagnostic record
of `src/diagnostics.lisp` carries no context field yet. A `repair_hint` that the
producing stage stores as a plain string is normalized to the object form with `kind`
`rewrite`, the string as `summary`, and an empty `edits` array, because such a hint is
a suggested change with no mechanical edit. Every other field is emitted exactly as
recorded on the diagnostic.


## 8. Deterministic source map schema v0.1 (`#104`)

`drogen build <file> --target wasm|c|wat -o <out> --emit-sourcemap <path>` writes a
deterministic source map to `<path>` alongside the emitted artifact. A build without the
flag emits exactly the bytes it emitted before, and a build with the flag bypasses the
build cache so the map always matches the artifact of that invocation.

The document is canonical JSON (section 2.6) with two space indentation, newline line
endings, one trailing newline, and fixed member order. `mappings` is sorted by target
position and then by function name.

```json
{
  "schema_version": "0.1",
  "source_file": "examples/math_utils.drg",
  "source_sha256": "<64 lower case hex digits>",
  "target": "wasm",
  "output_file": "math.wasm",
  "mappings": [
    {
      "fn": "square",
      "source_line": 24,
      "source_col": 3,
      "source_end_line": 25,
      "source_end_col": 19,
      "target_offset": 78,
      "target_line": null
    }
  ]
}
```

| Member | Meaning |
| --- | --- |
| `schema_version` | Always `"0.1"`. |
| `source_file` | The source file path as given to `drogen build`. |
| `source_sha256` | `query-sha256-hex` over the UTF-8 source text. |
| `target` | `wasm`, `c`, or `wat`. |
| `output_file` | The `-o` output path as given to `drogen build`. |
| `mappings[].fn` | The declared function name. |
| `mappings[].source_line` | 1-based start line of the `def-fn` span. |
| `mappings[].source_col` | 1-based start column of the `def-fn` span. |
| `mappings[].source_end_line` | 1-based end line of the `def-fn` span. |
| `mappings[].source_end_col` | 1-based end column of the `def-fn` span. |
| `mappings[].target_offset` | File byte offset of the function body in the Wasm Code section, or `null` for `c` and `wat`. |
| `mappings[].target_line` | 1-based line of the function definition in the emitted `.c` or `.wat` file, or `null` for `wasm`. |

`drogen:resolve-trap-location (sourcemap target-pos)` maps a runtime trap position back to
its originating source location. For a `wasm` map, `target-pos` is a byte offset inside a
Code section function body; for `c` and `wat`, it is a line number. It returns
`(:file <source_file> :fn <name> :line <source_line> :col <source_col>)`, or `nil` when no
mapping covers the position. The pure entry points `build-sourcemap`,
`emit-sourcemap-json`, and `resolve-trap-location` live in `src/sourcemap.lisp`.
