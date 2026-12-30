// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the metered WebAssembly build of examples/fuel_demo.drg end-to-end (issue #96).
//
// The build under test is the metered one:
//
//   drogen build examples/fuel_demo.drg --target wasm --max-fuel 1000 -o fuel_demo.wasm
//
// The script reads fuel_demo.wasm from the directory given as process.argv[2] (default
// /tmp) and instantiates a fresh module for every case, because the fuel global is module
// state: one call that spends the budget leaves nothing for the next one.
//
// Two halves of the metering contract are pinned here. A program that ends on its own and
// fits inside the budget returns the exact answer it returns without metering, so the
// instrumentation never changes a result. A program that does not end, and a recursion
// that runs past the budget, both trap through the WebAssembly unreachable instruction
// instead of hanging: a run of this script that never exits is itself the failure. The CI
// step that runs it is wrapped in `timeout 5`.
//
// The same inputs and expectations appear in tests/conformance/run_fuel_demo_c99.c.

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

const file = path.join(dir, "fuel_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

// A fresh instance per case: the fuel budget is module state.
async function instantiate(label) {
  try {
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return instance.exports;
  } catch (error) {
    fail("cannot instantiate " + file + " for " + label + ": " + error.message);
  }
}

const sumLoop = "sum-loop";
const sumCalls = "sum-calls";

// The finite loop and the finite recursion finish inside the budget of 1000 ticks.
for (const [label, zero, five, ten] of [[sumLoop, 0, 15, 55], [sumCalls, 0, 15, 55]]) {
  const exports = await instantiate(label);
  check(typeof exports[label], "function", "fuel_demo export " + label);
  check(exports[label](0), zero, label + "(0)");
  check(exports[label](5), five, label + "(5)");
  check(exports[label](10), ten, label + "(10)");
}

// The loop that never ends traps instead of hanging.
{
  const exports = await instantiate("spin");
  check(typeof exports.spin, "function", "fuel_demo export spin");
  let trapped = false;
  try {
    exports.spin(1);
  } catch (error) {
    trapped = error instanceof WebAssembly.RuntimeError;
  }
  check(trapped, true, "spin(1) traps with a WebAssembly RuntimeError");
}

// A recursion past the budget traps as well, so a runaway call is metered by the same
// counter the loop charges.
{
  const exports = await instantiate("deep recursion");
  let trapped = false;
  try {
    exports[sumCalls](2000);
  } catch (error) {
    trapped = error instanceof WebAssembly.RuntimeError;
  }
  check(trapped, true, "sum-calls(2000) traps with a WebAssembly RuntimeError");
}

console.log("WASM fuel metering exec tests passed: " + assertions + " assertions");
