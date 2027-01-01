# Security Policy

This document states which versions of Drogen receive security fixes, how to report a
vulnerability, what the supply chain looks like, and what the execution threat model of the
compiler and of its generated code actually is. Every claim below is limited to the
behavior that exists in the `v0.3.x` line. Planned behavior is marked as planned.

## Supported versions

| Version | Supported |
| --- | --- |
| `0.3.x` | Yes |
| `< 0.3.0` | No |

Only the latest published `0.3.x` release (latest published release `v0.3.0`) receives fixes.
There is no maintenance branch for older `0.3.x` releases and no backport policy, because every
`0.3.x` release of the compiler is a bootstrap image built from `main`.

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

- **Linear memory sandbox.** Generated modules use one 64 KiB page of linear memory and can
  grow it with `memory.grow` through `mem-grow` and `alloc-bytes` up to a deterministic
  ceiling: sixteen pages (1 MiB) by default, settable with `--max-mem <pages>`. Every load
  and store is confined to the linear memory by the host Wasm runtime, and an out-of-bounds
  address traps in the host, which reports for example `RuntimeError: memory access out of
  bounds`. Addresses are unsigned, so a negative `i32` becomes a large offset and also traps.
- **Explicit, enumerable imports.** A `v0.3.x` module imports only the host hooks its
  capabilities name, all from module `env`: the five `io` hooks `print_i32`, `print_str`,
  `print_i64`, `print_f64`, and `proc_exit`; the `fs` shims `fs_read_file` and
  `fs_write_file`; the `env` shims `env_argc`, `env_get_arg`, and `env_get_var`; and one
  function import per referenced `def-extern` C symbol under the `ffi` capability. Each
  import is emitted only when the module uses it, and an export that reaches a host
  capability must carry the matching `(capability io)`, `(capability fs)`, `(capability env)`,
  or `(capability ffi)` token. A module that uses no hook writes no Import section at all, so
  the permission surface of a compiled artifact can be enumerated by scanning its Import
  section. A module that declares no capability cannot reach the host.
- **Traps through `unreachable`.** Guards such as division by zero, the most negative value
  divided by minus one, and out-of-bounds access end in the `unreachable` instruction. The
  trap is observable by the host and never continues past the failing instruction.
- **No ambient authority.** Generated Wasm performs no network or clock access. File and
  environment access happen only through the explicit `fs` and `env` host imports gated by
  the matching capability tokens and effect tags, and foreign calls only through explicit
  `def-extern` imports gated by `ffi`.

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
`pure`, `alloc`, `io`, `ffi`, `fs`, `env`, and `panic`, and the checker in
`src/checker/ir-checker.lisp` accepts a call only when the caller's declared effect set covers
the callee's.

- `pure` functions reach neither linear memory nor the host.
- `alloc` gates linear memory and arena operations including `mem-load-i32`, `mem-store-i32`,
  `mem-pages`, `mem-grow`, and `alloc-bytes`. `alloc` is not a host boundary: it is satisfied
  by the linear memory of the artifact and reaches no host callback.
- `io` gates the five host hooks `print-i32`, `print-str`, `print-i64`, `print-f64`, and
  `proc-exit` when the export carries the `(capability io)` token.
- `fs` gates `fs-read-file` and `fs-write-file` when the export carries the `(capability fs)`
  token.
- `env` gates `env-argc`, `env-get-arg`, and `env-get-var` when the export carries the
  `(capability env)` token. The buffer shims also require `alloc`.
- `ffi` gates every `def-extern` call when the export carries the `(capability ffi)` token.
  In the Wasm target each referenced extern becomes one `env` function import named by its C
  symbol; in the C99 target the call is a direct C call and remains unsandboxed.

The permission surface of a `v0.3.x` artifact is therefore its Import section: the referenced
`io`, `fs`, `env`, and `ffi` host entries, each enabled only when the source declares the
matching effect and capability token. A module that declares none reaches no host hook.

## Out of scope and known limitations

- **Bounded linear memory growth.** `v0.3.x` grows linear memory through `memory.grow` up to a
  deterministic ceiling of sixteen pages (1 MiB) by default, settable with `--max-mem <pages>`.
  An allocation or growth past the ceiling traps deterministically instead of corrupting
  memory; size the working set within the ceiling.
- **Deterministic fuel metering, not a wall-clock limit.** `drogen build --max-fuel <ticks>`
  and `drogen run --max-fuel <ticks>` meter function entries and loop heads and trap
  deterministically when the budget runs out. Metering is opt-in per build or run, there is
  no host wall-clock timeout, and there are no OS-level CPU or memory limits on a native
  binary. Any host that runs untrusted generated artifacts must still impose its own
  wall-clock timeout and process resource limits.
- **No cryptographic guarantees on generated code.** Drogen makes no claim about
  constant-time execution, secret-independent control flow, absence of speculation side
  channels, or cache-timing robustness of emitted code, and it ships no cryptographic
  primitives. Do not build a cryptographic implementation on the assumption that a particular
  sequence of Drogen operations compiles to a constant-time sequence of machine instructions.
- **Crash resistance hardening is ongoing.** A deterministic seeded compiler fuzz suite
  (`tests/fuzz-tests.lisp`, `#97`) runs in CI. A malformed `.drg` file that crashes or hangs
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
