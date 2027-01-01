# C Header Bindgen and Drogen Library Header Exporter (#183)

| Field | Value |
| --- | --- |
| Status | Stage 1 (`drogen bindgen`) and stage 2 (`drogen build --target c-lib`) on `main` (#183) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, parser tables, or emitter tables. |
| Issue | #183 (Add C header (.h) binding generator and Drogen library header exporter) |
| Related issues | #183, #182 (structs, views, and callbacks across the boundary), #169 (typed pointers), #170 (stack-allocated aggregates) |
| Depends on | [FFI.md](FFI.md), [ABI.md](ABI.md), [BACKEND_NATIVE.md](BACKEND_NATIVE.md), [SPEC.md](SPEC.md), [DIAGNOSTICS.md](DIAGNOSTICS.md) |

**Status: partly implemented (#183).** Both directions of header binding, announced as
[FFI.md](FFI.md) section 9.5 and specified here in full, are on `main`: `drogen bindgen`
reads a C99 header and writes Drogen declarations (section 2, `src/bindgen.lisp`), and
`drogen build --target c-lib` writes the public header and its companion C99 library unit
(section 4, `src/bindgen.lisp` and `src/cli.lisp`). The struct, union, callback, and pointer
rows of section 3 still wait on #169 and #182, and `--lib-kind` with the static archive of
section 4.5 is not emitted yet: the exporter writes `<out-stem>.h` and `<out-stem>.c` and
no archive. A c-lib build is also never stored in the build cache, because its two
artifacts do not fit the one artifact key of section 4.1.

The normative words MUST, MUST NOT, SHOULD, and MAY carry the meaning given in
[CORE_IR.md](CORE_IR.md). A MUST states a requirement on the implementation that lands
with #183, not a claim about the compiler of today.

## Status at a glance

| Section | Status | Implementation on `main` |
| --- | --- | --- |
| 1. Purpose and scope | Planned (#183) | None |
| 2. `drogen bindgen` CLI contract | Implemented (#183) | `drogen bindgen` subcommand |
| 3. C-to-Drogen mapping rules | Planned (#183) | None |
| 4. `build --target c-lib` exporter | Implemented (#183) | `--target c-lib -o <out-stem>` writes `<out-stem>.h` and `<out-stem>.c` |
| 5. Determinism obligations | Planned (#183) | Applies, and is enforced today, for the emitted C99 unit |
| 6. Verification and test plan | Plan only | No fixtures yet |
| 7. Non-goals | Informative | Not applicable |

## 1. Purpose and Scope

Drogen interoperates with a C or C++ build in two directions, and this document fixes both
of them so that neither direction can be guessed:

1. **Import (bindgen).** `drogen bindgen <header.h>` reads one C header and writes Drogen
   `def-extern` declarations that a module can call. It is the tool a user runs when the
   foreign library is shipped as a header plus a compiled object.
2. **Export (c-lib).** `drogen build <file> --target c-lib -o <out>` writes a public C
   header, one companion C library unit, and the emitted artifacts for a module that other C
   or C++ code links against. It is the tool a user runs when the Drogen module is the
   library.

Both directions read the **one** type mapping of [FFI.md](FFI.md) section 2 and of
[ABI.md](ABI.md) sections 2, 4, and 5, so a header and the bindings generated from it cannot
drift apart. Every type the generator accepts is a type the exporter can spell, and every
type the exporter spells is a type the generator can read back, so a generated header
round-trips through bindgen to the same declarations it describes.

Scope:

- **In scope.** The C99 subset of section 2.6, the boundary types of [FFI.md](FFI.md)
  section 2 and section 9, deterministic output, structured diagnostics, and the exported
  library header of section 4.
- **Out of scope.** Anything in section 7. In particular the generator is a C declaration
  reader, never a C preprocessor and never a C preprocessor macro evaluator.

## 2. `drogen bindgen <header.h>` CLI Contract

### 2.1 Invocation

    drogen bindgen <header.h> -o <out.drg> [options]
    drogen bindgen <header.h> --stdout [options]

| Option | Meaning |
| --- | --- |
| `<header.h>` | The one required positional. A path to a C header file. |
| `-o <out.drg>` | Output path for the generated Drogen source. Required unless `--stdout` is given. |
| `--stdout` | Write the generated source to standard output instead of a file. Exactly one of `-o` and `--stdout` MUST be given. |
| `--module <name>` | Name of the generated `(module ...)` form. Default: the file stem of `<header.h>` with every character that is not an ASCII letter or digit replaced by `-`, lower-cased. |
| `--prefix <string>` | Prefix added in front of every generated `def-extern` name. Default: empty. The C symbol is never changed by the prefix. |
| `--export-symbols` | Also emit the generated names in the module `(exports ...)` list. Without it the list is `(exports)` and the declarations are module-private. |
| `--allow <name>` | Emit only the declaration named `<name>`. The option may be repeated; when it is present every other declaration is skipped silently. |
| `--deny <name>` | Skip the declaration named `<name>`. The option may be repeated. |
| `--diag-format json\|sexp` | Format of the diagnostic envelope, as in [DIAGNOSTICS.md](DIAGNOSTICS.md) section 2. Default: `text`. |
| `--stdin-name <path>` | The path reported in diagnostics when the input is a pipe. It MUST NOT be written into the output. |

Exit codes follow the existing CLI: `0` on success, `1` when the input produced at least one
error diagnostic, and `2` on a usage error such as a missing option or an unknown flag.

### 2.2 Output shape

The generated file is one `(module ...)` form and nothing else, exactly as
[SPEC.md](SPEC.md) section 4.2 requires, so `drogen check` accepts the result unmodified:

    (module c-math
      (version "0.1")
      (exports)
      (imports)
      (def-extern ext-mix ((a i32) (b i32)) -> i32 ! (ffi) "drogen_c_mix")
      ...)

- `(version "0.1")` comes first, then `(exports ...)`, then `(imports)`.
- Every generated declaration carries the `ffi` effect. A declaration whose C build would
  require another effect is out of scope and reported, never emitted.
- Declarations are emitted in one fixed order, given in section 2.5.
- The generated text is formatted by the canonical formatter of [SPEC.md](SPEC.md)
  section 2.7, so `drogen format` is a no-op on it.

### 2.3 Supported C99 subset

The reader accepts the following C99 declarations, and only these:

| Construct | Example | Generated Drogen |
| --- | --- | --- |
| Scalar typedef | `typedef int32_t drg_word;` | The typedef name is resolved to the ABI type of [FFI.md](FFI.md) section 2 and used directly. |
| Scalar function prototype | `int32_t mix(int32_t a, int32_t b);` | `def-extern` of section 3.1. |
| Pointer parameter | `void mix(int32_t *out);` | `def-extern` with a typed pointer, once #169 lands (section 3.5). |
| Const pointer parameter | `void mix(const int32_t *in);` | `(ptr T)`, the read-only pointer of [ABI.md](ABI.md) section 5.1. |
| Struct definition | `struct point { int32_t x; int32_t y; };` | `def-type` with a `struct` body, once #182 lands (section 3.3). |
| Enum definition | `enum shape { SHAPE_A = 0, SHAPE_B = 1 };` | `def-type` with an `enum` body (section 3.4). |
| Function pointer typedef | `typedef int32_t (*cmp)(int32_t, int32_t);` | `def-callback`, once #182 lands (section 3.6). |
| Include guard | `#ifndef X_H` / `#define X_H` / `#endif` | Accepted and ignored; the guard never reaches the output. |

Names are lower-cased and every character that is not an ASCII letter, digit, or underscore
becomes `-`, matching the C99 escaping rule of [ABI.md](ABI.md) section 6.1 in reverse and
keeping the [SPEC.md](SPEC.md) section 2.3 symbol rules. A generated `def-extern` name
MUST be a legal Drogen symbol, and a name that would start with a digit or a hyphen
MUST be prefixed with `ext-` so that the output always parses.

The C symbol of every generated declaration is the C name verbatim, as the trailing string
of the `def-extern` form, so the compiler never invents a symbol for a foreign function.

### 2.4 Unsupported constructs and structured diagnostics

Any construct outside section 2.3 is **reported and skipped, never guessed**. A construct
that no boundary type of [FFI.md](FFI.md) section 2 can express is a diagnostic, the one
declaration that contains it is left out of the output, and the generator continues with the
rest of the header so a user sees every problem in one run.

| Construct | Behavior |
| --- | --- |
| A body with statements, a macro expansion, an inline definition | Reported, declaration skipped. |
| `static`, `inline`, or `_Thread_local` | Reported, declaration skipped, because a symbol the library does not export cannot be called. |
| Variadic prototype (`...`) | Reported, declaration skipped. |
| A parameter or return type that is not a boundary type (`double complex`, `union`, an array decay it cannot prove, a bit-field struct) | Reported, declaration skipped ([FFI.md](FFI.md) section 9.5). |
| A struct reached only by value before #182 lands | Reported, declaration skipped, with the issue number in the record. |
| A macro that expands to a declaration | Not expanded. Section 7. |
| An unknown `#include` | Ignored; headers are not followed. Section 7. |
| A recursion through a typedef or a struct | Reported, declaration skipped, matching the no-recursive-types rule of [SPEC.md](SPEC.md) section 3.2. |

Every diagnostic is one record in the shape of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 2,
with the `file`, the byte `offset` and `length` of the offending token span, a stable code, the
`expected` and `found` spellings, and a `repair_hint` that names the offending C name. The
record is emitted in the `--diag-format` the user asked for, and in `text` format on
standard error.

Codes for the generator stage use the thousand digit `7`, which the registry of
[DIAGNOSTICS.md](DIAGNOSTICS.md) section 4 reserves per subsystem, and the landing pull
request MUST register them there in the same change:

| Code | Condition |
| --- | --- |
| `DRG-E7001` | The header path is missing or unreadable. |
| `DRG-E7002` | A C token or declaration is malformed, including an unterminated comment or a mismatched brace. |
| `DRG-E7003` | A declaration uses a construct that section 2.3 does not accept, so it is skipped. |
| `DRG-E7004` | A declaration uses a type that no boundary type of [FFI.md](FFI.md) section 2 can express. |
| `DRG-E7005` | Two declarations would generate the same Drogen name, including a name that differs only by its [ABI.md](ABI.md) section 6.1 escaping. |

### 2.5 Deterministic ordering

The generator MUST produce the same bytes for the same header, in the order below:

1. The module header, `(version ...)`, `(exports ...)`, `(imports)`, in that order.
2. Then the emitted declarations, sorted by their generated Drogen name in ascending byte
   order of the ASCII name, with the C symbol as the tie breaker. Declaration order of the
   header is therefore not preserved, and that is deliberate: two headers that declare the
   same set of functions in a different order generate the same output, so a header edit that
   only moves a line does not churn a bindings diff.
3. A skipped declaration emits no line and does not change the sort.

Section 5 fixes the remaining reproducibility obligations.

## 3. C-to-Drogen Mapping Rules

### 3.1 `def-extern`

A prototype maps to one `def-extern` whose parameter list is the C parameter list in
declaration order, whose return type is the C return type, whose effect set is `! (ffi)`,
and whose trailing string is the C symbol:

    /* int32_t mix(int32_t a, int32_t b); */
    (def-extern mix ((a i32) (b i32)) -> i32 ! (ffi) "mix")

The default `drg_ext_<sanitized name>` symbol of [FFI.md](FFI.md) section 1 is never used by
the generator, because a generated binding always names the existing C function.

A `void` return maps to `unit`. A `bool` return or parameter, spelled `bool` in the header
with `<stdbool.h>` included or not, maps to the `bool` row of [FFI.md](FFI.md) section 2,
which is `int32_t` in C and the value `0` or `1` in Drogen.

### 3.2 Scalar types

| C99 type | Drogen type | Source |
| --- | --- | --- |
| `int8_t`, `signed char` | `i8` (planned, #169) | [ABI.md](ABI.md) section 2 |
| `uint8_t`, `unsigned char` | `u8` (planned, #169) | [ABI.md](ABI.md) section 2 |
| `int16_t`, `short` | `i32`, widened by an explicit note in the diagnostic record | [FFI.md](FFI.md) section 2 admits no 16-bit carrier |
| `int32_t`, `int` | `i32` | [FFI.md](FFI.md) section 2 |
| `uint32_t`, `unsigned int` | `u32` | [FFI.md](FFI.md) section 2 |
| `int64_t`, `long long` | `i64` | [FFI.md](FFI.md) section 2 |
| `uint64_t`, `unsigned long long` | `u64` | [FFI.md](FFI.md) section 2 |
| `float` | `f32` | [FFI.md](FFI.md) section 2 |
| `double` | `f64` | [FFI.md](FFI.md) section 2 |
| `bool` | `bool` | [FFI.md](FFI.md) section 2 |
| `void` (return) | `unit` | [FFI.md](FFI.md) section 2 |

A width that the boundary does not carry is a `DRG-E7004` diagnostic, never a silent
widening, because [ABI.md](ABI.md) section 1 forbids an implicit coercion. `size_t`,
`ptrdiff_t`, `intptr_t`, and `char` are reported rather than mapped, because their width is
not fixed by the language.

### 3.3 `def-struct`

A C `struct` whose fields are all boundary types, recursively, maps to one `def-type` with a
`struct` body. The generator of #183 emits this form only once the aggregate rules of
[FFI.md](FFI.md) section 9.1 land under #182; until then the declaration is reported and
skipped.

    /* struct point { int32_t x; int32_t y; }; */
    (def-type point (struct (x i32) (y i32)))

- Field labels are keywords, in C declaration order, with the lower-casing rule of
  section 2.3.
- The Drogen layout MUST equal the C layout byte for byte. Because the algorithm of
  [ABI.md](ABI.md) section 4.1 lays fields out in declaration order with `MAX_ALIGN = 8`, no
  packing, and zero padding, a struct the generator accepts is one whose C layout a host C
  compiler computes with the same offsets. The generator compares its own computed layout
  with the C offsets it read from the header and reports `DRG-E7004` when they differ, so a
  `#pragma pack`, an `__attribute__((packed))`, or an aligned field never becomes a silent
  layout mismatch.
- A `union` has no Drogen layout of [ABI.md](ABI.md) section 4 and is `DRG-E7004`.
- A struct with a bit-field is `DRG-E7004`, because [ABI.md](ABI.md) section 1 forbids any
  reliance on host bit-field order.

### 3.4 `def-enum`

A C `enum` with a known constant value per enumerator maps to a `def-type` with an `enum`
body, in declaration order:

    /* enum shape { SHAPE_A = 0, SHAPE_B = 1 }; */
    (def-type shape (enum (shape-a i32) (shape-b i32)))

- Enumerator values are read from the header when they are integer literals. The tag of
  [ABI.md](ABI.md) section 4.3 is the zero-based declaration index, so the generator
  requires the enumerator values to be `0, 1, 2, ...` in declaration order and reports
  `DRG-E7004` otherwise, because a C enumerator with value `0x10` has no Drogen tag it can
  match.
- An enumerator whose value cannot be read without evaluating a macro expression is
  `DRG-E7003`, by section 7.
- The C integer width of an enum is not trusted. The ABI restricts an enum boundary value
  to the `i32` tag rule of [ABI.md](ABI.md) section 4.3, so a hidden enum wider than that is
  a `DRG-E7004` and not a silent truncation.

### 3.5 Pointers, views, strings, and callbacks

The remaining boundary spellings come from [FFI.md](FFI.md) section 9 and are emitted only
when the matching issue has landed:

| C spelling | Drogen spelling | Source |
| --- | --- | --- |
| `T *` (parameter, callee writes) | `(mut-ptr T)` | [ABI.md](ABI.md) section 5.1 |
| `const T *` (parameter, read-only) | `(ptr T)` | [ABI.md](ABI.md) section 5.1 |
| `T *` return | `(mut-ptr T)` | [ABI.md](ABI.md) section 5.1 |
| `const char *` with a declared length parameter | `str` or `bytes`, carried as the descriptor of section 9.2 | [FFI.md](FFI.md) section 9.2 |
| `struct drg_fat_ptr` | the `{ ptr, len }` descriptor of section 9.2, size 8, alignment 4, matching `drg_fat_ptr` in `include/drogen_rt.h` | [FFI.md](FFI.md) section 9.2 |
| `int32_t (*)(int32_t, int32_t)` | `(callback name)` of a generated `def-callback` | [FFI.md](FFI.md) section 9.3 |
| `void *` | Not mapped. `DRG-E7004` | [FFI.md](FFI.md) section 2 forbids an untyped pointer across the boundary |

Strings need one extra rule, which the generator MUST enforce and MUST NOT guess: a
`const char *` parameter with no declared length has no boundary type, because the ABI never
derives a length from a NUL terminator ([FFI.md](FFI.md) section 9.2). The generator reports
`DRG-E7004` and names the explicit copy helper of section 9.2 in the `repair_hint`.

A pointer that the header marks nullable is spelled `(opt (ptr T))` or `(opt (mut-ptr T))`,
never a bare pointer with an unstated null, following [SPEC.md](SPEC.md) section 3.4.

## 4. `drogen build --target c-lib` Exporter Contract

### 4.1 Invocation

    drogen build <file> --target c-lib -o <out-stem> [--public-name <name>]
        [--lib-kind static|object] [--diag-format json|sexp]

`--target c-lib` is a new value of the existing `--target` option, alongside `wasm`, `c`, and
`wat`. Every other build option keeps its current meaning, and the cache key of the build
cache includes the new target value, so a `c-lib` artifact never shares a cache entry with a
`c` artifact.

| Option | Meaning |
| --- | --- |
| `-o <out-stem>` | The output stem. The exporter writes `<out-stem>.h`, `<out-stem>.c`, and the library artifact named in section 4.5. |
| `--public-name <name>` | The public library name used in the header guard, in the macros of section 4.3, and in the artifact file name. Default: the module name of the source. |
| `--lib-kind static` | Also produce a static library. This is the default. |
| `--lib-kind object` | Produce only object files, so a host build system links them itself. |

A `c-lib` build of a module whose exported function carries an effect other than `pure`,
`alloc`, or `ffi` MUST NOT emit a header that hides the effect. The exported signature
carries the capability token of [CAPABILITIES.md](CAPABILITIES.md), and the header comment
above the prototype names the effect set, so a caller reads the requirement from the header
itself.

### 4.2 Emitted public header

The exporter writes one `<out-stem>.h` file that a C or C++ translation unit can include on
its own:

    /* generated by drogen --target c-lib. Do not edit. */
    #ifndef DRG_LIB_<PUBLIC_NAME>_H
    #define DRG_LIB_<PUBLIC_NAME>_H

    #include <stdint.h>
    #include <stddef.h>

    #ifdef __cplusplus
    extern "C" {
    #endif

    /* ... declarations of section 4.3 ... */

    #ifdef __cplusplus
    }
    #endif

    #endif /* DRG_LIB_<PUBLIC_NAME>_H */

The rules are:

- **Include guard.** One guard, `DRG_LIB_<PUBLIC_NAME>_H`, where `<PUBLIC_NAME>` is the
  public name upper-cased with every character that is not an ASCII letter or digit replaced
  by an underscore. The guard is the only preprocessor condition in the file, and the file has
  no `#pragma once`.
- **C++ wrapper.** The `extern "C" { ... }` block is guarded by `#ifdef __cplusplus`, so one
  header serves both languages. The block opens after the includes and closes before the
  include guard closes, so every declaration of the header sits inside it.
- **No host dependency.** The only includes are the two standard C headers above, so the
  header compiles under `-std=c99 -Wall -Wextra -Werror`, does not depend on
  `include/drogen_rt.h`, and does not expose any runtime helper of [ABI.md](ABI.md)
  section 6.2.
- **No host path, no timestamp.** Nothing else is written into the comment, per section 5.

### 4.3 Exported declarations

- **Visibility macro.** The header defines `DRG_EXPORT` once, before the wrapper opens, as a
  deterministic spelling of the platform visibility attribute: on a Windows target the
  `dllexport` and `dllimport` pair, selected by `DRG_BUILDING_LIBRARY`, and elsewhere
  `__attribute__((visibility("default")))`. A toolchain that supports none of them falls back
  to an empty macro, and the expansion is a pure function of the target triple the build
  already records.
- **Function prototypes.** One prototype per export of the module, in the order fixed by
  section 4.4, spelled with the declaration prefix of [ABI.md](ABI.md) section 6.1 so that
  the C symbol in the header is the symbol the emitted library unit defines:

      DRG_EXPORT int32_t drg_fn_mix(int32_t a, int32_t b);

  The identifier is the escaped Core IR name, `drg_fn_` plus the [ABI.md](ABI.md) section 6.1
  escaping, never the raw Drogen name.
- **Struct typedefs.** One `typedef struct` per exported `struct` type, whose fields are the
  boundary C carriers of [ABI.md](ABI.md) section 4.1 in declaration order, with the same
  offsets and the same padding. The exporter emits no packing attribute and no reordering, so
  the C compiler computes the layout of [ABI.md](ABI.md) section 4.1 for itself. A field
  whose type is not a boundary type is `DRG-E4001`, exactly as for the C99 unit.
- **Enum typedefs.** One `typedef` and one enumerator block per exported `enum` type, in
  declaration order, with the enumerator value equal to the tag of [ABI.md](ABI.md)
  section 4.3, `0` for the first variant.
- **Descriptor and callback typedefs.** The `{ ptr, len }` descriptor typedef matching
  `drg_fat_ptr`, and one typedef per `def-callback` of [FFI.md](FFI.md) section 9.3, are
  emitted only when the module declares them, and only after the corresponding issue has
  landed.
- **Effect comment.** One line of comment above an export names its effect set when the set
  is not `pure`, for example `/* effects: ffi */`.

### 4.4 Deterministic declaration order

The header lists, in this order: the visibility macro, the descriptor typedefs, the struct
and enum typedefs, the callback typedefs, then the function prototypes. Within each group
the entries are sorted by their emitted C identifier in ascending byte order of the ASCII
name, and never by the order the module happens to declare them. The same sort is used for
the companion library unit of section 4.5, so the header and the unit always agree.

### 4.5 Companion library unit and link guidance

The exporter also writes `<out-stem>.c`, one translation unit that includes the emitted
header and the generated C99 unit of [BACKEND_NATIVE.md](BACKEND_NATIVE.md) section 3.1 and
that compiles under `-std=c99 -Wall -Wextra -Werror` with no warning. It is the unit that
defines every `drg_fn_*` symbol the header declares, and it defines nothing the header does
not declare.

Link guidance, which the exporter writes as a comment and which its tests assert:

| Artifact | How it is produced |
| --- | --- |
| `<out-stem>.h` | Written by the exporter. Include it from C and C++. |
| `<out-stem>.c` | Written by the exporter. Compile it as one unit; do not edit it. |
| `<out-stem>.a` | The static archive of the compiled unit, with the deterministic archive determined by the host toolchain flags of [BACKEND_NATIVE.md](BACKEND_NATIVE.md) section 5.5. |
| `<out-stem>.lib` | The same archive on a Windows target. |

- Two objects that include the same header link together because the header defines no
  object with external linkage; the `static inline` helpers of `include/drogen_rt.h` carry
  `DRG_MAYBE_UNUSED` for the same reason ([ABI.md](ABI.md) section 6.2).
- The exporter MUST NOT place a host path, an absolute path, or a timestamp in the archive,
  and it emits `drg_trap` references through the same helper the C99 backend uses, so the
  link never needs an extra object of its own.
- The ABI of this library is the ABI of [ABI.md](ABI.md) and of nothing else. No promise
  beyond that document is made, per section 7.

## 5. Determinism and Reproducibility Obligations

Both directions of the tooling are deterministic by construction, and the obligations below
are the same ones [BACKEND_NATIVE.md](BACKEND_NATIVE.md) section 5.5 already places on the
emitted C99 unit.

1. **No timestamp, host name, process id, user name, or random identifier** in any emitted
   byte, in either the generated Drogen source or the exported C header, unit, or archive.
2. **No host path.** A path of the input file appears in no emitted line. A diagnostic may
   carry a path, because a diagnostic is not an artifact; a `bindgen` output never does.
3. **No `__FILE__`, `__LINE__`, `__DATE__`, or `__TIME__`** in the exported C.
4. **Canonical symbol sorting.** Declarations are ordered by the rule of section 2.5 for
   bindgen and by the rule of section 4.4 for the exporter. Neither direction preserves an
   incidental header or module order.
5. **Stable LF output.** Every emitted file uses one LF byte per line and no CR byte, on
   every host, and ends with one LF. No trailing whitespace, no tab, and no non-ASCII byte.
6. **SHA-256 parity rule.** Two runs over the same input with the same options MUST produce
   byte-identical output, and both directions verify this by comparing the SHA-256 digest of
   the two productions. A difference is `DRG-E4003`
   (`determinism-verification-failure`), the code [DIAGNOSTICS.md](DIAGNOSTICS.md)
   section 4.4 already registers, and never a warning.
7. **Round-trip parity.** The digest of a header the exporter writes and the digest of the
   declarations bindgen reads back out of that header are compared over the declaration
   set, not over the comment lines, so a header that loses or garbles one signature fails
   the check of section 6.

A generated artifact is never cached without its digest being recorded, and the build cache
key of a `c-lib` build includes the public name and the library kind, so two runs that
differ in those options never share stored bytes.

## 6. Verification and Test Plan

### 6.1 Unit tests

| Area | Test |
| --- | --- |
| Scanner | Every token class of section 2.3, including the unterminated comment and the mismatched brace cases of `DRG-E7002`. |
| Type mapping | A table driven test over every row of section 3.2 and every refusal case, asserting the exact diagnostic code. |
| Layout agreement | For each accepted struct of section 3.3, the computed offsets of [ABI.md](ABI.md) section 4.1 are compared with the offsets a host C compiler reports, and a mismatch is a `DRG-E7004`. |
| Name escaping | The generated name of section 2.3 is a legal Drogen symbol for a corpus including hyphens, digits first, and reserved-looking names. |
| Sorting | Two headers with the same declarations in different order bind to the same bytes. |

### 6.2 Golden header diffs

One golden file per fixture under `tests/conformance/bindgen/`, checked as a byte diff:

- `scalar_demo.h` yields `scalar_demo.drg` with the exact expected text.
- `unsupported_demo.h` yields a fixed diagnostic envelope in both `json` and `sexp`, and the
  generated module holds only the declarations section 2.4 keeps.
- `struct_demo.h` and `enum_demo.h` yield the expected declarations once #182 lands, and a
  `DRG-E7004` diagnostic before it.

Every golden pair is byte-compared, so a change in order, spacing, or line ending fails the
test rather than passing a normalized comparison.

### 6.3 Round-trip C++ `extern "C"` call test

The end-to-end fixture is one module, one exported header, and one C++ translation unit:

1. `drogen build tests/conformance/c_lib/mix_demo.drg --target c-lib -o build/mix_demo`
   writes `build/mix_demo.h` and `build/mix_demo.c`.
2. A C++ test file includes `build/mix_demo.h` without wrapping it in its own `extern "C"`,
   proving the header's own wrapper works, and calls one exported function.
3. The test is compiled and linked against the static library, and the observed result is
   compared with the same function run through `drogen run --target wasm`.
4. The same header is included a second time in the same translation unit, proving the
   include guard.
5. The header is also compiled as C99 with `-Wall -Wextra -Werror`, proving it is valid in
   both languages.

A second fixture runs the two directions together: `drogen bindgen` reads the exported
header and the resulting `def-extern` declarations compile as a Drogen module that calls the
same library, which is the round-trip parity check of section 5 rule 7.

### 6.4 CI integration

- The unit tests and the golden diffs run in the existing `sbcl` test job, next to the
  conformance suite, so a `bindgen` change cannot land without them.
- The C++ round-trip needs a host compiler and runs in the job that already compiles the
  emitted C99 units, gated on that compiler being present, so a machine with no compiler
  still runs the golden diffs.
- The determinism test compiles every fixture twice and compares digests, per section 5
  rule 6, and a difference fails the job with `DRG-E4003`.

## 7. Non-Goals

1. **No C preprocessor.** The generator is not a preprocessor. It does not follow
   `#include`, it does not expand a macro, and it evaluates no macro condition. It accepts
   an include guard and an integer constant enumerator, which are the only two preprocessor
   forms of section 2.3, and reports the rest with `DRG-E7003`.
2. **No macro execution beyond that.** A macro that hides a type or a declaration is
   reported as unsupported, never partially expanded.
3. **No full C++ parser.** The generator reads the C99 declaration subset of section 2.3.
   It does not read templates, namespaces, classes, overloads, default arguments,
   references, or `noexcept`, and a header that uses them is a diagnostic. The exporter
   emits the `extern "C"` wrapper of section 4.2 so C++ code can consume a Drogen library,
   and that is the whole of the C++ story here.
4. **No ABI stability promise beyond [ABI.md](ABI.md).** Neither direction adds a stable
   layout, a stable symbol version, or a stable struct size of its own. A struct layout is
   the layout of [ABI.md](ABI.md) section 4.1, a symbol is the symbol of [ABI.md](ABI.md)
   section 6.1, and a boundary type is the type of [FFI.md](FFI.md) section 2. A library
   whose ABI must be pinned follows the versioning rules of [ABI.md](ABI.md) section 7.3.
5. **No dynamic loading contract.** The exporter writes a linkable library, and the
   generator writes static declarations. Neither specifies `dlopen`, `LoadLibrary`, symbol
   lookup, or a plugin protocol.
6. **No ownership or allocation transfer.** The generated bindings inherit the ownership
   rules of [FFI.md](FFI.md) section 3 and section 9.4 unchanged. No destructor, free
   helper, or reference count is invented by either direction.
7. **No packaging or publishing.** Neither direction writes a package manifest, uploads an
   artifact, or touches [PACKAGES.md](PACKAGES.md).

## References

- [FFI.md](FFI.md)
- [ABI.md](ABI.md)
- [BACKEND_NATIVE.md](BACKEND_NATIVE.md)
- [SPEC.md](SPEC.md)
- [DIAGNOSTICS.md](DIAGNOSTICS.md)
- [CAPABILITIES.md](CAPABILITIES.md)
- [CLEANROOM.md](CLEANROOM.md)
