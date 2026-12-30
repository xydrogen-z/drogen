// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/float_math.drg end-to-end.
//
// The script reads float_math.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with an empty import object, and calls the two exported f64
// functions on concrete input tuples, asserting the result within a tight 1e-9 tolerance.
//
// The same four tuples and expected values appear in tests/conformance/run_float_math_c99.c,
// so the Wasm and C99 backends are pinned to one behavior for the f64 example of #53.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

const EPSILON = 1e-9;

let assertions = 0;

function fail(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}

function check(actual, expected, label) {
  assertions += 1;
  if (Math.abs(actual - expected) > EPSILON) {
    fail(label + ": expected " + expected + ", got " + actual);
  }
}

function checkExport(actual, label) {
  assertions += 1;
  if (typeof actual !== "function") {
    fail(label + ": expected a function export, got " + typeof actual);
  }
}

const file = path.join(dir, "float_math.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let floatMath;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  floatMath = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const fma = floatMath["fma-f64"];
const lerp = floatMath["lerp-f64"];

checkExport(fma, "float_math export fma-f64");
checkExport(lerp, "float_math export lerp-f64");

check(fma(2.0, 3.0, 4.0), 10.0, "fma-f64(2.0, 3.0, 4.0)");
check(fma(1.5, 4.0, -1.0), 5.0, "fma-f64(1.5, 4.0, -1.0)");

check(lerp(0.0, 10.0, 0.25), 2.5, "lerp-f64(0.0, 10.0, 0.25)");
check(lerp(10.0, 20.0, 0.5), 15.0, "lerp-f64(10.0, 20.0, 0.5)");

console.log("WASM float_math exec tests passed: " + assertions + " assertions");
