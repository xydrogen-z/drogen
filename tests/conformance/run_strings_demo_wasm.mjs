// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/strings_demo.drg end-to-end.
//
// The script reads strings_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the view
// support of issue #67: the static data region of docs/ABI.md section 5, the str, bytes,
// and slice primitives, literal deduplication, UTF-8 multibyte bytes, arena placement
// above the static data region, and the out of bounds traps of bytes-get and slice-get.
//
// The same inputs and expected values for the valid accesses appear in
// tests/conformance/run_strings_demo_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour for the static data layout of docs/ABI.md section 5.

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

function countSequence(haystack, needle) {
  let count = 0;
  let from = 0;
  for (;;) {
    const at = haystack.indexOf(needle, from);
    if (at < 0) {
      return count;
    }
    count += 1;
    from = at + 1;
  }
}

function dataSegmentEnd(bytes) {
  let index = 8;
  function leb() {
    let result = 0;
    let shift = 0;
    let byte = 0;
    do {
      byte = bytes[index];
      index += 1;
      result |= (byte & 0x7f) << shift;
      shift += 7;
    } while ((byte & 0x80) !== 0);
    return result;
  }
  while (index < bytes.length) {
    const id = bytes[index];
    index += 1;
    const length = leb();
    const start = index;
    if (id === 11) {
      let cursor = start;
      function uleb() {
        let result = 0;
        let shift = 0;
        let byte = 0;
        do {
          byte = bytes[cursor];
          cursor += 1;
          result |= (byte & 0x7f) << shift;
          shift += 7;
        } while ((byte & 0x80) !== 0);
        return result;
      }
      const count = uleb();
      let maximum = 0;
      for (let segment = 0; segment < count; segment += 1) {
        const flags = uleb();
        if (flags !== 0) {
          fail("data segment flags must be 0 for an active segment");
        }
        if (bytes[cursor] !== 0x41) {
          fail("data segment offset must be i32.const");
        }
        cursor += 1;
        let offset = 0;
        let shift = 0;
        let byte = 0;
        do {
          byte = bytes[cursor];
          cursor += 1;
          offset |= (byte & 0x7f) << shift;
          shift += 7;
        } while ((byte & 0x80) !== 0);
        if (bytes[cursor] !== 0x0b) {
          fail("data segment offset must end with end");
        }
        cursor += 1;
        const length = uleb();
        const end = offset + length;
        if (end > maximum) {
          maximum = end;
        }
        cursor += length;
      }
      return maximum;
    }
    index = start + length;
  }
  return 0;
}

const file = path.join(dir, "strings_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

// The static data region is interned and deduplicated: the literal "repeat" appears
// exactly once in the module even though the source writes it twice.
check(countSequence(bytes, Buffer.from("repeat", "ascii")), 1,
      "the duplicated literal \"repeat\" is interned once");
// The UTF-8 escape compiles to the two byte sequence c3 a9, not four source characters.
check(countSequence(bytes, Buffer.from([0x63, 0x61, 0x66, 0xc3, 0xa9])), 1,
      "the string literal \"caf\\u{e9}\" is stored as five UTF-8 bytes");

const end = dataSegmentEnd(bytes);
check(end > 8, true, "the module carries an active static data segment at byte offset 8");

let strings;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  strings = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const hellolen = strings["hellolen"];
const utf8len = strings["utf8len"];
const duplen = strings["duplen"];
const bytelen = strings["bytelen"];
const byteat = strings["byteat"];
const slicebuild = strings["slicebuild"];
const slicesum = strings["slicesum"];
const sliceat = strings["sliceat"];
const heapsafe = strings["heapsafe"];
const heapmark = strings["heapmark"];

check(typeof hellolen, "function", "strings_demo exports hellolen");
check(typeof sliceat, "function", "strings_demo exports sliceat");

// Literal lengths.
check(hellolen(0), 5, "str-len of \"hello\" is 5");
check(utf8len(0), 5, "str-len of \"caf\\u{e9}\" is 5 UTF-8 bytes");
check(duplen(0), 12, "str-len of the twice written \"repeat\" is 12");
check(bytelen(0), 4, "bytes-len of #b[1 2 3 255] is 4");

// Byte contents, including the high byte 255.
check(byteat(0), 1, "bytes-get 0 returns 1");
check(byteat(1), 2, "bytes-get 1 returns 2");
check(byteat(2), 3, "bytes-get 2 returns 3");
check(byteat(3), 255, "bytes-get 3 returns 255");

// Slice indexing through the fat pointer descriptor built in the arena.
const slice = slicebuild(0);
check(slicesum(slice), 63, "slice-len plus the three slice elements is 63");
check(sliceat(slice, 0), 10, "slice-get 0 returns 10");
check(sliceat(slice, 1), 20, "slice-get 1 returns 20");
check(sliceat(slice, 2), 30, "slice-get 2 returns 30");

// The bump heap base sits above the static data region, so an arena allocation can never
// overwrite a string or bytes literal.
check(heapmark(0) >= end, true, "the arena heap base sits at or above the end of the data segment");
check(heapsafe(0), 8, "a static literal byte survives an arena allocation and store");

// Out of bounds indices trap before memory is touched, for negative and past the end.
expectTrap(() => byteat(4), "bytes-get(4) traps");
expectTrap(() => byteat(-1), "bytes-get(-1) traps");
expectTrap(() => sliceat(slice, 3), "slice-get(3) traps");
expectTrap(() => sliceat(slice, -1), "slice-get(-1) traps");

console.log("WASM strings demo exec tests passed: " + assertions + " assertions");
