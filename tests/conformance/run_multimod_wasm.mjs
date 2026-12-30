// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of tests/conformance/multimod/app.drg end-to-end.
//
// The script reads multimod.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with an empty import object, and calls the three exported
// functions of the entry module on concrete input tuples, asserting the exact integer
// result. The imported math_lib.drg helpers stay internal to the linked module, so the
// only exports are the entry module exports of app.drg.
//
// The same tuples and expected values appear in run_multimod_c99.c, so the Wasm and C99
// backends are pinned to one behavior for the multi-module program of #69.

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

const file = path.join(dir, "multimod.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let app;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  app = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const answer = app.answer;
const doubleSquare = app["double-square"];
const cubePlusOne = app["cube-plus-one"];

check(typeof answer, "function", "multimod export answer");
check(typeof doubleSquare, "function", "multimod export double-square");
check(typeof cubePlusOne, "function", "multimod export cube-plus-one");
check(typeof app["math-lib__square"], "undefined", "multimod keeps imports internal");

check(answer(3, 4), 25, "answer(3, 4)");
check(answer(-2, 5), 29, "answer(-2, 5)");

check(doubleSquare(5), 50, "double-square(5)");
check(doubleSquare(-4), 32, "double-square(-4)");

check(cubePlusOne(3), 28, "cube-plus-one(3)");
check(cubePlusOne(-2), -7, "cube-plus-one(-2)");

console.log("WASM multimod exec tests passed: " + assertions + " assertions");
