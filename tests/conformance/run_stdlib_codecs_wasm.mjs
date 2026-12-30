// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly builds of stdlib/hash.drg, stdlib/json.drg, and
// stdlib/sexp.drg end-to-end.
//
// The script reads hash.wasm, json.wasm, and sexp.wasm from the directory given as
// process.argv[2] (default /tmp) and instantiates each one with an empty import object.
// Every call passes an address into linear memory, so the harness lays its inputs into
// the zero initialized page through the byte writer export of each module and reads its
// outputs back through the byte reader export, and it keeps both buffers far above the
// arena region the modules allocate from: the bump pointer starts at DRG_HEAP_BASE 8 and
// no helper here allocates more than 64 bytes, so the input buffer at 8192 and the output
// buffer at 16384 never overlap it.
//
// The same inputs, expected values, and final results line appear in
// tests/conformance/run_stdlib_codecs_c99.c, so the Wasm and C99 backends are pinned to
// one behaviour for every codec of issue #93.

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
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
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

const IN = 8192;
const OUT = 16384;

// The three modules keep distinct byte helper names so one C99 harness can include all
// three emitted units at once, and each adapter below hides that difference.
function adapter(mod, writeName, readName) {
  return {
    put(text) {
      for (let i = 0; i < text.length; i += 1) {
        mod[writeName](IN + i, text.charCodeAt(i));
      }
      return text.length;
    },
    bytes(base, count) {
      let text = "";
      for (let i = 0; i < count; i += 1) {
        text += String.fromCharCode(mod[readName](base + i) >>> 0);
      }
      return text;
    },
    hex(base, count) {
      let text = "";
      for (let i = 0; i < count; i += 1) {
        text += (mod[readName](base + i) >>> 0).toString(16).padStart(2, "0");
      }
      return text;
    },
  };
}

function requireExports(mod, label, names) {
  for (const name of names) {
    check(typeof mod[name], "function", label + " export " + name);
  }
}

// --- stdlib/hash.drg ------------------------------------------------------------------

const hash = await loadModule("hash.wasm");
requireExports(hash, "stdlib/hash",
  ["fnv1a-32", "sha256-hash", "byte-write", "byte-read"]);

const hashMem = adapter(hash, "byte-write", "byte-read");
const fnv1a = hash["fnv1a-32"];
const sha256 = hash["sha256-hash"];

const FNV_CASES = [
  ["", 2166136261],
  ["a", 3826002220],
  ["abc", 440920331],
  ["drogen", 1699692542],
  ["foobar", 3214735720],
  ["The quick brown fox jumps over the lazy dog", 76545936],
  ["a".repeat(55), 690607918],
  ["b".repeat(56), 1285480133],
  ["c".repeat(64), 972334981],
  ["d".repeat(119), 3430935139],
  ["e".repeat(120), 3616086301],
];

for (const [text, expected] of FNV_CASES) {
  const length = hashMem.put(text);
  const digest = fnv1a(IN, length) >>> 0;
  check(digest, expected, "fnv1a-32(" + JSON.stringify(text.slice(0, 12)) + ")");
  results.push(digest);
}

const SHA256_CASES = [
  ["", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"],
  ["abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"],
  ["drogen", "d59fe26d1975cf5e9ac341bc95113a3c13dd1481acccab507d2e160a247cb404"],
  ["foobar", "c3ab8ff13720e8ad9047dd39466b3c8974e592c2fa383d4a3960714caef0c4f2"],
  ["The quick brown fox jumps over the lazy dog",
    "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"],
  ["a".repeat(55), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"],
  ["b".repeat(56), "a5fc6e203a4c2b657d0d153885932414b2ffc6a93f0f8bf8b3183315e5a7212c"],
  ["c".repeat(64), "52b6419d27bd7f547cee3b92f8c17a908b8a49601ecbec161e5030de1dfe9e0a"],
  ["d".repeat(119), "d75b7766811333963504f1e81158db3d0b5070c7c0a8948bd566ed622ea67f0e"],
  ["e".repeat(120), "6e18f27b6e91c5b16cdc9da280d12cf60edc4d9b30136c6a935727cfed616b52"],
];

for (const [text, expected] of SHA256_CASES) {
  const length = hashMem.put(text);
  const written = sha256(IN, length, OUT);
  check(written, 32, "sha256-hash returns 32 for " + JSON.stringify(text.slice(0, 12)));
  const digest = hashMem.hex(OUT, 32);
  check(digest, expected, "sha256-hash(" + JSON.stringify(text.slice(0, 12)) + ")");
  results.push(digest);
}

// --- stdlib/json.drg ------------------------------------------------------------------

const json = await loadModule("json.wasm");
requireExports(json, "stdlib/json", ["json-validate", "json-write-i32", "json-write-bool",
  "json-parse-i32", "json-byte-write", "json-byte-read"]);

const jsonMem = adapter(json, "json-byte-write", "json-byte-read");
const validate = json["json-validate"];
const writeI32 = json["json-write-i32"];
const writeBool = json["json-write-bool"];
const parseI32 = json["json-parse-i32"];

const BACKSLASH = String.fromCharCode(92);
const JSON_CASES = [
  ["{}", 0],
  ["[]", 0],
  ["[1,2,3]", 0],
  ["null", 0],
  ["true", 0],
  ["false", 0],
  ["0", 0],
  ["-0", 0],
  ["-12.5e-3", 0],
  ['"abc"', 0],
  ['"a' + BACKSLASH + '"b"', 0],
  ['"a' + BACKSLASH + BACKSLASH + 'b"', 0],
  ['"a' + BACKSLASH + 'nb' + BACKSLASH + 'tc"', 0],
  [' { "a" : [ true , { "b" : null } ] } ', 0],
  ["", 1],
  ["tru", 1],
  ["+1", 1],
  [".5", 1],
  ["1.", 1],
  ["1e", 1],
  ['{"a":1,}', 1],
  ["[1,]", 1],
  ['{"a" 1}', 1],
  ["{a:1}", 1],
  ['"abc', 2],
  ['"a' + BACKSLASH + 'qb"', 2],
  ['"a' + String.fromCharCode(1) + 'b"', 2],
  ["1 2", 3],
  ["{} {}", 3],
  ["[1,2", 1],
  ["(", 1],
];

for (const [text, expected] of JSON_CASES) {
  const code = validate(IN, jsonMem.put(text));
  check(code, expected, "json-validate(" + JSON.stringify(text.slice(0, 24)) + ")");
  results.push(code);
}

// Deep nesting: 32 containers are accepted, 33 report the depth code 4.
const deepOpen = "[".repeat(32);
const deepClose = "]".repeat(32);
const nested32 = validate(IN, jsonMem.put(deepOpen + deepClose));
const nested33 = validate(IN, jsonMem.put("[" + deepOpen + deepClose + "]"));
check(nested32, 0, "json-validate depth 32");
check(nested33, 4, "json-validate depth 33");
results.push(nested32, nested33);

const WRITE_CASES = [0, 1, -1, 9, 10, 123, -123, 2147483647, -2147483648, 1000000000];

for (const value of WRITE_CASES) {
  const written = writeI32(value, OUT, 24);
  check(written, String(value).length, "json-write-i32 length for " + value);
  const text = jsonMem.bytes(OUT, written);
  check(text, String(value), "json-write-i32 text for " + value);
  results.push(text);
}

const shortBuffer = writeI32(12345, OUT, 3);
const oneByteShort = writeI32(-2147483648, OUT, 10);
const exactBuffer = writeI32(-2147483648, OUT, 11);
check(shortBuffer, -1, "json-write-i32 rejects a short buffer");
check(oneByteShort, -1, "json-write-i32 rejects a buffer short by one");
check(exactBuffer, 11, "json-write-i32 accepts an exact buffer");
results.push(shortBuffer, oneByteShort, exactBuffer);

const trueLength = writeBool(true, OUT, 8);
const trueText = jsonMem.bytes(OUT, 4);
const falseLength = writeBool(false, OUT, 8);
const falseText = jsonMem.bytes(OUT, 5);
const shortBool = writeBool(false, OUT, 4);
check(trueLength, 4, "json-write-bool true length");
check(trueText, "true", "json-write-bool true text");
check(falseLength, 5, "json-write-bool false length");
check(falseText, "false", "json-write-bool false text");
check(shortBool, -1, "json-write-bool rejects a short buffer");
results.push(trueText, falseText, shortBool);

const PARSE_CASES = [0, 1, -1, 123, -2147483648, 2147483647];

for (const value of PARSE_CASES) {
  const text = String(value);
  const code = parseI32(IN, jsonMem.put(text), OUT);
  check(code, 0, "json-parse-i32 code for " + text);
  const stored = json["json-byte-read"](OUT) | (json["json-byte-read"](OUT + 1) << 8) |
    (json["json-byte-read"](OUT + 2) << 16) | (json["json-byte-read"](OUT + 3) << 24);
  check(stored, value, "json-parse-i32 value for " + text);
  results.push(code, stored);
}

for (const text of ["", "-", "01", "1.5", "1e3", "12a", "abc", "2147483648", "-2147483649"]) {
  const code = parseI32(IN, jsonMem.put(text), OUT);
  check(code, 1, "json-parse-i32 rejects " + JSON.stringify(text));
  results.push(code);
}

// --- stdlib/sexp.drg ------------------------------------------------------------------

const sexp = await loadModule("sexp.wasm");
requireExports(sexp, "stdlib/sexp", ["sexp-validate", "sexp-count-forms", "sexp-depth",
  "sexp-byte-write", "sexp-byte-read"]);

const sexpMem = adapter(sexp, "sexp-byte-write", "sexp-byte-read");
const sexpValidate = sexp["sexp-validate"];
const sexpCount = sexp["sexp-count-forms"];
const sexpDepth = sexp["sexp-depth"];

const SEXP_CASES = [
  ["", 0],
  ["abc", 0],
  ["(a b c)", 0],
  ["(a (b (c)))", 0],
  ["[a [b [c]]]", 0],
  ["; comment\n(a b)", 0],
  ['(a "b c")', 0],
  ['(a "b' + BACKSLASH + '"c")', 0],
  ["(a b", 4],
  ["a)", 1],
  ["(a]", 1],
  ['(a "bc', 2],
  ['(a "b' + BACKSLASH + 'qc")', 2],
  ["(", 4],
];

for (const [text, expected] of SEXP_CASES) {
  const code = sexpValidate(IN, sexpMem.put(text));
  check(code, expected, "sexp-validate(" + JSON.stringify(text.slice(0, 24)) + ")");
  results.push(code);
}

const open64 = "(".repeat(64);
const close64 = ")".repeat(64);
const nested64 = sexpValidate(IN, sexpMem.put(open64 + close64));
const nested65 = sexpValidate(IN, sexpMem.put("(" + open64 + close64 + ")"));
check(nested64, 0, "sexp-validate depth 64");
check(nested65, 3, "sexp-validate depth 65");
results.push(nested64, nested65);

const COUNT_CASES = [
  ["", 0],
  ["(a b)", 1],
  ["(a b) (c) d", 3],
  ["a b c", 3],
  ['(a "b c") (d)', 2],
  ["; nothing here", 0],
  ["(a", -1],
];

for (const [text, expected] of COUNT_CASES) {
  const count = sexpCount(IN, sexpMem.put(text));
  check(count, expected, "sexp-count-forms(" + JSON.stringify(text.slice(0, 24)) + ")");
  results.push(count);
}

const DEPTH_CASES = [
  ["abc", 0],
  ["(a b)", 1],
  ["(a (b (c)))", 3],
  ["[a [b]]", 2],
  ["(a", -1],
];

for (const [text, expected] of DEPTH_CASES) {
  const depth = sexpDepth(IN, sexpMem.put(text));
  check(depth, expected, "sexp-depth(" + JSON.stringify(text.slice(0, 24)) + ")");
  results.push(depth);
}

console.log("WASM stdlib codecs exec tests passed: " + assertions + " assertions");
console.log("results: " + results.join(" "));
