// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly conformance fixtures end-to-end.
//
// The script reads pos-add.wasm, pos-branch.wasm, and pos-call.wasm from the directory
// given as process.argv[2] (default /tmp), instantiates each module with an empty import
// object, calls every exported function on concrete input tuples, and asserts the exact
// integer result. The same tuples and the same expected values appear in
// tests/conformance/run_c99_exec.c, so the two backends are pinned to one behavior.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

const I32_MIN = -2147483648;
const I32_MAX = 2147483647;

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

async function loadExports(name) {
  const file = path.join(dir, name + ".wasm");
  let bytes;
  try {
    bytes = fs.readFileSync(file);
  } catch (error) {
    fail("cannot read " + file + ": " + error.message);
  }
  try {
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return instance.exports;
  } catch (error) {
    fail("cannot instantiate " + file + ": " + error.message);
  }
}

// pos-add.drg exports add(a: i32, b: i32) -> i32, whose body returns a.
const posAdd = await loadExports("pos-add");
check(typeof posAdd.add, "function", "pos-add export add");
check(posAdd.add(3, 4), 3, "add(3, 4)");
check(posAdd.add(0, 0), 0, "add(0, 0)");
check(posAdd.add(-7, 5), -7, "add(-7, 5)");
check(posAdd.add(I32_MAX, -1), I32_MAX, "add(I32_MAX, -1)");
check(posAdd.add(I32_MIN, 1), I32_MIN, "add(I32_MIN, 1)");

// pos-branch.drg exports max(c: bool, a: i32, b: i32) -> i32, which returns a when c is
// true and b when c is false.
const posBranch = await loadExports("pos-branch");
check(typeof posBranch.max, "function", "pos-branch export max");
check(posBranch.max(1, -5, 9), -5, "max(true, -5, 9)");
check(posBranch.max(0, -5, 9), 9, "max(false, -5, 9)");
check(posBranch.max(1, 0, 0), 0, "max(true, 0, 0)");
check(posBranch.max(0, I32_MAX, I32_MIN), I32_MIN, "max(false, I32_MAX, I32_MIN)");
check(posBranch.max(1, 42, -42), 42, "max(true, 42, -42)");

// pos-call.drg exports entry(n: i32) -> i32, which forwards n to the helper declared later
// in the module.
const posCall = await loadExports("pos-call");
check(typeof posCall.entry, "function", "pos-call export entry");
check(posCall.entry(0), 0, "entry(0)");
check(posCall.entry(7), 7, "entry(7)");
check(posCall.entry(-1), -1, "entry(-1)");
check(posCall.entry(I32_MAX), I32_MAX, "entry(I32_MAX)");
check(posCall.entry(I32_MIN), I32_MIN, "entry(I32_MIN)");

console.log("WASM exec tests passed: " + assertions + " assertions");
