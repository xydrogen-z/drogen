// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/enums_demo.drg end-to-end.
//
// The script reads enums_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the tagged
// union support of issue #63: the deterministic layout of docs/ABI.md section 4.3, the
// enum-set, enum-is, and enum-payload instructions, the pure enum-size and enum-tag
// constants, and the exhaustive match that covers all three variants.
//
// One enum type is declared by the module:
//
//   shape  (enum (empty) (square i32) (rectwide i64))  tag 0, payload offset 8, size 16
//
// The same inputs and expected values appear in tests/conformance/run_enums_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behaviour for the enum layout of
// docs/ABI.md section 4.3.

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

const file = path.join(dir, "enums_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let enums;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  enums = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their Core IR names, including the hyphens.
const shapeSize = enums["shape-size"];
const emptyTag = enums["empty-tag"];
const squareTag = enums["square-tag"];
const rectwideTag = enums["rectwide-tag"];
const shapeArea = enums["shape-area"];
const shapeWeight = enums["shape-weight"];
const isSquare = enums["is-square"];
const squarePayload = enums["square-payload"];

check(typeof shapeSize, "function", "enums_demo exports shape-size");
check(typeof emptyTag, "function", "enums_demo exports empty-tag");
check(typeof squareTag, "function", "enums_demo exports square-tag");
check(typeof rectwideTag, "function", "enums_demo exports rectwide-tag");
check(typeof shapeArea, "function", "enums_demo exports shape-area");
check(typeof shapeWeight, "function", "enums_demo exports shape-weight");
check(typeof isSquare, "function", "enums_demo exports is-square");
check(typeof squarePayload, "function", "enums_demo exports square-payload");

// enum-size and enum-tag are the pure constants of docs/ABI.md section 4.3. The tag is
// the zero based index in declaration order, and the size is 16 because the widest
// payload of the enum is the eight byte i64 of rectwide.
check(shapeSize(), 16, "enum-size shape is 16");
check(emptyTag(), 0, "enum-tag shape empty is 0");
check(squareTag(), 1, "enum-tag shape square is 1");
check(rectwideTag(), 2, "enum-tag shape rectwide is 2");

// An exhaustive match reads each of the three variants, so a payload written at the wrong
// offset or a tag that did not round trip would not return these numbers.
check(shapeArea(0, 5), 0, "shape-area of empty is 0");
check(shapeArea(1, 5), 105, "shape-area of square(5) is 5 + 100");
check(shapeArea(2, 5), 1005, "shape-area of rectwide(5) is 5 + 1000");

// The same three variants through a match whose arms return instead of assigning.
check(shapeWeight(0, 5), 0, "shape-weight of empty is 0");
check(shapeWeight(1, 5), 105, "shape-weight of square(5) is 5 + 100");
check(shapeWeight(2, 5), 1005, "shape-weight of rectwide(5) is 5 + 1000");

// enum-is compares the tag at offset 0 with the discriminant of the named variant.
check(isSquare(0), 0, "is-square of empty is 0");
check(isSquare(1), 1, "is-square of square is 1");
check(isSquare(2), 0, "is-square of rectwide is 0");

// enum-payload reads the payload only after its tag agrees with the named variant.
check(squarePayload(), 42, "enum-payload of square is the stored payload 42");

// The enum size really is the deterministic layout of docs/ABI.md section 4.3: the tag
// occupies offsets 0..3 and the payload area starts at offset 8, so the bytes at offsets
// 4..7 are padding and are never part of a payload read. A payload written into the
// eight byte payload area round trips whatever value the caller supplies.
check(shapeArea(1, 1234), 1334, "a square payload round trips");
check(shapeArea(2, 1234), 2234, "a rectwide payload round trips");
check(shapeWeight(1, 0), 100, "a zero square payload round trips");

console.log("WASM enums demo exec tests passed: " + assertions + " assertions");
