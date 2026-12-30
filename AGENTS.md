# AGENTS.md

Machine-oriented guide for AI agents working on or with Drogen.

## Repo map

| Path | Purpose |
| --- | --- |
| `drogen.asd` | ASDF system definitions for `drogen` and `drogen/tests`. |
| `src/` | Compiler source root: packages, diagnostics, reader, printer, expander, checker,
backends, and the CLI driver in `src/cli.lisp`. |
| `tests/` | Test root: `tests/package.lisp`, per-stage test files, conformance fixtures, and
`tests/suite.lisp`. |
| `docs/` | Cleanroom, architecture, and roadmap documents. |
| `.github/workflows/ci.yml` | CI jobs `hygiene` and `sbcl-test`. |
| `.github/pull_request_template.md` | Required pull request sections and cleanroom checkboxes. |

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

Local test command, identical to CI:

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
`expand <file> [--trace]`, and `build <file> --target wasm|c|wat -o <out> [--diag-format
json|sexp]`.

Invoke it directly with SBCL:

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(drogen:main (list "check" "file.drg"))'
```

## Rules

- Cleanroom only: never copy third-party source code, grammar tables, or emitter tables.
- `;;;; SPDX-License-Identifier: AGPL-3.0-or-later` on line 1 of every `.lisp` and `.asd` file.
- No personal absolute paths in files, commits, pull request bodies, or reports.
- No em-dashes in files, commits, pull request bodies, or reports.
- Never claim an unimplemented feature exists. Only the ASDF scaffold and CI exist today; mark
  every compiler stage as planned or in design until it is actually implemented and tested.

## References

- [CONTRIBUTING.md](CONTRIBUTING.md)
- [docs/CLEANROOM.md](docs/CLEANROOM.md)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- [docs/ROADMAP.md](docs/ROADMAP.md)
