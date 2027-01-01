// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/pointer_arith_demo.drg end-to-end.
//
// The script reads pointer_arith_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the pointer
// arithmetic and slice sub-ranging primitives of issue #172: the element scaled
// ptr-add and ptr-sub of docs/POINTER_ARITH.md section 2, the signed element distance of
// ptr-diff, the zero copy slice-sub of section 4, the unchecked forms of section 2.7, and
// the deterministic traps of section 3.2.
//
// The same inputs and expected values for every checked primitive appear in
// tests/conformance/run_pointer_arith_demo_c99.c, so the Wasm and C99 backends are pinned
// to one behaviour for the stride rule step(T) = size-of(T) of section 2.2 and for the
// half open range of section 4.2.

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

const file = path.join(dir, "pointer_arith_demo.wasm");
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
const stepDistance = demo["step-distance"];
const backDistance = demo["back-distance"];
const crossSum = demo["cross-sum"];
const makeSlice = demo["make-slice"];
const subLen = demo["sub-len"];
const subFirst = demo["sub-first"];
const subEmpty = demo["sub-empty"];
const unsafeDistance = demo["unsafe-distance"];
const unsafeWrap = demo["unsafe-wrap"];
const walkHigh = demo["walk-high"];
const walkGuard = demo["walk-guard"];
const subReversed = demo["sub-reversed"];
const subHigh = demo["sub-high"];

check(typeof stepDistance, "function", "pointer_arith_demo exports step-distance");
check(typeof backDistance, "function", "pointer_arith_demo exports back-distance");
check(typeof crossSum, "function", "pointer_arith_demo exports cross-sum");
check(typeof makeSlice, "function", "pointer_arith_demo exports make-slice");
check(typeof subLen, "function", "pointer_arith_demo exports sub-len");
check(typeof subFirst, "function", "pointer_arith_demo exports sub-first");
check(typeof subEmpty, "function", "pointer_arith_demo exports sub-empty");
check(typeof unsafeDistance, "function", "pointer_arith_demo exports unsafe-distance");
check(typeof unsafeWrap, "function", "pointer_arith_demo exports unsafe-wrap");
check(typeof walkHigh, "function", "pointer_arith_demo exports walk-high");
check(typeof walkGuard, "function", "pointer_arith_demo exports walk-guard");
check(typeof subReversed, "function", "pointer_arith_demo exports sub-reversed");
check(typeof subHigh, "function", "pointer_arith_demo exports sub-high");

// One ptr-add step of an (mut-ptr i32) is one whole element, so the element distance is 1
// whatever address the arena handed out.
check(stepDistance(7), 1, "step-distance(7) is one element");
check(stepDistance(0), 1, "step-distance(0) is one element");

// The same step backwards with ptr-sub is -1, so the count is signed.
check(backDistance(7), -1, "back-distance(7) is minus one element");
check(backDistance(0), -1, "back-distance(0) is minus one element");

// ptr-sub then ptr-add returns the address it started from, so cross-sum reads both
// slots back rather than the first one twice.
check(crossSum(3, 4), 7, "cross-sum(3, 4)");
check(crossSum(-100, 40), -60, "cross-sum(-100, 40)");

// slice-sub narrows the four element view to [1, 3): two elements, zero copies, and
// element 0 of the result is element 1 of the source.
const slice = makeSlice(10, 20, 30, 40);
check(subLen(slice), 2, "slice-sub s 1 3 has length 2");
check(subFirst(slice), 20, "element 0 of slice-sub s 1 3 is element 1 of s");

// The empty half open range [2, 2) is legal and never traps.
check(subEmpty(slice), 0, "slice-sub s 2 2 has length 0");

// The unchecked forms of section 2.7 inside an unsafe block measure the same element step
// with the range check of section 2.3 left out.
check(unsafeDistance(7), 1, "unsafe-distance(7) is one element");

// The unchecked form wraps modulo 2^32 instead of trapping: 536870912 elements is 2^31
// bytes, so the carrier lands 2^31 bytes below the base and the element distance back to
// the base is -536870912.
check(unsafeWrap(7), -536870912, "unsafe-wrap(7) wraps to minus 2^31 bytes");

// The checked arithmetic traps past the byte size of the linear memory and below the
// guard of 0x0008, and a reversed or too large half open range traps before any access.
expectTrap(() => walkHigh(0), "ptr-add past the memory size traps");
expectTrap(() => walkGuard(0), "ptr-add below the guard traps");
expectTrap(() => subReversed(slice), "slice-sub s 3 1 traps");
expectTrap(() => subHigh(slice), "slice-sub s 0 5 traps");

// A trap never touches a byte of the linear memory, so the source view is still intact.
check(subLen(slice), 2, "slice-sub s 1 3 still returns 2 after the traps");

console.log("WASM pointer arithmetic demo exec tests passed: " + assertions + " assertions");
