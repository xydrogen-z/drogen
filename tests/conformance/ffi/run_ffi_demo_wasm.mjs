// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of tests/conformance/ffi/ffi_demo.drg end-to-end.
// The script reads ffi_demo.wasm from the directory given as process.argv[2] (default
// /tmp), supplies the env.drogen_c_mix host import, and asserts the same results the C99
// harness asserts, so both backends are pinned to one deterministic FFI contract.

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
    fail(label + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
  }
}

const file = path.join(dir, "ffi_demo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let module;
try {
  module = new WebAssembly.Module(bytes);
} catch (error) {
  fail("cannot validate " + file + ": " + error.message);
}

const imports = WebAssembly.Module.imports(module).map((entry) => entry.module + "." + entry.name);
check(imports.join(","), "env.drogen_c_mix", "the Import section carries exactly the used extern");
check(WebAssembly.Module.imports(module).every((entry) => entry.kind === "function"),
      true, "the extern import is a function import");

const env = {
  drogen_c_mix(a, b) {
    return Math.imul(a, 3) + b;
  },
};

let instance;
try {
  instance = new WebAssembly.Instance(module, { env });
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const mix = instance.exports.mix;
check(typeof mix, "function", "ffi_demo exports mix");

check(mix(2, 3), 9, "mix(2, 3) returns 9");
check(mix(-4, 5), -7, "mix(-4, 5) returns -7");
check(mix(10, -1), 29, "mix(10, -1) returns 29");

console.log("WASM ffi demo exec tests passed: " + assertions + " assertions");
