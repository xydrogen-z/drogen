// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/casts.drg end-to-end.
//
// The script reads casts.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and calls the exported functions on
// concrete input tuples, asserting the exact result. The same tuples and expected values
// appear in tests/conformance/run_casts_c99.c, so the Wasm and C99 backends are pinned to
// one behavior for the explicit numeric conversions of #86.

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
    fail(label + ": expected " + expected + ", got " + actual);
  }
}

const file = path.join(dir, "casts.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let casts;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  casts = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const widenS = casts["widen-s"];
const widenU = casts["widen-u"];
const wrapI64 = casts["wrap-i64"];
const intToF64 = casts["int-to-f64"];
const f64ToF32 = casts["f64-to-f32"];
const f32ToF64 = casts["f32-to-f64"];
const truncF64I32 = casts["trunc-f64-i32"];
const truncF64U32 = casts["trunc-f64-u32"];

check(typeof widenS, "function", "casts export widen-s");
check(typeof widenU, "function", "casts export widen-u");
check(typeof wrapI64, "function", "casts export wrap-i64");
check(typeof intToF64, "function", "casts export int-to-f64");
check(typeof f64ToF32, "function", "casts export f64-to-f32");
check(typeof f32ToF64, "function", "casts export f32-to-f64");
check(typeof truncF64I32, "function", "casts export trunc-f64-i32");
check(typeof truncF64U32, "function", "casts export trunc-f64-u32");

// A signed widening conversion keeps the sign, so -1 stays -1.
check(widenS(-1), -1n, "widen-s(-1)");
check(widenS(2147483647), 2147483647n, "widen-s(2147483647)");
check(widenS(-2147483648), -2147483648n, "widen-s(-2147483648)");

// An unsigned widening conversion reinterprets the bit pattern, so -1 becomes 2^32 - 1.
check(widenU(-1), 4294967295n, "widen-u(-1)");
check(widenU(0), 0n, "widen-u(0)");

// A wrap keeps the low 32 bits only.
check(wrapI64(0x10000002an), 42, "wrap-i64(0x10000002a)");
check(wrapI64(-1n), -1, "wrap-i64(-1)");
check(wrapI64(4294967296n), 0, "wrap-i64(4294967296)");

// An integer to float conversion is exact for small magnitudes.
check(intToF64(-7), -7.0, "int-to-f64(-7)");
check(intToF64(0), 0.0, "int-to-f64(0)");
check(intToF64(123456), 123456.0, "int-to-f64(123456)");

// A float width conversion never traps and is exact for binary fractions.
check(f64ToF32(1.5), 1.5, "f64-to-f32(1.5)");
check(f64ToF32(-0.25), -0.25, "f64-to-f32(-0.25)");
check(f32ToF64(2.25), 2.25, "f32-to-f64(2.25)");
check(f32ToF64(-3.5), -3.5, "f32-to-f64(-3.5)");

// A truncation truncates toward zero, so -3.9 becomes -3 and 42.8 becomes 42.
check(truncF64I32(-3.9), -3, "trunc-f64-i32(-3.9)");
check(truncF64I32(42.8), 42, "trunc-f64-i32(42.8)");
check(truncF64I32(0.0), 0, "trunc-f64-i32(0)");
check(truncF64U32(123.7), 123, "trunc-f64-u32(123.7)");
check(truncF64U32(0.9), 0, "trunc-f64-u32(0.9)");

console.log("WASM casts exec tests passed: " + assertions + " assertions");
