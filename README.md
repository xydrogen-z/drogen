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

## Documentation

- [CONTRIBUTING.md](CONTRIBUTING.md): issue and pull request workflow, branch prefixes, commit
  author policy, and required checks.
- [AGENTS.md](AGENTS.md): machine-oriented guide for AI agents working on Drogen.
- [docs/CLEANROOM.md](docs/CLEANROOM.md): cleanroom policy and documentation provenance rules.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): compiler pipeline overview and component status.
- [docs/ROADMAP.md](docs/ROADMAP.md): staged milestones linked to GitHub issues.

## License

Drogen is licensed under the GNU Affero General Public License v3.0. See [LICENSE](LICENSE).
