# AGENTS.md

Machine-oriented guide for AI agents working on or with Drogen.

## Repo map

| Path | Purpose |
| --- | --- |
| `drogen.asd` | ASDF system definitions for `drogen` and `drogen/tests`. |
| `src/` | Compiler source root: packages, diagnostics, reader, printer, expander, checker,
backends, the test runner in `src/test-runner.lisp`, and the CLI driver in `src/cli.lisp`. |
| `tests/` | Test root: `tests/package.lisp`, per-stage test files, conformance fixtures, and
`tests/suite.lisp`. |
| `examples/` | Compilable Drogen programs; `examples/math_utils.drg` is the surface dogfood example. |
| `stdlib/` | Reusable pure surface modules; `stdlib/core.drg` exports the core helpers below. |
| `scripts/` | Helper scripts; `scripts/build-cli.lisp` builds a standalone `drogen` executable image and `scripts/bench_cache.py` benchmarks the build cache. |
| `docs/` | Cleanroom, architecture, and roadmap documents. |
| `.github/workflows/ci.yml` | CI jobs `hygiene` and `sbcl-test`. |
| `.github/pull_request_template.md` | Required pull request sections and cleanroom checkboxes. |

## Standard library

`stdlib/core.drg` is a pure, zero-dependency surface module named `stdlib-core`. Reuse an
export instead of re-deriving it, and keep any change to it pinned by
`tests/conformance/run_stdlib_core_wasm.mjs` and `tests/conformance/run_stdlib_core_c99.c`:

- `i32`: `i32-min`, `i32-max`, `i32-abs`, `i32-clamp`, `i32-sign`.
- `i64`: `i64-min`, `i64-max`, `i64-abs`, `i64-clamp`.
- `f64`: `f64-min`, `f64-max`, `f64-abs`, `f64-clamp`.
- bits (`i32`): `bit-get`, `bit-set`, `bit-clear`, `bit-toggle`, `is-pow2` (returns `bool`).

Every helper is `! (pure)`. `i32-abs` of `INT32_MIN` and `i64-abs` of `INT64_MIN` wrap
back to the input, and the bit helpers mask `pos` with `31` per the WebAssembly shift rule.

## Parametric generics

`src/generics.lisp` is a pure surface to surface pass that runs in `lower-module` right
after macro expansion and before lowering. A `def-fn` or a `def-struct` declares its type
parameters in a square bracket list after its name, and an instantiation names its type
arguments the same way, with no inference:

```
(def-fn identity [t] ((x t)) -> t ! (pure) x)
(identity [i32] 42i32)
(def-struct pair [a b] (first a) (second b))
(struct-size (pair [i32 i64]))
```

- The mangled name of one specialization is the declared name, two underscores, and the
  type arguments joined by underscores: `identity__i32`, `pair__i32_i64`.
- Identical instantiations are deduplicated and emitted in lexicographic order of their
  mangled names, so the output does not depend on the order of the call sites.
- Generic to generic calls are resolved transitively with a bounded fixpoint.
- Every generic declaration is removed, and an `(exports ...)` entry that names a generic
  is replaced by the sorted list of its concrete specializations, so the lowerer, the
  checker, and both backends only see concrete declarations.
- A wrong type argument count is `DRG-E3002`; an unknown generic, an unknown type
  argument, or a repeated type parameter is `DRG-E3003`.
- `drogen:monomorphize-module` and `drogen:monomorphize-source` are the public entry
  points, and a module without generics comes back node for node.

`examples/generics_demo.drg` is the surface example and `tests/generics-tests.lisp` covers
the specializations, the deduplication, the emission order, the rejections, the untouched
non generic modules, and the demo values on Wasm and C99.

## Language invariants

Any code, specification, or IR proposal for Drogen must preserve these invariants:

- Canonical single-form S-expressions: one unambiguous surface form per construct, no reader
  ambiguity, no read-time sugar.
- Deterministic output: identical inputs produce byte-identical compiler output.
- Explicit types and effects: typing and effect information is written in the source and checked
  statically, never inferred silently.
- Structured diagnostics: every error carries a stable machine-readable code and structured fields,
  not prose only.

## Workflow

1. Claim the GitHub issue by commenting on it.
2. Branch from a fresh `origin/main` using the `feat/`, `fix/`, `docs/`, or `chore/` prefix.
3. Keep the pull request focused on one issue.
4. Update documentation in the same pull request.
5. Verify hygiene and run the SBCL test suite before pushing.
6. Open the pull request against `main` and reference `Closes #N`.

Local test command, identical to CI (4,366 checks today):

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(asdf:test-system "drogen")'
```

## Command line driver

`src/cli.lisp` provides `drogen:cli-run` and `drogen:main`:

- `(cli-run args &key (out *standard-output*) (err *error-output*))` returns an integer exit
  code (`0` success, `1` diagnostics reported, `2` invalid usage) and never calls `uiop:quit`,
  so tests exercise every subcommand in process.
- `(main &optional (args (uiop:command-line-arguments)))` calls `(uiop:quit (cli-run args))`.

Subcommands: `version`, `format <file>`, `check <file> [--diag-format json|sexp]`,
`fix <file> [--apply] [--format json|sexp|text]`, `expand <file> [--trace]
[--trace-format json|sexp]`, `build <file> --target wasm|c|wat -o <out> [--max-mem <pages>] [--max-fuel <ticks>]
[--diag-format json|sexp] [--contracts check|strip] [--emit-sourcemap <path>] [--no-cache]
[--cache-dir <dir>]`, `query <file>
[--format json|sexp]`, `pkg verify [<dir>] [--format json|sexp]`, `mcp`, `run <file>
[--target wasm|c] [--fn <name>] [--args <v1,v2,...>] [--max-mem <pages>]
[--max-fuel <ticks>] [--diag-format json|sexp] [--contracts check|strip]`, and `test <file> [--target wasm|c] [--format
json|sexp|text] [--max-mem <pages>] [--contracts check|strip]`.

`fix` drives the repair engine of `src/fix.lisp`. `drogen:apply-text-edits` applies a list
of `(:span ... :replacement ...)` edits in reverse offset order and rejects every overlap,
and `drogen:fix-source` repairs one source text and returns the fixed text, the applied
edits, the remaining diagnostics, and whether the text changed. A `--apply` run writes the
repaired text back and exits `0` only when the unit then checks clean; a dry run never
writes. DRG-E1005 bare literals, DRG-E3004 missing effect tags, and canonical formatting
drift are the repairs the engine computes today.

`build` consults the content addressed build cache of `src/cache.lisp` unless `--no-cache` is
given. The key of one build is
`SHA-256(version + "\n" + target + "\n" + max-mem + "\n" + max-fuel + "\n" + contracts + "\n" + source text)`,
where `max-mem` is the `--max-mem` page ceiling, `max-fuel` is the `--max-fuel` metering
budget, and `contracts` is the `--contracts` mode, so any edit to the source and any change
of ceiling, fuel budget, or contract mode produces a new key and a cache hit copies the bytes a miss would have emitted. The cache root is
`--cache-dir <dir>` when given, else the `DROGEN_CACHE_DIR` environment variable, else
`build/cache/`. A rejected build is never stored. The pure helpers
are `cache-key`, `cache-lookup`, `cache-store`, `cache-clear`, and `cache-default-directory`.
`scripts/bench_cache.py` measures cold and warm build latency over the example set and checks
that every cold and warm artifact is byte identical.

`build --emit-sourcemap <path>` writes the deterministic v0.1 JSON source map of
`src/sourcemap.lisp` (docs/DIAGNOSTICS.md section 8) beside the artifact and bypasses the
build cache, so a build without the flag keeps its output byte identical. `build-sourcemap`
records one sorted mapping per function with the `def-fn` span and the Wasm Code section
body offset or the C99 or WAT definition line, `emit-sourcemap-json` serializes it, and
`resolve-trap-location` maps a Wasm trap offset or a C99 line back to `{ file, fn, line,
col }`. `tests/sourcemap-tests.lisp` pins all three targets, trap localization,
determinism, and the unchanged default build.

`run` compiles the source, invokes the named export (`--fn`, default `main`) with the
comma separated integer `--args` values, and prints the returned value on stdout. The wasm
target instantiates the module with `node`, and the C target compiles a small driver with
`cc`, `gcc`, or `clang`. Every artifact of one invocation lives in a scratch directory
under `/tmp` (`TMPDIR`, `TEMP`) that is removed again before the command returns.

`test` runs the built-in `(def-test name expr)` blocks of `src/test-runner.lisp`. A
block body is a `bool` expression over the functions of the same module, and a repeated
test name or a malformed block is `DRG-E3003`. Normal lowering strips every `def-test`
member, so `check`, `build`, and `run` emit artifacts that carry no test code; the runner
is the only consumer of the blocks and it drives them by synthesizing a module with one
exported zero argument `bool` wrapper `__drg_test_<name>` per test. `drogen:extract-module-tests`
returns the blocks of a read module in declaration order and `drogen:run-module-tests`
returns the report text, the diagnostics of a rejected module, and the exit code. The
report is the `text`, `json`, or `sexp` record of the `--format` option: `0` when every
test passed, `1` when a test failed or the module was rejected, and `2` on invalid usage.
`examples/tested_math.drg` is the surface example of the command.

Executable contract annotations of issue #77 live in `src/lower/lower.lisp`: a `def-fn`
body may carry leading `(pre expr)` and `(post expr)` clauses with `result` bound to the
returned value in a post, and a `loop` body may carry leading `(invariant expr)` clauses.
Every predicate is checked as `bool` and a malformed clause or non-bool predicate is
`DRG-E3003`. In `--contracts check` mode (the default) the lowerer emits a deterministic
trap check before the body, before every return, and at the loop header, which requires
the `panic` effect; in `--contracts strip` mode it drops every clause, so the emitted wasm,
WAT, and C99 are byte identical to the contract free function. `examples/contracts_demo.drg`
is the surface example and `tests/contracts-tests.lisp` covers lowering, strip identity, and
checked traps on Wasm and C99.

`check` and `build` accept two source surfaces and detect them from the parsed top level forms.
A source whose top level form is `(module ...)`, optionally preceded by `def-macro` definitions,
is a surface program: it is passed through `lower-module` and the resulting `(ir-module ...)`
node is validated and emitted. A source whose top level form is `(ir-module ...)` stays on the
unchanged Core IR path. `examples/math_utils.drg` is the end to end surface example used by
`tests/cli-tests.lisp` and by the `verify-backends` CI job.

Invoke it directly with SBCL:

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(drogen:main (list "check" "file.drg"))'
```

Build a standalone executable image and call it without SBCL:

```
DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp
./build/drogen version
./build/drogen check examples/math_utils.drg
./build/drogen build examples/loops.drg --target wasm -o loops.wasm
```

`scripts/build-cli.lisp` reads the optional output path from the `DROGEN_OUT` environment
variable, defaulting to `build/drogen`, creates the parent directory, and dumps the image with
`sb-ext:save-lisp-and-die` on a zero argument toplevel that calls `drogen:main`. `build/` is
gitignored, so a built image is never committed.

## MCP tool server

`src/mcp/server.lisp` implements a minimal stdio Model Context Protocol server, entered
with `drogen mcp`. It speaks newline delimited JSON-RPC 2.0 (`initialize`, `ping`,
`tools/list`, `tools/call`) and exposes the tools `drogen_version`, `drogen_check`,
`drogen_format`, `drogen_expand`, `drogen_query`, `drogen_build`, and `drogen_pkg_verify`.
The pure helpers `drogen:mcp-serve` and `drogen:mcp-handle-line` are what `tests/mcp-tests.lisp`
drives in process, so a tool can be tested without spawning a subprocess.

Point an MCP client at the built image:

```json
{
  "mcpServers": {
    "drogen": {
      "command": "drogen",
      "args": ["mcp"]
    }
  }
}
```

## Rules

- Cleanroom only: never copy third-party source code, grammar tables, or emitter tables.
- `;;;; SPDX-License-Identifier: AGPL-3.0-or-later` on line 1 of every `.lisp` and `.asd` file.
- No personal absolute paths in files, commits, pull request bodies, or reports.
- No em-dashes in files, commits, pull request bodies, or reports.
- Never claim an unimplemented feature exists. Every stage of the pipeline is implemented and
  pinned by tests on `main`. Closures of issue #88 (PR #166) and the stage-1 scalar checker and
  Wasm emitter of issue #109 (PR #168) are merged on `main`; the concurrency of
  `docs/CONCURRENCY.md` (`#187`, `#188`) and full Stage-2 == Stage-3 self-hosting (`#193`)
  remain planned or open and MUST be named as such. `docs/ROADMAP.md` holds the normative
  **v1.0.0 Readiness Checklist** of what is verified and what still gates the release.

## References

- [docs/AI_COOKBOOK.md](docs/AI_COOKBOOK.md) for the compact grammar, CLI, and diagnostic
  repair reference an agent needs before writing or fixing Drogen source.
- [CONTRIBUTING.md](CONTRIBUTING.md)
- [docs/CLEANROOM.md](docs/CLEANROOM.md)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- [docs/ROADMAP.md](docs/ROADMAP.md)
