// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/loops.drg end-to-end.
//
// The script reads loops.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and calls the two exported loop functions
// on concrete inputs, asserting the exact integer result.
//
// The same seven inputs and expected values appear in tests/conformance/run_loops_c99.c,
// so the Wasm and C99 backends are pinned to one behavior for the loop and recur example
// of issue #46.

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

const file = path.join(dir, "loops.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let loops;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  loops = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const sumTo = loops["sum-to"];
const fact = loops.fact;

check(typeof sumTo, "function", "loops export sum-to");
check(typeof fact, "function", "loops export fact");

check(sumTo(0), 0, "sum-to(0)");
check(sumTo(5), 15, "sum-to(5)");
check(sumTo(10), 55, "sum-to(10)");

check(fact(0), 1, "fact(0)");
check(fact(5), 120, "fact(5)");

console.log("WASM loops exec tests passed: " + assertions + " assertions");
