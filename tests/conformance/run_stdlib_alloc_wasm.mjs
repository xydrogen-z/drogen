// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/alloc.drg end-to-end.
//
// The script reads alloc.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises the allocator interface of
// issue #171, stage 1: the four entry points alloc, realloc, free, and alloc-usable, and
// the constructors arena-allocator, pool-new, slab-new, and general-new.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_alloc_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour. The regions the traces run over start at fixed eight byte aligned offsets well
// above the bump arena the constructors take their sixteen byte descriptors from:
//
//   pool      base 8192,   block size 24, capacity 8,  stride 24, payload at block + 8
//   slab      base 12288,  size 4096, classes 16..2048,  eight objects a slab
//   general   base 24576,  size 16384, nine bins, sixteen byte guards at both ends
//
// On top of the shared scenarios this harness pins the documented traps as
// WebAssembly.RuntimeError: a pool exhausted by one allocation too many, a slab request
// past its region, an alignment that is not a power of two, a double free, a free of an
// address that is not a block of the allocator, an unknown strategy tag, and a free of a
// block of the bump arena.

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

function checkTrue(value, label) {
  assertions += 1;
  if (!value) {
    fail(label + ": expected a true value");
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

const file = path.join(dir, "alloc.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let mod;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  mod = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const alloc = mod["alloc"];
const realloc = mod["realloc"];
const free = mod["free"];
const allocUsable = mod["alloc-usable"];
const arenaAllocator = mod["arena-allocator"];
const poolNew = mod["pool-new"];
const slabNew = mod["slab-new"];
const generalNew = mod["general-new"];

for (const [name, fn] of [["alloc", alloc], ["realloc", realloc], ["free", free],
                          ["alloc-usable", allocUsable], ["arena-allocator", arenaAllocator],
                          ["pool-new", poolNew], ["slab-new", slabNew],
                          ["general-new", generalNew]]) {
  checkTrue(typeof fn === "function", "the module exports " + name);
}

const P = 8192;
const S = 12288;
const G = 24576;

// ---------------------------------------------------------------------------------------
// Pool: a fixed size pool hands out block 0 first and reuses the most recently freed block
// ---------------------------------------------------------------------------------------

const pool = poolNew(P, 24, 8);
checkTrue(pool !== 0, "pool-new returns a descriptor");
check(alloc(pool, 24, 8), P + 40, "the first pool payload is block 0 at base + 32 + 8");
check(alloc(pool, 24, 8), P + 64, "the second pool payload is block 1, one stride later");
check(allocUsable(pool, P + 40), 16, "a pool block owns stride - 8 usable bytes");
check(realloc(pool, P + 40, 8, 8), P + 40, "pool realloc keeps the block in place");
free(pool, P + 64);
check(alloc(pool, 24, 8), P + 64, "a freed pool block is handed out again first");
free(pool, P + 40);
free(pool, P + 64);
check(alloc(pool, 24, 8), P + 64, "the pool freelist is last in first out");
free(pool, 0);
checkTrue(true, "free of the null sentinel is a no-op");

// The pool has 8 blocks and one is live, so seven more fit and the next one traps.
for (let i = 0; i < 7; i += 1) {
  checkTrue(alloc(pool, 24, 8) !== 0, "pool block " + i + " of the refill is nonzero");
}
expectTrap(() => alloc(pool, 24, 8), "a pool exhausted by one allocation too many traps");
// Release the block handed out at P + 64 so a later case can allocate a block to double free.
free(pool, P + 64);

// ---------------------------------------------------------------------------------------
// Slab: classes 16..2048, eight objects a slab, LIFO per class
// ---------------------------------------------------------------------------------------

const slab = slabNew(S, 4096);
const sa = alloc(slab, 12, 8);
check(sa, S + 136, "the first slab object is the first payload of the first slab");
const sb = alloc(slab, 12, 8);
check(sb, S + 168, "the second slab object is one class size later");
check(allocUsable(slab, sa), 24, "a class 1 object owns 32 - 8 usable bytes");
free(slab, sa);
check(alloc(slab, 12, 8), sa, "a freed slab object of the same class is reused first");
const sd = alloc(slab, 100, 8);
check(sd, S + 424, "a request of a new class carves the next slab after the first");
check(allocUsable(slab, sd), 120, "a class 3 object owns 128 - 8 usable bytes");
const moved = realloc(slab, sd, 12, 8);
check(moved, S + 200, "a slab realloc into a new class returns the next class 1 object");
check(allocUsable(slab, moved), 24, "a class 1 object owns 32 - 8 usable bytes after the move");
check(alloc(slab, 12, 8), S + 232, "the class freelist continues with the next free object");
free(slab, moved);
free(slab, sb);
expectTrap(() => alloc(slab, 4096, 8), "a slab request past the 2048 byte ceiling traps");
expectTrap(() => alloc(slab, 2040, 8), "a slab request past the class table traps");
free(slab, 0);
checkTrue(true, "free of the null sentinel on a slab is a no-op");

// ---------------------------------------------------------------------------------------
// General purpose: boundary tags, coalescing, and reuse of one block
// ---------------------------------------------------------------------------------------

const general = generalNew(G, 16384);
const g0 = alloc(general, 32, 8);
check(g0, G + 88, "the first general purpose payload is the block after the first guard");
check(allocUsable(general, g0), 36, "a general block of 48 bytes owns 48 - 12 usable bytes");
free(general, g0);
check(alloc(general, 32, 8), g0, "the freed general block is reused for the same request");
const g2 = alloc(general, 64, 8);
check(g2, G + 136, "the next general block follows the first one");
check(allocUsable(general, g2), 68, "a general block of 80 bytes owns 68 usable bytes");
const g3 = alloc(general, 200, 8);
check(allocUsable(general, g3), 204, "a general block of 216 bytes owns 204 usable bytes");
check(realloc(general, g3, 64, 8), g3, "a general realloc that shrinks keeps the block");
checkTrue(allocUsable(general, g3) >= 64, "the shrunk block still owns the requested bytes");
free(general, g0);
free(general, g2);
free(general, g3);
check(alloc(general, 1000, 8), g0, "eager coalescing returns the whole region to one block");
free(general, 0);
checkTrue(true, "free of the null sentinel on a general allocator is a no-op");

// ---------------------------------------------------------------------------------------
// Traps: alignment, double free, invalid free, and the strategy tag
// ---------------------------------------------------------------------------------------

expectTrap(() => alloc(pool, 8, 3), "an alignment of 3 traps");
expectTrap(() => alloc(pool, 8, 16), "an alignment of 16 traps");
expectTrap(() => alloc(slab, 8, 5), "an alignment of 5 on a slab traps");

const doomed = alloc(pool, 24, 8);
free(pool, doomed);
expectTrap(() => free(pool, doomed), "a double free traps");
expectTrap(() => free(pool, 1), "a free of an address outside every region traps");
expectTrap(() => free(slab, doomed), "a pool block freed through a slab descriptor traps");
expectTrap(() => free(general, 1234560), "a free of an address outside linear memory traps");

// The arena constructor stamps the bump arena strategy onto a descriptor that already
// carries a valid region, so a scratch pool descriptor is the carrier of the check. A
// block of the bump arena is not a block of the pool, and the bump arena releases only
// whole suffixes, so its strategy reports the arena cannot free condition.
const scratch = poolNew(45056, 16, 2);
const arena = arenaAllocator(scratch);
const arenaBlock = alloc(arena, 16, 8);
checkTrue(arenaBlock !== 0, "the arena strategy allocates from the bump arena");
expectTrap(() => free(arena, arenaBlock), "a free of a bump arena block traps");
expectTrap(() => alloc(70000, 8, 8), "a descriptor outside linear memory traps");

// The unknown strategy trap, a strategy tag outside 0..3, is pinned in the C99 harness,
// which can write the four words of a descriptor directly.

console.log("WASM stdlib alloc exec tests passed: " + assertions + " assertions");
