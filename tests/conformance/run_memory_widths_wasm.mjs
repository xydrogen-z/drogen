// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/memory_widths.drg end-to-end.
//
// The script reads memory_widths.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and calls each of the
// seven exported round trip functions on concrete inputs, asserting the exact result. The
// same inputs and expected values appear in tests/conformance/run_memory_widths_c99.c, so
// the Wasm and C99 backends are pinned to one behaviour for every width of issue #65.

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

const file = path.join(dir, "memory_widths.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let widths;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  widths = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their Core IR names, including the hyphens.
const rtI32 = widths["rt-i32"];
const rtU32 = widths["rt-u32"];
const rtI64 = widths["rt-i64"];
const rtU64 = widths["rt-u64"];
const rtF32 = widths["rt-f32"];
const rtF64 = widths["rt-f64"];
const rtU8 = widths["rt-u8"];

check(typeof rtI32, "function", "memory_widths exports rt-i32");
check(typeof rtU32, "function", "memory_widths exports rt-u32");
check(typeof rtI64, "function", "memory_widths exports rt-i64");
check(typeof rtU64, "function", "memory_widths exports rt-u64");
check(typeof rtF32, "function", "memory_widths exports rt-f32");
check(typeof rtF64, "function", "memory_widths exports rt-f64");
check(typeof rtU8, "function", "memory_widths exports rt-u8");

// A four byte signed integer round trips, including the most negative value.
check(rtI32(0), 0, "rt-i32(0)");
check(rtI32(-123456789), -123456789, "rt-i32(-123456789)");
check(rtI32(2147483647), 2147483647, "rt-i32(2147483647)");
check(rtI32(-2147483648), -2147483648, "rt-i32(-2147483648)");

// A four byte unsigned integer round trips through the same four bytes. The WebAssembly
// boundary hands JavaScript a signed i32, so the result is read back as unsigned.
check(rtU32(0) >>> 0, 0, "rt-u32(0)");
check(rtU32(4294967295) >>> 0, 4294967295, "rt-u32(4294967295)");
check(rtU32(305419896) >>> 0, 305419896, "rt-u32(305419896)");

// An eight byte signed integer round trips, including a value wider than 2^32.
check(rtI64(0n), 0n, "rt-i64(0)");
check(rtI64(-1234567890123n), -1234567890123n, "rt-i64(-1234567890123)");
check(rtI64(9223372036854775807n), 9223372036854775807n, "rt-i64(9223372036854775807)");
check(rtI64(-9223372036854775808n), -9223372036854775808n, "rt-i64(-9223372036854775808)");

// An eight byte unsigned integer round trips, including the largest u64. The WebAssembly
// boundary hands JavaScript a signed i64, so the result is read back as unsigned.
check(BigInt.asUintN(64, rtU64(0n)), 0n, "rt-u64(0)");
check(BigInt.asUintN(64, rtU64(1234567890123456789n)), 1234567890123456789n,
      "rt-u64(1234567890123456789)");
check(BigInt.asUintN(64, rtU64(18446744073709551615n)), 18446744073709551615n,
      "rt-u64(18446744073709551615)");

// The float widths transfer the raw bit pattern, so a binary fraction is exact.
check(rtF32(0.0), 0.0, "rt-f32(0)");
check(rtF32(1.5), 1.5, "rt-f32(1.5)");
check(rtF32(-0.25), -0.25, "rt-f32(-0.25)");
check(rtF64(0.0), 0.0, "rt-f64(0)");
check(rtF64(-2.25), -2.25, "rt-f64(-2.25)");
check(rtF64(1.5e300), 1.5e300, "rt-f64(1.5e300)");

// A single byte store keeps the low eight bits and a single byte load zero extends them.
check(rtU8(0), 0, "rt-u8(0)");
check(rtU8(255), 255, "rt-u8(255)");
check(rtU8(427), 171, "rt-u8(0x1AB)");
check(rtU8(256), 0, "rt-u8(256)");

console.log("WASM memory widths exec tests passed: " + assertions + " assertions");
