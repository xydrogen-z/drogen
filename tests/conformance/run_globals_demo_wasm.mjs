// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/globals_demo.drg end-to-end.
//
// The script reads globals_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the module
// level constants and the explicitly effected mutable global of issue #89 together with
// the arena primitives of issue #66. The Global section of the emitted module holds the
// arena bump pointer at index 0 followed by the five immutable def-const globals and the
// one mutable def-global, so every arena instruction keeps naming index 0.
//
// The same inputs and expected values appear in
// tests/conformance/run_globals_demo_c99.c, so the Wasm and C99 backends are pinned to
// one behaviour: reading a module constant reports no effect, and writing the mutable
// global is the global-set the checker gated on the alloc effect.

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

const file = path.join(dir, "globals_demo.wasm");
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

// The exports keep their Core IR names, including the hyphens.
const limitValue = demo["limit-value"];
const bigValue = demo["big-value"];
const ratioValue = demo["ratio-value"];
const flagValue = demo["flag-value"];
const wideValue = demo["wide-value"];
const counterValue = demo["counter-value"];
const counterAdd = demo["counter-add"];
const arenaAndConst = demo["arena-and-const"];

check(typeof limitValue, "function", "globals_demo exports limit-value");
check(typeof bigValue, "function", "globals_demo exports big-value");
check(typeof ratioValue, "function", "globals_demo exports ratio-value");
check(typeof flagValue, "function", "globals_demo exports flag-value");
check(typeof wideValue, "function", "globals_demo exports wide-value");
check(typeof counterValue, "function", "globals_demo exports counter-value");
check(typeof counterAdd, "function", "globals_demo exports counter-add");
check(typeof arenaAndConst, "function", "globals_demo exports arena-and-const");

// The five immutable def-const globals, one per scalar type, read by pure functions.
check(limitValue(1), 43, "limit-value(1) adds the i32 constant 42");
check(limitValue(-42), 0, "limit-value(-42) cancels the constant");
check(bigValue(2n), 9000000002n, "big-value(2) adds the i64 constant 9000000000");
check(ratioValue(0.5), 2, "ratio-value(0.5) adds the f64 constant 1.5");
check(flagValue(1), 1, "flag-value(true) conjoins the bool constant true");
check(flagValue(0), 0, "flag-value(false) conjoins the bool constant true");
check(wideValue(1), 8, "wide-value(1) adds the u32 constant 7");

// The mutable def-global starts at zero and is only changed by counter-add.
check(counterValue(5), 5, "counter-value(5) reads the initial global 0");
check(counterAdd(3), 3, "counter-add(3) writes 0 + 3 and returns it");
check(counterAdd(4), 7, "counter-add(4) writes 3 + 4 and returns it");
check(counterValue(0), 7, "counter-value(0) reads the written global 7");
check(counterAdd(-7), 0, "counter-add(-7) wraps the global back to zero");
check(counterValue(0), 0, "counter-value(0) reads the written global 0");

// The arena global and the module globals share one Global section: this function
// allocates from the arena, stores a module constant plus n, reads it back, resets the
// arena, and returns the loaded value plus the distance between the two marks, which is
// zero.
check(arenaAndConst(1), 43, "arena-and-const(1) stores and reloads 42 + 1");
check(arenaAndConst(100), 142, "arena-and-const(100) stores and reloads 42 + 100");

console.log("WASM globals demo exec tests passed: " + assertions + " assertions");
