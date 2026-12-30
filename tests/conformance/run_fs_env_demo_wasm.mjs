// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of examples/fs_env_demo.drg end-to-end.
//
// The script reads fs_env_demo.wasm from the directory given as process.argv[2] (default
// /tmp), instantiates it with a host import object that implements the five fs and env
// shims of issue #75, and asserts the exact summaries and file contents the module
// produces:
//
//   env.fs_read_file(path_ptr, path_len, out_ptr, out_cap)   bytes read, or -1
//   env.fs_write_file(path_ptr, path_len, data_ptr, data_len) bytes written, or -1
//   env.env_argc()                                           the host argument count
//   env.env_get_arg(index, out_ptr, out_cap)                 bytes written, or -1
//   env.env_get_var(name_ptr, name_len, out_ptr, out_cap)    bytes written, or -1
//
// The module references all five shims, so the harness also asserts that the Import
// section carries exactly those five imports in canonical table order and that the module
// exports its memory as memory, because four of the five shims hand the host a byte range
// of the linear memory.
//
// tests/conformance/run_fs_env_demo_c99.c asserts the same summaries with drg_set_argv and
// the same environment variable, so the Wasm and C99 backends are pinned to one behaviour.
// The harness is invoked as
//
//   DRG_DEMO=hello node tests/conformance/run_fs_env_demo_wasm.mjs /tmp
//
// so the present variable DRG_DEMO and the absent variable DRG_NOPE are the same on both
// sides.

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

const file = path.join(dir, "fs_env_demo.wasm");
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

// Only the five fs and env shims the module references are present, in canonical order.
const imports = WebAssembly.Module.imports(module).map((entry) => entry.module + "." + entry.name);
check(imports.join(","),
      "env.fs_read_file,env.fs_write_file,env.env_argc,env.env_get_arg,env.env_get_var",
      "the Import section carries exactly the five fs and env imports");
check(WebAssembly.Module.imports(module).every((entry) => entry.kind === "function"),
      true, "every fs and env import is a function import");

// The host argument vector of the module, matched by the C99 harness of the same name.
const hostArgv = ["drogen-demo", "alpha", "beta"];

let memory = null;

function decode(bytesArray) {
  return Buffer.from(bytesArray).toString("utf8");
}

function checkedRange(ptr, len, label) {
  if (ptr < 0 || len < 0 || ptr + len > memory.buffer.byteLength) {
    fail(label + " range out of bounds: ptr " + ptr + " len " + len);
  }
  return new Uint8Array(memory.buffer, ptr, len);
}

function readHostString(ptr, len, label) {
  return decode(checkedRange(ptr, len, label));
}

function writeHostString(ptr, cap, value, label) {
  const target = checkedRange(ptr, cap, label);
  const encoded = Buffer.from(value, "utf8");
  const count = Math.min(encoded.length, cap);
  for (let i = 0; i < count; i += 1) {
    target[i] = encoded[i];
  }
  return count;
}

const env = {
  fs_read_file(pathPtr, pathLen, outPtr, outCap) {
    const name = readHostString(pathPtr, pathLen, "fs_read_file path");
    let data;
    try {
      data = fs.readFileSync(path.join(dir, name));
    } catch (error) {
      return -1;
    }
    const target = checkedRange(outPtr, outCap, "fs_read_file buffer");
    const count = Math.min(data.length, outCap);
    for (let i = 0; i < count; i += 1) {
      target[i] = data[i];
    }
    return count;
  },
  fs_write_file(pathPtr, pathLen, dataPtr, dataLen) {
    const name = readHostString(pathPtr, pathLen, "fs_write_file path");
    const data = Buffer.from(checkedRange(dataPtr, dataLen, "fs_write_file buffer"));
    try {
      fs.writeFileSync(path.join(dir, name), data);
    } catch (error) {
      return -1;
    }
    return data.length;
  },
  env_argc() {
    return hostArgv.length;
  },
  env_get_arg(index, outPtr, outCap) {
    if (index < 0 || index >= hostArgv.length) {
      return -1;
    }
    return writeHostString(outPtr, outCap, hostArgv[index], "env_get_arg buffer");
  },
  env_get_var(namePtr, nameLen, outPtr, outCap) {
    const name = readHostString(namePtr, nameLen, "env_get_var name");
    const value = process.env[name];
    if (value === undefined) {
      return -1;
    }
    return writeHostString(outPtr, outCap, value, "env_get_var buffer");
  },
};

let api;
try {
  const { instance } = await WebAssembly.instantiate(bytes, { env });
  api = instance.exports;
  memory = api.memory;
  if (!memory) {
    fail("the module exports no memory for the fs and env shims to read");
  }
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

const roundTrip = api["round-trip"];
const readMissing = api["read-missing"];
const argc = api["argc"];
const arg = api["arg"];
const variable = api["var"];
const varAbsent = api["var-absent"];

check(typeof roundTrip, "function", "fs_env_demo exports round-trip");
check(typeof readMissing, "function", "fs_env_demo exports read-missing");
check(typeof argc, "function", "fs_env_demo exports argc");
check(typeof arg, "function", "fs_env_demo exports arg");
check(typeof variable, "function", "fs_env_demo exports var");
check(typeof varAbsent, "function", "fs_env_demo exports var-absent");

// The demo file must not exist before the round trip, so a stale artifact of an earlier
// run can never make the write path look correct by accident.
const demoPath = path.join(dir, "drg.tmp");
try {
  fs.unlinkSync(demoPath);
} catch (error) {
  if (error.code !== "ENOENT") {
    fail("cannot remove a stale " + demoPath + ": " + error.message);
  }
}

// write-file then read-file: written 5, read 5, first byte 104 ('h') of "hello".
check(roundTrip(0), 50604, "round-trip writes and reads back five bytes");
check(fs.existsSync(demoPath), true, "round-trip created the demo file");
check(fs.readFileSync(demoPath, "utf8"), "hello", "the demo file holds the five written bytes");

// A missing file is the ordinary value -1, never a trap.
check(readMissing(0), -1, "read-missing answers -1 for a path that does not exist");

// The host argument vector of the harness: ["drogen-demo", "alpha", "beta"].
check(argc(0), 3, "argc reports the three host arguments");
check(arg(0), 11100, "arg 0 copies drogen-demo: length 11 and first byte 100");
check(arg(1), 5097, "arg 1 copies alpha: length 5 and first byte 97");
check(arg(2), 4098, "arg 2 copies beta: length 4 and first byte 98");
check(arg(99), -1, "an out of range argument index answers -1");
check(arg(-1), -1, "a negative argument index answers -1");

// The environment variable DRG_DEMO is set to the five bytes "hello" by the caller, and
// DRG_NOPE is never set: the length and the first byte of the present value are the same
// summary the round trip produced.
if (process.env["DRG_DEMO"] !== "hello") {
  fail("the harness must be invoked with DRG_DEMO=hello");
}
check(variable(0), 5104, "var copies DRG_DEMO: length 5 and first byte 104");
check(varAbsent(0), -1, "var-absent answers -1 for a variable that is not set");

try {
  fs.unlinkSync(demoPath);
} catch (error) {
  fail("cannot remove " + demoPath + ": " + error.message);
}

console.log("WASM fs_env demo exec tests passed: " + assertions + " assertions");
