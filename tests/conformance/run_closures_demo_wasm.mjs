// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/closures_demo.drg end-to-end.
//
// The script reads closures_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and drives the two
// closure constructors and the two higher order callers.
//
// A closure of issue #88 is the i32 byte offset of one environment record in linear
// memory, so a closure value crosses the module boundary as an ordinary i32 argument and
// the harness can build one, keep it, and pass it to a caller declared with the matching
// closure type.
//
// The same inputs and expected values appear in tests/conformance/run_closures_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behavior for the closures example.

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

const file = path.join(dir, "closures_demo.wasm");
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

const makeAdder = demo["make-adder"];
const makeAffine = demo["make-affine"];
const applyClosure = demo["apply-closure"];
const applyTwiceClosure = demo["apply-twice-closure"];
const adderSum = demo["adder-sum"];

check(typeof makeAdder, "function", "closures_demo export make-adder");
check(typeof makeAffine, "function", "closures_demo export make-affine");
check(typeof applyClosure, "function", "closures_demo export apply-closure");
check(typeof applyTwiceClosure, "function", "closures_demo export apply-twice-closure");
check(typeof adderSum, "function", "closures_demo export adder-sum");

// make-adder captures one i32 binding at offset 4 of its environment record.
check(applyClosure(makeAdder(7), 5), 12, "apply-closure(make-adder(7), 5)");
check(applyClosure(makeAdder(0), 0), 0, "apply-closure(make-adder(0), 0)");
check(applyClosure(makeAdder(-4), 4), 0, "apply-closure(make-adder(-4), 4)");

// make-affine captures two i32 bindings at offsets 4 and 8 of its environment record.
check(applyClosure(makeAffine(2, 3), 4), 11, "apply-closure(make-affine(2, 3), 4)");
check(applyClosure(makeAffine(1, 0), -5), -5, "apply-closure(make-affine(1, 0), -5)");
check(applyClosure(makeAffine(-3, 10), 2), 4, "apply-closure(make-affine(-3, 10), 2)");

// A different closure value is a different record, so two of them never share captures.
const seven = makeAdder(7);
const ten = makeAdder(10);
check(applyClosure(seven, 1), 8, "two closure records: seven applied to 1");
check(applyClosure(ten, 1), 11, "two closure records: ten applied to 1");

// apply-twice-closure reads one environment record twice.
check(applyTwiceClosure(seven, 5), 19, "apply-twice-closure(make-adder(7), 5)");
check(applyTwiceClosure(makeAffine(2, 3), 4), 25, "apply-twice-closure(make-affine(2, 3), 4)");
check(applyTwiceClosure(makeAdder(0), 3), 3, "apply-twice-closure(make-adder(0), 3)");

// adder-sum builds a closure and calls it inside one function.
check(adderSum(7, 5, 8), 20, "adder-sum(7, 5, 8)");
check(adderSum(0, 1, 2), 3, "adder-sum(0, 1, 2)");
check(adderSum(-1, -2, -3), -6, "adder-sum(-1, -2, -3)");

console.log("WASM closures_demo exec tests passed: " + assertions + " assertions");
