# Changelog

All notable changes to Drogen are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
semantic versioning once it reaches 1.0.0. Until then the minor line tracks the language scope
released from `docs/SPEC.md`.

## [0.1.0] - 2026-12-30

First release of the Drogen bootstrap compiler. It covers the v0.1 subset of the surface language
end to end: source text in, validated Core IR in the middle, WebAssembly MVP and portable C99 out,
plus a command line driver and a conformance suite that executes both emitted artifacts.

### Added

- AI-native Lisp language specification in `docs/SPEC.md`, describing the canonical single-form
  S-expressions, explicit types and effects, deterministic output, and structured diagnostics.
- Structured diagnostics in `docs/DIAGNOSTICS.md` with stable machine-readable codes and structured
  fields, implemented in `src/diagnostics.lisp`, and JSON and S-expression serializers in
  `src/diagnostics-format.lisp`.
- Canonical reader and printer (`src/reader/`, `src/printer/`) with source spans and no read-time
  sugar.
- Hygienic macro expander in `src/expander/expander.lisp`, specified in `docs/MACROS.md`, with
  expansion traces and per-step hygiene marks.
- Typed Core IR and static type and effect checker in `docs/CORE_IR.md` and
  `src/checker/ir-checker.lisp`.
- Surface to Core IR lowering pass in `src/lower/lower.lisp` for the v0.1 surface subset, rejecting
  unsupported constructs with `DRG-E4001` at stage `lower`.
- Dotted symbol support, so typed operators such as `i32.add` and `f64.mul` read and expand as
  single symbols.
- Structured `loop` and `recur`, lowered to Core IR and emitted by both backends.
- Capability-gated `print-i32` shim behind the `io` capability in the Wasm and C99 backends.
- Linear memory support: `mem-load-i32` and `mem-store-i32` behind the `alloc` capability over the
  64 KiB linear memory of both backends.
- Cleanroom WebAssembly MVP emitter in `src/backend/wasm/wasm-emitter.lisp` with WAT output.
- Cleanroom portable C99 emitter in `src/backend/native/c99-emitter.lisp` and the runtime header
  `include/drogen_rt.h`.
- Command line driver in `src/cli.lisp` exposing `version`, `format`, `check`, `expand`, and
  `build --target wasm|c|wat`, with `drogen:cli-run` as a pure exit code function and
  `drogen:main` as the only quitting entry point.
- Standalone executable image build in `scripts/build-cli.lisp`, honouring `DROGEN_OUT`.
- Conformance test suite across the reader, printer, expander, lowering, checker, both backends,
  diagnostics serialization, and the command line driver; the repository runs the whole suite with
  zero SBCL warnings.
- Live Wasm and C99 execution in CI: `examples/math_utils.drg`, `examples/float_math.drg`, and
  `examples/loops.drg` are compiled and executed by the `verify-backends` job.

### Known Limitations

- v0.1.0 covers the scalar types `i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `bool`, and `unit` only.
- Compilation is single module: there are no module imports or cross-module linking yet.
- The only host hook is `print-i32` behind the `io` capability.
- Linear memory is a fixed 64 KiB region addressed by `i32` load and store instructions.
- Aggregate types (`struct`, `enum`, `slice`), multi-module imports, and garbage collection or
  allocator strategies beyond the bump and static arena are planned for future releases.

[0.1.0]: https://github.com/xydrogen-z/drogen/releases/tag/v0.1.0
