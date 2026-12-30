// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/math_utils.drg end-to-end.
//
// The script reads math_utils.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with an empty import object, and calls the three exported
// functions on concrete input tuples, asserting the exact integer result.
//
// The same eight tuples and expected values appear in tests/conformance/run_math_utils_c99.c,
// so the Wasm and C99 backends are pinned to one behavior for the i32 math example of #44.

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

const file = path.join(dir, "math_utils.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let mathUtils;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  mathUtils = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const square = mathUtils.square;
const clampPositive = mathUtils["clamp-positive"];
const sumOfSquares = mathUtils["sum-of-squares"];

check(typeof square, "function", "math_utils export square");
check(typeof clampPositive, "function", "math_utils export clamp-positive");
check(typeof sumOfSquares, "function", "math_utils export sum-of-squares");

check(square(0), 0, "square(0)");
check(square(5), 25, "square(5)");
check(square(-4), 16, "square(-4)");

check(clampPositive(-5), 0, "clamp-positive(-5)");
check(clampPositive(0), 0, "clamp-positive(0)");
check(clampPositive(9), 9, "clamp-positive(9)");

check(sumOfSquares(3, 4), 25, "sum-of-squares(3, 4)");
check(sumOfSquares(-2, 5), 29, "sum-of-squares(-2, 5)");

console.log("WASM math_utils exec tests passed: " + assertions + " assertions");
