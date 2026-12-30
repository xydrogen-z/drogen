# Drogen

Drogen is a cleanroom, Lisp-based programming language designed specifically for AI agents.

The language is optimized for unambiguous parsing, deterministic compilation, explicit effects,
and machine-readable diagnostics rather than for human syntactic sugar. Drogen is bootstrapped in
Common Lisp (SBCL) and targets deterministic WebAssembly and native compilation.

## Current status

- Version: `v0.1.0-dev`
- Scaffolding is complete: the ASDF system definition, source and test package layout, repository
  CI, and PR template are in place.
- No compiler passes are implemented yet. Specifications and compiler passes are tracked via
  GitHub issues, and each stage is listed in [docs/ROADMAP.md](docs/ROADMAP.md).
- What exists today: `src/package.lisp`, `tests/package.lisp`, and `tests/suite.lisp`.

## Quick start

Requires SBCL.

Run the test suite exactly as CI does:

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(asdf:test-system "drogen")'
```

## Command line

The driver lives in `src/cli.lisp`. `drogen:cli-run` is a pure function of its argument list
and returns the process exit code (`0` success, `1` rejected source, `2` invalid usage), so tests
drive every subcommand in process. `drogen:main` is the only entry point that quits.

Subcommands:

```
version
format <file>
check <file> [--diag-format json|sexp]
expand <file> [--trace]
build <file> --target wasm|c|wat -o <out> [--diag-format json|sexp]
```

`check` and `build` accept both source surfaces and pick the right path on their own:

- a surface Drogen program, whose top level form is `(module ...)`, optionally preceded by
  `def-macro` definitions. It is expanded and lowered to Core IR by `lower-module` before the
  module is validated or emitted.
- a Core IR unit, whose top level form is `(ir-module ...)`. It is validated and emitted
  directly, unchanged.

The repository ships a multi-function surface example, `examples/math_utils.drg`, so the whole
surface path is compilable straight from the command line:

```
drogen check examples/math_utils.drg
drogen build examples/math_utils.drg --target wasm -o math_utils.wasm
drogen build examples/math_utils.drg --target c -o math_utils.c
```

The example exports `square`, `clamp-positive`, and `sum-of-squares` over real `i32`
arithmetic with the typed operators `i32.mul`, `i32.lt`, and `i32.add`. The `verify-backends`
job of CI executes both emitted artifacts: `tests/conformance/run_math_utils_wasm.mjs` runs the
Wasm build in Node, and `tests/conformance/run_math_utils_c99.c` runs the C99 build under
`gcc`, and both assert the same eight results.

Run one subcommand without building an executable image:

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(drogen:main (list "check" "file.drg"))'
```

The driver never prints prose to stdout: `check` writes the canonical diagnostic envelope
(JSON by default, S-expression with `--diag-format sexp`) and `format` and `expand` write the
canonical surface form from `print-program`.

## Documentation

- [CONTRIBUTING.md](CONTRIBUTING.md): issue and pull request workflow, branch prefixes, commit
  author policy, and required checks.
- [AGENTS.md](AGENTS.md): machine-oriented guide for AI agents working on Drogen.
- [docs/CLEANROOM.md](docs/CLEANROOM.md): cleanroom policy and documentation provenance rules.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): compiler pipeline overview and component status.
- [docs/ROADMAP.md](docs/ROADMAP.md): staged milestones linked to GitHub issues.

## License

Drogen is licensed under the GNU Affero General Public License v3.0. See [LICENSE](LICENSE).
