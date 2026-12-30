// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/arena_demo.drg end-to-end.
//
// The script reads arena_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the three
// arena primitives of issue #66: alloc-bytes, arena-mark, and arena-reset. Per
// docs/ABI.md, addresses 0..7 are the null sentinel, so the heap pointer starts at
// DRG_HEAP_BASE 8 and every allocation is eight byte aligned inside the single 64 KiB
// linear memory page.
//
// The same inputs and expected values appear in tests/conformance/run_arena_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behaviour. The two trap paths, a
// negative size and a request that does not fit in the page, are asserted here through
// WebAssembly.RuntimeError.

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

function checkTraps(fn, label) {
  assertions += 1;
  let threw = false;
  try {
    fn();
  } catch (error) {
    threw = error instanceof WebAssembly.RuntimeError;
    if (!threw) {
      fail(label + ": expected a WebAssembly.RuntimeError, got " + error);
    }
  }
  if (!threw) {
    fail(label + ": expected a trap, but the call returned normally");
  }
}

const file = path.join(dir, "arena_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let arena;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  arena = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their Core IR names, including the hyphens.
const allocPairSum = arena["alloc-pair-sum"];
const checkAlignment = arena["check-alignment"];
const checkResetReuse = arena["check-reset-reuse"];
const curMark = arena["cur-mark"];
const allocNegative = arena["alloc-negative"];
const allocTooBig = arena["alloc-too-big"];

check(typeof allocPairSum, "function", "arena_demo exports alloc-pair-sum");
check(typeof checkAlignment, "function", "arena_demo exports check-alignment");
check(typeof checkResetReuse, "function", "arena_demo exports check-reset-reuse");
check(typeof curMark, "function", "arena_demo exports cur-mark");
check(typeof allocNegative, "function", "arena_demo exports alloc-negative");
check(typeof allocTooBig, "function", "arena_demo exports alloc-too-big");

// The mark of a fresh arena is the heap base 8, because addresses 0..7 are the null
// sentinel of docs/ABI.md.
check(curMark(), 8, "cur-mark() starts at the heap base 8");

// Two four byte allocations are eight bytes apart, and the pair round trips a and b.
check(allocPairSum(3, 4), 7, "alloc-pair-sum(3, 4)");
check(allocPairSum(-100, 40), -60, "alloc-pair-sum(-100, 40)");
check(allocPairSum(2147483647, 1), -2147483648, "alloc-pair-sum(2147483647, 1)");
// Every one of them reset the arena to the mark it took, so the mark is the base again.
check(curMark(), 8, "cur-mark() is the base after the pair allocations");

// The distance between two allocations is always a multiple of eight, which is what the
// eight byte alignment of alloc-bytes guarantees.
check(checkAlignment(0), 0, "check-alignment(0)");
check(checkAlignment(1), 8, "check-alignment(1)");
check(checkAlignment(4), 8, "check-alignment(4)");
check(checkAlignment(8), 8, "check-alignment(8)");
check(checkAlignment(9), 16, "check-alignment(9)");
check(checkAlignment(12), 16, "check-alignment(12)");
check(checkAlignment(16), 16, "check-alignment(16)");
check(curMark(), 8, "cur-mark() is the base after the alignment checks");

// arena-reset hands the whole suffix of the page back, so the same allocation sequence
// run twice after a reset yields exactly the same address.
check(checkResetReuse(), 0, "check-reset-reuse() returns the same address twice");
check(curMark(), 8, "cur-mark() is the base after the reuse check");

// A negative size is a deterministic trap.
checkTraps(() => allocNegative(), "alloc-bytes(-1) traps");
check(curMark(), 8, "cur-mark() is the base after the negative size trap");

// A request larger than the whole 64 KiB page is a deterministic trap.
checkTraps(() => allocTooBig(), "alloc-bytes(70000) traps");
check(curMark(), 8, "cur-mark() is the base after the oversized request trap");

console.log("WASM arena demo exec tests passed: " + assertions + " assertions");
