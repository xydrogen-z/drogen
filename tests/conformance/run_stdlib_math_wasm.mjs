// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/math.drg end-to-end.
//
// The script reads math.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and calls every exported helper on normal
// values, +0.0, -0.0, Infinity, -Infinity, and NaN. Object.is pins the sign of zero and
// the infinities, and Number.isNaN pins every NaN result. The same tuples and expected
// values appear in tests/conformance/run_stdlib_math_c99.c, so the Wasm and C99 backends
// are pinned to one IEEE-754 edge policy for stdlib/math.drg of issue #94.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

let assertions = 0;

function fail(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}

// Exact value and sign bit, the Object.is behavior without its single NaN rule.
function check(actual, expected, label) {
  assertions += 1;
  if (!Object.is(actual, expected)) {
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
  }
}

// A bool result travels as 0 or 1.
function checkBool(actual, expected, label) {
  assertions += 1;
  if (actual !== (expected ? 1 : 0)) {
    fail(label + ": expected " + (expected ? 1 : 0) + ", got " + String(actual));
  }
}

function checkNan(actual, label) {
  assertions += 1;
  if (!Number.isNaN(actual)) {
    fail(label + ": expected NaN, got " + String(actual));
  }
}

const file = path.join(dir, "math.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let math;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  math = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const f64Abs = math["f64-abs"];
const f64Neg = math["f64-neg"];
const f64Min = math["f64-min"];
const f64Max = math["f64-max"];
const f64Clamp = math["f64-clamp"];
const f64IsNan = math["f64-is-nan"];
const f64IsInf = math["f64-is-inf"];
const f64IsFinite = math["f64-is-finite"];
const f64ApproxEq = math["f64-approx-eq"];
const f32Abs = math["f32-abs"];
const f32Min = math["f32-min"];
const f32Max = math["f32-max"];
const f32IsNan = math["f32-is-nan"];

for (const [name, fn] of [
  ["f64-abs", f64Abs],
  ["f64-neg", f64Neg],
  ["f64-min", f64Min],
  ["f64-max", f64Max],
  ["f64-clamp", f64Clamp],
  ["f64-is-nan", f64IsNan],
  ["f64-is-inf", f64IsInf],
  ["f64-is-finite", f64IsFinite],
  ["f64-approx-eq", f64ApproxEq],
  ["f32-abs", f32Abs],
  ["f32-min", f32Min],
  ["f32-max", f32Max],
  ["f32-is-nan", f32IsNan],
]) {
  check(typeof fn, "function", "stdlib/math export " + name);
}

const POS_ZERO = 0.0;
const NEG_ZERO = -0.0;

// f64-abs: normal values, both zeros, both infinities, and NaN.
check(f64Abs(3.5), 3.5, "f64-abs(3.5)");
check(f64Abs(-3.5), 3.5, "f64-abs(-3.5)");
check(f64Abs(POS_ZERO), POS_ZERO, "f64-abs(+0.0) is +0.0");
check(f64Abs(NEG_ZERO), POS_ZERO, "f64-abs(-0.0) is +0.0");
check(f64Abs(Infinity), Infinity, "f64-abs(Infinity)");
check(f64Abs(-Infinity), Infinity, "f64-abs(-Infinity)");
checkNan(f64Abs(NaN), "f64-abs(NaN)");

// f64-neg: the sign bit flips, including on both zeros.
check(f64Neg(3.5), -3.5, "f64-neg(3.5)");
check(f64Neg(-3.5), 3.5, "f64-neg(-3.5)");
check(f64Neg(POS_ZERO), NEG_ZERO, "f64-neg(+0.0) is -0.0");
check(f64Neg(NEG_ZERO), POS_ZERO, "f64-neg(-0.0) is +0.0");
check(f64Neg(Infinity), -Infinity, "f64-neg(Infinity)");
check(f64Neg(-Infinity), Infinity, "f64-neg(-Infinity)");
checkNan(f64Neg(NaN), "f64-neg(NaN)");

// f64-min on normal values.
check(f64Min(2.5, -1.5), -1.5, "f64-min(2.5, -1.5)");
check(f64Min(-1.5, 2.5), -1.5, "f64-min(-1.5, 2.5)");
check(f64Min(3.0, 3.0), 3.0, "f64-min(3.0, 3.0)");
check(f64Min(-2.0, -1.0), -2.0, "f64-min(-2.0, -1.0)");
check(f64Min(1.0, 2.0), 1.0, "f64-min(1.0, 2.0)");
check(f64Min(1e308, 5.0), 5.0, "f64-min(1e308, 5.0)");

// f64-min signed zero: the negative zero wins in either argument order.
check(f64Min(POS_ZERO, NEG_ZERO), NEG_ZERO, "f64-min(+0.0, -0.0) is -0.0");
check(f64Min(NEG_ZERO, POS_ZERO), NEG_ZERO, "f64-min(-0.0, +0.0) is -0.0");
check(f64Min(NEG_ZERO, NEG_ZERO), NEG_ZERO, "f64-min(-0.0, -0.0) is -0.0");
check(f64Min(POS_ZERO, POS_ZERO), POS_ZERO, "f64-min(+0.0, +0.0) is +0.0");

// f64-min infinities and NaN propagation.
check(f64Min(-Infinity, 1.0), -Infinity, "f64-min(-Infinity, 1.0)");
check(f64Min(1.0, -Infinity), -Infinity, "f64-min(1.0, -Infinity)");
check(f64Min(Infinity, -Infinity), -Infinity, "f64-min(Infinity, -Infinity)");
check(f64Min(-Infinity, -Infinity), -Infinity, "f64-min(-Infinity, -Infinity)");
check(f64Min(Infinity, Infinity), Infinity, "f64-min(Infinity, Infinity)");
checkNan(f64Min(NaN, 1.0), "f64-min(NaN, 1.0)");
checkNan(f64Min(1.0, NaN), "f64-min(1.0, NaN)");
checkNan(f64Min(NaN, NaN), "f64-min(NaN, NaN)");
checkNan(f64Min(NaN, -Infinity), "f64-min(NaN, -Infinity)");

// f64-max on normal values.
check(f64Max(2.5, -1.5), 2.5, "f64-max(2.5, -1.5)");
check(f64Max(-1.5, 2.5), 2.5, "f64-max(-1.5, 2.5)");
check(f64Max(3.0, 3.0), 3.0, "f64-max(3.0, 3.0)");
check(f64Max(-2.0, -1.0), -1.0, "f64-max(-2.0, -1.0)");
check(f64Max(1.0, 2.0), 2.0, "f64-max(1.0, 2.0)");
check(f64Max(-1e308, -5.0), -5.0, "f64-max(-1e308, -5.0)");

// f64-max signed zero: the positive zero wins in either argument order.
check(f64Max(POS_ZERO, NEG_ZERO), POS_ZERO, "f64-max(+0.0, -0.0) is +0.0");
check(f64Max(NEG_ZERO, POS_ZERO), POS_ZERO, "f64-max(-0.0, +0.0) is +0.0");
check(f64Max(NEG_ZERO, NEG_ZERO), NEG_ZERO, "f64-max(-0.0, -0.0) is -0.0");
check(f64Max(POS_ZERO, POS_ZERO), POS_ZERO, "f64-max(+0.0, +0.0) is +0.0");

// f64-max infinities and NaN propagation.
check(f64Max(Infinity, 1.0), Infinity, "f64-max(Infinity, 1.0)");
check(f64Max(1.0, Infinity), Infinity, "f64-max(1.0, Infinity)");
check(f64Max(-Infinity, Infinity), Infinity, "f64-max(-Infinity, Infinity)");
check(f64Max(Infinity, Infinity), Infinity, "f64-max(Infinity, Infinity)");
check(f64Max(-Infinity, -Infinity), -Infinity, "f64-max(-Infinity, -Infinity)");
checkNan(f64Max(NaN, 1.0), "f64-max(NaN, 1.0)");
checkNan(f64Max(1.0, NaN), "f64-max(1.0, NaN)");
checkNan(f64Max(NaN, NaN), "f64-max(NaN, NaN)");
checkNan(f64Max(NaN, Infinity), "f64-max(NaN, Infinity)");

// f64-clamp below, inside, above, signed zero, infinities, and NaN.
check(f64Clamp(-1.5, POS_ZERO, 1.0), POS_ZERO, "f64-clamp(-1.5, 0.0, 1.0)");
check(f64Clamp(0.5, POS_ZERO, 1.0), 0.5, "f64-clamp(0.5, 0.0, 1.0)");
check(f64Clamp(1.5, POS_ZERO, 1.0), 1.0, "f64-clamp(1.5, 0.0, 1.0)");
check(f64Clamp(POS_ZERO, POS_ZERO, 1.0), POS_ZERO, "f64-clamp(+0.0, +0.0, 1.0) is +0.0");
check(f64Clamp(-1.0, NEG_ZERO, 1.0), NEG_ZERO, "f64-clamp(-1.0, -0.0, 1.0) is -0.0");
check(f64Clamp(-Infinity, -1.0, 1.0), -1.0, "f64-clamp(-Infinity, -1.0, 1.0)");
check(f64Clamp(Infinity, -1.0, 1.0), 1.0, "f64-clamp(Infinity, -1.0, 1.0)");
checkNan(f64Clamp(NaN, POS_ZERO, 1.0), "f64-clamp(NaN, 0.0, 1.0)");
checkNan(f64Clamp(0.5, NaN, 1.0), "f64-clamp(0.5, NaN, 1.0)");
checkNan(f64Clamp(0.5, POS_ZERO, NaN), "f64-clamp(0.5, 0.0, NaN)");

// f64-is-nan.
checkBool(f64IsNan(NaN), true, "f64-is-nan(NaN)");
checkBool(f64IsNan(POS_ZERO), false, "f64-is-nan(+0.0)");
checkBool(f64IsNan(NEG_ZERO), false, "f64-is-nan(-0.0)");
checkBool(f64IsNan(Infinity), false, "f64-is-nan(Infinity)");
checkBool(f64IsNan(-Infinity), false, "f64-is-nan(-Infinity)");
checkBool(f64IsNan(1.5), false, "f64-is-nan(1.5)");

// f64-is-inf.
checkBool(f64IsInf(Infinity), true, "f64-is-inf(Infinity)");
checkBool(f64IsInf(-Infinity), true, "f64-is-inf(-Infinity)");
checkBool(f64IsInf(POS_ZERO), false, "f64-is-inf(+0.0)");
checkBool(f64IsInf(NEG_ZERO), false, "f64-is-inf(-0.0)");
checkBool(f64IsInf(1.5), false, "f64-is-inf(1.5)");
checkBool(f64IsInf(NaN), false, "f64-is-inf(NaN)");

// f64-is-finite.
checkBool(f64IsFinite(1.5), true, "f64-is-finite(1.5)");
checkBool(f64IsFinite(-1.5), true, "f64-is-finite(-1.5)");
checkBool(f64IsFinite(POS_ZERO), true, "f64-is-finite(+0.0)");
checkBool(f64IsFinite(NEG_ZERO), true, "f64-is-finite(-0.0)");
checkBool(f64IsFinite(1e308), true, "f64-is-finite(1e308)");
checkBool(f64IsFinite(Infinity), false, "f64-is-finite(Infinity)");
checkBool(f64IsFinite(-Infinity), false, "f64-is-finite(-Infinity)");
checkBool(f64IsFinite(NaN), false, "f64-is-finite(NaN)");

// f64-approx-eq on normal values, zeros, infinities, NaN, and eps edges.
checkBool(f64ApproxEq(1.0, 1.0, 1e-9), true, "f64-approx-eq(1.0, 1.0, 1e-9)");
checkBool(f64ApproxEq(1.0, 1.0000000001, 1e-9), true, "f64-approx-eq(1.0, 1.0 + 1e-10, 1e-9)");
checkBool(f64ApproxEq(1.0, 1.1, 1e-9), false, "f64-approx-eq(1.0, 1.1, 1e-9)");
checkBool(f64ApproxEq(-1.0, -1.0, POS_ZERO), true, "f64-approx-eq(-1.0, -1.0, 0.0)");
checkBool(f64ApproxEq(POS_ZERO, NEG_ZERO, POS_ZERO), true, "f64-approx-eq(+0.0, -0.0, 0.0)");
checkBool(f64ApproxEq(NEG_ZERO, POS_ZERO, POS_ZERO), true, "f64-approx-eq(-0.0, +0.0, 0.0)");
checkBool(f64ApproxEq(Infinity, Infinity, 1.0), false, "f64-approx-eq(Infinity, Infinity, 1.0)");
checkBool(f64ApproxEq(Infinity, -Infinity, 1.0), false, "f64-approx-eq(Infinity, -Infinity, 1.0)");
checkBool(f64ApproxEq(NaN, NaN, 1.0), false, "f64-approx-eq(NaN, NaN, 1.0)");
checkBool(f64ApproxEq(NaN, 1.0, 100.0), false, "f64-approx-eq(NaN, 1.0, 100.0)");
checkBool(f64ApproxEq(1.0, 2.0, Infinity), true, "f64-approx-eq(1.0, 2.0, Infinity)");
checkBool(f64ApproxEq(1.0, 1.0, -1.0), false, "f64-approx-eq(1.0, 1.0, -1.0)");
checkBool(f64ApproxEq(1.0, 2.0, -Infinity), false, "f64-approx-eq(1.0, 2.0, -Infinity)");

// f32-abs: normal values, both zeros, both infinities, and NaN.
check(f32Abs(3.5), 3.5, "f32-abs(3.5)");
check(f32Abs(-3.5), 3.5, "f32-abs(-3.5)");
check(f32Abs(POS_ZERO), POS_ZERO, "f32-abs(+0.0) is +0.0");
check(f32Abs(NEG_ZERO), POS_ZERO, "f32-abs(-0.0) is +0.0");
check(f32Abs(Infinity), Infinity, "f32-abs(Infinity)");
check(f32Abs(-Infinity), Infinity, "f32-abs(-Infinity)");
checkNan(f32Abs(NaN), "f32-abs(NaN)");

// f32-min on normal values, signed zero, infinities, and NaN.
check(f32Min(2.5, -1.5), -1.5, "f32-min(2.5, -1.5)");
check(f32Min(-1.5, 2.5), -1.5, "f32-min(-1.5, 2.5)");
check(f32Min(3.0, 3.0), 3.0, "f32-min(3.0, 3.0)");
check(f32Min(POS_ZERO, NEG_ZERO), NEG_ZERO, "f32-min(+0.0, -0.0) is -0.0");
check(f32Min(NEG_ZERO, POS_ZERO), NEG_ZERO, "f32-min(-0.0, +0.0) is -0.0");
check(f32Min(NEG_ZERO, NEG_ZERO), NEG_ZERO, "f32-min(-0.0, -0.0) is -0.0");
check(f32Min(POS_ZERO, POS_ZERO), POS_ZERO, "f32-min(+0.0, +0.0) is +0.0");
check(f32Min(-Infinity, 0.5), -Infinity, "f32-min(-Infinity, 0.5)");
check(f32Min(0.5, -Infinity), -Infinity, "f32-min(0.5, -Infinity)");
check(f32Min(-Infinity, -Infinity), -Infinity, "f32-min(-Infinity, -Infinity)");
check(f32Min(Infinity, Infinity), Infinity, "f32-min(Infinity, Infinity)");
checkNan(f32Min(NaN, 1.0), "f32-min(NaN, 1.0)");
checkNan(f32Min(1.0, NaN), "f32-min(1.0, NaN)");
checkNan(f32Min(NaN, NaN), "f32-min(NaN, NaN)");

// f32-max on normal values, signed zero, infinities, and NaN.
check(f32Max(2.5, -1.5), 2.5, "f32-max(2.5, -1.5)");
check(f32Max(-1.5, 2.5), 2.5, "f32-max(-1.5, 2.5)");
check(f32Max(3.0, 3.0), 3.0, "f32-max(3.0, 3.0)");
check(f32Max(POS_ZERO, NEG_ZERO), POS_ZERO, "f32-max(+0.0, -0.0) is +0.0");
check(f32Max(NEG_ZERO, POS_ZERO), POS_ZERO, "f32-max(-0.0, +0.0) is +0.0");
check(f32Max(NEG_ZERO, NEG_ZERO), NEG_ZERO, "f32-max(-0.0, -0.0) is -0.0");
check(f32Max(POS_ZERO, POS_ZERO), POS_ZERO, "f32-max(+0.0, +0.0) is +0.0");
check(f32Max(Infinity, 0.5), Infinity, "f32-max(Infinity, 0.5)");
check(f32Max(0.5, Infinity), Infinity, "f32-max(0.5, Infinity)");
check(f32Max(-Infinity, Infinity), Infinity, "f32-max(-Infinity, Infinity)");
check(f32Max(Infinity, Infinity), Infinity, "f32-max(Infinity, Infinity)");
check(f32Max(-Infinity, -Infinity), -Infinity, "f32-max(-Infinity, -Infinity)");
checkNan(f32Max(NaN, 1.0), "f32-max(NaN, 1.0)");
checkNan(f32Max(1.0, NaN), "f32-max(1.0, NaN)");
checkNan(f32Max(NaN, NaN), "f32-max(NaN, NaN)");

// f32-is-nan.
checkBool(f32IsNan(NaN), true, "f32-is-nan(NaN)");
checkBool(f32IsNan(POS_ZERO), false, "f32-is-nan(+0.0)");
checkBool(f32IsNan(NEG_ZERO), false, "f32-is-nan(-0.0)");
checkBool(f32IsNan(Infinity), false, "f32-is-nan(Infinity)");
checkBool(f32IsNan(-Infinity), false, "f32-is-nan(-Infinity)");
checkBool(f32IsNan(1.5), false, "f32-is-nan(1.5)");

console.log("WASM stdlib math exec tests passed: " + assertions + " assertions");
