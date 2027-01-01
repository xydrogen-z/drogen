// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/bitset.drg end-to-end.
//
// The script reads bitset.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of the
// pure arena-backed bitset standard library of issue #194: bitset-new, bitset-len,
// bitset-set, bitset-clear, bitset-toggle, bitset-get, bitset-count, and bitset-clear-all.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_bitset_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour. The layout under test is:
//
//   bitset header [nbits @0, nwords @4, data_ptr @8], then nwords i32 words
//   nwords = (nbits + 31) / 32, computed with the unsigned shift of the module
//
// Bit indices are probed on both sides of every word boundary of a 100 bit set: 0, 1, 31,
// 32, 63, 64, 95, and 99, so a wrong word index or a wrong bit mask shows up immediately.
// On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a non positive length in bitset-new, and a negative or too
// large index in bitset-set, bitset-clear, bitset-toggle, and bitset-get.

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

const file = path.join(dir, "bitset.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let bitset;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  bitset = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const bitsetNew = bitset["bitset-new"];
const bitsetLen = bitset["bitset-len"];
const bitsetSet = bitset["bitset-set"];
const bitsetClear = bitset["bitset-clear"];
const bitsetToggle = bitset["bitset-toggle"];
const bitsetGet = bitset["bitset-get"];
const bitsetCount = bitset["bitset-count"];
const bitsetClearAll = bitset["bitset-clear-all"];

for (const [name, fn] of [
  ["bitset-new", bitsetNew],
  ["bitset-len", bitsetLen],
  ["bitset-set", bitsetSet],
  ["bitset-clear", bitsetClear],
  ["bitset-toggle", bitsetToggle],
  ["bitset-get", bitsetGet],
  ["bitset-count", bitsetCount],
  ["bitset-clear-all", bitsetClearAll],
]) {
  check(typeof fn, "function", "stdlib/bitset export " + name);
}

// ---------------------------------------------------------------------------------------
// construction and length
// ---------------------------------------------------------------------------------------

// A fresh bitset reports the length it was created with and owns no set bit.
const b1 = bitsetNew(1);
check(bitsetLen(b1), 1, "bitset-new(1) len is 1");
check(bitsetCount(b1), 0, "bitset-new(1) count is 0");
check(bitsetGet(b1, 0), 0, "bitset-new(1) bit 0 is clear");

const b32 = bitsetNew(32);
check(bitsetLen(b32), 32, "bitset-new(32) len is 32");
check(bitsetCount(b32), 0, "bitset-new(32) count is 0");

const b33 = bitsetNew(33);
check(bitsetLen(b33), 33, "bitset-new(33) len is 33");
check(bitsetCount(b33), 0, "bitset-new(33) count is 0");

// 100 bits spans four words: 32 + 32 + 32 + 4.
const b100 = bitsetNew(100);
check(bitsetLen(b100), 100, "bitset-new(100) len is 100");
check(bitsetCount(b100), 0, "bitset-new(100) count is 0");
check(bitsetGet(b100, 0), 0, "bitset-new(100) bit 0 is clear");
check(bitsetGet(b100, 31), 0, "bitset-new(100) bit 31 is clear");
check(bitsetGet(b100, 32), 0, "bitset-new(100) bit 32 is clear");
check(bitsetGet(b100, 63), 0, "bitset-new(100) bit 63 is clear");
check(bitsetGet(b100, 64), 0, "bitset-new(100) bit 64 is clear");
check(bitsetGet(b100, 99), 0, "bitset-new(100) bit 99 is clear");

// ---------------------------------------------------------------------------------------
// set and get across word boundaries
// ---------------------------------------------------------------------------------------

// Every probe sits on a word boundary or at the last bit of the set, so a wrong word index
// or a wrong bit offset cannot hide.
for (const idx of [0, 1, 31, 32, 63, 64, 95, 99]) {
  bitsetSet(b100, idx);
  check(bitsetGet(b100, idx), 1, "bitset-set then get bit " + String(idx));
}

// Exactly the eight probed bits are set, and no neighbour picked one up.
check(bitsetCount(b100), 8, "bitset-count is 8 after eight sets");
for (let i = 0; i < 100; i += 1) {
  const expected = [0, 1, 31, 32, 63, 64, 95, 99].includes(i) ? 1 : 0;
  check(bitsetGet(b100, i), expected, "bitset-get bit " + String(i) + " after boundary sets");
}

// Setting the same bit twice leaves the count unchanged.
bitsetSet(b100, 64);
check(bitsetGet(b100, 64), 1, "bitset-set is idempotent on bit 64");
check(bitsetCount(b100), 8, "bitset-set twice keeps the count at 8");

// Neighbour isolation on one word: bits 32 and 34 set, bit 33 clear.
const bWords = bitsetNew(64);
bitsetSet(bWords, 32);
bitsetSet(bWords, 34);
check(bitsetGet(bWords, 32), 1, "word 1 bit 0 is set");
check(bitsetGet(bWords, 33), 0, "word 1 bit 1 stays clear");
check(bitsetGet(bWords, 34), 1, "word 1 bit 2 is set");
check(bitsetGet(bWords, 31), 0, "word 0 bit 31 stays clear");
check(bitsetCount(bWords), 2, "word 1 neighbour test count is 2");

// ---------------------------------------------------------------------------------------
// clear and toggle
// ---------------------------------------------------------------------------------------

bitsetClear(b100, 31);
check(bitsetGet(b100, 31), 0, "bitset-clear bit 31");
check(bitsetCount(b100), 7, "bitset-count is 7 after one clear");
check(bitsetGet(b100, 32), 1, "bitset-clear bit 31 leaves bit 32 set");
check(bitsetGet(b100, 0), 1, "bitset-clear bit 31 leaves bit 0 set");

// Clearing an already clear bit is a no-op.
bitsetClear(b100, 31);
check(bitsetGet(b100, 31), 0, "bitset-clear twice keeps bit 31 clear");
check(bitsetCount(b100), 7, "bitset-clear twice keeps the count at 7");

// Toggling flips the bit whichever way it currently sits.
bitsetToggle(b100, 0);
check(bitsetGet(b100, 0), 0, "bitset-toggle turns bit 0 off");
check(bitsetCount(b100), 6, "bitset-count is 6 after one toggle");
bitsetToggle(b100, 0);
check(bitsetGet(b100, 0), 1, "bitset-toggle turns bit 0 back on");
check(bitsetCount(b100), 7, "bitset-count is 7 after the second toggle");
bitsetToggle(b100, 31);
check(bitsetGet(b100, 31), 1, "bitset-toggle turns the cleared bit 31 on");
check(bitsetCount(b100), 8, "bitset-count is 8 after toggling bit 31");
bitsetToggle(b100, 99);
check(bitsetGet(b100, 99), 0, "bitset-toggle turns the last bit 99 off");
check(bitsetGet(b100, 95), 1, "bitset-toggle bit 99 leaves bit 95 set");
check(bitsetCount(b100), 7, "bitset-count is 7 after toggling bit 99");

// ---------------------------------------------------------------------------------------
// clear-all
// ---------------------------------------------------------------------------------------

bitsetClearAll(b100);
check(bitsetCount(b100), 0, "bitset-clear-all leaves no set bit");
check(bitsetLen(b100), 100, "bitset-clear-all keeps the length at 100");
for (const idx of [0, 1, 31, 32, 63, 64, 95, 99]) {
  check(bitsetGet(b100, idx), 0, "bitset-clear-all clears bit " + String(idx));
}

// A cleared bitset is fully usable again.
bitsetSet(b100, 99);
check(bitsetGet(b100, 99), 1, "bitset-set after clear-all sets bit 99");
check(bitsetCount(b100), 1, "bitset-count is 1 after one set on a cleared bitset");
bitsetClearAll(b100);
check(bitsetCount(b100), 0, "bitset-clear-all empties the reused bitset");

// clear-all on a set with a single word and on a set whose last word holds one bit.
const bOne = bitsetNew(1);
bitsetSet(bOne, 0);
check(bitsetCount(bOne), 1, "cap 1 bitset count is 1");
bitsetClearAll(bOne);
check(bitsetCount(bOne), 0, "cap 1 bitset is empty after clear-all");
check(bitsetGet(bOne, 0), 0, "cap 1 bitset bit 0 is clear after clear-all");

// A 33 bit set spans two words, and the last word carries exactly one live bit.
check(bitsetLen(b33), 33, "bitset-new(33) length is unchanged");
bitsetSet(b33, 32);
check(bitsetGet(b33, 32), 1, "bit 32 of a 33 bit set is set");
check(bitsetGet(b33, 31), 0, "bit 31 of a 33 bit set stays clear");
check(bitsetCount(b33), 1, "33 bit set count is 1");
bitsetSet(b33, 0);
check(bitsetCount(b33), 2, "33 bit set count is 2 across both words");
bitsetClearAll(b33);
check(bitsetCount(b33), 0, "33 bit set is empty after clear-all");

// A 32 bit set is exactly one word: the top bit 31 is the last live bit.
bitsetSet(b32, 31);
check(bitsetGet(b32, 31), 1, "bit 31 of a 32 bit set is set");
check(bitsetCount(b32), 1, "32 bit set count is 1");
bitsetSet(b32, 0);
check(bitsetCount(b32), 2, "32 bit set count is 2");
check(bitsetGet(b32, 0), 1, "bit 0 of a 32 bit set is set");
bitsetClear(b32, 31);
check(bitsetCount(b32), 1, "32 bit set count is 1 after clearing bit 31");
check(bitsetGet(b32, 31), 0, "bit 31 of a 32 bit set is clear again");

// ---------------------------------------------------------------------------------------
// documented traps
// ---------------------------------------------------------------------------------------

// A length of zero or less traps.
expectTrap(() => bitsetNew(0), "bitset-new(0) traps");
expectTrap(() => bitsetNew(-1), "bitset-new(-1) traps");
expectTrap(() => bitsetNew(-1000), "bitset-new(-1000) traps");

// Every indexed accessor traps on a negative index and on idx = nbits.
const bz = bitsetNew(4);
bitsetSet(bz, 3);
check(bitsetGet(bz, 3), 1, "trap probe bitset has bit 3 set");
expectTrap(() => bitsetGet(bz, -1), "bitset-get(-1) traps");
expectTrap(() => bitsetGet(bz, 4), "bitset-get(nbits) traps");
expectTrap(() => bitsetSet(bz, -1), "bitset-set(-1) traps");
expectTrap(() => bitsetSet(bz, 4), "bitset-set(nbits) traps");
expectTrap(() => bitsetClear(bz, -1), "bitset-clear(-1) traps");
expectTrap(() => bitsetClear(bz, 4), "bitset-clear(nbits) traps");
expectTrap(() => bitsetToggle(bz, -1), "bitset-toggle(-1) traps");
expectTrap(() => bitsetToggle(bz, 4), "bitset-toggle(nbits) traps");

// The last valid index still works, and the trap on the next one leaves the set intact.
check(bitsetGet(bz, 3), 1, "bit 3 survives the failed calls around it");
check(bitsetCount(bz), 1, "the failed calls did not change the count");
expectTrap(() => bitsetGet(b100, 100), "bitset-get(nbits) traps on the 100 bit set");
expectTrap(() => bitsetSet(b100, 100), "bitset-set(nbits) traps on the 100 bit set");
expectTrap(() => bitsetClear(b100, 100), "bitset-clear(nbits) traps on the 100 bit set");
expectTrap(() => bitsetToggle(b100, 100), "bitset-toggle(nbits) traps on the 100 bit set");

console.log("WASM stdlib bitset exec tests passed: " + assertions + " assertions");
