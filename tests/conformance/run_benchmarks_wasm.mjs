// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly builds of examples/crc32.drg and examples/mini_vm.drg
// end-to-end.
//
// The script reads crc32.wasm and mini_vm.wasm from the directory given as process.argv[2]
// (default /tmp), instantiates them with an empty import object, lays the input data into
// linear memory through the byte writer and the poke export of each module, and asserts
// the exact results of the two benchmark programs of issue #83:
//
//   - crc32-range over the nine ASCII bytes "123456789" is the standard IEEE 802.3 test
//     vector 0xCBF43926, and an empty range of length 0 is 0x00000000;
//   - vm-run over the program for (2 + 3) * (10 - 4) is 30, and over the program for
//     (7 * 6) + 0 is 42.
//
// The same inputs and expected values appear in
// tests/conformance/run_benchmarks_c99.c, so the two backends are pinned to one behaviour.
// Every u32 result crosses the WebAssembly boundary as a signed i32, so each one is read
// back with >>> 0. The last line of stdout lists the four results in order, and the C99
// harness prints the same line, so the two backends can be diffed directly.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

let assertions = 0;
const results = [];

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

function loadModule(name) {
  const file = path.join(dir, name);
  let bytes;
  try {
    bytes = fs.readFileSync(file);
  } catch (error) {
    fail("cannot read " + file + ": " + error.message);
  }
  return WebAssembly.instantiate(bytes, {}).then(
    (result) => result.instance.exports,
    (error) => fail("cannot instantiate " + file + ": " + error.message)
  );
}

// --- crc32.drg ------------------------------------------------------------------------

const crc32 = await loadModule("crc32.wasm");

// The exports keep their Core IR names, including the hyphens.
const writeByte = crc32["write-byte"];
const crc32Step = crc32["crc32-step"];
const crc32Range = crc32["crc32-range"];

check(typeof writeByte, "function", "crc32 exports write-byte");
check(typeof crc32Step, "function", "crc32 exports crc32-step");
check(typeof crc32Range, "function", "crc32 exports crc32-range");

// Lay the standard check message into linear memory one byte at a time.
const message = "123456789";
for (let i = 0; i < message.length; i += 1) {
  writeByte(i, message.charCodeAt(i));
}

// The standard IEEE 802.3 test vector of the nine ASCII digits.
const messageCrc = crc32Range(0, message.length) >>> 0;
check(messageCrc, 3421780262, "crc32-range(\"123456789\")");
check(messageCrc, 0xCBF43926, "crc32-range(\"123456789\") as hex");
results.push(messageCrc);

// An empty range never folds a byte, so the two 0xFFFFFFFF xors cancel out.
const emptyCrc = crc32Range(0, 0) >>> 0;
check(emptyCrc, 0, "crc32-range(empty)");
results.push(emptyCrc);

// One step is pure, so it can be pinned on its own as well. Folding the first byte of the
// message, 0x31, into the initial running value 0xFFFFFFFF gives 0x7C231048.
check(crc32Step(4294967295, 49) >>> 0, 2082672712, "crc32-step(0xFFFFFFFF, 0x31)");
results.push(crc32Step(4294967295, 49) >>> 0);

// --- mini_vm.drg ----------------------------------------------------------------------

const vm = await loadModule("mini_vm.wasm");

const vmPoke = vm["vm-poke"];
const vmRun = vm["vm-run"];

check(typeof vmPoke, "function", "mini_vm exports vm-poke");
check(typeof vmRun, "function", "mini_vm exports vm-run");

// The stack of every program lives above the bytecode, at the offset the caller chooses.
const CODE_BASE = 0;
const STACK_BASE = 256;

function loadProgram(cells) {
  for (let i = 0; i < cells.length; i += 1) {
    vmPoke(CODE_BASE + i * 4, cells[i]);
  }
}

// The bytecode of (2 + 3) * (10 - 4):
//   PUSH 2, PUSH 3, ADD, PUSH 10, PUSH 4, SUB, MUL, HALT
loadProgram([1, 2, 1, 3, 2, 1, 10, 1, 4, 3, 4, 0]);
const product = vmRun(CODE_BASE, STACK_BASE);
check(product, 30, "vm-run((2 + 3) * (10 - 4))");
results.push(product);

// The bytecode of (7 * 6) + 0:
//   PUSH 7, PUSH 6, MUL, PUSH 0, ADD, HALT
loadProgram([1, 7, 1, 6, 4, 1, 0, 2, 0]);
const sum = vmRun(CODE_BASE, STACK_BASE);
check(sum, 42, "vm-run((7 * 6) + 0)");
results.push(sum);

console.log("WASM benchmark exec tests passed: " + assertions + " assertions");
console.log("results: " + results.join(" "));
