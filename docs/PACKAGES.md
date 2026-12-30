# Packages: manifest and lockfile

Status: implemented (v0.1). Source: `src/pkg.lisp`. Tests: `tests/pkg-tests.lisp`.

Drogen packages are content addressed: the package manifest declares what a package is and
which files it ships, the lockfile records the SHA-256 digest of every one of them, and
`drogen pkg verify` recomputes those digests and refuses to continue when a single byte
differs. This document specifies both documents and the verification rules. Every rule in
it is normative.

## 1. Package root

A package is a directory called the package root. It holds two fixed documents plus the
files they declare:

```
<root>/
  drogen.pkg.drg    the manifest
  drogen.lock       the lockfile
  src/main.drg      an entrypoint, at the path the manifest declares
  vendor/util/...   the files of a path dependency
```

Both document names are fixed. A package root never holds more than one of either.

Both documents are ordinary Drogen S-expressions read by the canonical reader of
`src/reader/reader.lisp`, so they reuse the reader's grammar, its spans, and its
diagnostics. There is no second grammar and no reader sugar.

## 2. Manifest: `drogen.pkg.drg`

The manifest is exactly one `(pkg ...)` form. Its members may appear in any order, and the
order never affects the result of any command.

```
(pkg
  (name "<package-name>")
  (version "<version>")
  (entry "<relative-path>")
  (dep (name "<dependency-name>") (path "<relative-path>"))
  (dep (name "<dependency-name>") (git "<url>") (rev "<revision>")))
```

### 2.1 Members

| Member | Cardinality | Shape | Rule |
| --- | --- | --- | --- |
| `name` | exactly one | `(name "text")` | ASCII letters, digits, `.`, `_`, or `-`, at least one character. |
| `version` | exactly one | `(version "text")` | ASCII letters, digits, `.`, `+`, or `-`, at least one character. |
| `entry` | one or more | `(entry "path")` | A safe relative path (section 5). Each path appears at most once. |
| `dep` | zero or more | see section 2.2 | Each dependency name appears at most once. |

Any other member is rejected with `DRG-E5002`. A member that does not hold exactly one
string literal is rejected with `DRG-E5002`. Rejected members never produce a partial
manifest: a manifest is either accepted whole or rejected whole.

### 2.2 Dependencies

A `dep` member is one of two kinds, and never both:

```
(dep (name "util") (path "vendor/util"))            local path dependency
(dep (name "net") (git "https://example.invalid/net.git") (rev "<40 or 64 hex digits>"))
```

- `name` is required and obeys the package name rule of section 2.1.
- A local path dependency carries `path`, a safe relative path inside the package root.
  Its content is the directory that path names, digested as a whole (section 4.2).
- A git dependency carries `git` and `rev`. `rev` is a full object name: 40 or 64 lower
  case hexadecimal digits. A git dependency is not resident in the package root, so
  verification checks its recorded identity instead of its bytes (section 6).
- A `dep` member that carries both `path` and `git`, or neither, is rejected with
  `DRG-E5002`. A `dep` member inside the manifest never carries `digest`: digests belong
  to the lockfile only.

## 3. Lockfile: `drogen.lock`

The lockfile is exactly one `(lock ...)` form. Its members may appear in any order.

```
(lock
  (package (name "<package-name>") (version "<version>") (digest "sha256:<64 hex>"))
  (file (path "<relative-path>") (digest "sha256:<64 hex>"))
  (dep (name "<dependency-name>") (path "<relative-path>") (digest "sha256:<64 hex>"))
  (dep (name "<dependency-name>") (git "<url>") (rev "<revision>") (digest "sha256:<64 hex>")))
```

### 3.1 Members

| Member | Cardinality | Shape | Rule |
| --- | --- | --- | --- |
| `package` | exactly one | `(package (name ...) (version ...) (digest ...))` | `name` and `version` repeat the manifest values; `digest` is the package digest of section 4.3. |
| `file` | zero or more | `(file (path "p") (digest "d"))` | One record per entrypoint. Each path appears at most once. |
| `dep` | zero or more | see section 2.2 plus `digest` | One record per dependency. Each dependency name appears at most once. |

A record whose digest is not a canonical digest string (section 4) is rejected with
`DRG-E5004`. So is any member that is not part of the format, any duplicated key, and any
`file` path that is not a safe relative path.

### 3.2 Canonical digest string

A digest is written as the algorithm name, a colon, and 64 lower case hexadecimal digits:

```
sha256:<64 lower case hex digits>
```

Uppercase hexadecimal, a missing prefix, a truncated digest, or any other spelling is
rejected with `DRG-E5004`.

## 4. Content digests

Every digest is computed by the SHA-256 implementation of `src/query.lisp`
(`query-sha256-hex` and its octet entry point). No other hash function is used anywhere in
this module. Two rules make the digests reproducible on every host:

- A file digest covers the raw bytes of the file, unmodified. Nothing is normalized before
  hashing: a carriage return, a trailing newline, and a byte order mark all change the
  digest. This is the reason the repository keeps every committed file at LF endings.
- A listing digest sorts its entries by key in ascending byte order before hashing, so the
  order a caller inserts entries in, and the order a host file system reports them in,
  never reach a digest.

### 4.1 File digest

```
file-digest(path) = "sha256:" + hex(sha256(raw bytes of path))
```

An empty file digests to
`sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855`.

### 4.2 Directory digest and listing digest

A listing is a list of `(key . digest)` pairs. Its canonical text is one line per pair,
sorted by key in ascending byte order:

```
<key> <digest>\n
```

The key is written verbatim, then one space, then the full digest string, then one line
feed. The listing digest is the SHA-256 of the UTF-8 bytes of that text, with the usual
`sha256:` prefix. A listing with no entry digests to the SHA-256 of the empty string.

The directory digest of a directory is the listing digest of every regular file below it,
where the key is the path of the file relative to that directory, spelled with forward
slashes, and the digest is the file digest of that file. An empty directory therefore
digests like an empty listing.

### 4.3 Package digest

The package digest is the listing digest of two kinds of entry:

- one entry per manifest `entry`, with the entry path as the key and the file digest of
  that entrypoint as the digest;
- one entry per manifest `dep`, with the key `dep/<dependency-name>` and, as the digest,
  the directory digest of a path dependency or the digest the lockfile records for a git
  dependency.

The `dep/` key prefix keeps a dependency name from colliding with a relative path.

Because the listing is sorted before hashing, the package digest of a package is the same
whatever order the manifest lists its members in and whatever order the lockfile lists
its records in.

## 5. Safe relative paths

A declared path is a safe relative path when all of the following hold:

- it is a non-empty string;
- it holds no backslash and no colon, so it names neither an absolute path nor a Windows
  drive letter;
- it neither starts nor ends with a forward slash;
- it splits at every forward slash into segments, and none of those segments is empty,
  `.`, or `..`.

A path that fails any of these rules is rejected with `DRG-E5005`. A declared path can
never name a file outside the package root. The same check applies to `entry`, to a
dependency `path`, and to a lockfile `file` path.

## 6. Resolution rules

`drogen pkg verify` reads the manifest and the lockfile of one package root and applies
these rules in order. Every failing rule produces one structured diagnostic and the command
exits `1`; no rule stops the others from being checked, so one run reports every deviation.

1. `drogen.pkg.drg` must exist and be readable, else `DRG-E5001`.
2. The manifest must read and parse as exactly one `(pkg ...)` form of section 2, else
   `DRG-E5002`, except that a manifest path that fails section 5 is `DRG-E5005`. A source
   the reader itself rejects keeps the reader's own `DRG-E1xxx` code.
3. `drogen.lock` must exist and be readable, else `DRG-E5003`.
4. The lockfile must read and parse as exactly one `(lock ...)` form of section 3, else
   `DRG-E5004`.
5. The lockfile `package` record must name the same package name and version as the
   manifest, else `DRG-E5008`.
6. Every manifest entrypoint must exist as a file (`DRG-E5006`), must have a `file` record
   in the lockfile (`DRG-E5008`), and its recomputed file digest must equal the recorded
   digest (`DRG-E5007`).
7. Every manifest path dependency must exist as a directory (`DRG-E5006`), must have a
   `dep` record in the lockfile (`DRG-E5008`), and its recomputed directory digest must
   equal the recorded digest (`DRG-E5007`).
8. Every manifest git dependency must have a `dep` record of the same kind in the lockfile
   whose `git` url and `rev` equal the manifest values, else `DRG-E5008`.
9. Every lockfile `file` record must name an entrypoint the manifest declares, and every
   lockfile `dep` record must name a dependency the manifest declares, else `DRG-E5008`.
   A stale record is never silently ignored.
10. The package digest recomputed from the manifest and the files must equal the `digest`
    of the lockfile `package` record, else `DRG-E5007`.

Diagnostics are sorted by `(file, byte-start, byte-end, code)` before they are reported,
as specified by `docs/DIAGNOSTICS.md`, so the output of one run is byte-identical to the
output of the next.

## 7. `drogen pkg verify`

```
drogen pkg verify [<dir>] [--format json|sexp]
```

`<dir>` is the package root and defaults to the current directory. `--format` selects the
diagnostic envelope of `docs/DIAGNOSTICS.md` and defaults to `json`. The command only
reads: it never writes a file, never rewrites the lockfile, and never touches the network.

| Exit code | Meaning |
| --- | --- |
| `0` | The manifest and the lockfile were accepted and every digest matched. The envelope status is `ok` and its diagnostic list is empty. |
| `1` | A manifest, lockfile, path, or digest was rejected. The envelope status is `error` and holds the `DRG-E5xxx` records. |
| `2` | Invalid usage: a missing or unknown subcommand, a `--format` value other than `json` or `sexp`, or a directory that does not exist. Nothing is written to the envelope. |

`version`, `format`, `check`, `expand`, `build`, `query`, and `run` keep their existing
exit code meanings; `pkg verify` adds no meaning to them.

## 8. Diagnostic codes

Every code below is registered in `docs/DIAGNOSTICS.md` section 4.5 and carries stage
`pkg`.

| Code | Name | Condition |
| --- | --- | --- |
| `DRG-E5001` | `missing-manifest` | The package root holds no readable `drogen.pkg.drg`. |
| `DRG-E5002` | `malformed-manifest` | The manifest is not the canonical `(pkg ...)` form of section 2. |
| `DRG-E5003` | `missing-lockfile` | The package root holds no readable `drogen.lock`. |
| `DRG-E5004` | `malformed-lockfile` | The lockfile is not the canonical `(lock ...)` form of section 3. |
| `DRG-E5005` | `unsafe-package-path` | A declared path is absolute, holds a colon or backslash, or holds a `.` or `..` segment. |
| `DRG-E5006` | `missing-package-file` | A declared entrypoint or dependency is absent from the package root. |
| `DRG-E5007` | `hash-mismatch` | A recomputed digest differs from the digest the lockfile records. |
| `DRG-E5008` | `stale-lockfile` | The lockfile does not describe this manifest: another name, another version, a missing record, another dependency kind or revision, or a record the manifest never declares. |

## 9. Worked example

```
(pkg
  (name "atlas")
  (version "0.1.0")
  (entry "src/main.drg")
  (dep (name "util") (path "vendor/util")))
```

```
(lock
  (package (name "atlas") (version "0.1.0")
           (digest "sha256:25e8364899bd7d5715ab9fc96e68b409dd96a8d14ac127c4b388522ac35b6762"))
  (file (path "src/main.drg")
        (digest "sha256:f9b10306529283d7c394d5709d68667df1f6af65b7436e193fdfe669a80dff41"))
  (dep (name "util") (path "vendor/util")
       (digest "sha256:dc780e1e65dbabf119a445d0328e7c4e1923007b8d678099f3be37c88350ea2e")))
```

```
$ drogen pkg verify .
{
  "schema_version": "0.1",
  "status": "ok",
  "diagnostics": []
}
```

Editing one byte of `vendor/util/util.drg` makes the next run report `DRG-E5007` on
`vendor/util`, because a directory digest covers every file below the directory.

## 10. Determinism guarantees

- The manifest and the lockfile member order never change a digest or a diagnostic.
- Directory listings are sorted by relative path with `/` separators before they are
  hashed, so the host file system order never reaches a digest.
- No digest depends on locale, time, the host name, the absolute position of the package
  root, or hash table iteration order.
- The verification output is the canonical diagnostic envelope, whose records are sorted
  before they are written, so two runs over one package tree produce byte-identical output.

## 11. Related documents

- [DIAGNOSTICS.md](DIAGNOSTICS.md) for the diagnostic envelope and the code registry.
- [ARCHITECTURE.md](ARCHITECTURE.md) for where the package module sits in the tree.
- [SPEC.md](SPEC.md) for the canonical S-expression surface both documents use.
