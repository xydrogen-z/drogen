// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/structs_demo.drg end-to-end.
//
// The script reads structs_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the struct
// support of issue #61: the deterministic layout of docs/ABI.md section 4.1, the
// field-get and field-set instructions, and the pure struct-size constant.
//
// Two struct types are declared by the module:
//
//   point (x i32) (y i32)          offsets 0 and 4, size 8,  align 4
//   mixed (a i32) (b i64) (c i32)  offsets 0, 8, 16,   size 24, align 8
//
// mixed is the padding case: b is aligned up from offset 4 to offset 8, so bytes 4..7
// are padding, and the size 20 is rounded up to 24 by the struct alignment 8.
//
// The same inputs and expected values appear in tests/conformance/run_structs_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behaviour byte for byte. The byte probe
// pins the offset of every field: a layout that moved a field could not pass.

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

const file = path.join(dir, "structs_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let structs;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  structs = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their Core IR names, including the hyphens.
const pointRoundTrip = structs["point-round-trip"];
const pointSize = structs["point-size"];
const mixedSize = structs["mixed-size"];
const mixedFieldSum = structs["mixed-field-sum"];
const mixedBIntact = structs["mixed-b-intact"];
const mixedProbe = structs["mixed-probe"];

check(typeof pointRoundTrip, "function", "structs_demo exports point-round-trip");
check(typeof pointSize, "function", "structs_demo exports point-size");
check(typeof mixedSize, "function", "structs_demo exports mixed-size");
check(typeof mixedFieldSum, "function", "structs_demo exports mixed-field-sum");
check(typeof mixedBIntact, "function", "structs_demo exports mixed-b-intact");
check(typeof mixedProbe, "function", "structs_demo exports mixed-probe");

// struct-size is the pure byte size of docs/ABI.md section 4.1.
check(pointSize(), 8, "struct-size point is 8");
check(mixedSize(), 24, "struct-size mixed is 24, trailing padding included");

// field-set then field-get round trips both i32 fields of point.
check(pointRoundTrip(3, 4), 7, "point-round-trip(3, 4)");
check(pointRoundTrip(-100, 40), -60, "point-round-trip(-100, 40)");
check(pointRoundTrip(2147483647, 1), -2147483648, "point-round-trip(2147483647, 1)");
check(pointRoundTrip(0, 0), 0, "point-round-trip(0, 0)");

// The i64 field b is written between the two i32 fields, so a packed or overlapping
// layout would corrupt a or c.
check(mixedFieldSum(), 42, "mixed-field-sum writes a = 10 and c = 32 around b");

// b survives the two i32 writes that follow it, and its low word is the low 32 bits of
// 5000000000, which is 705032704.
check(mixedBIntact(), 705032704, "mixed-b-intact round trips the i64 field b");

// The byte probe: little-endian bytes of a = 10 at offset 0, b = 5000000000 at offset 8,
// and c = 32 at offset 16. The field bytes alone pin every offset, so no padding byte is
// asserted here.
const expectedBytes = new Map([
  [0, 10], [1, 0], [2, 0], [3, 0],
  [8, 0], [9, 242], [10, 5], [11, 42], [12, 1], [13, 0], [14, 0], [15, 0],
  [16, 32], [17, 0], [18, 0], [19, 0],
]);
for (const [offset, expected] of expectedBytes) {
  check(mixedProbe(offset), expected, "mixed byte at offset " + offset);
}

console.log("WASM structs demo exec tests passed: " + assertions + " assertions");
