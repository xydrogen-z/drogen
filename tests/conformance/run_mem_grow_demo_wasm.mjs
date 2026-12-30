// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/mem_grow_demo.drg end-to-end.
//
// The script reads mem_grow_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the two
// dynamic linear memory primitives of issue #107: mem-pages, which lowers to memory.size,
// and mem-grow, which lowers to memory.grow.
//
// The same inputs and expected values appear in tests/conformance/run_mem_grow_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behaviour: a fresh memory is one page,
// mem-grow returns the previous page count, a growth past the sixteen page ceiling of the
// Memory section returns -1 and changes nothing, a store at an address at or past 65536
// round trips once the memory holds two pages, an allocation of 70000 bytes crosses the
// page boundary without losing the bytes an earlier allocation wrote, and an allocation
// that would need more pages than the ceiling is a deterministic trap.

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

const file = path.join(dir, "mem_grow_demo.wasm");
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

// The exports keep their Core IR names, including the hyphens.
const pageCount = mod["page-count"];
const growN = mod["grow-n"];
const writeReadFar = mod["write-read-far"];
const allocCross = mod["alloc-cross"];
const allocTooBig = mod["alloc-too-big"];

check(typeof pageCount, "function", "mem_grow_demo exports page-count");
check(typeof growN, "function", "mem_grow_demo exports grow-n");
check(typeof writeReadFar, "function", "mem_grow_demo exports write-read-far");
check(typeof allocCross, "function", "mem_grow_demo exports alloc-cross");
check(typeof allocTooBig, "function", "mem_grow_demo exports alloc-too-big");

// A fresh linear memory is exactly one 64 KiB page, which is the minimum the Memory
// section declares.
check(pageCount(), 1, "page-count() starts at one page");

// memory.grow returns the previous page count, so growing one page from one returns 1.
check(growN(1), 1, "grow-n(1) returns the previous page count");
check(pageCount(), 2, "page-count() is two pages after growing one");
// A growth of zero pages succeeds and changes nothing.
check(growN(0), 2, "grow-n(0) returns the current page count");
check(pageCount(), 2, "page-count() is unchanged by a zero growth");

// An address inside the second page is at or past 65536, which is the byte the fixed
// 64 KiB limit of issue #54 could not reach. The write round trips cleanly.
check(writeReadFar(12345), 12345, "write-read-far(12345) round trips at offset 65544");

// An allocation of 70000 bytes crosses the page boundary and leaves the eight bytes the
// previous allocation wrote at offset 8 untouched.
check(allocCross(), 333, "alloc-cross() keeps the earlier allocation across the boundary");
check(pageCount(), 2, "alloc-cross() needs no page beyond the second");

// Growing up to the sixteen page ceiling succeeds and returns the previous count.
check(growN(14), 2, "grow-n(14) returns the previous page count");
check(pageCount(), 16, "page-count() is sixteen pages at the ceiling");
// One page past the ceiling returns -1 and leaves the page count alone.
check(growN(1), -1, "grow-n(1) at the ceiling returns -1");
check(pageCount(), 16, "page-count() is unchanged by a refused growth");
check(growN(-1), -1, "grow-n(-1) returns -1");
check(pageCount(), 16, "page-count() is unchanged by a negative growth");

// An allocation that needs more pages than the ceiling is a deterministic trap.
checkTraps(() => allocTooBig(), "alloc-bytes(2000000) past the ceiling traps");
check(pageCount(), 16, "page-count() is the ceiling after the refused allocation trap");

console.log("WASM mem_grow_demo exec tests passed: " + assertions + " assertions");
