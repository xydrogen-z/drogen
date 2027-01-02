# Drogen Debug Information Specification v0.1

| Field | Value |
| --- | --- |
| Status | Implemented (live C99 `#line` + `-g`, live ELF64 DWARF v5 embedding, standalone COFF CodeView section/PDB emitter awaiting future Win64 COFF backend) |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, compiler tables, or emitter tables. |
| Issue | #192 (Debug info emission) |
| Implementation state | **Implemented in `src/debug-info.lisp`, `src/backend/native/c99-emitter.lisp`, `src/backend/native/elf64.lisp`, and `src/cli.lisp`.** C99 `#line` directives and `-g` compilation are live under `--debug`; direct native ELF64 objects (`--target native` / `--target elf64`) embed deterministic DWARF v5 sections (`.debug_info`, `.debug_abbrev`, `.debug_line`, `.debug_str`) directly into the emitted `.o` under `--debug` / `--debug-level <0\|1\|2>` with real `.text` function offsets and sizes, zero timestamps, and zero personal paths while keeping default builds byte-identical; and deterministic standalone COFF CodeView (`.debug$S`, `.debug$T`, deterministic PDB GUID/age) section emitters and structural round-trip readers are shipped awaiting a future Win64 COFF backend. |
| Depends on | `docs/SPEC.md`, `docs/ABI.md`, `docs/BACKEND_NATIVE.md`, `docs/DIAGNOSTICS.md` |

This document specifies how a Drogen build emits debug information so that Drogen programs
can be stepped and inspected at source level in `gdb`, `lldb`, and `WinDbg`. It is a
specification only. The key words MUST, MUST NOT, SHOULD, and MAY are used with the
normative meaning given in `docs/CORE_IR.md`, and the same meaning carries into every
section.

Determinism is a first class requirement, not a debugging convenience. A build without a
debug request MUST emit exactly the bytes it emitted before this feature existed, and a
build with a debug request MUST be byte-identical across hosts, directories, and clock
values.

## 1. Goals and Non-Goals

Goals:

- Source-level debugging of Drogen programs in `gdb`, `lldb`, and `WinDbg`: functions, line
  tables, and local variable spans resolve to the originating `.drg` source position.
- Deterministic builds are preserved. Debug emission is opt-in through `--debug` on the
  `build`, `run`, and `test` commands, or through `--emit-debug <path>` on `build` for the
  standalone side file. A build that passes neither flag MUST stay byte-identical to the
  pre-feature output of the same commit.
- Reuse of the deterministic source map of `#104` (`src/sourcemap.lisp`) instead of a second
  independent span computation.
- Zero host absolute paths and zero host timestamps in every debug section, so two builds
  from two machines agree bit for bit.

Non-goals for v0.1:

- Debugging WebAssembly output. The `wasm` target keeps its source map of `#104` and does not
  gain a DWARF section.
- Optimized-code debugging, inlined frame reconstruction, and variable location across
  `--contracts strip`.
- Any debug information for the self-hosted stage-1 compiler under `selfhost/`.

## 2. Flags and Interaction With the Source Map

| Flag | Commands | Effect |
| --- | --- | --- |
| `--debug` | `build`, `run`, `test` | Requests debug emission for the selected target and keeps the debug side file beside the output artifact. |
| `--emit-debug <path>` | `build` | Writes the standalone debug side file to `<path>`. Requires `--debug`; a request without it is a usage error. |
| `--debug-level <0\|1\|2>` | `build` | Optional verbosity selector. Level `0` is the default of `--debug`, level `2` adds type and struct member entries. |

Rules:

- Omitting every debug flag MUST NOT change one byte of any emitted artifact, and the build
  cache key MUST NOT include a debug flag that is absent.
- Passing `--debug` bypasses the build cache for that invocation, exactly like
  `--emit-sourcemap` in `docs/DIAGNOSTICS.md` section 8, so the debug sections always match
  the artifact of that invocation.
- `--debug` on the `wasm` target is accepted and emits no debug section. The invocation
  still writes the `#104` source map when `--emit-sourcemap` is given.
- `run` and `test` with `--debug` build with debug sections and then execute as usual. The
  runtime trap backtrace of `#104` MUST remain unchanged.

The source map of `#104` stays the single source of truth for spans. Every debug record in
section 4 and section 5 MUST be derived from the `sourcemap` and `sourcemap-mapping` records
of `src/sourcemap.lisp`: the `fn`, `source-line`, `source-col`, `source-end-line`,
`source-end-col`, and `target-line` fields, in the mapping order fixed by
`sourcemap-sort-mappings`. A debug emitter MUST NOT recompute a span from the surface text.

## 3. Coordinate Convention and Path Policy

Every path that appears in a debug section MUST be repo-relative with POSIX forward slashes.

- The compilation directory is the empty string by default. When the build sets a
  compilation directory explicitly through `DROGEN_DEBUG_COMP_DIR`, the value MUST be
  normalized to a repo-relative POSIX path before emission.
- No debug section, no side file, and no `#line` directive MAY contain a drive letter, a user
  home directory, a temporary directory, or any other absolute host path.
- Line numbers are 1-based and column numbers are 1-based, matching
  `sourcemap-mapping.source-line` and `sourcemap-mapping.source-col` of `#104`.
- A file name recorded in a debug line table is the `source-file` of the source map after
  the path policy of this section is applied.

## 4. C99 Backend Path

Implemented in `src/backend/native/c99-emitter.lisp`. The C99 emitter provides a debug mode
(`:debug-lines`, enabled by `--debug` in `src/cli.lisp`) that only adds preprocessor line
directives and never changes the emitted code.

Line directives:

- In debug mode the emitter MUST emit a `#line <n> "<path>"` directive before every function
  body it renders, where `<n>` is the 1-based `source-line` of the matching source map
  mapping and `<path>` is the repo-relative POSIX path of section 3.
- The directive MUST be placed so that the line directive applies to the first statement line
  of the function and so that the diagnostic line numbers reported by a C compiler for the
  emitted unit continue to point at the `.drg` source.
- A function that has no source map mapping MUST NOT receive a directive, and the emitter
  MUST NOT emit an invented line number.
- Outside debug mode the emitter MUST NOT emit any `#line` directive, keeping the emitted
  unit byte-identical to the pre-feature output.

The emitted unit MUST stay strict C99 and MUST compile clean under
`clang -std=c99 -Wall -Wextra -Werror` and under `gcc -std=c99 -Wall -Wextra -Werror`, with
`-g` requested so the C compiler produces the final DWARF from the directives.

## 5. Native Backend Path

Live DWARF v5 embedding into direct native x86-64 ELF64 objects (`--target native` /
`--target elf64`) is implemented in `src/backend/native/elf64.lisp` and
`src/debug-info.lisp` (`debug-build-elf-dwarf-sections`), emitting non-allocatable
`SHT_PROGBITS` `.debug_info`, `.debug_abbrev`, `.debug_line`, and `.debug_str` sections
with real `.text` function offsets and sizes whenever `--debug` is set. Builds without
`--debug` omit those sections and stay byte-identical to the default 9-section ELF64
layout. Deterministic standalone COFF CodeView section emitters (`.debug$S`, `.debug$T`,
deterministic PDB GUID/age) and structural round-trip readers are implemented in
`src/debug-info.lisp` awaiting a future Win64 COFF backend.

### 5.1 DWARF v5 on ELF and Mach-O

For ELF and Mach-O outputs the debug writer MUST emit the following DWARF v5 sections:

| Section | Required content |
| --- | --- |
| `.debug_info` | One `DW_TAG_compile_unit` per translation unit and one `DW_TAG_subprogram` per Drogen function. |
| `.debug_abbrev` | The abbreviation table referenced by `.debug_info`, sorted deterministically. |
| `.debug_line` | The line number program of section 6, one row set per source file. |
| `.debug_str` | The string table referenced by the compilation unit and subprogram names. |

Determinism rules for the DWARF path:

- No `DW_AT_producer` string may embed a version timestamp, host name, or host path.
- The compilation directory attribute MUST follow the path policy of section 3 and MUST be
  the empty string unless a repo-relative value is set.
- No section may carry a wall clock value, a build identifier derived from one, or a
  random file identifier. Any file identifier a target format requires MUST be derived
  deterministically from the source digests, for example from
  `query-sha256-hex` over the translation unit text.
- `.debug_info` and `.debug_line` row order MUST follow the sorted mapping order of `#104`,
  so two runs produce identical sections.

### 5.2 CodeView and PDB on Windows COFF

For Windows COFF outputs the debug writer MUST emit the CodeView symbol and type sections:

| Section | Required content |
| --- | --- |
| `.debug$S` | The CodeView symbol subsections, including the section contributions, object name, and the line contribution for each function. |
| `.debug$T` | The CodeView type record stream. |

PDB side file:

- When `--emit-debug <path>` is given on Windows the writer MUST also produce the PDB
  metadata for the same translation unit at `<path>`, with the same symbol and line records
  that `.debug$S` carries.
- The PDB GUID and age MUST NOT be random. The GUID MUST be derived deterministically, for
  example from `query-sha256-hex` over the translation unit text and the repo-relative source
  path, so a rebuild of unchanged inputs reproduces the same PDB identity.
- The PDB must record the compilation directory under the path policy of section 3 and MUST
  NOT record a host absolute path.

## 6. Line Table Construction

The line table is the shared output that both the DWARF and the CodeView writers consume.
The construction MUST be identical on both targets.

| Column | Source |
| --- | --- |
| Address | The emitted function address determined by the backend. |
| File | The repo-relative POSIX path of the matching source map mapping. |
| Line | The 1-based `source-line` of the matching source map mapping. |
| Column | The 1-based `source-col` of the matching source map mapping. |
| End sequence | Set on the last row of the file. |

Rules:

- One row MUST be emitted per function mapping that the backend actually emitted, in the
  sorted mapping order of `#104`.
- Line numbers MUST be monotonically non-decreasing inside one file sequence; a mapping out
  of order is a backend error, not a silently sorted table.
- The line table MUST NOT include a row for a synthetic helper or a dispatch function of
  `docs/BACKEND_NATIVE.md` section 0.1 unless that function has a source mapping.

## 7. Determinism Requirements

A build with any debug flag MUST satisfy all of the following:

- Reproducibility: two builds of unchanged inputs in two different directories MUST produce
  byte-identical debug sections and side files.
- No clock: no timestamp, no build date, and no sequentially assigned identifier that
  depends on order of invocation outside the sorted mapping order.
- No host state: no host name, no user name, no absolute path, and no environment value that
  is not documented in this specification.
- Defaults unchanged: any build without a debug flag MUST emit the exact bytes emitted by
  the same commit before this feature, verified by a byte comparison in the test suite.

## 8. Verification Plan

The implementation MUST add automated smoke tests, and the tests MUST be deterministic and
free of external debugger dependencies where possible:

1. Line table round-trip. Build a small sample program with `--debug`, read the emitted
   `.debug_line` or CodeView line contribution back with the test helper, and assert that
   every row resolves to the same `fn`, `line`, and `col` that
   `resolve-trap-location` of `#104` reports for the same function.
2. Determinism. Build the same sample twice into two separate temporary directories and
   assert that the debug sections and the debug side file are byte-identical.
3. Unchanged default build. Build the same sample without any debug flag and assert byte
   equality against a recorded artifact of the pre-feature commit.
4. Path policy. Assert that no debug section and no debug side file contains a drive letter,
   a backslash separator, or an absolute host path, and that no `#line` directive in a debug
   C99 build contains an absolute path.
5. C99 hygiene. Compile a debug C99 build with `-std=c99 -Wall -Wextra -Werror -g` and
   assert a clean compile and a resolvable line table.
6. Variable spans. With `--debug-level 2`, assert that a declared local of a sample function
   appears in the debug record with the source line of its declaration.

A failure of any check is a test failure and is reported with the offending section name and
the expected and actual values.

## 9. Cleanroom and License

All text, identifiers, section layouts, and tables in this document and in the code that
implements it are original cleanroom work written for Drogen under
`AGPL-3.0-or-later`. The DWARF and CodeView formats are public specifications that were read
only to learn their mechanisms; no table, string, or code excerpt was copied from another
compiler, linker, or debugger project. New source files MUST carry the SPDX header
`;;;; SPDX-License-Identifier: AGPL-3.0-or-later` on line 1.
