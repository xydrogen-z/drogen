# Dogen Language Server Setup

This is the editor setup guide for the Dogen language server. The server is
implemented in `src/lsp/server.lisp` and started with the `lsp` subcommand of
the `drogen` command line driver. The protocol is specified in
[LSP.md](LSP.md). This guide covers only how to launch the server from one
editor.

## The server

`drogen lsp` starts the server with no file arguments and no options. The
server reads JSON-RPC 2.0 messages from standard input and writes framed
messages to standard output. Every human readable log line goes to standard
error, so standard output carries protocol frames and nothing else.

Each message is a block of headers, a blank line, and a body:

```text
Content-Length: <byte-count>
<optional headers>

<body>
```

The header lines end with CRLF, and the body is exactly the declared number
of UTF-8 bytes.

The server is quiet until it receives `initialize`. The first request must
be `initialize`, and its parameters must include `rootUri` or at least one
entry in `workspaceFolders`; otherwise the request is answered with
`InvalidParams`.

Document handling:

- `textDocument/didOpen` inserts the overlay text and publishes the
  complete diagnostic set for the document URI.
- `textDocument/didChange` replaces the overlay with the new full text
  and republishes the diagnostics; the version must increase.
- `textDocument/didClose` removes the overlay and publishes an empty
  diagnostic array for the URI.

The server also answers `shutdown` and `exit`, and implements
`textDocument/formatting`, `textDocument/codeAction`, `textDocument/hover`,
`textDocument/definition`, and `textDocument/documentSymbol`.

## Status

| LSP surface | Status |
| --- | --- |
| `initialize`, `initialized`, `shutdown`, `exit` | Implemented |
| `textDocument/didOpen`, `textDocument/didChange`, `textDocument/didClose` | Implemented |
| `textDocument/publishDiagnostics` | Implemented as a server notification |
| `textDocument/formatting` | Implemented |
| `textDocument/codeAction` | Implemented |
| `textDocument/hover` | Implemented |
| `textDocument/definition` | Implemented |
| `textDocument/documentSymbol` | Implemented |

The initialize result advertises `positionEncoding: "utf-8"`,
`textDocumentSync` with `openClose: true` and `change: 1`, `hoverProvider`,
`definitionProvider`, `documentSymbolProvider`, `formattingProvider`, and
`codeActionProvider`. Hover answers with the signature of the declaration the
requested position names, and definition answers with the location of that
declaration; a position that names no declaration gets `null`.

## Prerequisites

`drogen` must be on `PATH`. Install a prebuilt binary with the installer
commands from the README, or build the standalone image:

```sh
DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp
```

Then check that `drogen version` works in a terminal. The `lsp` subcommand
takes no options; any argument is a usage error.

## VS Code

Install the Language Client extension (the `vscode-languageclient` extension).
Put the following in the workspace settings file `.vscode/settings.json`:

```json
{
  "vscode-languageclient": {
    "languages": [
      {
        "id": "drogen",
        "extensions": [".drg"]
      }
    ],
    "clients": [
      {
        "name": "drogen",
        "command": "drogen",
        "args": ["lsp"]
      }
    ]
  }
}
```

The client starts `drogen lsp`. The `drogen` language id covers the `.drg`
extension, so the client sends the workspace root and the document lifecycle
notifications for `.drg` files.

## Neovim

Add this to your Neovim configuration. It starts the server for every
`*.drg` buffer:

```lua
vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
  pattern = "*.drg",
  callback = function()
    vim.lsp.start({
      name = "drogen",
      cmd = {'drogen', 'lsp'},
    })
  end,
})
```

The server command is `{'drogen', 'lsp'}`, so the server receives no file
arguments. The initialize request must still carry `rootUri` or
`workspaceFolders`; pass the workspace root when starting the server if your
client does not send it. This needs Neovim 0.8 or later.

## Zed

Edit `settings.json`. Add an `lsp` entry for the server and a `languages`
entry for `.drg`:

```json
{
  "lsp": {
    "drogen": {
      "command": "drogen",
      "args": ["lsp"]
    }
  },
  "languages": [
    {
      "name": "drogen",
      "path_suffixes": [".drg"]
    }
  ]
}
```

## Emacs

Add this to your init file. It registers the server for the `drogen-mode`
and `lisp-mode` major modes:

```elisp
(require 'eglot)
(add-to-list 'eglot-server-programs
             '(("drogen-mode" . ("drogen" "lsp"))
               ("lisp-mode" . ("drogen" "lsp"))))
```

## Troubleshooting

- `drogen` is not found. The editor cannot start the server. Run
  `drogen version` in a terminal to check that the command is on `PATH`.
- Standard output must carry framed protocol messages only. Human
  readable logs go to standard error.
- Framing: a message starts with a `Content-Length: <n>` header line,
  header lines end with CRLF, then a blank line, then exactly `n`
  UTF-8 body bytes. A hand written client must follow this; the editor
  LSP clients do it for you.
- Comparison with `drogen mcp`: `drogen mcp` speaks newline-delimited
  JSON-RPC 2.0 with no Content-Length header block. The two servers must
  not be mixed on one standard input and standard output pair.
