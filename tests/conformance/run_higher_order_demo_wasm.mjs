// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/higher_order_demo.drg end-to-end.
//
// The script reads higher_order_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and drives both the direct
// higher order wrappers and the exported apply-twice and fold-range helpers.
//
// The function reference table of issue #70 gives the referenced functions the slots they
// take in declaration order: add-one is 0, double is 1, i32-add is 2, and i32-mul is 3.
// The exported helpers take one of those slots as their first argument, so the script can
// pass a callback by reference from outside the module.
//
// The same inputs and expected values appear in tests/conformance/run_higher_order_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behavior for the higher order example.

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

const file = path.join(dir, "higher_order_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let demo;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  demo = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const applyTwice = demo["apply-twice"];
const foldRange = demo["fold-range"];
const twiceAddOne = demo["twice-add-one"];
const twiceDouble = demo["twice-double"];
const foldAdd = demo["fold-add"];
const foldMul = demo["fold-mul"];

check(typeof applyTwice, "function", "higher_order_demo export apply-twice");
check(typeof foldRange, "function", "higher_order_demo export fold-range");
check(typeof twiceAddOne, "function", "higher_order_demo export twice-add-one");
check(typeof twiceDouble, "function", "higher_order_demo export twice-double");
check(typeof foldAdd, "function", "higher_order_demo export fold-add");
check(typeof foldMul, "function", "higher_order_demo export fold-mul");

// The direct wrappers pass the callbacks by name inside the module.
check(twiceAddOne(0), 2, "twice-add-one(0)");
check(twiceAddOne(5), 7, "twice-add-one(5)");
check(twiceAddOne(-1), 1, "twice-add-one(-1)");
check(twiceDouble(0), 0, "twice-double(0)");
check(twiceDouble(5), 20, "twice-double(5)");
check(twiceDouble(-3), -12, "twice-double(-3)");

check(foldAdd(1, 5, 0), 10, "fold-add(1, 5, 0)");
check(foldAdd(0, 4, 10), 16, "fold-add(0, 4, 10)");
check(foldAdd(4, 4, 7), 7, "fold-add(4, 4, 7)");
check(foldMul(1, 5, 1), 24, "fold-mul(1, 5, 1)");
check(foldMul(2, 5, 1), 24, "fold-mul(2, 5, 1)");
check(foldMul(3, 6, 1), 60, "fold-mul(3, 6, 1)");

// The exported helpers take the table slot of the callback, so the harness passes the
// four slots by number.
check(applyTwice(0, 5), 7, "apply-twice(slot 0, 5)");
check(applyTwice(1, 5), 20, "apply-twice(slot 1, 5)");
check(foldRange(2, 0, 1, 5), 10, "fold-range(slot 2, 0, 1, 5)");
check(foldRange(3, 1, 1, 5), 24, "fold-range(slot 3, 1, 1, 5)");

console.log("WASM higher_order_demo exec tests passed: " + assertions + " assertions");
