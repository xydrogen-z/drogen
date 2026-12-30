// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/core.drg end-to-end.
//
// The script reads core.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and calls every exported helper on
// negative, zero, positive, and edge inputs, asserting the exact result. The same tuples
// and expected values appear in tests/conformance/run_stdlib_core_c99.c, so the Wasm and
// C99 backends are pinned to one behavior for the pure core standard library of #73.
//
// Two edges are pinned on purpose: i32-abs of INT32_MIN and i64-abs of INT64_MIN wrap
// back to the input, because the negation is the wrapping two's-complement sub of zero
// minus the value, and the bit helpers address the low five bits of the position because
// the WebAssembly shift count is masked with width - 1.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

let assertions = 0;

function fail(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}

function check(actual, expected, label) {
  assertions += 1;
  if (actual !== expected) {
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
  }
}

const file = path.join(dir, "core.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let core;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  core = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const i32Min = core["i32-min"];
const i32Max = core["i32-max"];
const i32Abs = core["i32-abs"];
const i32Clamp = core["i32-clamp"];
const i32Sign = core["i32-sign"];
const i64Min = core["i64-min"];
const i64Max = core["i64-max"];
const i64Abs = core["i64-abs"];
const i64Clamp = core["i64-clamp"];
const f64Min = core["f64-min"];
const f64Max = core["f64-max"];
const f64Abs = core["f64-abs"];
const f64Clamp = core["f64-clamp"];
const bitGet = core["bit-get"];
const bitSet = core["bit-set"];
const bitClear = core["bit-clear"];
const bitToggle = core["bit-toggle"];
const isPow2 = core["is-pow2"];

for (const [name, fn] of [
  ["i32-min", i32Min],
  ["i32-max", i32Max],
  ["i32-abs", i32Abs],
  ["i32-clamp", i32Clamp],
  ["i32-sign", i32Sign],
  ["i64-min", i64Min],
  ["i64-max", i64Max],
  ["i64-abs", i64Abs],
  ["i64-clamp", i64Clamp],
  ["f64-min", f64Min],
  ["f64-max", f64Max],
  ["f64-abs", f64Abs],
  ["f64-clamp", f64Clamp],
  ["bit-get", bitGet],
  ["bit-set", bitSet],
  ["bit-clear", bitClear],
  ["bit-toggle", bitToggle],
  ["is-pow2", isPow2],
]) {
  check(typeof fn, "function", "stdlib/core export " + name);
}

const INT32_MIN = -2147483648;
const INT32_MAX = 2147483647;

// i32-min and i32-max on negative, zero, positive, and the full range.
check(i32Min(-5, 3), -5, "i32-min(-5, 3)");
check(i32Min(3, 3), 3, "i32-min(3, 3)");
check(i32Min(0, -1), -1, "i32-min(0, -1)");
check(i32Min(INT32_MIN, INT32_MAX), INT32_MIN, "i32-min(INT32_MIN, INT32_MAX)");
check(i32Max(-5, 3), 3, "i32-max(-5, 3)");
check(i32Max(3, 3), 3, "i32-max(3, 3)");
check(i32Max(0, -1), 0, "i32-max(0, -1)");
check(i32Max(INT32_MIN, INT32_MAX), INT32_MAX, "i32-max(INT32_MIN, INT32_MAX)");

// i32-abs wraps on INT32_MIN instead of trapping.
check(i32Abs(0), 0, "i32-abs(0)");
check(i32Abs(7), 7, "i32-abs(7)");
check(i32Abs(-7), 7, "i32-abs(-7)");
check(i32Abs(INT32_MAX), INT32_MAX, "i32-abs(INT32_MAX)");
check(i32Abs(INT32_MIN), INT32_MIN, "i32-abs(INT32_MIN) wraps");

// i32-clamp below, inside, above, and at the edges.
check(i32Clamp(-5, 0, 10), 0, "i32-clamp(-5, 0, 10)");
check(i32Clamp(5, 0, 10), 5, "i32-clamp(5, 0, 10)");
check(i32Clamp(15, 0, 10), 10, "i32-clamp(15, 0, 10)");
check(i32Clamp(0, 0, 0), 0, "i32-clamp(0, 0, 0)");
check(i32Clamp(INT32_MIN, -1, 1), -1, "i32-clamp(INT32_MIN, -1, 1)");

// i32-sign maps negative to -1, zero to 0, and positive to 1.
check(i32Sign(-9), -1, "i32-sign(-9)");
check(i32Sign(0), 0, "i32-sign(0)");
check(i32Sign(9), 1, "i32-sign(9)");
check(i32Sign(INT32_MIN), -1, "i32-sign(INT32_MIN)");
check(i32Sign(INT32_MAX), 1, "i32-sign(INT32_MAX)");

const INT64_MIN = -9223372036854775808n;
const INT64_MAX = 9223372036854775807n;

// i64 helpers mirror the i32 ones, including the wrapping INT64_MIN negation.
check(i64Min(-5n, 3n), -5n, "i64-min(-5, 3)");
check(i64Min(0n, -1n), -1n, "i64-min(0, -1)");
check(i64Min(INT64_MIN, INT64_MAX), INT64_MIN, "i64-min(INT64_MIN, INT64_MAX)");
check(i64Max(-5n, 3n), 3n, "i64-max(-5, 3)");
check(i64Max(0n, -1n), 0n, "i64-max(0, -1)");
check(i64Max(INT64_MIN, INT64_MAX), INT64_MAX, "i64-max(INT64_MIN, INT64_MAX)");
check(i64Abs(0n), 0n, "i64-abs(0)");
check(i64Abs(7n), 7n, "i64-abs(7)");
check(i64Abs(-7n), 7n, "i64-abs(-7)");
check(i64Abs(INT64_MIN), INT64_MIN, "i64-abs(INT64_MIN) wraps");
check(i64Clamp(-5n, 0n, 10n), 0n, "i64-clamp(-5, 0, 10)");
check(i64Clamp(5n, 0n, 10n), 5n, "i64-clamp(5, 0, 10)");
check(i64Clamp(15n, 0n, 10n), 10n, "i64-clamp(15, 0, 10)");
check(i64Clamp(0n, 0n, 0n), 0n, "i64-clamp(0, 0, 0)");

// f64 helpers.
check(f64Min(-1.5, 2.5), -1.5, "f64-min(-1.5, 2.5)");
check(f64Min(2.5, -1.5), -1.5, "f64-min(2.5, -1.5)");
check(f64Min(0.0, 0.0), 0.0, "f64-min(0.0, 0.0)");
check(f64Max(-1.5, 2.5), 2.5, "f64-max(-1.5, 2.5)");
check(f64Max(2.5, -1.5), 2.5, "f64-max(2.5, -1.5)");
check(f64Max(0.0, 0.0), 0.0, "f64-max(0.0, 0.0)");
check(f64Abs(0.0), 0.0, "f64-abs(0.0)");
check(f64Abs(3.5), 3.5, "f64-abs(3.5)");
check(f64Abs(-3.5), 3.5, "f64-abs(-3.5)");
check(f64Clamp(-1.5, 0.0, 1.0), 0.0, "f64-clamp(-1.5, 0.0, 1.0)");
check(f64Clamp(0.5, 0.0, 1.0), 0.5, "f64-clamp(0.5, 0.0, 1.0)");
check(f64Clamp(1.5, 0.0, 1.0), 1.0, "f64-clamp(1.5, 0.0, 1.0)");

// bit-get reads one bit without sign extension, and the position is masked with 31.
check(bitGet(10, 0), 0, "bit-get(10, 0)");
check(bitGet(10, 1), 1, "bit-get(10, 1)");
check(bitGet(10, 3), 1, "bit-get(10, 3)");
check(bitGet(-1, 31), 1, "bit-get(-1, 31)");
check(bitGet(INT32_MIN, 30), 0, "bit-get(INT32_MIN, 30)");
check(bitGet(INT32_MIN, 31), 1, "bit-get(INT32_MIN, 31)");
check(bitGet(10, 33), 1, "bit-get(10, 33) masks to bit 1");

// bit-set, bit-clear, and bit-toggle on zero, populated, negative, and top bit inputs.
check(bitSet(0, 3), 8, "bit-set(0, 3)");
check(bitSet(8, 3), 8, "bit-set(8, 3)");
check(bitSet(-1, 0), -1, "bit-set(-1, 0)");
check(bitSet(0, 31), INT32_MIN, "bit-set(0, 31)");
check(bitSet(0, 33), 2, "bit-set(0, 33) masks to bit 1");
check(bitClear(-1, 0), -2, "bit-clear(-1, 0)");
check(bitClear(15, 2), 11, "bit-clear(15, 2)");
check(bitClear(0, 5), 0, "bit-clear(0, 5)");
check(bitClear(-1, 31), INT32_MAX, "bit-clear(-1, 31)");
check(bitToggle(0, 0), 1, "bit-toggle(0, 0)");
check(bitToggle(1, 0), 0, "bit-toggle(1, 0)");
check(bitToggle(-1, 31), INT32_MAX, "bit-toggle(-1, 31)");
check(bitToggle(0, 31), INT32_MIN, "bit-toggle(0, 31)");

// is-pow2 is true only for a strictly positive single-bit value.
check(isPow2(0), 0, "is-pow2(0)");
check(isPow2(1), 1, "is-pow2(1)");
check(isPow2(8), 1, "is-pow2(8)");
check(isPow2(6), 0, "is-pow2(6)");
check(isPow2(1073741824), 1, "is-pow2(2^30)");
check(isPow2(-8), 0, "is-pow2(-8)");
check(isPow2(1073741823), 0, "is-pow2(2^30 - 1)");
check(isPow2(INT32_MIN), 0, "is-pow2(INT32_MIN)");
check(isPow2(INT32_MAX), 0, "is-pow2(INT32_MAX)");

console.log("WASM stdlib core exec tests passed: " + assertions + " assertions");
