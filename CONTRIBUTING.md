# Contributing to Drogen

## Issues and pull requests

Every change starts from a claimed GitHub issue and lands through a pull request.

1. Claim an issue by commenting on it before you start work.
2. Create your branch from a fresh `origin/main`.
3. Open a pull request against `main` and reference the issue with `Closes #N` in the body.
4. Wait for the required checks to pass and for a review before merging.
5. Delete the source branch after the pull request is merged.

Direct pushes to `main` are not allowed. Merged branches are deleted.

## Branch prefixes

Use one of these prefixes for every branch name:

- `feat/` for new functionality
- `fix/` for bug fixes
- `docs/` for documentation only changes
- `chore/` for repository, tooling, or maintenance work

## Commit author policy

Commits authored for this repository by its maintainer or automation must use:

```
xydrogen-z <364339527+xydrogen-z@users.noreply.github.com>
```

Configure it before committing:

```
git config user.name "xydrogen-z"
git config user.email "364339527+xydrogen-z@users.noreply.github.com"
```

External contributors keep their own git identity for their pull requests.

## Pull request scope

Keep pull requests small and focused. Do not mix refactors with behavior changes in the same pull
request. Update documentation in the same pull request that changes the documented behavior.

## Required checks and hygiene

Two CI jobs must pass on every pull request:

- `hygiene`: scans tracked files for personal absolute paths and requires an SPDX header on line 1
  of every `.lisp` and `.asd` file.
- `sbcl-test`: loads the `drogen` ASDF system and runs `asdf:test-system`.

Hygiene rules enforced on every file, commit message, pull request body, and report:

- An `AGPL-3.0-or-later` SPDX header on line 1 of every `.lisp` and `.asd` file:
  `;;;; SPDX-License-Identifier: AGPL-3.0-or-later`
- No personal absolute paths.
- No em-dashes.
- No secrets, keys, tokens, or unintended binary artifacts.

## Adding Conformance Fixtures

The end-to-end conformance harness in `tests/conformance-tests.lisp` runs every fixture under
`tests/conformance/fixtures/` through the public pipeline, which is `read-source`,
`check-ir-module`, and `emit-wasm-module` reached through `drogen:emit-wasm-source`.

Fixture naming:

- `pos-*.drg` is a Core IR module that must validate cleanly and emit a WebAssembly MVP module.
  The harness also checks that the emitted bytes are identical across two runs.
- `neg-*.drg` is a Core IR module that must be rejected, and the matching `neg-*.expected` file
  holds the single diagnostic code the first reported diagnostic must carry.

Guidelines:

- Keep one fixture per behaviour, and sort order in the harness is by file name, so the report is
  deterministic.
- Write integer literals with an explicit width suffix such as `42i32`, because the canonical
  reader rejects a bare integer with `DRG-E1005`.
- Use lowercase symbol names, because the canonical reader rejects a dotted or mixed case symbol
  with `DRG-E1004`.
- Put the expected code on line 1 of the `.expected` file and nothing else.

Run the suite exactly as CI does:

```
sbcl --non-interactive --eval '(require :asdf)' --eval '(push (truename ".") asdf:*central-registry*)' --eval '(asdf:load-system "drogen")' --eval '(asdf:test-system "drogen")'
```

## SHA-256 repository note

`xydrogen-z/drogen` uses the SHA-256 Git object format. Because `actions/checkout@v4` does not
handle this repository format, CI workflows clone with `git clone` instead of `actions/checkout@v4`.
Keep that approach when you edit `.github/workflows/ci.yml`.

## Tagging a Release

Releases are cut from tags. An annotated tag whose name starts with `v` triggers
`.github/workflows/release.yml`, which builds the standalone `drogen` binary on three runners:
Linux x64 (`drogen-linux-x64`), macOS arm64 (`drogen-macos-arm64`) and Windows x64
(`drogen-windows-x64.exe`). Each binary is smoke-tested on its own runner, then collected into
a single release job that packages the three binaries, `include/drogen_rt.h`, `LICENSE` and one
combined `SHA256SUMS.txt` listing all of them, and publishes every asset on a GitHub Release.

```
git tag -a v0.1.0 -m "Drogen v0.1.0"
git push origin v0.1.0
```

The tag name becomes the release title, and release notes are generated automatically.

## Cleanroom

All contributions must be cleanroom originals. Read [docs/CLEANROOM.md](docs/CLEANROOM.md) before
submitting code, specifications, IR, or backends.
