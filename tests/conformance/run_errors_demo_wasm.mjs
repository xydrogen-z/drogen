// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/errors_demo.drg end-to-end.
//
// The script reads errors_demo.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates it with an empty import object, and exercises the opt, res,
// and try support of issue #64: the tagged union layout of docs/ABI.md section 4.3 with
// none and some for an (opt T) value and err and ok for a (res T E) value, the four
// constructors, the exhaustive match over both types, and the explicit propagation of the
// failing variant through (try ...).
//
// Every export returns one i32, so no memory is decoded here: a score function reads a
// value through a match and reports 1000 + payload for a res err arm, 100 + payload for a
// res ok arm, -1 for an opt none arm, and the payload itself for an opt some arm.
//
// The same inputs and expected values appear in tests/conformance/run_errors_demo_c99.c,
// so the Wasm and C99 backends are pinned to one behaviour for the layout of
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

const file = path.join(dir, "errors_demo.wasm");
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
const divScore = mod["div-score"];
const divPlusOneScore = mod["div-plus-one-score"];
const divChainScore = mod["div-chain-score"];
const optScore = mod["opt-score"];
const halfOrZeroScore = mod["half-or-zero-score"];
const variantTags = mod["variant-tags"];
const variantSizes = mod["variant-sizes"];
const somePayload = mod["some-payload"];

check(typeof divScore, "function", "errors_demo exports div-score");
check(typeof divPlusOneScore, "function", "errors_demo exports div-plus-one-score");
check(typeof divChainScore, "function", "errors_demo exports div-chain-score");
check(typeof optScore, "function", "errors_demo exports opt-score");
check(typeof halfOrZeroScore, "function", "errors_demo exports half-or-zero-score");
check(typeof variantTags, "function", "errors_demo exports variant-tags");
check(typeof variantSizes, "function", "errors_demo exports variant-sizes");
check(typeof somePayload, "function", "errors_demo exports some-payload");

// The oracle: what the score functions of the demo report for one input pair.
//
// safe-div(a, b) is the error 7 when b is zero and the quotient otherwise, so div-score
// reports 1000 + 7 for a zero divisor and 100 + (a / b) for a quotient. The quotient is
// truncated toward zero, which is i32.div-s exactly like the C99 strlen of the same
// expression.
function divOracle(a, b) {
  if (b === 0) {
    return 1007;
  }
  return 100 + Math.trunc(a / b);
}

// div-plus-one adds one to a quotient and propagates the error of safe-div unchanged.
function divPlusOneOracle(a, b) {
  if (b === 0) {
    return 1007;
  }
  return 100 + (Math.trunc(a / b) + 1);
}

// div-chain divides twice, adding 100 to the second quotient and propagating the error of
// whichever division failed first.
function divChainOracle(a, b) {
  if (b === 0) {
    return 1007;
  }
  const q = Math.trunc(a / b);
  if (b === 0) {
    return 1007;
  }
  return 100 + (Math.trunc(q / b) + 100);
}

// maybe-half is some n for an even n and none for an odd one, so opt-score reports the
// argument for an even one and -1 for an odd one.
function optOracle(n) {
  if (n % 2 !== 0) {
    return -1;
  }
  return n;
}

// half-or-zero propagates none for an odd argument and reports the halved argument
// otherwise.
function halfOrZeroOracle(n) {
  if (n % 2 !== 0) {
    return -1;
  }
  return Math.trunc(n / 2);
}

// The discriminant of the opt and res variants is fixed by declaration order: none and
// err are 0, some and ok are 1.
check(variantTags(), 10, "enum-tag of none, some, err, ok packs to 2 + 8");

// The byte size: an (opt i32) is the four byte tag plus the four byte payload area, so it
// is 8 bytes, and a (res i32 i64) has an eight byte payload area at offset 8, so it is 16
// bytes. Their sum is 24.
check(variantSizes(), 24, "enum-size of (opt i32) plus (res i32 i64) is 8 + 16");

// enum-payload reads the payload of a built value through an (opt i32) type node.
check(somePayload(), 42, "enum-payload of some reads the stored payload 42");

// The res value of safe-div, read through an exhaustive match.
check(divScore(9, 3), divOracle(9, 3), "div-score of 9 / 3 is the ok arm");
check(divScore(7, 0), divOracle(7, 0), "div-score of 7 / 0 is the err arm");
check(divScore(-8, 2), divOracle(-8, 2), "div-score of -8 / 2 is the ok arm");
check(divScore(0, 5), divOracle(0, 5), "div-score of 0 / 5 is the ok arm");

// The propagated value of div-plus-one: the ok payload is the quotient plus one and the
// err payload is the error 7 that was propagated.
check(divPlusOneScore(9, 3), divPlusOneOracle(9, 3), "div-plus-one of 9 / 3 is the ok arm");
check(divPlusOneScore(7, 0), divPlusOneOracle(7, 0), "div-plus-one of 7 / 0 propagates the error");

// The twice propagated value of div-chain: the first failure returns at once and the
// second failure returns the error of the second division.
check(divChainScore(100, 10), divChainOracle(100, 10), "div-chain of 100 / 10 is the ok arm");
check(divChainScore(100, 7), divChainOracle(100, 7), "div-chain of 100 / 7 is the ok arm");
check(divChainScore(100, 0), divChainOracle(100, 0), "div-chain of 100 / 0 propagates the first error");

// The opt value of maybe-half, read through the match of opt-score.
check(optScore(4), optOracle(4), "opt-score of 4 is the some arm");
check(optScore(5), optOracle(5), "opt-score of 5 is the none arm");
check(optScore(0), optOracle(0), "opt-score of 0 is the some arm");

// The propagated opt value of half-or-zero.
check(halfOrZeroScore(8), halfOrZeroOracle(8), "half-or-zero-score of 8 is the some arm");
check(halfOrZeroScore(7), halfOrZeroOracle(7), "half-or-zero-score of 7 is the none arm");
check(halfOrZeroScore(0), halfOrZeroOracle(0), "half-or-zero-score of 0 is the some arm");

console.log("WASM errors demo exec tests passed: " + assertions + " assertions");
