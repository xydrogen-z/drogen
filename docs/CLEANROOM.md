# Cleanroom Policy

## Purpose

Drogen must be a strictly original work so that all of its code, specifications, IR, and backends can
be released under the GNU Affero General Public License v3.0. See [LICENSE](../LICENSE).

## Rules

- Study public papers, published specifications, and external languages only to learn mechanisms and
  ideas. Mechanisms are not copied text.
- Never copy third-party source code.
- Never copy verbatim grammar tables, emitter tables, or diagnostic tables from another project
  unless that source carries an explicit license that is compatible with AGPL-3.0-or-later and the
  provenance is recorded in the pull request.
- Write every identifier, comment, and document sentence from scratch.
- When a design is derived from an external mechanism, describe the mechanism in your own words in
  the pull request body.

## SPDX header requirement

Line 1 of every new `.lisp` and `.asd` file must be exactly:

```
;;;; SPDX-License-Identifier: AGPL-3.0-or-later
```

The `hygiene` CI job fails a pull request when any `.lisp` or `.asd` file is missing this header.

## No secrets, keys, personal paths, or unintended binaries

Tracked files must not contain:

- Secrets, API keys, or access tokens.
- Personal absolute paths of any machine or user account.
- Unintended binary artifacts; if a binary asset is truly required, call it out in the pull request.

Em-dashes are also disallowed in files, commit messages, pull request bodies, and reports.

## Documentation provenance checklist

Every pull request body must carry the checklist from
[`.github/pull_request_template.md`](../.github/pull_request_template.md) with these boxes checked:

- Original cleanroom implementation
- `AGPL-3.0-or-later` SPDX header on new source files
- No personal paths or secrets
- No em-dashes

If any box cannot be checked, explain why in the pull request body before requesting review.
