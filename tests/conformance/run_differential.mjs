// SPDX-License-Identifier: AGPL-3.0-or-later

// Differential Wasm-vs-C99 execution oracle (issue #98).
//
// Usage:
//   node tests/conformance/run_differential.mjs <artifact-dir> <c-runner-binary>... \
//        [--mode <1..4>] [--emit-vectors-only]
//
// The script loads math_utils.wasm, bitwise_ops.wasm, casts.wasm, and core.wasm from
// <artifact-dir>, feeds each exported function the same deterministic vector stream, and
// compares every result line for line with the stdout of the C99 runner binaries. Each
// C99 runner is tests/conformance/run_differential_c99.c compiled with one emitted unit:
//
//   clang -std=c99 -Wall -Wextra -Werror -Iinclude -I. \
//     -DDRG_DIFF_MODE=1 -DDRG_UNIT='"<dir>/math_utils.c"' \
//     -o <runner1> tests/conformance/run_differential_c99.c
//   clang -std=c99 -Wall -Wextra -Werror -Iinclude -I. \
//     -DDRG_DIFF_MODE=2 -DDRG_UNIT='"<dir>/bitwise_ops.c"' \
//     -o <runner2> tests/conformance/run_differential_c99.c
//   clang -std=c99 -Wall -Wextra -Werror -Iinclude -I. \
//     -DDRG_DIFF_MODE=3 -DDRG_UNIT='"<dir>/casts.c"' \
//     -o <runner3> tests/conformance/run_differential_c99.c
//   clang -std=c99 -Wall -Wextra -Werror -Iinclude -I. \
//     -DDRG_DIFF_MODE=4 -DDRG_UNIT='"<dir>/core.c"' \
//     -o <runner4> tests/conformance/run_differential_c99.c
//
// A runner argument that ends in .txt, .out, or .log is read as captured stdout instead
// of executed, so a previous run can be diffed offline. By default every mode must be
// covered; pass --mode <1..4> to compare one emitted module only.
//
// --emit-vectors-only prints the canonical Wasm result lines and exits without running or
// reading any C99 runner.
//
// The vector stream comes from a 32-bit xorshift generator with the fixed seed
// 0xD06E1234, mirrored instruction for instruction by the C99 runner. Every line has the
// canonical shape <function>:<vector-index>=<result>:
//
//   i32 result    eight lowercase hex digits of the bit pattern
//   i64 result    sixteen lowercase hex digits of the bit pattern
//   f64 result    sixteen lowercase hex digits of the bit pattern, or "nan"
//   f32 result    eight lowercase hex digits of the bit pattern, or "nan"
//   bool result   0 or 1
//
// Comparing raw bit patterns through DataView keeps -0.0 distinct from +0.0, while the
// "nan" token makes the NaN class match strictly without depending on NaN payload bits.
// The vector tables cover 0, 1, -1, INT32_MIN, INT32_MAX, 0x80000000, shift counts of 32
// and 64, negative signed remainders, INT32_MIN % -1, INT64_MIN % -1, fractional floats,
// -0.0, NaN, and both infinities. Remainder vectors never carry a zero divisor and the
// float to integer truncation vectors pass through a deterministic range guard that both
// sides apply, so neither backend is ever asked to trap.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";

const SEED = 0xd06e1234;

const EDGE_RANDOM = 12;
const PAIR_RANDOM = 14;
const TRIPLE_RANDOM = 12;
const BOOL_RANDOM = 16;
const I64_RANDOM = 12;
const F64_RANDOM = 12;
const F32_RANDOM = 12;
const TRUNC_RANDOM = 12;

function fail(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}

function usage(message) {
  if (message !== undefined) {
    console.error("error: " + message);
  }
  console.error(
    "usage: node tests/conformance/run_differential.mjs <artifact-dir> <c-runner-binary>..." +
      " [--mode <1..4>] [--emit-vectors-only]",
  );
  process.exit(2);
}

// ---------------------------------------------------------------------------------------
// Deterministic generator, fixed seed 0xD06E1234, mirrored by run_differential_c99.c
// ---------------------------------------------------------------------------------------

let rngState = SEED >>> 0;

function resetRng() {
  rngState = SEED >>> 0;
}

function next32() {
  let s = rngState;
  s = (s ^ (s << 13)) >>> 0;
  s = (s ^ (s >>> 17)) >>> 0;
  s = (s ^ (s << 5)) >>> 0;
  rngState = s;
  return s;
}

function randomI32() {
  return next32() | 0;
}

function randomI64() {
  const hi = BigInt(next32());
  const lo = BigInt(next32());
  return BigInt.asIntN(64, (hi << 32n) | lo);
}

const view = new DataView(new ArrayBuffer(8));

function randomF64() {
  const hi = BigInt(next32());
  const lo = BigInt(next32());
  view.setBigUint64(0, (hi << 32n) | lo, false);
  return view.getFloat64(0, false);
}

function f64FromBits(bits) {
  view.setBigUint64(0, bits, false);
  return view.getFloat64(0, false);
}

function f32FromBits(bits) {
  view.setUint32(0, bits >>> 0, false);
  return view.getFloat32(0, false);
}

// ---------------------------------------------------------------------------------------
// Canonical result lines
// ---------------------------------------------------------------------------------------

function fmtI32(v) {
  return (v >>> 0).toString(16).padStart(8, "0");
}

function fmtI64(v) {
  return BigInt.asUintN(64, v).toString(16).padStart(16, "0");
}

function fmtF64(v) {
  if (Number.isNaN(v)) {
    return "nan";
  }
  view.setFloat64(0, v, false);
  return view.getBigUint64(0, false).toString(16).padStart(16, "0");
}

function fmtF32(v) {
  if (Number.isNaN(v)) {
    return "nan";
  }
  view.setFloat32(0, v, false);
  return view.getUint32(0, false).toString(16).padStart(8, "0");
}

function fmtBool(v) {
  return v ? "1" : "0";
}

// ---------------------------------------------------------------------------------------
// Edge tables, mirrored byte for byte by run_differential_c99.c
// ---------------------------------------------------------------------------------------

const I32_EDGES = [
  0, 1, -1, 2, -2, 7, -7, 8, -8, 10, -10, 90, 255, 309,
  31, 32, 33, 60, 63, 64, 65,
  1073741823, 1073741824, 2147483646, 2147483647, -2147483647, -2147483648,
];

const I32_PAIRS = [
  [0, 0], [1, 1], [-1, 1], [1, -1], [-1, -1],
  [7, 3], [-7, 3], [7, -3], [-7, -3],
  [309, 10], [255, 4],
  [1, 31], [1, 32], [1, 33],
  [-1, 31], [-1, 32], [-1, 63], [-1, 64],
  [-16, 2], [-16, 34],
  [-2147483648, -1], [2147483647, 1],
  [-2147483648, 31], [2147483647, 31],
  [1073741824, 1], [1073741823, 31],
];

const I32_TRIPLES = [
  [0, 0, 0], [5, 0, 10], [-5, 0, 10], [15, 0, 10],
  [-2147483648, -1, 1], [2147483647, -1, 1],
  [2147483647, -2147483648, 2147483647],
  [-2147483648, -2147483648, 2147483647],
  [10, 10, 10], [10, 11, 20], [0, -1, 0], [7, 7, 3],
];

const I64_EDGES = [
  0n, 1n, -1n, 42n, -42n,
  4294967295n, 4294967296n, 4294967297n,
  -4294967296n, 68719476778n,
  2147483647n, -2147483648n, 2147483648n,
  -2147483649n, 9223372036854775807n, -9223372036854775808n,
];

const I64_TRIPLES = [
  [-11n, 4n, 65n],
  [-9223372036854775808n, -1n, 1n],
  [9223372036854775807n, 1n, 63n],
  [-1n, 2n, 64n],
  [0n, 1n, 0n],
  [0n, 5n, 63n],
  [9223372036854775807n, -1n, 0n],
  [-9223372036854775808n, 2n, 63n],
  [1234567890123n, 1000000007n, 33n],
  [-1234567890123n, 1000000007n, 33n],
  [-9223372036854775808n, -1n, 63n],
  [7n, -3n, 64n],
];

// f64 edge values as raw bit patterns so the exact pattern reaches both backends.
const F64_EDGE_BITS = [
  0x0000000000000000n, // +0.0
  0x8000000000000000n, // -0.0
  0x3ff0000000000000n, // 1.0
  0xbff0000000000000n, // -1.0
  0x3fe0000000000000n, // 0.5
  0xbfe0000000000000n, // -0.5
  0x3ff8000000000000n, // 1.5
  0xbfd0000000000000n, // -0.25
  0x3fb999999999999an, // 0.1
  0x47efffffe0000000n, // FLT_MAX widened
  0x47f0000000000000n, // 3.5e38, overflows f32 to infinity
  0xc7f0000000000000n, // -3.5e38, overflows f32 to -infinity
  0x36a0000000000000n, // smallest f32 subnormal widened
  0x36a0000000000001n, // next f32 subnormal step
  0x380fffffe0000000n, // just below the smallest f32 normal
  0x3810000000000000n, // smallest f32 normal
  0x7fefffffffffffffn, // DBL_MAX
  0xffefffffffffffffn, // -DBL_MAX
  0x41dfffffffc00000n, // 2147483647.0
  0xc1e0000000000000n, // -2147483648.0
  0x41dfffffffd00000n, // 2147483647.5
  0x7ff0000000000000n, // positive infinity
  0xfff0000000000000n, // negative infinity
  0x7ff8000000000000n, // quiet NaN
  0x7ff8000000000001n, // quiet NaN with payload
  0x7ff0000000000001n, // signaling NaN
];

// f32 edge values as raw bit patterns.
const F32_EDGE_BITS = [
  0x00000000, 0x80000000, 0x3f800000,
  0xbf800000, 0x3fc00000, 0xbfd00000,
  0x3dcccccd, 0x7f7fffff, 0xff7fffff,
  0x00000001, 0x80000001, 0x00800000,
  0x80800000, 0x7f800000, 0xff800000,
  0x7fc00000, 0x7f800001, 0x42f6e979,
  0x4b000000, 0x4f000000,
];

// Truncation-safe f64 edge values, all exact in binary so both languages read the same
// double from the same literal.
const F64_SAFE_EDGES = [
  0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 3.9, -3.9, 42.8, -42.8,
  123.7, -123.7, 0.9, -0.9, 1e-9, -1e-9,
  2147483647.0, -2147483648.0, 2147483647.5, -2147483647.5,
  4294967295.0, 4294967295.9, -0.5, 4294967295.5,
];

function guardI32(x) {
  if (!(x >= -2147483648.0 && x < 2147483648.0)) {
    return 0.0;
  }
  return x;
}

function guardU32(x) {
  if (!(x > -1.0 && x < 4294967296.0)) {
    return 0.0;
  }
  return x;
}

// ---------------------------------------------------------------------------------------
// Vector loops, mirrored by run_differential_c99.c
// ---------------------------------------------------------------------------------------

function put(out, fn, idx, value) {
  out.set(fn + ":" + idx, value);
}

function runI32ToI32(out, fn, impl) {
  let idx = 0;
  for (const e of I32_EDGES) {
    put(out, fn, idx, fmtI32(impl(e)));
    idx += 1;
  }
  for (let i = 0; i < EDGE_RANDOM; i++) {
    put(out, fn, idx, fmtI32(impl(randomI32())));
    idx += 1;
  }
}

function runI32ToBool(out, fn, impl) {
  let idx = 0;
  for (const e of I32_EDGES) {
    put(out, fn, idx, fmtBool(impl(e)));
    idx += 1;
  }
  for (let i = 0; i < EDGE_RANDOM; i++) {
    put(out, fn, idx, fmtBool(impl(randomI32())));
    idx += 1;
  }
}

function runI32ToI64(out, fn, impl) {
  let idx = 0;
  for (const e of I32_EDGES) {
    put(out, fn, idx, fmtI64(impl(e)));
    idx += 1;
  }
  for (let i = 0; i < EDGE_RANDOM; i++) {
    put(out, fn, idx, fmtI64(impl(randomI32())));
    idx += 1;
  }
}

function runI32ToF64(out, fn, impl) {
  let idx = 0;
  for (const e of I32_EDGES) {
    put(out, fn, idx, fmtF64(impl(e)));
    idx += 1;
  }
  for (let i = 0; i < EDGE_RANDOM; i++) {
    put(out, fn, idx, fmtF64(impl(randomI32())));
    idx += 1;
  }
}

function runI32Pair(out, fn, impl, nonzeroB) {
  let idx = 0;
  for (const [a0, b0] of I32_PAIRS) {
    const b = nonzeroB && b0 === 0 ? 1 : b0;
    put(out, fn, idx, fmtI32(impl(a0, b)));
    idx += 1;
  }
  for (let i = 0; i < PAIR_RANDOM; i++) {
    const a = randomI32();
    let b = randomI32();
    if (nonzeroB && b === 0) {
      b = 1;
    }
    put(out, fn, idx, fmtI32(impl(a, b)));
    idx += 1;
  }
}

function runI32Triple(out, fn, impl) {
  let idx = 0;
  for (const [a, b, c] of I32_TRIPLES) {
    put(out, fn, idx, fmtI32(impl(a, b, c)));
    idx += 1;
  }
  for (let i = 0; i < TRIPLE_RANDOM; i++) {
    const a = randomI32();
    const b = randomI32();
    const c = randomI32();
    put(out, fn, idx, fmtI32(impl(a, b, c)));
    idx += 1;
  }
}

const BOOL_COMBOS = [
  [0, 0],
  [1, 0],
  [0, 1],
  [1, 1],
];

function runBoolPair(out, fn, impl) {
  let idx = 0;
  for (const [a, b] of BOOL_COMBOS) {
    put(out, fn, idx, fmtBool(impl(a, b)));
    idx += 1;
  }
  for (let i = 0; i < BOOL_RANDOM; i++) {
    const a = next32() & 1;
    const b = next32() & 1;
    put(out, fn, idx, fmtBool(impl(a, b)));
    idx += 1;
  }
}

function runI64ToI32(out, fn, impl) {
  let idx = 0;
  for (const e of I64_EDGES) {
    put(out, fn, idx, fmtI32(impl(e)));
    idx += 1;
  }
  for (let i = 0; i < I64_RANDOM; i++) {
    put(out, fn, idx, fmtI32(impl(randomI64())));
    idx += 1;
  }
}

function runI64TripleRem(out, fn, impl) {
  let idx = 0;
  for (const [a, b0, s] of I64_TRIPLES) {
    const b = b0 === 0n ? 1n : b0;
    put(out, fn, idx, fmtI64(impl(a, b, s)));
    idx += 1;
  }
  for (let i = 0; i < TRIPLE_RANDOM; i++) {
    const a = randomI64();
    let b = randomI64();
    const s = randomI64();
    if (b === 0n) {
      b = 1n;
    }
    put(out, fn, idx, fmtI64(impl(a, b, s)));
    idx += 1;
  }
}

function runF64ToF32(out, fn, impl) {
  let idx = 0;
  for (const bits of F64_EDGE_BITS) {
    put(out, fn, idx, fmtF32(impl(f64FromBits(bits))));
    idx += 1;
  }
  for (let i = 0; i < F64_RANDOM; i++) {
    put(out, fn, idx, fmtF32(impl(randomF64())));
    idx += 1;
  }
}

function runF32ToF64(out, fn, impl) {
  let idx = 0;
  for (const bits of F32_EDGE_BITS) {
    put(out, fn, idx, fmtF64(impl(f32FromBits(bits))));
    idx += 1;
  }
  for (let i = 0; i < F32_RANDOM; i++) {
    put(out, fn, idx, fmtF64(impl(f32FromBits(next32()))));
    idx += 1;
  }
}

function runF64ToI32(out, fn, impl) {
  let idx = 0;
  for (const x of F64_SAFE_EDGES) {
    put(out, fn, idx, fmtI32(impl(guardI32(x))));
    idx += 1;
  }
  for (let i = 0; i < TRUNC_RANDOM; i++) {
    put(out, fn, idx, fmtI32(impl(guardI32(randomF64()))));
    idx += 1;
  }
}

function runF64ToU32(out, fn, impl) {
  let idx = 0;
  for (const x of F64_SAFE_EDGES) {
    put(out, fn, idx, fmtI32(impl(guardU32(x))));
    idx += 1;
  }
  for (let i = 0; i < TRUNC_RANDOM; i++) {
    put(out, fn, idx, fmtI32(impl(guardU32(randomF64()))));
    idx += 1;
  }
}

// ---------------------------------------------------------------------------------------
// Per-mode vector programs, in the same order as the C99 runner
// ---------------------------------------------------------------------------------------

function runMode1(exports) {
  const out = new Map();
  resetRng();
  runI32ToI32(out, "square", exports.square);
  runI32ToI32(out, "clamp-positive", exports["clamp-positive"]);
  runI32Pair(out, "sum-of-squares", exports["sum-of-squares"], false);
  return out;
}

function runMode2(exports) {
  const out = new Map();
  resetRng();
  runI32Pair(out, "bit-mix", exports["bit-mix"], false);
  runI32Pair(out, "shl-masked", exports["shl-masked"], false);
  runI32Pair(out, "shr-signed", exports["shr-signed"], false);
  runI32Pair(out, "shr-unsigned", exports["shr-unsigned"], false);
  runI32Pair(out, "rem-signed", exports["rem-signed"], true);
  runI32Pair(out, "rem-unsigned", exports["rem-unsigned"], true);
  runBoolPair(out, "bool-combo", exports["bool-combo"]);
  runI64TripleRem(out, "i64-rem-shift", exports["i64-rem-shift"]);
  return out;
}

function runMode3(exports) {
  const out = new Map();
  resetRng();
  runI32ToI64(out, "widen-s", exports["widen-s"]);
  runI32ToI64(out, "widen-u", exports["widen-u"]);
  runI64ToI32(out, "wrap-i64", exports["wrap-i64"]);
  runI32ToF64(out, "int-to-f64", exports["int-to-f64"]);
  runF64ToF32(out, "f64-to-f32", exports["f64-to-f32"]);
  runF32ToF64(out, "f32-to-f64", exports["f32-to-f64"]);
  runF64ToI32(out, "trunc-f64-i32", exports["trunc-f64-i32"]);
  runF64ToU32(out, "trunc-f64-u32", exports["trunc-f64-u32"]);
  return out;
}

function runMode4(exports) {
  const out = new Map();
  resetRng();
  runI32Pair(out, "i32-min", exports["i32-min"], false);
  runI32Pair(out, "i32-max", exports["i32-max"], false);
  runI32ToI32(out, "i32-abs", exports["i32-abs"]);
  runI32Triple(out, "i32-clamp", exports["i32-clamp"]);
  runI32ToBool(out, "is-pow2", exports["is-pow2"]);
  return out;
}

const MODES = [
  {
    mode: 1,
    artifact: "math_utils",
    functions: ["square", "clamp-positive", "sum-of-squares"],
    run: runMode1,
  },
  {
    mode: 2,
    artifact: "bitwise_ops",
    functions: [
      "bit-mix",
      "shl-masked",
      "shr-signed",
      "shr-unsigned",
      "rem-signed",
      "rem-unsigned",
      "bool-combo",
      "i64-rem-shift",
    ],
    run: runMode2,
  },
  {
    mode: 3,
    artifact: "casts",
    functions: [
      "widen-s",
      "widen-u",
      "wrap-i64",
      "int-to-f64",
      "f64-to-f32",
      "f32-to-f64",
      "trunc-f64-i32",
      "trunc-f64-u32",
    ],
    run: runMode3,
  },
  {
    mode: 4,
    artifact: "core",
    functions: ["i32-min", "i32-max", "i32-abs", "i32-clamp", "is-pow2"],
    run: runMode4,
  },
];

// ---------------------------------------------------------------------------------------
// Artifact loading and comparison
// ---------------------------------------------------------------------------------------

async function loadExports(dir, artifact) {
  const file = path.join(dir, artifact + ".wasm");
  let bytes;
  try {
    bytes = fs.readFileSync(file);
  } catch (error) {
    fail("cannot read " + file + ": " + error.message);
  }
  try {
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return instance.exports;
  } catch (error) {
    fail("cannot instantiate " + file + ": " + error.message);
  }
}

function collectCRunnerLines(runners) {
  const lines = new Map();
  for (const runner of runners) {
    let text;
    if (/\.(txt|out|log)$/i.test(runner)) {
      try {
        text = fs.readFileSync(runner, "utf8");
      } catch (error) {
        fail("cannot read captured output " + runner + ": " + error.message);
      }
    } else {
      let command = runner;
      if (process.platform === "win32" && fs.existsSync(runner + ".exe")) {
        command = runner + ".exe";
      }
      try {
        text = execFileSync(command, [], { encoding: "utf8" });
      } catch (error) {
        fail("cannot execute C99 runner " + runner + ": " + error.message);
      }
    }
    for (const raw of text.split(/\r?\n/)) {
      const line = raw.trim();
      if (line === "") {
        continue;
      }
      const eq = line.indexOf("=");
      if (eq <= 0) {
        fail("malformed C99 runner line: " + line);
      }
      const key = line.slice(0, eq);
      const value = line.slice(eq + 1);
      if (!/^[-A-Za-z0-9]+:[0-9]+$/.test(key)) {
        fail("malformed C99 runner key: " + key);
      }
      if (lines.has(key)) {
        fail("duplicate C99 runner line for " + key);
      }
      lines.set(key, value);
    }
  }
  return lines;
}

function parseArgs(argv) {
  let emitOnly = false;
  let onlyMode = null;
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--emit-vectors-only") {
      emitOnly = true;
    } else if (arg === "--mode") {
      const value = argv[i + 1];
      i += 1;
      if (value === undefined || !/^[1-4]$/.test(value)) {
        usage("--mode expects 1, 2, 3, or 4");
      }
      onlyMode = Number(value);
    } else if (arg.startsWith("--")) {
      usage("unknown option " + arg);
    } else {
      positional.push(arg);
    }
  }
  if (positional.length === 0) {
    usage("missing <artifact-dir>");
  }
  if (!emitOnly && positional.length < 2) {
    usage("missing <c-runner-binary>");
  }
  return {
    emitOnly,
    onlyMode,
    artifactDir: positional[0],
    runners: positional.slice(1),
  };
}

async function main() {
  const options = parseArgs(process.argv.slice(2));
  const selected = MODES.filter(
    (def) => options.onlyMode === null || def.mode === options.onlyMode,
  );

  if (options.emitOnly) {
    const emitted = [];
    for (const def of selected) {
      const exports = await loadExports(options.artifactDir, def.artifact);
      const results = def.run(exports);
      for (const [key, value] of results) {
        emitted.push(key + "=" + value);
      }
    }
    process.stdout.write(emitted.join("\n") + "\n");
    return;
  }

  const cLines = collectCRunnerLines(options.runners);
  let matched = 0;

  for (const def of selected) {
    const exports = await loadExports(options.artifactDir, def.artifact);
    const results = def.run(exports);
    for (const fn of def.functions) {
      const prefix = fn + ":";
      let seen = 0;
      for (const [key, wasmValue] of results) {
        if (!key.startsWith(prefix)) {
          continue;
        }
        seen += 1;
        if (!cLines.has(key)) {
          fail("missing C99 result for vector " + key + " (wasm=" + wasmValue + ")");
        }
        const cValue = cLines.get(key);
        if (cValue !== wasmValue) {
          fail(
            "mismatch at vector " +
              key +
              ": wasm=" +
              wasmValue +
              " c99=" +
              cValue,
          );
        }
        matched += 1;
      }
      if (seen === 0) {
        fail("no vectors produced for " + fn + " in mode " + def.mode);
      }
    }
  }

  console.log(
    "Differential oracle passed: " + matched + " vectors matched bit-for-bit",
  );
}

await main();
