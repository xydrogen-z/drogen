# Security Policy

This document states which versions of Drogen receive security fixes, how to report a
vulnerability, what the supply chain looks like, and what the execution threat model of the
compiler and of its generated code actually is. Every claim below is limited to the
behavior that exists in the `v0.1.x` line. Planned behavior is marked as planned.

## Supported versions

| Version | Supported |
| --- | --- |
| `0.1.x` | Yes |
| `< 0.1.0` | No |

Only the latest published `0.1.x` release receives fixes. There is no maintenance branch for
older `0.1.x` releases and no backport policy, because every `0.1.x` release of the compiler
is a bootstrap image built from `main`.

## Reporting a vulnerability

Report privately through GitHub private vulnerability reporting:

1. Open <https://github.com/xydrogen-z/drogen>.
2. Select the **Security** tab and choose **Report a vulnerability**.
3. Submit the report there.

Do **not** open a public issue, a public pull request, or a public discussion for a bug that
is exploitable. A public report is only appropriate once a fix has been released or once the
maintainer has agreed that the report is not sensitive.

A useful report carries:

- A minimal `.drg` reproducer, reduced to the smallest module that still triggers the
  behavior.
- The exact CLI command and subcommand, including the backend target (`wasm`, `c`, or `wat`)
  and any flags such as `--diag-format`.
- The full diagnostic output, including the stable diagnostic code and the structured fields.
  Prefer `--diag-format json` when the report describes a diagnostics defect.
- The compiler version from `drogen version` and the commit identifier from
  `git rev-parse HEAD` when you built from source.
- A short statement of the impact you believe the bug has, and the environment you observed
  it in (operating system, SBCL version, Wasm runtime or C compiler if the generated output
  is involved).

The maintainer acknowledges a report, confirms or rejects the impact, and proposes a fix or a
mitigation plan in the private thread. Credit is given in the release notes unless you ask
otherwise.

## Cleanroom and zero-dependency supply chain

Drogen is a cleanroom project. The rules that keep it one are in
[docs/CLEANROOM.md](docs/CLEANROOM.md): no third-party source code, grammar tables, or
emitter tables are copied, and every identifier, comment, and document sentence is original.

The dependency surface is deliberately empty:

- **No third-party runtime dependencies.** `drogen.asd` declares no `:depends-on` entry for
  the `drogen` system beyond ASDF itself. Every component is a file inside this repository.
  There is no package manager manifest, no lockfile, and no vendored library.
- **Bootstrap toolchain only.** Building the compiler from source requires SBCL and ASDF,
  and nothing else. `scripts/build-cli.lisp` dumps the standalone image with
  `sb-ext:save-lisp-and-die`. SBCL and ASDF are build-time tools; they are not linked into or
  shipped with generated artifacts.
- **Standard C99 headers only.** `include/drogen_rt.h` is the entire runtime of the C99
  backend. It includes only `stdint.h`, `stddef.h`, `stdlib.h`, `stdio.h`, `string.h`, and
  `math.h`. Every helper is `static inline` and cleanroom original work. The generated C99
  needs no library beyond libc and the compiler builtins used by `isnan`.
- **SHA-256 Git object format.** The repository uses the SHA-256 Git object format, so every
  commit, tree, and blob is content addressed with SHA-256.
- **CI checks out with `git clone`.** The `hygiene` and `sbcl-test` jobs in
  `.github/workflows/ci.yml` fetch the exact commit under test with `git clone` before
  running, rather than trusting a prebuilt cache.
- **Published checksums.** The release workflow writes `SHA256SUMS.txt` with `sha256sum` over
  the published binary `drogen-linux-x64`, `drogen_rt.h`, and `LICENSE`, and uploads it
  alongside them on the GitHub Release. Verify a download with:

  ```sh
  sha256sum -c SHA256SUMS.txt
  ```

## Execution threat model

The compiler is a host program that consumes an untrusted `.drg` source file and produces
either diagnostics or a target artifact. The two backends have very different isolation
properties, and the difference is the most important security fact in this document.

### Compiler front end (host)

`check`, `format`, `expand`, and `build` treat the input file as untrusted text.

- **Canonical reader only.** The source is parsed by the reader in `src/reader/`, which
  implements the Drogen canonical S-expression surface. It never calls the Common Lisp
  `read` function, performs no read-time evaluation, and has no `#.` or user-defined reader
  macro escape hatch. There is no way to make parsing a `.drg` file execute code.
- **No network access.** The compiler opens no socket at any stage.
- **No arbitrary file execution.** `check`, `format`, and `expand` read the single input path
  given on the command line and write only to standard output. `build` additionally writes
  exactly one artifact to the path given by `-o`. The compiler does not walk the filesystem,
  does not read environment-controlled include paths, and does not invoke external programs.
- **Structured failure, not a crash.** Malformed input is reported as a diagnostic with a
  stable code and structured fields in the envelope described in
  [docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md). Hardening against crash-inducing inputs is an
  ongoing effort tracked in issue #97.
- **Residual risk.** The compiler runs with the permissions of the user who invoked it.
  Untrusted sources should be processed in a low-privilege account or a sandbox, because a
  defect in the reader or the emitter is still a defect in a host process.

### WebAssembly MVP output

The `wasm` target is the isolated backend and the recommended one for untrusted code.

- **Linear memory sandbox.** Generated modules use one 64 KiB page of linear memory with no
  `memory.grow` in `v0.1.x`. Every load and store is confined to that page by the host Wasm
  runtime, and an out-of-bounds address traps in the host, which reports for example
  `RuntimeError: memory access out of bounds`. Addresses are unsigned, so a negative `i32`
  becomes a large offset and also traps.
- **Explicit, enumerable imports.** The only import a `v0.1.x` module can declare is module
  `env`, field `print_i32`, signature `(i32) -> ()`, and it is emitted only when the module
  declares the `io` effect and the export carries the matching `(capability io)` token. A
  module that does not use the hook writes no Import section at all, so the permission
  surface of a compiled artifact can be enumerated by scanning its Import section. A module
  that declares no `io` capability cannot reach the host at all.
- **Traps through `unreachable`.** Guards such as division by zero, the most negative value
  divided by minus one, and out-of-bounds access end in the `unreachable` instruction. The
  trap is observable by the host and never continues past the failing instruction.
- **No ambient authority.** Generated Wasm performs no file, network, environment, or clock
  access.

### Portable C99 output

The `c` target produces a translation unit that is compiled by your C compiler and linked
against `include/drogen_rt.h`. It is **not** sandboxed.

- **Runtime header does the safety work.** Generated code delegates to the header for:
  wrapping two's complement arithmetic on the matching unsigned carrier, so signed overflow
  is never undefined behavior; bounds-checked `drg_mem_load_i32` and `drg_mem_store_i32`
  over the `drg_mem` array, transferring through `memcpy` so no unaligned access and no
  strict aliasing violation occurs; bounds-checked float-to-integer truncation helpers that
  trap on NaN and out-of-range values; the portable `drg_i32_shr_s` and `drg_i64_shr_s`
  arithmetic shifts; the guarded remainder helpers; and the bump arena `drg_arena_alloc`,
  which traps on exhaustion.
- **Traps.** `drg_trap(msg)` writes one line to standard error and calls `abort()`. The trap
  message text is diagnostic output and is not a stable interface.
- **Native binaries share host OS permissions.** A compiled C99 binary runs as an ordinary
  process of the operating system with the full rights of the user who started it. There is
  no sandbox, no capability enforcement at the syscall level, and no memory isolation beyond
  what the operating system gives every process. An out-of-bounds linear memory access traps
  deterministically through `drg_trap`, but the process itself can do anything its user can
  do. If you need isolation for untrusted code, compile to Wasm and run it under a Wasm
  runtime instead.
- **No host layout assumptions.** The emitter does not depend on C struct packing, bit-field
  order, character signedness, strict aliasing, host endianness, or `long double`. The ABI
  invariants behind that statement are in [docs/ABI.md](docs/ABI.md) section 1.

### Capability boundaries

Effects are written in the source and checked statically in Core IR. The effect tags are
`pure`, `alloc`, `io`, `ffi`, and `panic`, and the checker in `src/checker/ir-checker.lisp`
accepts a call only when the caller's declared effect set covers the callee's.

- `pure` functions reach neither linear memory nor the host.
- `alloc` gates the linear memory primitives `mem-load-i32` and `mem-store-i32`. `alloc` is
  not a host boundary: it is satisfied by the linear memory of the artifact and reaches no
  host callback.
- `io` gates `print-i32`, the only implemented host hook in `v0.1.x`, and only when the
  export also carries the `(capability io)` token.

Be aware of the current limit of this claim: the `ffi`, `fs`, and `env` capability namespaces
listed in [docs/ABI.md](docs/ABI.md) section 7.2 are planned and are **not implemented** in
`v0.1.x`. There is no `ffi` call, no file access hook, and no environment hook in the shipped
compiler. A module that tries to use one is refused by the checker rather than lowered, so no
host boundary crossing exists for them today. The permission surface of the current compiler
is therefore exactly one hook: `env.print_i32` under `io`.

## Out of scope and known limitations

- **Fixed linear memory.** `v0.1.x` always uses a single 64 KiB page and never emits
  `memory.grow`. Dynamic growth is tracked in issue #107. Size your working set accordingly;
  exceeding the page is a trap, not a silent corruption.
- **No run time fuel or gas metering.** There is no instruction budget, no loop bound, and no
  memory budget enforcement in the generated code. A hostile module can loop forever or
  allocate the whole page. Any host that runs untrusted generated artifacts must impose its
  own wall-clock timeout and resource limits. Metering is tracked in issue #96.
- **No cryptographic guarantees on generated code.** Drogen makes no claim about
  constant-time execution, secret-independent control flow, absence of speculation side
  channels, or cache-timing robustness of emitted code, and it ships no cryptographic
  primitives. Do not build a cryptographic implementation on the assumption that a particular
  sequence of Drogen operations compiles to a constant-time sequence of machine instructions.
- **Crash resistance hardening is in progress.** Compiler fuzzing and property-based crash
  resistance testing are tracked in issue #97. A malformed `.drg` file that crashes or hangs
  the compiler is worth reporting, but it is treated as a denial-of-service defect rather than
  a code execution vulnerability unless it violates the reader contract stated above.
- **Third-party components are out of scope.** Vulnerabilities in SBCL, in the host Wasm
  runtime, in the C compiler, or in libc are not Drogen vulnerabilities and should be reported
  upstream.
- **Release integrity is checklist-based.** Release assets are covered by the published
  `SHA256SUMS.txt`. The project does not ship signed binary attestations beyond those
  checksums.

## Related documents

- [docs/CLEANROOM.md](docs/CLEANROOM.md)
- [docs/ABI.md](docs/ABI.md)
- [docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- [CONTRIBUTING.md](CONTRIBUTING.md)
- [LICENSE](LICENSE)
