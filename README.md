<div align="center">

<a href="https://github.com/xydrogen-z/drogen">
  <img src="assets/drogen-banner.jpg" alt="Drogen Programming Language" width="100%">
</a>

<br>

[![Release](https://img.shields.io/github/v/release/xydrogen-z/drogen?style=flat-square&color=00d2d3)](https://github.com/xydrogen-z/drogen/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/xydrogen-z/drogen/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/xydrogen-z/drogen/actions/workflows/ci.yml)
[![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-6c5ce7?style=flat-square)](LICENSE)
[![Bootstrap: Common Lisp (SBCL)](https://img.shields.io/badge/bootstrap-Common%20Lisp%20(SBCL)-3b82f6?style=flat-square)](docs/ARCHITECTURE.md)
[![Targets: Wasm | C99](https://img.shields.io/badge/targets-Wasm%20%7C%20C99-0ea5e9?style=flat-square)](docs/BACKEND_WASM.md)

**A cleanroom, AI-native Lisp programming language designed for deterministic compilation, explicit effects, and machine-readable diagnostics.**

[Example](#example) | [Quick start](#quick-start) | [CLI](#command-line) | [Documentation](#documentation) | [Roadmap](docs/ROADMAP.md) | [Releases](https://github.com/xydrogen-z/drogen/releases)

</div>

---

## Why Drogen?

Drogen optimizes for **unambiguous generation and verification by AI agents** rather than human syntactic sugar:

- **Canonical syntax:** Regular, prefix-only S-expressions with source spans and zero read-time magic or operator-precedence surprises.
- **Explicit types and effects:** Scalar types (`i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `bool`, `unit`), aggregate types (`struct`, `array`, `enum`, `opt`, `res`), and declared capabilities (`pure`, `io`, `alloc`, `panic`, `fs`, `env`, `ffi`) with static validation in Core IR.
- **Deterministic builds:** Same source yields byte-identical output, independent of hash iteration order, host locale, or timestamps.
- **Structured diagnostics:** Stable error codes with JSON and S-expression envelopes ready for automated repair loops instead of prose stderr.
- **Portable backends:** Cleanroom WebAssembly MVP emitter (plus WAT text output) and strict portable C99 emitter with `include/drogen_rt.h`.

## Compiler pipeline

```text
source (.drg)
  -> canonical reader (src/reader/)
  -> hygienic macro expander (src/expander/)
  -> multi-module loader and linker (src/modules/loader.lisp)
  -> generic monomorphization (src/generics.lisp)
  -> surface to Core IR lowering (src/lower/)
  -> static type and effect checker (src/checker/)
  -> optional Core IR passes (src/opt/)
  -> WebAssembly MVP (src/backend/wasm/) | C99 (src/backend/native/)
```

## Example

From [examples/math_utils.drg](examples/math_utils.drg):

```lisp
(module math-utils
  (version "0.1")
  (exports square clamp-positive sum-of-squares)
  (imports)
  (def-fn square ((x i32)) -> i32 ! (pure)
    (i32.mul x x))
  (def-fn clamp-positive ((x i32)) -> i32 ! (pure)
    (if (i32.lt x 0i32) 0i32 x))
  (def-fn sum-of-squares ((a i32) (b i32)) -> i32 ! (pure)
    (let [(sa i32 (square a))
          (sb i32 (square b))]
      (i32.add sa sb))))
```

Check and compile to both targets:

```sh
drogen check examples/math_utils.drg
drogen build examples/math_utils.drg --target wasm -o math_utils.wasm
drogen build examples/math_utils.drg --target c -o math_utils.c
```

Both emitted artifacts of every example and standard library module are compiled and executed in CI (`verify-backends`) using Node.js for WebAssembly and `gcc -std=c99 -Wall -Wextra -Werror` for C99: 25 Wasm harnesses and 27 C99 harnesses under `tests/conformance/`, plus the differential Wasm-vs-C99 oracle, the seeded fuzz suite, and the reproducible byte-identical build job.

## Current status

- End-to-end bootstrap compiler implemented in Common Lisp (SBCL), with zero SBCL warnings in CI and **4,366 checks** passing across the SBCL test suite.
- Implemented stages: canonical reader and printer, structured diagnostics runtime with JSON and S-expression serializers, hygienic macro expander with multi-clause patterns and expansion traces, deterministic multi-module loader and linker, parametric generic monomorphization, surface to Core IR lowering, Typed Core IR validator with static type and effect checking, deterministic Core IR optimization (constant folding, dead-code elimination), deterministic fuel metering, WebAssembly MVP/WAT backend, and portable C99 backend.
- Implemented language surface: scalar types, dotted operator symbols (`i32.add`, `f64.mul`, ...), bitwise and remainder operators, explicit numeric conversions, structured `loop`/`recur`, `def-const` and typed module globals, `struct` with `field-get`/`field-set`/`struct-size`, fixed-size `array` with bounds-checked indexing, tagged-union `enum` with exhaustive `match`, `opt`/`res` with explicit `try` propagation, UTF-8 `str` and byte `slice` fat pointers over a static data region, first-class function references with `call-indirect`, `def-extern` FFI declarations, executable `pre`/`post`/`invariant` contracts, and explicit effect and capability declarations (`pure`, `io`, `alloc`, `panic`, `fs`, `env`, `ffi`).
- Implemented tooling: `drogen check`, `format`, `fix`, `expand`, `build`, `run`, `test`, `query`, `pkg verify`, and the `mcp` stdio tool server; a content addressed build cache, deterministic source maps with trap backtraces, and structured JSON and S-expression diagnostics for every stage.
- Implemented standard library: `stdlib/core.drg`, `stdlib/str.drg`, `stdlib/math.drg`, `stdlib/collections.drg`, `stdlib/hash.drg`, `stdlib/json.drg`, and `stdlib/sexp.drg`, each pinned by a live Wasm and C99 conformance harness. 23 example programs under `examples/` and 7 standard library modules under `stdlib/`, backed by 25 Wasm and 27 C99 execution harnesses under `tests/conformance/`.
- Self-hosting: milestone M1 of [docs/SELF_HOSTING.md](docs/SELF_HOSTING.md) is done, so the stage-1 reader and printer (`selfhost/reader.drg`, `selfhost/printer.drg`) match the stage-0 `format` output byte for byte. Closures (`#88`, PR #166) and the stage-1 scalar checker and WebAssembly emitter (`#109`, PR #168) are merged on `main`; full `selfhost/` coverage and the Stage-2 == Stage-3 fixed point remain open (`#193`).
- Prebuilt `linux-x64`, `macos-arm64`, and `windows-x64` binaries, `drogen_rt.h`, and `SHA256SUMS.txt` are published on the [release page](https://github.com/xydrogen-z/drogen/releases), with one-line installers for every platform.
- Known limitations are tracked in [CHANGELOG.md](CHANGELOG.md). The **v1.0.0 Readiness Checklist**, including the remaining gates, lives in [docs/ROADMAP.md](docs/ROADMAP.md).

## Quick start

### Install a prebuilt binary

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/xydrogen-z/drogen/main/scripts/install.ps1 | iex
```

Linux / macOS:

```sh
curl -fsSL https://raw.githubusercontent.com/xydrogen-z/drogen/main/scripts/install.sh | sh
```

Both installers download the release asset, `drogen_rt.h` and `SHA256SUMS.txt`, verify the SHA-256 checksums of both files, and refuse to install anything that does not match. Set `DROGEN_VERSION` to pin a release tag (for example `DROGEN_VERSION=v0.3.0`) and `DROGEN_INSTALL_DIR` to choose a custom prefix; the Linux and macOS script also accepts `--version` and `--prefix`.

Prebuilt binaries are published for `linux-x64` and `windows-x64` starting with `v0.2.0` (`macos-arm64` is built when the GitHub Actions macOS runner is available). Every other platform builds from source with SBCL, as described below.

### Run from source (requires SBCL)

Run the full conformance and unit test suite, which reports **4,366 checks**:

```sh
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval '(push (truename ".") asdf:*central-registry*)' \
  --eval '(asdf:load-system "drogen")' \
  --eval '(asdf:test-system "drogen")'
```

A dozen or more of those checks come from the conformance harnesses that compile and execute
both emitted artifacts of the `examples/` and `stdlib/` modules, including the differentially
compared Wasm and C99 pairs.

### Build the standalone CLI

Build a standalone executable image with `sb-ext:save-lisp-and-die` (`DROGEN_OUT` defaults to `build/drogen`, which is gitignored):

```sh
DROGEN_OUT=build/drogen sbcl --non-interactive --load scripts/build-cli.lisp
./build/drogen version
./build/drogen check examples/math_utils.drg
./build/drogen build examples/loops.drg --target wasm -o loops.wasm
```

Or run a single subcommand without dumping an image:

```sh
sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval '(push (truename ".") asdf:*central-registry*)' \
  --eval '(asdf:load-system "drogen")' \
  --eval '(drogen:main (list "check" "examples/math_utils.drg"))'
```

## Command line

The driver lives in `src/cli.lisp`. `drogen:cli-run` is a pure function of its argument list returning exit code `0` (success), `1` (rejected source), or `2` (invalid usage). `drogen:main` is the only entry point that exits the process.

| Subcommand | Description |
| --- | --- |
| `version` | Print compiler version. |
| `format <file>` | Emit canonical formatted surface source from `print-program`. |
| `check <file> [--diag-format json\|sexp]` | Parse, expand, lower, and validate a module; print diagnostic envelope. |
| `fix <file> [--apply] [--format json\|sexp\|text]` | Propose the safe repairs of a module, and write them with `--apply`. |
| `expand <file> [--trace] [--trace-format json\|sexp]` | Expand macros and print canonical output, preceded by the expansion trace when `--trace` is given. |
| `build <file> --target wasm\|c\|c-lib\|wat -o <out> [--max-mem <pages>] [--max-fuel <ticks>] [--diag-format json\|sexp] [--contracts check\|strip] [--emit-sourcemap <path>] [--public-name <name>] [--no-cache] [--cache-dir <dir>]` | Compile a surface `(module ...)` or Core IR `(ir-module ...)` unit. `--target c-lib` writes the public header `<out>.h` and the companion C99 library unit `<out>.c`. |
| `run <file> [--target wasm\|c] [--fn <name>] [--args <v1,v2,...>] [--max-mem <pages>] [--max-fuel <ticks>] [--diag-format json\|sexp] [--contracts check\|strip]` | Compile the unit and print the value one exported function returns for the given arguments. |
| `test <file> [--target wasm\|c] [--format json\|sexp\|text] [--max-mem <pages>] [--contracts check\|strip]` | Run every `(def-test name expr)` block of the module and report one pass or fail per block. |
| `pkg verify [<dir>] [--format json\|sexp]` | Check a package root against its `drogen.pkg.drg` manifest and its `drogen.lock` lockfile. |
| `mcp` | Serve the Model Context Protocol tool server on stdin and stdout. |

`pkg verify` recomputes the SHA-256 digest of every declared entrypoint and dependency and
prints the diagnostic envelope. It exits `0` when every digest matches, `1` when the
manifest, the lockfile, a path, or a digest is rejected, and `2` on invalid usage. Both
package documents and the digest rules are specified in [docs/PACKAGES.md](docs/PACKAGES.md).

`run` compiles and executes in a single command: `--target wasm` instantiates the emitted module with `node`, and `--target c` compiles the emitted C99 unit with a tiny driver using `cc`, `gcc`, or `clang`. Both write the returned value to stdout. The name given to `--fn` defaults to `main` and must be an export of the module, and `--args` is a comma separated list of integers such as `3,4`. A rejected source reports the diagnostic envelope and exits `1` without running anything, and a bad argument list or a missing export exits `2`. Nothing is left behind: each invocation works in a fresh scratch directory that is removed on exit.

```
drogen run examples/math_utils.drg --fn sum-of-squares --args 3,4
drogen run examples/math_utils.drg --target c --fn square --args 7
```

`test` runs the built-in `(def-test name expr)` blocks of a module (`src/test-runner.lisp`).
The body of one block is a `bool` expression over the functions of the same module, and
the blocks are executed in declaration order through the same backend probe as `run`. The
report is one `PASS <name>` or `FAIL <name>` line per block plus a summary, or the JSON or
S-expression record that `--format` selects. The exit code is `0` when every block passed,
`1` when a block failed or the module was rejected, and `2` on invalid usage. A `def-test`
member never reaches an artifact: `check`, `build`, and `run` strip every block, so the
emitted wasm, C, and text artifacts of a tested module are byte identical to those of the
module with the blocks removed.

```
drogen test examples/tested_math.drg
drogen test examples/tested_math.drg --target c --format json
```

A function may carry executable contract clauses: leading `(pre expr)` and `(post expr)`
clauses in its body, and leading `(invariant expr)` clauses in a loop body. Every
predicate has type `bool`, and `result` is bound to the returned value inside a `post`.
By default `--contracts check` lowers a clause to a deterministic trap check, so the
enclosing function declares `panic`; `--contracts strip` removes the clauses so the
emitted artifact is byte identical to the contract free function. An invalid value exits
`2`. See [examples/contracts_demo.drg](examples/contracts_demo.drg) and
[docs/SPEC.md](docs/SPEC.md) section 4.8.

```lisp
(def-fn safe-sub ((a i32) (b i32)) -> i32 ! (panic)
  (pre (i32.ge a b))
  (post (i32.ge result 0i32))
  (i32.sub a b))
```

```
drogen run examples/contracts_demo.drg --fn safe-sub --args 10,3
drogen build examples/contracts_demo.drg --target wasm -o contracts.wasm --contracts strip
```

A `def-fn` or a `def-struct` may declare type parameters in a square bracket list right
after its name, and an instantiation names its type arguments the same way, with no
inference anywhere. `src/generics.lisp` monomorphizes the surface AST before lowering:
every instantiation becomes one concrete specialization whose mangled name is the
declared name, two underscores, and the type arguments joined by underscores, so the
lowerer, the checker, and both backends only see ordinary monomorphic declarations. The
specializations are deduplicated and emitted in lexicographic order, so the output is
byte identical whatever the order of the call sites, and a module without generics passes
through untouched. A wrong type argument count is `DRG-E3002` and an unknown generic, an
unknown type argument, or a repeated type parameter is `DRG-E3003`. See
[examples/generics_demo.drg](examples/generics_demo.drg) and
[docs/SPEC.md](docs/SPEC.md) section 4.9.

```lisp
(def-fn identity [t] ((x t)) -> t ! (pure) x)
(def-fn call-it ((n i32)) -> i32 ! (pure) (identity [i32] n))
```

```
drogen check examples/generics_demo.drg
drogen run examples/generics_demo.drg --fn pair-size
```

`check` and `build` automatically detect whether the top-level form is a surface `(module ...)` program (optionally preceded by `def-macro` forms) or a Core IR `(ir-module ...)` unit.

`fix` applies the concrete edits that the structured repair hints of a diagnostic carry
(`src/fix.lisp`). Without `--apply` it prints the proposal and leaves the file alone;
with `--apply` it writes the repaired text back and exits `0` only when the repaired unit
reads and checks clean, `1` when a diagnostic no repair covers remains, and `2` on invalid
usage. The repaired text is either written completely or not at all: an edit that
overlaps another is rejected, and the input file is never partly rewritten. `--format
json` and `--format sexp` write the diagnostic envelope of
[docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md) with the concrete edits in place of the text
report.

```
drogen fix examples/math_utils.drg
drogen fix examples/math_utils.drg --apply
```

### Build cache

`build` keeps a deterministic, content addressed cache of emitted artifacts (`src/cache.lisp`). The key of one build is `SHA-256(version + "\n" + target + "\n" + max-mem + "\n" + max-fuel + "\n" + contracts + "\n" + source text)`, so the same source, the same target, the same `--max-mem` ceiling, the same `--max-fuel` budget, the same `--contracts` mode, and the same compiler version always map to the same artifact, and any edit to the source, the ceiling, the budget, the contract mode, or the target produces a new key. A cache hit copies the stored bytes onto `-o` byte for byte, and a cache miss compiles and then stores the emitted bytes. A rejected build is never stored, so caching never changes the output of `drogen build`.

| Flag | Effect |
| --- | --- |
| `--cache-dir <dir>` | Use `<dir>` as the cache root instead of the default. |
| `--no-cache` | Bypass the cache: neither read from it nor write to it. |

The cache root defaults to the `DROGEN_CACHE_DIR` environment variable when it is set and to `build/cache/` otherwise. Inside it, each target has one subdirectory of `<key>.art` files. `scripts/bench_cache.py` measures cold and warm build latency over the example set and checks that every pair of artifacts is byte identical:

```
python scripts/bench_cache.py --drogen build/drogen
```

### Source maps

`drogen build <file> --target wasm|c|wat -o <out> --emit-sourcemap <path>` writes a
deterministic source map (`src/sourcemap.lisp`) beside the artifact. The map records the
schema version, the source file and its SHA-256 digest, the target, the output file, and
one sorted mapping per function with its originating `def-fn` span and its Wasm Code
section byte offset or its `.c` or `.wat` definition line. The JSON schema is section 8 of
[docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md). `drogen:resolve-trap-location` maps a Wasm
trap offset or a C99 line back to `{ file, fn, line, col }`.

A build with `--emit-sourcemap` bypasses the build cache so the map always matches the
artifact of that invocation, and a build without the flag keeps its artifact byte
identical to the build emitted before source maps existed.

```
drogen build examples/math_utils.drg --target wasm -o math_utils.wasm \
  --emit-sourcemap math_utils.map.json
```

### Fuel metering

`drogen build --max-fuel <N>` and `drogen run --max-fuel <N>` meter a program so that it always
stops. The optional pass (`src/opt/fuel.lisp`) appends one mutable `i64` global that starts at
`N` and charges one unit of fuel at the entry of every function body and at the head of every
loop body, and both backends turn an empty budget into their own trap: WebAssembly
`unreachable` and C99 `drg_trap`. A program that would run forever therefore ends
deterministically instead of hanging, while a program that fits inside its budget returns
exactly the result the unmetered build returns. A build without the flag never runs the pass,
so its emitted bytes are byte-identical to the build produced before metering existed. `N` must be a positive integer, and `0` or any other value exits `2`.

```
drogen build examples/fuel_demo.drg --target wasm --max-fuel 1000 -o fuel_demo.wasm
drogen run examples/fuel_demo.drg --fn sum-loop --args 5 --max-fuel 1000
```

The example `examples/fuel_demo.drg` mixes a finite loop, a finite recursion, and a loop that
never ends, and `tests/conformance/run_fuel_demo_wasm.mjs` and
`tests/conformance/run_fuel_demo_c99.c` execute the metered build of it under `timeout 5`.

## MCP tool server

`drogen mcp` serves newline delimited JSON-RPC 2.0 (Model Context Protocol) over stdin and
stdout. It answers `initialize`, `ping`, `tools/list`, and `tools/call`, and exposes the
tools `drogen_version`, `drogen_check`, `drogen_format`, `drogen_expand`, `drogen_query`,
`drogen_build`, and `drogen_pkg_verify`, each returning the same JSON text and exit status
its command line counterpart reports. Register the built binary with an MCP client:

```json
{
  "mcpServers": {
    "drogen": {
      "command": "drogen",
      "args": ["mcp"]
    }
  }
}
```

## Brand assets

| Asset | File | Notes |
| --- | --- | --- |
| Logo | [`assets/drogen-logo.svg`](assets/drogen-logo.svg) | Transparent-background pure vector SVG (512x512 viewBox) for light and dark themes. |
| Banner | [`assets/drogen-banner.jpg`](assets/drogen-banner.jpg) | Repository header banner (1600x714). |

## Documentation

| Document | Purpose |
| --- | --- |
| [docs/SPEC.md](docs/SPEC.md) | Drogen v0.1 AI-native Lisp language specification. |
| [docs/AI_COOKBOOK.md](docs/AI_COOKBOOK.md) | Token-efficient AI agent cookbook: grammar, CLI, diagnostic repair table, valid patterns. |
| [docs/DIAGNOSTICS.md](docs/DIAGNOSTICS.md) | Machine-readable diagnostic envelope and code schema. |
| [docs/MACROS.md](docs/MACROS.md) | Deterministic hygienic macro model and trace format. |
| [docs/CORE_IR.md](docs/CORE_IR.md) | Typed Core IR representation and effect lattice. |
| [docs/BACKEND_WASM.md](docs/BACKEND_WASM.md) | WebAssembly MVP emitter design and encodings. |
| [docs/BACKEND_NATIVE.md](docs/BACKEND_NATIVE.md) | Portable C99 backend strategy and runtime header. |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Compiler pipeline overview and stage status. |
| [docs/ABI.md](docs/ABI.md) | Deterministic memory layout, calling convention, and host import ABI. |
| [docs/CAPABILITIES.md](docs/CAPABILITIES.md) | Effect lattice, capability tokens, and the `fs` and `env` host shims. |
| [docs/FFI.md](docs/FFI.md) | Deterministic `def-extern` declarations and C ABI binding. |
| [docs/PACKAGES.md](docs/PACKAGES.md) | Content addressed package manifest, lockfile, and `pkg verify` rules. |
| [docs/SELF_HOSTING.md](docs/SELF_HOSTING.md) | Self-hosting bootstrap stages, milestones, and fixed-point protocol. |
| [docs/CONCURRENCY.md](docs/CONCURRENCY.md) | Specified (not implemented) structured concurrency and actor model. |
| [docs/ROADMAP.md](docs/ROADMAP.md) | Staged milestones linked to GitHub issues, plus the v1.0.0 readiness checklist. |
| [docs/CLEANROOM.md](docs/CLEANROOM.md) | Cleanroom provenance and implementation rules. |
| [SECURITY.md](SECURITY.md) | Security policy, supported versions, vulnerability reporting, supply chain, and execution threat model. |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Issue/PR workflow, commit author policy, and checks. |
| [AGENTS.md](AGENTS.md) | Machine-oriented guide for AI agents working in this repo. |
| [CHANGELOG.md](CHANGELOG.md) | Release notes and known limitations. |

## License

Drogen is licensed under the GNU Affero General Public License v3.0. See [LICENSE](LICENSE).

<div align="center">
  <br>
  <img src="assets/drogen-logo.svg" alt="Drogen logo" width="84">
</div>
