// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/io_demo.drg end-to-end.
//
// The script reads io_demo.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with a host import object for the io hooks of issue #74, and
// asserts the exact output lines and the exact exit code the module produces:
//
//   env.print_str(ptr, len)  the len bytes of linear memory at ptr, then a newline
//   env.print_i64(value)     the decimal digits of the value, then a newline
//   env.print_f64(value)     six fractional digits (toFixed(6)), then a newline
//   env.proc_exit(code)      the host terminates with that exact exit code
//
// The module uses no print-i32 at all, so the harness also asserts that the Import section
// carries exactly the four used imports and no more, and that the memory the host reads is
// exported under the name memory. tests/conformance/run_io_demo_c99.c and the CI step that
// runs it pin the C99 backend to the same lines and the same exit code.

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

class ProcExit extends Error {
  constructor(code) {
    super("proc_exit " + code);
    this.code = code;
  }
}

const file = path.join(dir, "io_demo.wasm");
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

// Only the four io imports the module actually references are present, in canonical order.
const imports = WebAssembly.Module.imports(module).map((entry) => entry.module + "." + entry.name);
check(imports.join(","),
      "env.print_str,env.print_i64,env.print_f64,env.proc_exit",
      "the Import section carries exactly the four used io imports");
check(WebAssembly.Module.imports(module).every((entry) => entry.kind === "function"),
      true, "every io import is a function import");

const lines = [];
const rawBytes = [];
const exitCodes = [];
let memory = null;

function decode(bytesArray) {
  return Buffer.from(bytesArray).toString("utf8");
}

const env = {
  print_str(ptr, len) {
    if (memory === null) {
      fail("print_str ran before the memory export was read");
    }
    if (ptr < 0 || len < 0 || ptr + len > memory.buffer.byteLength) {
      fail("print_str range out of bounds: ptr " + ptr + " len " + len);
    }
    const slice = new Uint8Array(memory.buffer, ptr, len);
    rawBytes.push(Array.from(slice));
    lines.push(decode(slice));
  },
  print_i64(value) {
    lines.push(value.toString());
  },
  print_f64(value) {
    lines.push(value.toFixed(6));
  },
  proc_exit(code) {
    exitCodes.push(code);
    throw new ProcExit(code);
  },
};

let io;
try {
  const { instance } = await WebAssembly.instantiate(bytes, { env });
  io = instance.exports;
  memory = io.memory;
  if (!memory) {
    fail("the module exports no memory for print_str to read");
  }
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const hello = io["hello"];
const world = io["world"];
const numbers = io["numbers"];
const exitDemo = io["exit-demo"];

check(typeof hello, "function", "io_demo exports hello");
check(typeof world, "function", "io_demo exports world");
check(typeof numbers, "function", "io_demo exports numbers");
check(typeof exitDemo, "function", "io_demo exports exit-demo");

// print_str writes the exact UTF-8 bytes of the literal, then one newline.
lines.length = 0;
hello(0);
check(lines.join("\n"), "hello", "hello prints the ASCII literal once");
check(lines.length, 1, "hello prints exactly one line");

lines.length = 0;
rawBytes.length = 0;
world(0);
check(lines.join("\n"), "caf\u00e9", "world prints the UTF-8 literal cafe-acute");
check(rawBytes.length, 1, "print_str wrote exactly one slice");
check(rawBytes[0].join(","), "99,97,102,195,169", "print_str passed the five UTF-8 bytes");

// print_i64 writes the decimal digits of an i64, including one past 2^53.
lines.length = 0;
numbers(42n, 3.5);
check(lines.join("\n"), "42\n3.500000\ndone", "numbers prints i64, f64, and a str");
numbers(-1n, -2.25);
check(lines.slice(3).join("\n"), "-1\n-2.250000\ndone", "numbers prints negative values");
numbers(9007199254740993n, 1.5);
check(lines.slice(6).join("\n"), "9007199254740993\n1.500000\ndone",
      "print_i64 keeps all digits past 2^53");
numbers(-9223372036854775808n, 0.5);
check(lines.slice(9).join("\n"), "-9223372036854775808\n0.500000\ndone",
      "print_i64 keeps the most negative i64");

// proc_exit terminates the host with the exact code it was handed.
exitCodes.length = 0;
let trapped = false;
try {
  exitDemo(7);
} catch (error) {
  if (error instanceof ProcExit) {
    trapped = true;
    check(error.code, 7, "proc_exit hands the host the code it was given");
  } else {
    fail("proc_exit raised an unexpected error: " + error);
  }
}
check(trapped, true, "proc_exit stops the host call");
check(exitCodes.length, 1, "proc_exit was reached exactly once");
check(exitCodes[0], 7, "the host observed exit code 7");
try {
  exitDemo(42);
  fail("the second proc_exit call did not stop the host");
} catch (error) {
  if (!(error instanceof ProcExit)) {
    fail("the second proc_exit call raised an unexpected error: " + error);
  }
  check(error.code, 42, "the host observed exit code 42");
}

console.log("WASM io demo exec tests passed: " + assertions + " assertions");
