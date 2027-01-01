// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/heap.drg end-to-end.
//
// The script reads heap.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of
// the arena-backed binary min-heap standard library module of issue #194:
// heap-new, heap-len, heap-cap, heap-push, heap-peek, and heap-pop.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_heap_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour:
//
//   heap  header [len @0, cap @4, data_ptr @8], growth doubles capacity in the arena
//
// On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a non positive constructor capacity, an empty heap-peek, and
// an empty heap-pop. It also pins growth past the initial capacity, duplicate values,
// negative values, already-sorted, reverse-sorted, and mixed insertion sequences popping
// in exact non-decreasing order, peek without removal, and reuse after draining to empty.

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
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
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

const file = path.join(dir, "heap.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let heap;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  heap = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const heapNew = heap["heap-new"];
const heapLen = heap["heap-len"];
const heapCap = heap["heap-cap"];
const heapPush = heap["heap-push"];
const heapPeek = heap["heap-peek"];
const heapPop = heap["heap-pop"];

for (const [name, fn] of [
  ["heap-new", heapNew],
  ["heap-len", heapLen],
  ["heap-cap", heapCap],
  ["heap-push", heapPush],
  ["heap-peek", heapPeek],
  ["heap-pop", heapPop],
]) {
  check(typeof fn, "function", "stdlib/heap export " + name);
}

// ---------------------------------------------------------------------------------------
// Construction and growth
// ---------------------------------------------------------------------------------------

// A fresh heap owns no elements and reports the capacity it was created with.
const h4 = heapNew(4);
check(heapLen(h4), 0, "heap-new(4) len is 0");
check(heapCap(h4), 4, "heap-new(4) cap is 4");
const h1 = heapNew(1);
check(heapLen(h1), 0, "heap-new(1) len is 0");
check(heapCap(h1), 1, "heap-new(1) cap is 1");
const h3 = heapNew(3);
check(heapLen(h3), 0, "heap-new(3) len is 0");
check(heapCap(h3), 3, "heap-new(3) cap is 3");

// Grow past the initial capacity of one: every push past a full buffer doubles cap, and
// the copy into the fresh arena buffer preserves every earlier element and the invariant.
heapPush(h1, 5);
check(heapLen(h1), 1, "heap-push 5 into cap 1: len is 1");
check(heapCap(h1), 1, "heap-push 5 into cap 1: cap stays 1");
check(heapPeek(h1), 5, "heap-peek after 5 returns 5");
heapPush(h1, 3);
check(heapLen(h1), 2, "heap-push 3 into cap 1: len is 2");
check(heapCap(h1), 2, "heap-push 3 into cap 1: cap doubles to 2");
check(heapPeek(h1), 3, "heap-peek after 3 returns 3");
heapPush(h1, 9);
check(heapLen(h1), 3, "heap-push 9 into cap 2: len is 3");
check(heapCap(h1), 4, "heap-push 9 into cap 2: cap doubles to 4");
check(heapPeek(h1), 3, "heap-peek after 9 returns 3");
heapPush(h1, 1);
check(heapLen(h1), 4, "heap-push 1 into cap 4: len is 4");
check(heapCap(h1), 4, "heap-push 1 into cap 4: cap stays 4");
check(heapPeek(h1), 1, "heap-peek after 1 returns 1");
heapPush(h1, 7);
check(heapLen(h1), 5, "heap-push 7 into cap 4: len is 5");
check(heapCap(h1), 8, "heap-push 7 into cap 4: cap doubles to 8");
check(heapPeek(h1), 1, "heap-peek after 7 returns 1");

// Peek does not remove the minimum, and popping a mixed sequence yields non-decreasing
// order 1, 3, 5, 7, 9 across the elements copied by every growth step.
check(heapPeek(h1), 1, "heap-peek twice still returns 1");
check(heapLen(h1), 5, "heap-peek leaves len at 5");
check(heapPop(h1), 1, "heap-pop from cap 1 run returns 1");
check(heapLen(h1), 4, "heap-pop returns len 4");
check(heapPeek(h1), 3, "heap-peek after pop returns 3");
check(heapPop(h1), 3, "heap-pop returns 3");
check(heapPeek(h1), 5, "heap-peek after second pop returns 5");
check(heapPop(h1), 5, "heap-pop returns 5");
check(heapPeek(h1), 7, "heap-peek after third pop returns 7");
check(heapPop(h1), 7, "heap-pop returns 7");
check(heapPeek(h1), 9, "heap-peek after fourth pop returns 9");
check(heapPop(h1), 9, "heap-pop returns 9");
check(heapLen(h1), 0, "heap-pop empties the cap 1 run");
check(heapCap(h1), 8, "heap-pop leaves cap at 8");

// ---------------------------------------------------------------------------------------
// Duplicates
// ---------------------------------------------------------------------------------------

// Equal keys are kept as separate elements and pop in non-decreasing order.
const dup = heapNew(2);
heapPush(dup, 5);
heapPush(dup, 5);
heapPush(dup, 5);
check(heapLen(dup), 3, "dup len is 3 after three 5s");
check(heapCap(dup), 4, "dup cap doubles from 2 to 4 on the third push");
check(heapPeek(dup), 5, "dup peek is 5");
heapPush(dup, 1);
heapPush(dup, 1);
check(heapLen(dup), 5, "dup len is 5 after three 5s and two 1s");
check(heapCap(dup), 8, "dup cap doubles from 4 to 8 on the fifth push");
check(heapPeek(dup), 1, "dup peek is 1");
check(heapPop(dup), 1, "dup pop returns the first 1");
check(heapPeek(dup), 1, "dup peek is still 1");
check(heapPop(dup), 1, "dup pop returns the second 1");
check(heapPeek(dup), 5, "dup peek is 5 after both 1s");
check(heapPop(dup), 5, "dup pop returns the first 5");
check(heapPop(dup), 5, "dup pop returns the second 5");
check(heapPop(dup), 5, "dup pop returns the third 5");
check(heapLen(dup), 0, "dup is empty after five pops");
check(heapCap(dup), 8, "dup cap stays 8 after draining");

// ---------------------------------------------------------------------------------------
// Negative values and extremes
// ---------------------------------------------------------------------------------------

// Negative values compare and sift exactly like positive ones.
const neg = heapNew(3);
heapPush(neg, -5);
check(heapPeek(neg), -5, "neg peek after -5 is -5");
heapPush(neg, 0);
check(heapPeek(neg), -5, "neg peek after 0 is -5");
heapPush(neg, -10);
check(heapLen(neg), 3, "neg len is 3");
check(heapCap(neg), 3, "neg cap stays 3 before growth");
check(heapPeek(neg), -10, "neg peek after -10 is -10");
heapPush(neg, 7);
check(heapCap(neg), 6, "neg cap doubles from 3 to 6 on the fourth push");
check(heapPeek(neg), -10, "neg peek after 7 is -10");
heapPush(neg, -10);
heapPush(neg, -3);
heapPush(neg, 2);
check(heapLen(neg), 7, "neg len is 7");
check(heapCap(neg), 12, "neg cap doubles from 6 to 12 on the seventh push");
check(heapPeek(neg), -10, "neg peek is -10");
check(heapPop(neg), -10, "neg pop returns -10");
check(heapPop(neg), -10, "neg pop returns the second -10");
check(heapPop(neg), -5, "neg pop returns -5");
check(heapPop(neg), -3, "neg pop returns -3");
check(heapPop(neg), 0, "neg pop returns 0");
check(heapPop(neg), 2, "neg pop returns 2");
check(heapPop(neg), 7, "neg pop returns 7");
check(heapLen(neg), 0, "neg is empty after seven pops");

// i32 minimum and maximum sift and compare without signed confusion.
const ext = heapNew(1);
heapPush(ext, 2147483647);
check(heapPeek(ext), 2147483647, "extremes peek after INT32_MAX");
heapPush(ext, -2147483648);
check(heapLen(ext), 2, "extremes len is 2");
check(heapCap(ext), 2, "extremes cap doubles to 2");
check(heapPeek(ext), -2147483648, "extremes peek after INT32_MIN");
heapPush(ext, 0);
check(heapLen(ext), 3, "extremes len is 3");
check(heapCap(ext), 4, "extremes cap doubles to 4");
check(heapPeek(ext), -2147483648, "extremes peek is INT32_MIN");
check(heapPop(ext), -2147483648, "extremes pop returns INT32_MIN");
check(heapPeek(ext), 0, "extremes peek is 0 after popping INT32_MIN");
check(heapPop(ext), 0, "extremes pop returns 0");
check(heapPop(ext), 2147483647, "extremes pop returns INT32_MAX");
check(heapLen(ext), 0, "extremes is empty");

// ---------------------------------------------------------------------------------------
// Already sorted, reverse sorted, and mixed insertion sequences
// ---------------------------------------------------------------------------------------

// Already-sorted input: 1 through 8 pushed in ascending order.
const sorted = heapNew(2);
for (let v = 1; v <= 8; v += 1) {
  heapPush(sorted, v);
}
check(heapLen(sorted), 8, "sorted len is 8");
check(heapCap(sorted), 8, "sorted cap grows through 2, 4, 8");
for (let v = 1; v <= 8; v += 1) {
  check(heapLen(sorted), 9 - v, "sorted len before pop " + String(v));
  check(heapPeek(sorted), v, "sorted peek before pop " + String(v));
  check(heapLen(sorted), 9 - v, "sorted peek leaves len before pop " + String(v));
  check(heapPop(sorted), v, "sorted pop " + String(v));
}
check(heapLen(sorted), 0, "sorted is empty after eight pops");

// Reverse-sorted input: 10 down to 1 pushed in descending order.
const rev = heapNew(2);
for (let v = 10; v >= 1; v -= 1) {
  heapPush(rev, v);
}
check(heapLen(rev), 10, "reverse len is 10");
check(heapCap(rev), 16, "reverse cap grows through 2, 4, 8, 16");
for (let v = 1; v <= 10; v += 1) {
  check(heapPeek(rev), v, "reverse peek before pop " + String(v));
  check(heapPop(rev), v, "reverse pop " + String(v));
}
check(heapLen(rev), 0, "reverse is empty after ten pops");

// Mixed input: interleaved highs and lows force both sift-up and sift-down work.
const mix = heapNew(2);
for (const v of [4, 1, 7, 3, 9, 2, 8, 5, 6, 0]) {
  heapPush(mix, v);
}
check(heapLen(mix), 10, "mix len is 10");
check(heapCap(mix), 16, "mix cap grows through 2, 4, 8, 16");
check(heapPeek(mix), 0, "mix peek is 0");
for (let v = 0; v <= 9; v += 1) {
  check(heapPeek(mix), v, "mix peek before pop " + String(v));
  check(heapPop(mix), v, "mix pop " + String(v));
}
check(heapLen(mix), 0, "mix is empty after ten pops");
check(heapCap(mix), 16, "mix cap stays 16 after draining");

// ---------------------------------------------------------------------------------------
// Reuse after draining to empty
// ---------------------------------------------------------------------------------------

// A drained heap keeps its capacity and accepts fresh values into slot 0 again.
heapPush(mix, 99);
heapPush(mix, -7);
heapPush(mix, 42);
heapPush(mix, 0);
check(heapLen(mix), 4, "reuse len is 4");
check(heapCap(mix), 16, "reuse cap stays 16");
check(heapPeek(mix), -7, "reuse peek is -7");
check(heapPop(mix), -7, "reuse pop returns -7");
check(heapPop(mix), 0, "reuse pop returns 0");
check(heapPop(mix), 42, "reuse pop returns 42");
check(heapPop(mix), 99, "reuse pop returns 99");
check(heapLen(mix), 0, "reuse is empty after four pops");
heapPush(mix, 13);
check(heapLen(mix), 1, "reuse single push len is 1");
check(heapPeek(mix), 13, "reuse single push peek is 13");
check(heapPop(mix), 13, "reuse single push pop returns 13");
check(heapLen(mix), 0, "reuse is empty after the single push and pop");

// A heap created with cap 4 accepts four elements without growing and grows on the
// fifth push while keeping the min-heap invariant.
const h5 = heapNew(4);
for (const v of [40, 30, 20, 10]) {
  heapPush(h5, v);
}
check(heapLen(h5), 4, "heap cap 4 len is 4");
check(heapCap(h5), 4, "heap cap 4 stays 4 after four pushes");
check(heapPeek(h5), 10, "heap cap 4 peek is 10");
heapPush(h5, 5);
check(heapLen(h5), 5, "heap cap 4 len is 5 after the fifth push");
check(heapCap(h5), 8, "heap cap 4 doubles to 8 on the fifth push");
check(heapPeek(h5), 5, "heap cap 4 peek is 5 after growth");
check(heapPop(h5), 5, "heap cap 4 pop returns 5");
check(heapPop(h5), 10, "heap cap 4 pop returns 10");
check(heapPop(h5), 20, "heap cap 4 pop returns 20");
check(heapPop(h5), 30, "heap cap 4 pop returns 30");
check(heapPop(h5), 40, "heap cap 4 pop returns 40");
check(heapLen(h5), 0, "heap cap 4 is empty after five pops");

// ---------------------------------------------------------------------------------------
// Documented traps
// ---------------------------------------------------------------------------------------

// A constructor capacity of zero or less traps.
expectTrap(() => heapNew(0), "heap-new(0) traps");
expectTrap(() => heapNew(-1), "heap-new(-1) traps");
expectTrap(() => heapNew(-100), "heap-new(-100) traps");

// heap-peek and heap-pop trap on a fresh empty heap.
expectTrap(() => heapPeek(heapNew(2)), "heap-peek on a fresh empty heap traps");
expectTrap(() => heapPop(heapNew(2)), "heap-pop on a fresh empty heap traps");

// heap-peek and heap-pop trap on a heap emptied by its last pop.
const t = heapNew(1);
heapPush(t, 42);
check(heapPeek(t), 42, "trap heap peek returns 42 before emptying");
check(heapPop(t), 42, "trap heap pop returns 42 before the empty trap");
check(heapLen(t), 0, "trap heap is empty after popping 42");
expectTrap(() => heapPeek(t), "heap-peek after emptying by pop traps");
expectTrap(() => heapPop(t), "heap-pop after emptying by pop traps");

// A heap that grew and then drained still traps on peek and pop while empty.
const tg = heapNew(1);
heapPush(tg, 2);
heapPush(tg, 1);
check(heapPop(tg), 1, "trap grown heap pop returns 1");
check(heapPop(tg), 2, "trap grown heap pop returns 2");
expectTrap(() => heapPeek(tg), "grown heap peek after draining traps");
expectTrap(() => heapPop(tg), "grown heap pop after draining traps");

console.log("WASM stdlib heap exec tests passed: " + assertions + " assertions");
