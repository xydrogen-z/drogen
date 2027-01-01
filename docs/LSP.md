# Language Server Protocol surface (Partially implemented #195)

> **Status: partially implemented (#195).** `drogen lsp` and `src/lsp/server.lisp`
> implement the sections of this document that cover the Content-Length framed stdio
> transport, the lifecycle, document overlays, published diagnostics, document
> formatting, and repair code actions. Hover, definition, and document symbols are
> specified here and are not implemented yet, so the server does not advertise those
> capabilities. Cancellation is accepted and ignored because every request is answered
> synchronously before the next message is read. The text is an original cleanroom work
> product: mechanisms from the published Language Server Protocol specification are
> described in this project's own words, and no sentence or table is copied from another
> project.

## 1. Transport and CLI entry point

### 1.1 Invocation

`drogen lsp` starts the server with no file arguments. It reads JSON-RPC 2.0 messages from
standard input and writes framed messages to standard output until the connection ends.
Every human-readable log line goes to standard error. Standard output carries protocol
frames and nothing else.

Unknown subcommands and unexpected arguments are usage errors: the command writes a usage
message to standard error and exits with status 2, matching the other subcommands. The LSP
subcommand itself takes no options in this specification.

The server is quiet until it receives `initialize`. It writes no framed message before that
request. A client that closes standard input without `initialize` or `shutdown` should expect
a non-zero exit status.

Exit statuses:

| Status | Meaning |
| --- | --- |
| `0` | `exit` arrived after a successful `shutdown`, or standard input closed after a successful `shutdown`. |
| `1` | `exit` arrived without a preceding successful `shutdown`; standard input closed before `shutdown`; or a fatal framing or parse error. |
| `2` | Command line usage error. |

### 1.2 Content-Length framing

Each message is a block of headers, a blank line, and a body:

```
Content-Length: <byte-count>
<optional headers>

<body>
```

The line endings in the header block are CRLF. The header block ends with an empty line.
`Content-Length` is mandatory and counts the bytes of the body, not the characters of the
JSON text. The body is exactly that many bytes and is one JSON value encoded as UTF-8 without
a byte-order mark. Header names are case insensitive. The server accepts additional headers
and ignores them. The server never writes a body longer or shorter than its declared length.

A missing or invalid `Content-Length`, a body shorter than declared, or trailing bytes that
do not form a valid next header block is a fatal framing error. The server logs the problem
to standard error and exits with status 1. It does not attempt to resynchronize the stream.

### 1.3 JSON-RPC 2.0

The server implements JSON-RPC 2.0 with these restrictions:

- A request is an object with `jsonrpc` equal to `"2.0"`, an `id` that is a string or a
  number, a `method`, and an optional `params`.
- A notification is a request-shaped object without `id`. It produces no response.
- A response is an object with `jsonrpc`, the original `id`, and exactly one of `result` or
  `error`. The server echoes the id value unchanged.
- Batch arrays are not supported. A request whose `params` is an array is invalid because
  every parameter in this protocol is an object.
- The server sends no requests to the client in v1. It sends notifications only:
  `textDocument/publishDiagnostics`, `window/logMessage`, and `window/showMessage`.
- Messages are handled one at a time in arrival order. Responses therefore appear in request
  order, except when a request is canceled and answered with `RequestCancelled`. A client
  may pipeline requests, but the server serializes them and the client must not depend on
  concurrent execution.

The server accepts only the `jsonrpc` value `"2.0"` and rejects a request whose `params` is
not an object when the method requires parameters.

### 1.4 Relation to `drogen mcp`

`drogen mcp` (issue #103, implemented in `src/mcp/server.lisp`) speaks newline-delimited
JSON-RPC 2.0: one JSON value per line, with no `Content-Length` header block. It is a tool
server for agents, not an editor protocol. The LSP server uses `Content-Length` framing and
editor semantics such as document versions and positions. The two must not be mixed on one
standard input and standard output pair; a client chooses either `drogen mcp` or
`drogen lsp`.

## 2. Core capabilities and reuse of existing compiler modules

### 2.1 Lifecycle

`initialize` is the first request. Its parameters may include `processId`, `rootUri`,
`workspaceFolders`, `initializationOptions`, `trace`, and `clientInfo`; unknown members are
ignored. The server requires `rootUri` or at least one entry in `workspaceFolders`; a request
without either is answered with `InvalidParams`.

The result contains `capabilities` and `serverInfo`:

```json
{
  "capabilities": {
    "positionEncoding": "utf-8",
    "textDocumentSync": { "openClose": true, "change": 1 },
    "hoverProvider": true,
    "definitionProvider": true,
    "documentSymbolProvider": true,
    "formattingProvider": true,
    "codeActionProvider": true
  },
  "serverInfo": { "name": "drogen-lsp", "version": "<version>" }
}
```

The current implementation advertises `positionEncoding`, `textDocumentSync`,
`formattingProvider`, and `codeActionProvider`, and omits the hover, definition, and
document symbol providers it does not implement yet.

`change` is 1 (`TextDocumentSyncKind.Full`), so every change carries the complete document.
`positionEncoding` is `utf-8`; clients that do not negotiate an encoding use the LSP default
of UTF-16. The version in `serverInfo` is the same version reported by `drogen version`.

After `initialize` succeeds, the server processes `initialized` and marks itself ready. Before
that point, every request other than `initialize` is answered with `ServerNotInitialized`
(-32002), and notifications are ignored.

`shutdown` returns null and marks the server no longer ready. After a successful `shutdown`,
the server answers any further request with `InvalidRequest` except `exit`, which terminates
the process with status 0. `exit` without a preceding successful `shutdown` terminates with
status 1. Notifications after `shutdown` are ignored.

### 2.2 Document synchronization and overlay snapshots

The server keeps one in-memory overlay per open document URI. The overlay is authoritative
while the document is open: the server parses and checks the overlay text, never the file on
disk. A save on disk, an external edit, or a stale file read cannot change the compiler input
for an open document. The overlay is a string plus a line index; the server writes no temp
file and performs no disk I/O for an open document.

| Notification | Required behavior |
| --- | --- |
| `textDocument/didOpen` | Insert the URI with the supplied text and version 1 (or the supplied version). Parse, analyze, and publish the full diagnostic set. |
| `textDocument/didChange` | Replace the whole document with the supplied text. Require exactly one content change whose `text` is the complete document. Increment the version. Re-analyze and publish the full diagnostic set. |
| `textDocument/didClose` | Remove the overlay. Publish an empty diagnostic array for the URI. |

For full synchronization, `contentChanges` must contain exactly one element. If it contains
zero or more than one element, the server logs a protocol violation to standard error and
ignores that notification, leaving the previous overlay unchanged. A change with a `range` or
`length` is still a full replacement; those members are ignored.

The server requires versions to increase. A `didChange` whose version is less than or equal to
the current version is ignored with a log line, because applying it could roll the document
back. The first `didChange` after `didOpen` must be greater than the open version.

A request for a URI that is not in the overlay is answered with `InvalidParams` and `data`
set to `{"reason":"documentClosed"}` when the URI was previously closed, or with
`InvalidParams` and `data` set to `{"reason":"documentNotOpen"}` when it was never opened.
Feature results are never synthesized from disk.

Diagnostics replace, they do not merge. Every successful analysis publishes the complete set
for that URI, so a fixed diagnostic disappears without a separate publish or unpublish. The
server publishes an empty array on close and does not publish a diagnostic set for a URI that
was never opened.

An unexpected internal failure while analyzing a document is logged to standard error and
reported to the client with `window/showMessage` of type `Error`. The previous diagnostic set
is replaced by an empty array only when the new text could not be analyzed at all; otherwise
the server publishes the diagnostics it has.

### 2.3 Publish diagnostics

Publication reuses the canonical diagnostic records of `src/diagnostics-format.lisp` and the
surface warnings of `src/lint.lisp` (`DRG-W5001` for an unused `let` binding whose name does
not start with an underscore, and `DRG-W5002` for a private `def-fn` that nothing references).
The analysis runs the reader, the expander, the generics pass, the lowerer, and the Core IR
checker with the same pipeline as `drogen check`, then runs the linter on a surface module.
Lint diagnostics are added to compiler diagnostics; duplicate records are removed.

The server sorts the combined list with the existing `sort-diagnostics` key:
`(file, byte_start, byte_end, code)`, with byte-wise ordering on the string fields and
numeric ordering on the offsets. It then maps each record to an LSP `Diagnostic`:

| LSP field | Source |
| --- | --- |
| `severity` | `error` becomes 1, `warning` becomes 2, and `info` becomes 3. |
| `code` | The diagnostic `code` string. |
| `source` | The string `drogen`. |
| `message` | The diagnostic `message` string, unchanged. |
| `range` | The diagnostic span converted to LSP positions (section 3.2). |
| `data` | The complete diagnostic record object, including `stage`, `expected`, `found`, `context`, and `repair_hint`. |
| `tags` | Omitted. |
| `relatedInformation` | Omitted. |

The `data` member is lossless with respect to `docs/DIAGNOSTICS.md` section 2.2. A consumer
that needs the expected and found values, the stage, or a machine-readable repair hint reads
`data` instead of parsing `message`. The server never puts absolute paths in a diagnostic
record: when a root URI is configured, the `file` field is the document path relative to that
root using `/` separators, and when no root is configured the URI path is used as supplied.

`textDocument/publishDiagnostics` is a notification, not a request. The server sends the full
array on `didOpen`, on every accepted `didChange`, and on `didClose` with an empty array. It
does not send incremental publish or unpublish messages.

### 2.4 Hover

Request: `textDocument/hover` with `textDocument` and `position`. Result: a `Hover` or null.
The contents are a `MarkupContent` with `kind` equal to `markdown` and a `value` string.

The hover value contains, in this fixed order:

1. A fenced signature block. For a function or method it shows the name, type parameters,
   parameter names and types, the return type, and the effect set in canonical order
   (`pure`, `alloc`, `io`, `ffi`, `panic`, `fs`, `env`).
2. A type line for the symbol at the position: the inferred type, or the declared type when
   the position is on a declaration.
3. For a type, a list of its fields or variants with their types.
4. For a `def-const` or `def-global`, the initializer expression's type when it differs from
   the declared type, or the declared type when it does not.

The reader drops comments, so the server has no documentation text to show and never
invents a doc comment. Hover resolves the innermost AST node that contains the position; when
several nodes contain the position, the one with the greatest start offset wins, and equal
starts are broken by the greater end offset. For a call, the hover targets the callee
signature. For a local binding, it targets the binding or parameter declaration. If the
position is not inside a node with a known type, or the document does not parse, the result
is null.

Hover is computed from the same checker environment and AST spans as `drogen check`. It does
not run a separate parser, does not execute the program, and does not include runtime values.

### 2.5 Definition

Request: `textDocument/definition` with `textDocument` and `position`. Result: a `Location`
or null.

The server resolves the symbol under the position through the AST and the lexical scope. A
successful result is a `Location` whose `uri` is the document URI of the declaration and whose
`range` covers the declaration name. A local binding resolves to its binding or parameter
name. A function, struct, enum, alias, constant, or global resolves to its top-level
declaration. A qualified or imported name resolves to the imported module when that module is
already loaded in the session; otherwise the result is null.

There is no text search, no fuzzy matching, and no fallback to a same-named symbol. When the
document does not parse, or the symbol is unresolved, the result is null. The server sends no
`LocationLink` objects in v1 and does not include a preview.

### 2.6 Document symbols

Request: `textDocument/documentSymbol`. Result: an array of `DocumentSymbol` in source order,
or an empty array when the document has no top-level declarations.

Each symbol describes one top-level declaration:

| Declaration | LSP `kind` | `detail` |
| --- | --- | --- |
| `def-fn` | `Function` | `function` |
| `def-const` | `Constant` | `constant` |
| `def-global` | `Variable` | `global` |
| `def-type` | `Class` | `type` |
| `def-struct` | `Struct` | `struct` |
| `def-enum` | `Enum` | `enum` |
| `def-array` | `Class` | `array` |
| `def-test` | `Function` | `test` |

The `range` covers the whole declaration and the `selectionRange` covers its name.
`children` is an empty array, `tags` is omitted, and `deprecated` is false. Local bindings,
nested `let` names, and struct fields are not document symbols in v1. Ordering is source
order, not lexicographic order. A document that does not parse returns an empty array; a
parse error is also published as a diagnostic.

### 2.7 Formatting

Request: `textDocument/formatting` with `textDocument` and `formattingOptions`. Result: one
`TextEdit`, an array of edits, or null.

The server parses the overlay. When the reader reports any error-severity diagnostic, the
result is null. Otherwise it runs the existing `print-program` on the canonical AST and
compares the result with the overlay text. When they are equal, the result is null. When they
differ, the result is one edit that replaces the whole document, from position `(0, 0)` to the
position just past the last character, with the canonical text as `newText`.

Because the reader drops comments, formatting removes comments. This matches `drogen format`
and is intentional: the canonical form is the formatted form. The server ignores
`formattingOptions.tabSize` and `formattingOptions.insertSpaces` so formatting cannot depend
on client settings; the canonical printer defines whitespace. Formatting never writes to disk
and is idempotent: formatting the returned text again returns null.

### 2.8 Code actions

Request: `textDocument/codeAction` with `textDocument`, `range`, and `context.diagnostics`.
Result: an array of `CodeAction`, or an empty array when no action applies.

The server uses the same repair engine as `src/fix.lisp`: `fix-diagnostics` annotates records
with concrete edits, and the fix engine deduplicates and orders them. It considers the
diagnostics in `context.diagnostics` that intersect the requested range and that still exist
in the current overlay. For each distinct repair set it returns a `CodeAction` with:

- `kind` set to `quickfix`.
- `title` a deterministic English phrase built from the diagnostic code and repair kind, with
  no timestamp, path, or runtime value.
- `diagnostics` the records the action addresses.
- `edit` a `WorkspaceEdit` whose `changes` map contains the document URI and the converted
  `TextEdit` list.
- `isPreferred` true for at most one action, chosen by the deterministic order of
  `(code, start offset, end offset)`; false for the others.

The edits are applied as a set, not one at a time. If the set overlaps itself or cannot be
applied to the current text, the action is omitted instead of returning a partial edit. The
server never edits the overlay or the disk; it returns edits for the client to apply. When
no diagnostic has a repair, the result is an empty array. Canonicalization is offered by
formatting, not by code actions.

A range that covers the whole document therefore exposes every available repair for that
document, while a narrow range exposes only repairs that intersect it.

### 2.9 Reuse map

| LSP surface | Existing module | Entry point |
| --- | --- | --- |
| `initialize`, `initialized`, `shutdown`, `exit` | `src/cli.lisp` | CLI dispatch and process lifecycle |
| `textDocument/didOpen`, `didChange`, `didClose` | new overlay state in the LSP server | in-memory snapshot |
| `textDocument/publishDiagnostics` | `src/diagnostics-format.lisp`, `src/lint.lisp` | `sort-diagnostics`, `format-diagnostics-json`, `lint-source` |
| `textDocument/hover` | `src/checker/` | type and effect environment plus AST spans |
| `textDocument/definition` | `src/query.lisp`, `src/checker/` | AST symbol resolution |
| `textDocument/documentSymbol` | `src/reader/`, `src/printer/` | AST traversal and spans |
| `textDocument/formatting` | `src/printer/printer.lisp` | `print-program` |
| `textDocument/codeAction` | `src/fix.lisp` | `fix-diagnostics`, `fix-candidate-edits`, `apply-text-edits` |

The LSP server is a client of these modules, not a fork of them. It adds only the protocol
shell: framing, lifecycle, overlays, position conversion, and LSP result mapping.

## 3. Determinism, positions, cancellation, and errors

### 3.1 Determinism

For a fixed sequence of notifications and requests over the same overlays, the server emits
byte-identical response streams. It contains no timestamps, process identifiers, random
values, host names, absolute paths, or hash iteration order. Internal memoization is content
keyed and cannot change an output. The JSON encoder writes members in a fixed order per
object and does not depend on associative container order.

Diagnostics are sorted by the existing key. Document symbols follow source order. Code actions
follow `(code, start offset, end offset)`. Hover fields follow the fixed order in section
2.4. A second run over the same inputs produces the same bytes.

### 3.2 Position conversion

Internally the server stores the overlay as a UTF-8 string, a table of line-start byte offsets,
and compiler spans whose offsets are 0-based UTF-8 byte offsets and whose line and column
values are 1-based Unicode scalar positions (`docs/DIAGNOSTICS.md` section 1.4). LSP positions
are 0-based line and character values in the negotiated encoding.

The server advertises `positionEncoding: "utf-8"`. A client that supports LSP 3.17 and accepts
the value uses UTF-8 code units; a client that does not use an encoding, or does not support
`positionEncoding`, uses UTF-16 code units. The server never advertises UTF-32.

The conversion rules are:

- UTF-8: one unit is one UTF-8 byte within the line. A line-relative byte offset is therefore
  the LSP character offset directly. A position inside a multi-byte UTF-8 sequence is invalid.
- UTF-16: one unit is one UTF-16 code unit. A code point outside the basic multilingual
  plane is two units, a high surrogate followed by a low surrogate. A position between the
  two surrogates is invalid.
- Line endings: the server treats CRLF, CR, and LF as one line terminator each. Terminator
  bytes are not line content. An offset inside a CRLF pair is mapped to the last column of the
  preceding line, and an offset after the terminator is the first column of the next line.
- Line and column validation: a line below 1 is an `InvalidParams` error. A line beyond the
  last line is clamped to the last line. A column below 1 is clamped to 1 (the first column).
  A column beyond the line length is clamped to the line length.
- Ranges: a range whose start is after its end is `InvalidParams`. Zero-length ranges are
  allowed at valid positions. Conversions are inverse for every valid position.

The compiler span to LSP conversion subtracts 1 from the 1-based line and column values and
converts the byte offsets to the negotiated unit. The end of a span is exclusive, matching
LSP range semantics. An insertion point has start equal to end.

### 3.3 Cancellation

The client may send `$/cancelRequest` with the id of an outstanding request. The server marks
that id canceled. If the request has not been answered, the server answers it with an error
whose code is `RequestCancelled` (-32800) and whose id is the original request id. It never
sends a success result for a canceled request. If the request already has a response, the
cancellation notification is ignored. A notification has no id and cannot be canceled.

The server checks cancellation between analysis stages and before building each result. A
canceled request may stop early, but it still receives the `RequestCancelled` error. Cancellation
does not affect other requests, documents, or published diagnostics. A cancellation for an
unknown id is ignored. The server never sends two responses for one request id.

### 3.4 Errors

| Code | Meaning | When |
| --- | --- | --- |
| `-32700` | `ParseError` | The received message is not valid JSON, or the JSON value is not an object where a message is required. |
| `-32600` | `InvalidRequest` | The message is not a valid request, notification, or response; a batch is received; or a request arrives after `shutdown`. |
| `-32601` | `MethodNotFound` | The method is unknown. |
| `-32602` | `InvalidParams` | Required parameters are missing or malformed, a document is not open, or a position is invalid. |
| `-32002` | `ServerNotInitialized` | A request other than `initialize` arrives before initialization completes. |
| `-32800` | `RequestCancelled` | The request was canceled before it was answered. |
| `-32000` | `ServerError` | An internal server failure. The message is generic and `data` carries a stable machine code. |

When the id of an unparseable message is not available, the ParseError response uses `id`
set to null. Unknown notifications are ignored and logged. The server never writes a partial
result, never returns both `result` and `error`, and never leaks stack traces, absolute paths,
or secrets in a response. Detailed internal information goes to standard error.

## 4. Verification and conformance plan

The implementation is verified with golden JSON-RPC transcripts in `tests/lsp-tests.lisp`.
Each transcript is a list of messages sent to a spawned `drogen lsp` process, with a fixed
id sequence. The harness reads framed messages, matches responses by id, and compares the
parsed JSON against the expected result. It also runs the same transcript twice and requires
byte-identical response streams after the ids are fixed by the transcript.

Covered cases:

1. Lifecycle: `initialize` capabilities and `serverInfo`, `initialized`, `shutdown`, and
   `exit` exit statuses 0 and 1.
2. Synchronization: `didOpen`, an accepted `didChange`, and `didClose`; diagnostics replace
   rather than merge; a closed document produces `InvalidParams`.
3. Diagnostics: a clean document publishes an empty array; a document with an unused binding
   publishes `DRG-W5001` with severity 2 and a range; a document with a type error publishes
   the compiler code and a `data` record with the full diagnostic object.
4. Features: hover shows a signature and effects; definition returns a location on the
   declaration name; document symbols follow source order; formatting returns one whole-document
   edit and is idempotent; code action returns a quickfix with a workspace edit.
5. Positions: UTF-8 and UTF-16 positions around a non-ASCII character and a non-BMP character;
   CRLF line endings; an invalid surrogate position; a range with start after end.
6. Errors: malformed JSON, an unknown method, a request before `initialize`, invalid params,
   and a closed document. Malformed framing exits non-zero.
7. Cancellation: a cancel for an unknown id is ignored; a cancel never yields two responses
   for one id; a canceled request yields `RequestCancelled` or a normal result if it already
   completed, and never both.
8. Determinism: two runs of the same transcript produce identical response bytes.

The acceptance criteria for the implementation issue are: every transcript passes, the
response streams are deterministic, no diagnostic or response contains a personal absolute
path, and `docs/LSP.md` contains no personal paths and no em-dashes. The transcripts are the
executable definition of this specification; this document is the normative text they encode.

## 5. Provenance

This document is an original cleanroom work product written for Drogen. It describes the
mechanisms of the published Language Server Protocol specification in the project's own words
and reuses only the repository's own compiler modules. No grammar table, diagnostic table, or
sentence is copied from another project. The implementation must preserve this provenance:
the LSP server is written independently, and any external specification consulted for a
mechanism is recorded in the pull request body rather than pasted into this document.