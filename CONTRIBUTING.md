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

## SHA-256 repository note

`xydrogen-z/drogen` uses the SHA-256 Git object format. Because `actions/checkout@v4` does not
handle this repository format, CI workflows clone with `git clone` instead of `actions/checkout@v4`.
Keep that approach when you edit `.github/workflows/ci.yml`.

## Cleanroom

All contributions must be cleanroom originals. Read [docs/CLEANROOM.md](docs/CLEANROOM.md) before
submitting code, specifications, IR, or backends.
