// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/arrays_demo.drg end-to-end.
//
// The script reads arrays_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the
// fixed-size array support of issue #62: the deterministic layout of docs/ABI.md
// section 4.2, the array-get and array-set instructions, the pure array-size and
// array-len constants, and the out of bounds traps on idx = -1 and idx = N.
//
// Two array types are declared by the module:
//
//   vec4   (array i32 4)  stride 4, size 16, align 4
//   pairs  (array f64 2)  stride 8, size 16, align 8
//
// The same inputs and expected values for the valid accesses appear in
// tests/conformance/run_arrays_demo_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour for the layout of docs/ABI.md section 4.2.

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

function expectTrap(fn, label) {
  assertions += 1;
  let trapped = false;
  try {
    fn();
  } catch (error) {
    if (error instanceof WebAssembly.RuntimeError) {
      trapped = true;
    } else {
      fail(label + ": expected a WebAssembly.RuntimeError, got " + error);
    }
  }
  if (!trapped) {
    fail(label + ": expected a trap, but the call returned");
  }
}

const file = path.join(dir, "arrays_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let arrays;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  arrays = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their Core IR names, including the hyphens.
const vec4Size = arrays["vec4-size"];
const vec4Len = arrays["vec4-len"];
const pairsSize = arrays["pairs-size"];
const pairsLen = arrays["pairs-len"];
const vec4Sum = arrays["vec4-sum"];
const pairsSum = arrays["pairs-sum"];
const vec4GetAt = arrays["vec4-get-at"];
const vec4SetAt = arrays["vec4-set-at"];

check(typeof vec4Size, "function", "arrays_demo exports vec4-size");
check(typeof vec4Len, "function", "arrays_demo exports vec4-len");
check(typeof pairsSize, "function", "arrays_demo exports pairs-size");
check(typeof pairsLen, "function", "arrays_demo exports pairs-len");
check(typeof vec4Sum, "function", "arrays_demo exports vec4-sum");
check(typeof pairsSum, "function", "arrays_demo exports pairs-sum");
check(typeof vec4GetAt, "function", "arrays_demo exports vec4-get-at");
check(typeof vec4SetAt, "function", "arrays_demo exports vec4-set-at");

// array-size and array-len are the pure constants of docs/ABI.md section 4.2.
check(vec4Size(), 16, "array-size vec4 is 4 * 4 = 16");
check(vec4Len(), 4, "array-len vec4 is 4");
check(pairsSize(), 16, "array-size pairs is 2 * 8 = 16");
check(pairsLen(), 2, "array-len pairs is 2");

// array-set then array-get round trips every element of the i32 array at stride 4.
check(vec4Sum(), 100, "vec4-sum writes 10 + 20 + 30 + 40 and reads them back");
check(pairsSum(), 4, "pairs-sum writes 1.5 and 2.5 at stride 8 and reads them back");

// Every in range index of vec4 reads and writes the element at offset idx * 4.
check(vec4GetAt(2), 77, "vec4-get-at(2) reads the value written to slot 2");
check(vec4SetAt(0, 55), 55, "vec4-set-at(0, 55) round trips slot 0");
check(vec4SetAt(3, 66), 66, "vec4-set-at(3, 66) round trips slot 3");

// The bound 0 <= idx < N traps before any address arithmetic reaches memory: idx = -1
// is a huge unsigned index, and idx = N is the first index past the end.
expectTrap(() => vec4GetAt(-1), "vec4-get-at(-1) traps");
expectTrap(() => vec4GetAt(4), "vec4-get-at(4) traps");
expectTrap(() => vec4SetAt(-1, 1), "vec4-set-at(-1, 1) traps");
expectTrap(() => vec4SetAt(4, 1), "vec4-set-at(4, 1) traps");

console.log("WASM arrays demo exec tests passed: " + assertions + " assertions");
