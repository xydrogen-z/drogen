// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/collections.drg end-to-end.
//
// The script reads collections.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with an empty import object, and exercises every exported helper
// of the pure arena-backed collections standard library of issue #92: vec, ring-buffer,
// and hash-map.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_collections_c99.c, so the Wasm and C99 backends are pinned
// to one behaviour for the three structures:
//
//   vec         header [len @0, cap @4, data_ptr @8], growth doubles capacity in the arena
//   ring-buffer header [head @0, tail @4, len @8, cap @12, data_ptr @16], wraparound indices
//   hash-map    header [len @0, cap @4, states @8, keys @12, vals @16], states 0/1/2
//
// On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a non positive constructor capacity, an out of bounds vec-get
// or vec-set on idx = -1 and idx = len, an empty vec-pop, and an empty ring-pop or
// ring-peek. It also pins vec growth past the initial capacity, ring wraparound across a
// full lap of the buffer, collision chains of keys that share a bucket modulo cap,
// tombstone delete plus re-insert plus lookup of a key behind a tombstone, and the full
// table policy of map-set.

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

const file = path.join(dir, "collections.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let collections;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  collections = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const vecNew = collections["vec-new"];
const vecLen = collections["vec-len"];
const vecCap = collections["vec-cap"];
const vecGet = collections["vec-get"];
const vecSet = collections["vec-set"];
const vecPush = collections["vec-push"];
const vecPop = collections["vec-pop"];
const ringNew = collections["ring-new"];
const ringLen = collections["ring-len"];
const ringCap = collections["ring-cap"];
const ringPush = collections["ring-push"];
const ringPop = collections["ring-pop"];
const ringPeek = collections["ring-peek"];
const mapHash = collections["map-hash"];
const mapNew = collections["map-new"];
const mapLen = collections["map-len"];
const mapCap = collections["map-cap"];
const mapSet = collections["map-set"];
const mapHas = collections["map-has"];
const mapGetOr = collections["map-get-or"];
const mapDelete = collections["map-delete"];

for (const [name, fn] of [
  ["vec-new", vecNew],
  ["vec-len", vecLen],
  ["vec-cap", vecCap],
  ["vec-get", vecGet],
  ["vec-set", vecSet],
  ["vec-push", vecPush],
  ["vec-pop", vecPop],
  ["ring-new", ringNew],
  ["ring-len", ringLen],
  ["ring-cap", ringCap],
  ["ring-push", ringPush],
  ["ring-pop", ringPop],
  ["ring-peek", ringPeek],
  ["map-hash", mapHash],
  ["map-new", mapNew],
  ["map-len", mapLen],
  ["map-cap", mapCap],
  ["map-set", mapSet],
  ["map-has", mapHas],
  ["map-get-or", mapGetOr],
  ["map-delete", mapDelete],
]) {
  check(typeof fn, "function", "stdlib/collections export " + name);
}

// ---------------------------------------------------------------------------------------
// vec
// ---------------------------------------------------------------------------------------

// A fresh vector owns no elements and reports the capacity it was created with.
const v4 = vecNew(4);
check(vecLen(v4), 0, "vec-new(4) len is 0");
check(vecCap(v4), 4, "vec-new(4) cap is 4");
const v1 = vecNew(1);
check(vecLen(v1), 0, "vec-new(1) len is 0");
check(vecCap(v1), 1, "vec-new(1) cap is 1");
const v3 = vecNew(3);
check(vecLen(v3), 0, "vec-new(3) len is 0");
check(vecCap(v3), 3, "vec-new(3) cap is 3");

// Grow past the initial capacity of one: every push past a full buffer doubles cap, and
// the copy into the fresh arena buffer preserves every earlier element.
vecPush(v1, 10);
check(vecLen(v1), 1, "vec-push 10 into cap 1: len is 1");
check(vecCap(v1), 1, "vec-push 10 into cap 1: cap stays 1");
vecPush(v1, 20);
check(vecLen(v1), 2, "vec-push 20 into cap 1: len is 2");
check(vecCap(v1), 2, "vec-push 20 into cap 1: cap doubles to 2");
vecPush(v1, 30);
check(vecLen(v1), 3, "vec-push 30 into cap 2: len is 3");
check(vecCap(v1), 4, "vec-push 30 into cap 2: cap doubles to 4");
vecPush(v1, 40);
check(vecLen(v1), 4, "vec-push 40 into cap 4: len is 4");
check(vecCap(v1), 4, "vec-push 40 into cap 4: cap stays 4");
vecPush(v1, 50);
check(vecLen(v1), 5, "vec-push 50 into cap 4: len is 5");
check(vecCap(v1), 8, "vec-push 50 into cap 4: cap doubles to 8");
check(vecGet(v1, 0), 10, "vec-get after growth keeps element 0");
check(vecGet(v1, 1), 20, "vec-get after growth keeps element 1");
check(vecGet(v1, 2), 30, "vec-get after growth keeps element 2");
check(vecGet(v1, 3), 40, "vec-get after growth keeps element 3");
check(vecGet(v1, 4), 50, "vec-get reads the element appended by the growing push");

// vec-set updates one slot in place without changing len or the neighbouring slots.
vecSet(v1, 2, 99);
check(vecGet(v1, 2), 99, "vec-set writes slot 2");
check(vecGet(v1, 0), 10, "vec-set leaves slot 0 alone");
check(vecGet(v1, 4), 50, "vec-set leaves slot 4 alone");
check(vecLen(v1), 5, "vec-set does not change len");

// vec-pop removes from the back and returns the removed value; popping every element
// empties the vector, and a later push reuses slot 0.
check(vecPop(v1), 50, "vec-pop returns the last element");
check(vecLen(v1), 4, "vec-pop decrements len");
check(vecPop(v1), 40, "vec-pop returns the next element");
check(vecPop(v1), 99, "vec-pop returns the updated element");
check(vecPop(v1), 20, "vec-pop returns element 1");
check(vecPop(v1), 10, "vec-pop returns element 0");
check(vecLen(v1), 0, "vec-pop empties the vector");
vecPush(v1, 77);
check(vecLen(v1), 1, "vec-push after empty len is 1");
check(vecGet(v1, 0), 77, "vec-push after empty writes slot 0");
check(vecPop(v1), 77, "vec-pop after re-push returns 77");
check(vecLen(v1), 0, "vec-pop after re-push empties the vector again");

// Pushing a run of ten values into a cap 1 vector grows through 2, 4, 8, and 16 and
// preserves every element across all four reallocations.
const run = vecNew(1);
for (let i = 1; i <= 10; i += 1) {
  vecPush(run, i * 3);
}
check(vecLen(run), 10, "vec run of 10 pushes: len is 10");
check(vecCap(run), 16, "vec run of 10 pushes: cap is 16");
for (let i = 0; i < 10; i += 1) {
  check(vecGet(run, i), (i + 1) * 3, "vec run element " + String(i) + " survives growth");
}
check(vecPop(run), 30, "vec run pop returns 30");
check(vecLen(run), 9, "vec run pop len is 9");
vecPush(run, 99);
check(vecLen(run), 10, "vec run re-push len is 10");
check(vecCap(run), 16, "vec run re-push cap stays 16");
check(vecGet(run, 9), 99, "vec run re-push overwrites slot 9");

// A vector created with cap 4 accepts four elements without growing and grows on the
// fifth push.
const v5 = vecNew(4);
for (let i = 0; i < 4; i += 1) {
  vecPush(v5, 100 + i);
}
check(vecCap(v5), 4, "vec cap 4 stays 4 after four pushes");
vecPush(v5, 104);
check(vecCap(v5), 8, "vec cap 4 doubles to 8 on the fifth push");
check(vecLen(v5), 5, "vec cap 4 len is 5 after the fifth push");
check(vecGet(v5, 0), 100, "vec cap 4 keeps element 0 across growth");
check(vecGet(v5, 4), 104, "vec cap 4 reads the fifth element");
vecSet(v5, 4, 555);
check(vecGet(v5, 4), 555, "vec cap 4 set on the last slot");

// ---------------------------------------------------------------------------------------
// ring-buffer
// ---------------------------------------------------------------------------------------

const r4 = ringNew(4);
check(ringLen(r4), 0, "ring-new(4) len is 0");
check(ringCap(r4), 4, "ring-new(4) cap is 4");
const r1 = ringNew(1);
check(ringLen(r1), 0, "ring-new(1) len is 0");
check(ringCap(r1), 1, "ring-new(1) cap is 1");

// FIFO order: the oldest element is peeked and popped first.
check(ringPush(r4, 10), 1, "ring-push 10 succeeds");
check(ringLen(r4), 1, "ring len is 1");
check(ringPeek(r4), 10, "ring-peek returns 10");
check(ringPush(r4, 20), 1, "ring-push 20 succeeds");
check(ringLen(r4), 2, "ring len is 2");
check(ringPush(r4, 30), 1, "ring-push 30 succeeds");
check(ringLen(r4), 3, "ring len is 3");
check(ringPeek(r4), 10, "ring-peek still returns the oldest element 10");
check(ringPop(r4), 10, "ring-pop returns 10");
check(ringLen(r4), 2, "ring len is 2 after one pop");
check(ringPeek(r4), 20, "ring-peek returns 20 after one pop");
check(ringPop(r4), 20, "ring-pop returns 20");
check(ringPeek(r4), 30, "ring-peek returns 30 after two pops");
check(ringPop(r4), 30, "ring-pop returns 30");
check(ringLen(r4), 0, "ring is empty after three pops");

// Full policy: ring-push returns 0 when the buffer is full and leaves the buffer intact.
const r3 = ringNew(3);
check(ringPush(r3, 1), 1, "ring-push 1 into cap 3");
check(ringPush(r3, 2), 1, "ring-push 2 into cap 3");
check(ringPush(r3, 3), 1, "ring-push 3 into cap 3");
check(ringPush(r3, 4), 0, "ring-push 4 into full cap 3 returns 0");
check(ringLen(r3), 3, "ring len stays 3 when full");
check(ringPeek(r3), 1, "ring-peek on a full buffer keeps the oldest element");
check(ringPop(r3), 1, "ring-pop 1 from full buffer");
check(ringPush(r3, 4), 1, "ring-push 4 succeeds after a pop frees a slot");
check(ringLen(r3), 3, "ring len is 3 after pop then push");
check(ringPop(r3), 2, "ring-pop 2");
check(ringPop(r3), 3, "ring-pop 3");
check(ringPop(r3), 4, "ring-pop 4");
check(ringLen(r3), 0, "ring cap 3 is empty again");

// Wraparound: after two pops head is 2 and after two pushes tail laps back to 1, so the
// live elements 3, 4, and 5 sit across the end of the buffer.
check(ringPush(r4, 1), 1, "ring wrap push 1");
check(ringPush(r4, 2), 1, "ring wrap push 2");
check(ringPush(r4, 3), 1, "ring wrap push 3");
check(ringPop(r4), 1, "ring wrap pop 1");
check(ringPop(r4), 2, "ring wrap pop 2");
check(ringPush(r4, 4), 1, "ring wrap push 4");
check(ringPush(r4, 5), 1, "ring wrap push 5");
check(ringLen(r4), 3, "ring wrap len is 3");
check(ringPeek(r4), 3, "ring wrap peek returns 3");
check(ringPop(r4), 3, "ring wrap pop returns 3");
check(ringPop(r4), 4, "ring wrap pop returns 4");
check(ringPop(r4), 5, "ring wrap pop returns 5");
check(ringLen(r4), 0, "ring wrap is empty");
check(ringPush(r4, 6), 1, "ring post-wrap push 6");
check(ringPush(r4, 7), 1, "ring post-wrap push 7");
check(ringPush(r4, 8), 1, "ring post-wrap push 8");
check(ringPush(r4, 9), 1, "ring post-wrap push 9");
check(ringLen(r4), 4, "ring post-wrap len is 4");
check(ringPop(r4), 6, "ring post-wrap pop 6");
check(ringPop(r4), 7, "ring post-wrap pop 7");
check(ringPop(r4), 8, "ring post-wrap pop 8");
check(ringPop(r4), 9, "ring post-wrap pop 9");
check(ringLen(r4), 0, "ring post-wrap is empty");

// Capacity one: every push and pop wraps at index 1.
check(ringPush(r1, 7), 1, "ring cap 1 push 7");
check(ringPush(r1, 8), 0, "ring cap 1 push 8 is rejected when full");
check(ringLen(r1), 1, "ring cap 1 len is 1");
check(ringPeek(r1), 7, "ring cap 1 peek returns 7");
check(ringPop(r1), 7, "ring cap 1 pop returns 7");
check(ringLen(r1), 0, "ring cap 1 is empty");
check(ringPush(r1, 8), 1, "ring cap 1 push 8 after pop");
check(ringPeek(r1), 8, "ring cap 1 peek returns 8");
check(ringPop(r1), 8, "ring cap 1 pop returns 8");

// ---------------------------------------------------------------------------------------
// map-hash
// ---------------------------------------------------------------------------------------

// The pinned 32 bit FNV-1a plus avalanche values: identical in the C99 harness.
check(mapHash(0), 1234692987, "map-hash(0)");
check(mapHash(1), 1647799542, "map-hash(1)");
check(mapHash(-1), 650290018, "map-hash(-1)");
check(mapHash(2), 1550700578, "map-hash(2)");
check(mapHash(42), 1693960512, "map-hash(42)");
check(mapHash(123456), 254541150, "map-hash(123456)");
check(mapHash(2147483647), 1242204975, "map-hash(INT32_MAX)");
check(mapHash(-2147483648), 143881274, "map-hash(INT32_MIN)");

// ---------------------------------------------------------------------------------------
// hash-map
// ---------------------------------------------------------------------------------------

const m1 = mapNew(8);
check(mapLen(m1), 0, "map-new(8) len is 0");
check(mapCap(m1), 8, "map-new(8) cap is 8");
check(mapHas(m1, 5), 0, "map-has on a fresh table is false");
check(mapGetOr(m1, 5, 777), 777, "map-get-or on a fresh table returns the default");
check(mapDelete(m1, 5), 0, "map-delete on a fresh table is false");

// Insert, lookup, and update.
check(mapSet(m1, 1, 100), 1, "map-set(1, 100) returns 1");
check(mapSet(m1, 2, 200), 1, "map-set(2, 200) returns 1");
check(mapSet(m1, 3, 300), 1, "map-set(3, 300) returns 1");
check(mapLen(m1), 3, "map len is 3 after three inserts");
check(mapHas(m1, 1), 1, "map-has(1) is true");
check(mapGetOr(m1, 1, -1), 100, "map-get-or(1) returns 100");
check(mapGetOr(m1, 3, -1), 300, "map-get-or(3) returns 300");
check(mapGetOr(m1, 4, -1), -1, "map-get-or(4) returns the default");
check(mapSet(m1, 2, 222), 1, "map-set updates an existing key");
check(mapLen(m1), 3, "map-set update does not change len");
check(mapGetOr(m1, 2, -1), 222, "map-get-or returns the updated value");
check(mapHas(m1, 2), 1, "map-has is still true after update");

// Delete writes a tombstone, decrements len, and a second delete reports the key is gone.
check(mapDelete(m1, 2), 1, "map-delete(2) returns true");
check(mapLen(m1), 2, "map-delete decrements len");
check(mapHas(m1, 2), 0, "map-has is false after delete");
check(mapGetOr(m1, 2, -1), -1, "map-get-or returns the default after delete");
check(mapDelete(m1, 2), 0, "map-delete of a deleted key returns false");
check(mapLen(m1), 2, "map-delete of a missing key does not change len");
check(mapSet(m1, 2, 999), 1, "map-set reinserts a deleted key");
check(mapLen(m1), 3, "map len is 3 after reinsert");
check(mapGetOr(m1, 2, -1), 999, "map-get-or returns the reinserted value");
check(mapHas(m1, 2), 1, "map-has is true after reinsert");

// Collision chain: keys 0, 9, 10, 16, 19, and 38 all hash to bucket 3 modulo 8, so they
// probe the same chain starting at slot 3.
const m2 = mapNew(8);
check(mapSet(m2, 0, 700), 1, "collision map set key 0");
check(mapSet(m2, 9, 709), 1, "collision map set key 9");
check(mapSet(m2, 10, 710), 1, "collision map set key 10");
check(mapSet(m2, 16, 716), 1, "collision map set key 16");
check(mapLen(m2), 4, "collision map len is 4");
check(mapHas(m2, 0), 1, "collision map has key 0");
check(mapHas(m2, 9), 1, "collision map has key 9");
check(mapHas(m2, 10), 1, "collision map has key 10");
check(mapHas(m2, 16), 1, "collision map has key 16");
check(mapGetOr(m2, 0, -1), 700, "collision map get key 0");
check(mapGetOr(m2, 9, -1), 709, "collision map get key 9");
check(mapGetOr(m2, 10, -1), 710, "collision map get key 10");
check(mapGetOr(m2, 16, -1), 716, "collision map get key 16");
check(mapHas(m2, 38), 0, "collision map misses key 38");
check(mapGetOr(m2, 38, -5), -5, "collision map returns the default for key 38");

// Delete the second key in the chain: keys behind the tombstone stay reachable, an update
// behind the tombstone finds the existing slot instead of duplicating the key, and a new
// colliding key reuses the tombstone.
check(mapDelete(m2, 9), 1, "collision map delete key 9");
check(mapLen(m2), 3, "collision map len is 3 after delete");
check(mapHas(m2, 9), 0, "collision map misses deleted key 9");
check(mapHas(m2, 10), 1, "collision map finds key 10 behind the tombstone");
check(mapGetOr(m2, 10, -1), 710, "collision map reads key 10 behind the tombstone");
check(mapHas(m2, 16), 1, "collision map finds key 16 behind the tombstone");
check(mapHas(m2, 0), 1, "collision map still finds key 0 before the tombstone");
check(mapSet(m2, 10, 1110), 1, "collision map updates key 10 behind the tombstone");
check(mapLen(m2), 3, "collision map update behind tombstone keeps len at 3");
check(mapGetOr(m2, 10, -1), 1110, "collision map reads the updated value behind the tombstone");
check(mapSet(m2, 38, 738), 1, "collision map inserts key 38 into the tombstone");
check(mapLen(m2), 4, "collision map len is 4 after tombstone reuse");
check(mapHas(m2, 38), 1, "collision map has key 38");
check(mapGetOr(m2, 38, -1), 738, "collision map reads key 38");
check(mapHas(m2, 16), 1, "collision map still has key 16 after tombstone reuse");
check(mapGetOr(m2, 16, -1), 716, "collision map still reads key 16 after tombstone reuse");
check(mapDelete(m2, 38), 1, "collision map deletes key 38");
check(mapSet(m2, 19, 719), 1, "collision map inserts key 19 into the second tombstone");
check(mapLen(m2), 4, "collision map len is 4 after the second reuse");
check(mapHas(m2, 0), 1, "collision map has key 0 in the reused chain");
check(mapHas(m2, 10), 1, "collision map has key 10 in the reused chain");
check(mapHas(m2, 16), 1, "collision map has key 16 in the reused chain");
check(mapHas(m2, 19), 1, "collision map has key 19 in the reused chain");
check(mapHas(m2, 9), 0, "collision map misses key 9 after the chain shifted");
check(mapHas(m2, 38), 0, "collision map misses key 38 after delete");

// Probe wraparound across the end of the table: keys -88, -79, -65, and -62 all hash to
// bucket 7 modulo 8, so the chain starts at the last slot and continues at slots 0 and 1.
const mWrap = mapNew(8);
check(mapSet(mWrap, -88, 100), 1, "wrap map set key -88");
check(mapSet(mWrap, -79, 200), 1, "wrap map set key -79");
check(mapSet(mWrap, -65, 300), 1, "wrap map set key -65");
check(mapLen(mWrap), 3, "wrap map len is 3");
check(mapHas(mWrap, -88), 1, "wrap map has key -88 at slot 7");
check(mapHas(mWrap, -79), 1, "wrap map has key -79 at slot 0");
check(mapHas(mWrap, -65), 1, "wrap map has key -65 at slot 1");
check(mapGetOr(mWrap, -88, -1), 100, "wrap map get key -88");
check(mapGetOr(mWrap, -79, -1), 200, "wrap map get key -79");
check(mapGetOr(mWrap, -65, -1), 300, "wrap map get key -65");
check(mapDelete(mWrap, -79), 1, "wrap map delete key -79 at slot 0");
check(mapHas(mWrap, -65), 1, "wrap map finds key -65 behind the wrapped tombstone");
check(mapGetOr(mWrap, -65, -1), 300, "wrap map reads key -65 behind the wrapped tombstone");
check(mapSet(mWrap, -65, 333), 1, "wrap map updates key -65 behind the tombstone");
check(mapLen(mWrap), 2, "wrap map update keeps len at 2");
check(mapGetOr(mWrap, -65, -1), 333, "wrap map reads the updated value of key -65");
check(mapSet(mWrap, -62, 400), 1, "wrap map reuses the wrapped tombstone for key -62");
check(mapLen(mWrap), 3, "wrap map len is 3 after wrapped tombstone reuse");
check(mapHas(mWrap, -62), 1, "wrap map has key -62");
check(mapGetOr(mWrap, -62, -1), 400, "wrap map reads key -62");
check(mapGetOr(mWrap, -65, -1), 333, "wrap map still reads key -65 after wrapped reuse");

// Full table and tombstone reuse: for cap 2, keys 0, 9, 13, and 19 all hash to bucket 1.
// Once both slots are occupied a colliding insert is rejected with 0, deleting one key
// opens a tombstone that the next colliding insert reuses, and the table fills again.
const mFull = mapNew(2);
check(mapSet(mFull, 0, 10), 1, "full map set key 0");
check(mapSet(mFull, 9, 20), 1, "full map set key 9");
check(mapLen(mFull), 2, "full map len is 2");
check(mapSet(mFull, 13, 30), 0, "full map rejects key 13 with no tombstone");
check(mapLen(mFull), 2, "full map len stays 2 after rejected insert");
check(mapHas(mFull, 13), 0, "full map misses key 13");
check(mapGetOr(mFull, 0, -1), 10, "full map keeps key 0 intact");
check(mapGetOr(mFull, 9, -1), 20, "full map keeps key 9 intact");
check(mapDelete(mFull, 0), 1, "full map deletes key 0");
check(mapLen(mFull), 1, "full map len is 1 after delete");
check(mapSet(mFull, 13, 30), 1, "full map reuses the tombstone for key 13");
check(mapLen(mFull), 2, "full map len is 2 after tombstone reuse");
check(mapHas(mFull, 0), 0, "full map misses deleted key 0");
check(mapHas(mFull, 9), 1, "full map has key 9");
check(mapHas(mFull, 13), 1, "full map has key 13");
check(mapGetOr(mFull, 9, -1), 20, "full map reads key 9");
check(mapGetOr(mFull, 13, -1), 30, "full map reads key 13");
check(mapSet(mFull, 19, 40), 0, "full map rejects key 19 once the tombstone is reused");
check(mapDelete(mFull, 19), 0, "full map delete of rejected key 19 is false");
check(mapDelete(mFull, 9), 1, "full map deletes key 9");
check(mapDelete(mFull, 13), 1, "full map deletes key 13");
check(mapLen(mFull), 0, "full map is empty after deleting every key");
check(mapHas(mFull, 9), 0, "full map misses key 9 after delete");
check(mapHas(mFull, 13), 0, "full map misses key 13 after delete");
check(mapGetOr(mFull, 13, -1), -1, "full map returns the default for deleted key 13");

// ---------------------------------------------------------------------------------------
// Documented traps
// ---------------------------------------------------------------------------------------

// A constructor capacity of zero or less traps.
expectTrap(() => vecNew(0), "vec-new(0) traps");
expectTrap(() => vecNew(-1), "vec-new(-1) traps");
expectTrap(() => ringNew(0), "ring-new(0) traps");
expectTrap(() => ringNew(-5), "ring-new(-5) traps");
expectTrap(() => mapNew(0), "map-new(0) traps");
expectTrap(() => mapNew(-3), "map-new(-3) traps");

// vec-get and vec-set trap on a negative index and on idx = len.
const vz = vecNew(2);
vecPush(vz, 1);
vecPush(vz, 2);
expectTrap(() => vecGet(vz, -1), "vec-get(-1) traps");
expectTrap(() => vecGet(vz, 2), "vec-get(len) traps");
expectTrap(() => vecSet(vz, -1, 5), "vec-set(-1) traps");
expectTrap(() => vecSet(vz, 2, 5), "vec-set(len) traps");

// vec-pop traps on an empty vector, including a vector emptied by pops.
expectTrap(() => vecPop(vecNew(1)), "vec-pop on a fresh empty vector traps");
const vp = vecNew(1);
vecPush(vp, 42);
check(vecPop(vp), 42, "vec-pop returns 42 before the empty trap");
expectTrap(() => vecPop(vp), "vec-pop after emptying traps");

// ring-pop and ring-peek trap on an empty ring buffer.
expectTrap(() => ringPop(ringNew(2)), "ring-pop on a fresh empty ring traps");
expectTrap(() => ringPeek(ringNew(2)), "ring-peek on a fresh empty ring traps");
const re = ringNew(2);
check(ringPush(re, 5), 1, "empty trap ring push 5");
check(ringPop(re), 5, "empty trap ring pop 5");
expectTrap(() => ringPop(re), "ring-pop after emptying traps");
expectTrap(() => ringPeek(re), "ring-peek after emptying traps");

console.log("WASM stdlib collections exec tests passed: " + assertions + " assertions");
