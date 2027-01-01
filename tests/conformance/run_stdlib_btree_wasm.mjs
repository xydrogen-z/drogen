// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/btree.drg end-to-end.
//
// The script reads btree.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of the
// arena-backed B-tree ordered map standard library of issue #194: btree-new, btree-len,
// btree-has, btree-get-or, btree-set, btree-min-key, and btree-max-key.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_btree_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour. The layout under test is a 2-3-4 tree with minimum degree T = 2:
//
//   tree header  [root @0, len @4]                                    8 bytes
//   node         [count @0, is-leaf @4, keys @8..19, vals @20..31,
//                 children @32..47]                                  48 bytes
//
// Three insert schedules force multi-level splits: ascending 1..50, descending 50..1, and
// fifty negative keys in a coprime stride order. Existing keys are then updated without
// changing len. On top of the shared scenarios this harness pins the documented traps
// as WebAssembly.RuntimeError: btree-min-key and btree-max-key on an empty tree.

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

const file = path.join(dir, "btree.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let btree;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  btree = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const btreeNew = btree["btree-new"];
const btreeLen = btree["btree-len"];
const btreeHas = btree["btree-has"];
const btreeGetOr = btree["btree-get-or"];
const btreeSet = btree["btree-set"];
const btreeMinKey = btree["btree-min-key"];
const btreeMaxKey = btree["btree-max-key"];

for (const [name, fn] of [
  ["btree-new", btreeNew],
  ["btree-len", btreeLen],
  ["btree-has", btreeHas],
  ["btree-get-or", btreeGetOr],
  ["btree-set", btreeSet],
  ["btree-min-key", btreeMinKey],
  ["btree-max-key", btreeMaxKey],
]) {
  check(typeof fn, "function", "stdlib/btree export " + name);
}

// ---------------------------------------------------------------------------------------
// empty tree
// ---------------------------------------------------------------------------------------

const empty = btreeNew();
check(btreeLen(empty), 0, "btree-new len is 0");
check(btreeHas(empty, 0), 0, "empty tree has 0 is false");
check(btreeHas(empty, 42), 0, "empty tree has 42 is false");
check(btreeHas(empty, -7), 0, "empty tree has -7 is false");
check(btreeGetOr(empty, 42, -99), -99, "empty tree get-or returns default");

// Empty-tree traps.
expectTrap(() => btreeMinKey(empty), "btree-min-key on empty tree traps");
expectTrap(() => btreeMaxKey(empty), "btree-max-key on empty tree traps");
check(btreeLen(empty), 0, "empty tree len survives the traps");

// ---------------------------------------------------------------------------------------
// single element
// ---------------------------------------------------------------------------------------

const one = btreeNew();
check(btreeSet(one, 42, 99), 1, "single set returns 1 on insert");
check(btreeLen(one), 1, "single set len is 1");
check(btreeHas(one, 42), 1, "single has key 42");
check(btreeHas(one, 41), 0, "single has key 41 is false");
check(btreeGetOr(one, 42, -1), 99, "single get-or returns 99");
check(btreeGetOr(one, 41, -1), -1, "single get-or miss returns -1");
check(btreeMinKey(one), 42, "single min-key is 42");
check(btreeMaxKey(one), 42, "single max-key is 42");
check(btreeSet(one, 42, 7), 0, "single update returns 0");
check(btreeLen(one), 1, "single update keeps len at 1");
check(btreeGetOr(one, 42, -1), 7, "single update stores the new value");

// ---------------------------------------------------------------------------------------
// ascending inserts 1..50
// ---------------------------------------------------------------------------------------

const asc = btreeNew();
for (let k = 1; k <= 50; k += 1) {
  check(btreeSet(asc, k, k * 10 + 1), 1, "ascending set " + String(k));
  check(btreeLen(asc), k, "ascending len after " + String(k));
}
check(btreeMinKey(asc), 1, "ascending min-key is 1");
check(btreeMaxKey(asc), 50, "ascending max-key is 50");
for (let k = 1; k <= 50; k += 1) {
  check(btreeHas(asc, k), 1, "ascending has " + String(k));
  check(btreeGetOr(asc, k, -1), k * 10 + 1, "ascending get-or " + String(k));
}
check(btreeHas(asc, 0), 0, "ascending has 0 is false");
check(btreeHas(asc, 51), 0, "ascending has 51 is false");
check(btreeGetOr(asc, 51, -5), -5, "ascending get-or 51 returns default");
check(btreeGetOr(asc, -3, -5), -5, "ascending get-or -3 returns default");

// Updates on the ascending tree do not change len or bounds.
for (const k of [1, 10, 25, 49, 50]) {
  check(btreeSet(asc, k, -k), 0, "ascending update " + String(k) + " returns 0");
  check(btreeLen(asc), 50, "ascending update keeps len at 50");
  check(btreeGetOr(asc, k, 0), -k, "ascending update stores -k");
}
check(btreeMinKey(asc), 1, "ascending min-key after updates is 1");
check(btreeMaxKey(asc), 50, "ascending max-key after updates is 50");

// ---------------------------------------------------------------------------------------
// descending inserts 50..1
// ---------------------------------------------------------------------------------------

const desc = btreeNew();
for (let k = 50; k >= 1; k -= 1) {
  check(btreeSet(desc, k, k * 100 + 7), 1, "descending set " + String(k));
  check(btreeLen(desc), 51 - k, "descending len after " + String(k));
}
check(btreeMinKey(desc), 1, "descending min-key is 1");
check(btreeMaxKey(desc), 50, "descending max-key is 50");
for (let k = 1; k <= 50; k += 1) {
  check(btreeHas(desc, k), 1, "descending has " + String(k));
  check(btreeGetOr(desc, k, -1), k * 100 + 7, "descending get-or " + String(k));
}
check(btreeHas(desc, 0), 0, "descending has 0 is false");
check(btreeHas(desc, 51), 0, "descending has 51 is false");
check(btreeSet(desc, 30, 1234), 0, "descending update 30 returns 0");
check(btreeLen(desc), 50, "descending update keeps len at 50");
check(btreeGetOr(desc, 30, -1), 1234, "descending update stores 1234");

// ---------------------------------------------------------------------------------------
// mixed negative keys in a coprime stride order
// ---------------------------------------------------------------------------------------

const mixed = btreeNew();
for (let i = 0; i < 50; i += 1) {
  const k = ((i * 17) % 50) - 25;
  check(btreeSet(mixed, k, k * 3 + 5), 1, "mixed set " + String(k));
  check(btreeLen(mixed), i + 1, "mixed len after " + String(i + 1));
}
check(btreeMinKey(mixed), -25, "mixed min-key is -25");
check(btreeMaxKey(mixed), 24, "mixed max-key is 24");
for (let k = -25; k <= 24; k += 1) {
  check(btreeHas(mixed, k), 1, "mixed has " + String(k));
  check(btreeGetOr(mixed, k, -1), k * 3 + 5, "mixed get-or " + String(k));
}
check(btreeHas(mixed, -26), 0, "mixed has -26 is false");
check(btreeHas(mixed, 25), 0, "mixed has 25 is false");
check(btreeGetOr(mixed, -26, 777), 777, "mixed get-or -26 returns 777");
check(btreeGetOr(mixed, 25, 777), 777, "mixed get-or 25 returns 777");
check(btreeSet(mixed, -25, 9001), 0, "mixed update -25 returns 0");
check(btreeSet(mixed, 24, 9002), 0, "mixed update 24 returns 0");
check(btreeSet(mixed, 0, 9003), 0, "mixed update 0 returns 0");
check(btreeLen(mixed), 50, "mixed updates keep len at 50");
check(btreeGetOr(mixed, -25, -1), 9001, "mixed updated -25 is 9001");
check(btreeGetOr(mixed, 24, -1), 9002, "mixed updated 24 is 9002");
check(btreeGetOr(mixed, 0, -1), 9003, "mixed updated 0 is 9003");
check(btreeMinKey(mixed), -25, "mixed min-key after updates is -25");
check(btreeMaxKey(mixed), 24, "mixed max-key after updates is 24");

// A separate tree keeps independent state.
const other = btreeNew();
check(btreeLen(other), 0, "second tree starts empty");
check(btreeHas(other, -25), 0, "second tree does not see mixed keys");
check(btreeLen(mixed), 50, "mixed tree unaffected by second tree");

console.log("WASM stdlib btree exec tests passed: " + assertions + " assertions");
