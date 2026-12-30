// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/bitwise_ops.drg end-to-end.
//
// The script reads bitwise_ops.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with an empty import object, and calls the exported functions on
// concrete input tuples, asserting the exact result. The same tuples and expected values
// appear in tests/conformance/run_bitwise_ops_c99.c, so the Wasm and C99 backends are
// pinned to one behavior for the bitwise, shift, remainder, and boolean operators of #85.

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

const file = path.join(dir, "bitwise_ops.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let bitwiseOps;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  bitwiseOps = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const bitMix = bitwiseOps["bit-mix"];
const shlMasked = bitwiseOps["shl-masked"];
const shrSigned = bitwiseOps["shr-signed"];
const shrUnsigned = bitwiseOps["shr-unsigned"];
const remSigned = bitwiseOps["rem-signed"];
const remUnsigned = bitwiseOps["rem-unsigned"];
const boolCombo = bitwiseOps["bool-combo"];
const i64RemShift = bitwiseOps["i64-rem-shift"];

check(typeof bitMix, "function", "bitwise_ops export bit-mix");
check(typeof shlMasked, "function", "bitwise_ops export shl-masked");
check(typeof shrSigned, "function", "bitwise_ops export shr-signed");
check(typeof shrUnsigned, "function", "bitwise_ops export shr-unsigned");
check(typeof remSigned, "function", "bitwise_ops export rem-signed");
check(typeof remUnsigned, "function", "bitwise_ops export rem-unsigned");
check(typeof boolCombo, "function", "bitwise_ops export bool-combo");
check(typeof i64RemShift, "function", "bitwise_ops export i64-rem-shift");

// and, or, shl, xor in one expression: ((0x135 & 255) | (10 << 4)) ^ 90 == 0xEF.
check(bitMix(0x135, 0x0a), 239, "bit-mix(0x135, 0x0A)");

// A shift count is masked with width - 1, so 33 becomes 1.
check(shlMasked(1, 33), 2, "shl-masked(1, 33)");

// An arithmetic right shift keeps the sign bit and masks its count too.
check(shrSigned(-16, 2), -4, "shr-signed(-16, 2)");
check(shrSigned(-16, 34), -4, "shr-signed(-16, 34)");

// A logical right shift fills with zeros and masks its count too.
check(shrUnsigned(-1, 28), 15, "shr-unsigned(-1, 28)");
check(shrUnsigned(-1, 60), 15, "shr-unsigned(-1, 60)");

// A signed remainder keeps the sign of the dividend, and MIN % -1 is zero.
check(remSigned(-7, 3), -1, "rem-signed(-7, 3)");
check(remSigned(7, -3), 1, "rem-signed(7, -3)");
check(remSigned(-2147483648, -1), 0, "rem-signed(INT32_MIN, -1)");

// An unsigned remainder reinterprets the dividend: 0xFFFFFFFF % 10 == 5.
check(remUnsigned(-1, 10), 5, "rem-unsigned(-1, 10)");

// (a or b) and not (a and b) is exclusive or.
check(boolCombo(0, 0), 0, "bool-combo(0, 0)");
check(boolCombo(1, 0), 1, "bool-combo(1, 0)");
check(boolCombo(0, 1), 1, "bool-combo(0, 1)");
check(boolCombo(1, 1), 0, "bool-combo(1, 1)");

// -11 % 4 is -3, the count 65 masks to 1, and -3 << 1 is -6.
check(i64RemShift(-11n, 4n, 65n), -6n, "i64-rem-shift(-11, 4, 65)");

console.log("WASM bitwise_ops exec tests passed: " + assertions + " assertions");
