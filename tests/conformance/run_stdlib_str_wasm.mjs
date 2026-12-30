// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/str.drg end-to-end.
//
// The script reads str.wasm from the directory given as process.argv[2] (default /tmp) and
// instantiates it with an empty import object. Every helper takes its bytes by pointer and
// length, so the harness lays its inputs into the zero initialized page through the byte
// writer export of the module and reads its outputs back through the byte reader export.
// It keeps the three buffers far above the arena region the module would allocate from:
// the bump pointer starts at DRG_HEAP_BASE 8 and no helper here allocates at all, so the
// buffer at A_BASE 8192, the buffer at B_BASE 10240, and the output buffer at OUT_BASE
// 16384 never overlap.
//
// The same inputs, expected values, and final results line appear in
// tests/conformance/run_stdlib_str_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour for every string helper, UTF-8 check, decimal formatter, and decimal parser of
// issue #91.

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

const A_BASE = 8192;
const B_BASE = 10240;
const OUT_BASE = 16384;

const mod = await loadModule("str.wasm");

const EXPORTS = ["str-eq", "str-starts-with", "str-ends-with", "str-slice-copy",
  "str-concat", "utf8-validate", "utf8-count", "format-i32", "format-i64", "parse-i32",
  "str-byte-write", "str-byte-read"];
for (const name of EXPORTS) {
  check(typeof mod[name], "function", "stdlib/str export " + name);
}

const strEq = mod["str-eq"];
const startsWith = mod["str-starts-with"];
const endsWith = mod["str-ends-with"];
const sliceCopy = mod["str-slice-copy"];
const concat = mod["str-concat"];
const utf8Validate = mod["utf8-validate"];
const utf8Count = mod["utf8-count"];
const formatI32 = mod["format-i32"];
const formatI64 = mod["format-i64"];
const parseI32 = mod["parse-i32"];
const byteWrite = mod["str-byte-write"];
const byteRead = mod["str-byte-read"];

// The byte string of the given byte values, so a test case can name an exact UTF-8
// sequence without depending on the harness source encoding.
function bytes(...values) {
  return String.fromCharCode(...values);
}

function put(base, text) {
  for (let i = 0; i < text.length; i += 1) {
    byteWrite(base + i, text.charCodeAt(i) & 0xff);
  }
  return text.length;
}

function readByte(addr) {
  return byteRead(addr) & 0xff;
}

function readText(base, count) {
  const values = [];
  for (let i = 0; i < count; i += 1) {
    values.push(readByte(base + i));
  }
  return String.fromCharCode(...values);
}

function readHex(base, count) {
  let text = "";
  for (let i = 0; i < count; i += 1) {
    text += readByte(base + i).toString(16).padStart(2, "0");
  }
  return text;
}

function readI32(addr) {
  return (readByte(addr) | (readByte(addr + 1) << 8) | (readByte(addr + 2) << 16) |
    (readByte(addr + 3) << 24)) | 0;
}

function push(value) {
  results.push(String(value));
}

// --- str-eq ---------------------------------------------------------------------------

const EQ_CASES = [
  ["abc", "abc", 1],
  ["abc", "abd", 0],
  ["abc", "ab", 0],
  ["", "", 1],
  [bytes(0x63, 0x61, 0x66, 0xc3, 0xa9), bytes(0x63, 0x61, 0x66, 0xc3, 0xa9), 1],
  [bytes(0x63, 0x61, 0x66, 0xc3, 0xa9), bytes(0x63, 0x61, 0x66, 0xc3, 0xa8), 0],
  ["abcdef", "abcdeg", 0],
];

for (const [left, right, expected] of EQ_CASES) {
  const l1 = put(A_BASE, left);
  const l2 = put(B_BASE, right);
  const got = strEq(A_BASE, l1, B_BASE, l2);
  check(got, expected, "str-eq(" + readHex(A_BASE, l1) + "," + readHex(B_BASE, l2) + ")");
  push(got);
}

// A negative length is refused even when both lengths match.
const eqNeg = strEq(A_BASE, -1, A_BASE, -1);
check(eqNeg, 0, "str-eq rejects a negative length");
push(eqNeg);

// --- str-starts-with ------------------------------------------------------------------

const STARTS_CASES = [
  ["hello", "he", 1],
  ["hello", "hello", 1],
  ["hello", "helloo", 0],
  ["hello", "x", 0],
  ["hello", "", 1],
  ["", "a", 0],
  ["", "", 1],
  ["hello", "ello", 0],
];

for (const [text, prefix, expected] of STARTS_CASES) {
  const l = put(A_BASE, text);
  const p = put(B_BASE, prefix);
  const got = startsWith(A_BASE, l, B_BASE, p);
  check(got, expected, "str-starts-with(" + text + "," + prefix + ")");
  push(got);
}

const startsNeg = startsWith(A_BASE, 5, B_BASE, -1);
check(startsNeg, 0, "str-starts-with rejects a negative prefix length");
push(startsNeg);

// --- str-ends-with --------------------------------------------------------------------

const ENDS_CASES = [
  ["hello", "lo", 1],
  ["hello", "hello", 1],
  ["hello", "helloo", 0],
  ["hello", "o", 1],
  ["hello", "h", 0],
  ["hello", "", 1],
  ["", "", 1],
  ["", "a", 0],
  ["hello", "llo", 1],
];

for (const [text, suffix, expected] of ENDS_CASES) {
  const l = put(A_BASE, text);
  const s = put(B_BASE, suffix);
  const got = endsWith(A_BASE, l, B_BASE, s);
  check(got, expected, "str-ends-with(" + text + "," + suffix + ")");
  push(got);
}

const endsNeg = endsWith(A_BASE, -2, B_BASE, 0);
check(endsNeg, 0, "str-ends-with rejects a negative length");
push(endsNeg);

// --- str-slice-copy and str-concat ----------------------------------------------------

// [label, start, end, cap, expected count, expected bytes as hex]
const SLICE_CASES = [
  ["whole", 0, 5, 8, 5, "68656c6c6f"],
  ["prefix", 0, 2, 8, 2, "6865"],
  ["suffix", 6, 11, 8, 5, "776f726c64"],
  ["empty-middle", 2, 2, 8, 0, ""],
  ["empty-at-end", 11, 11, 8, 0, ""],
  ["single-byte", 4, 5, 1, 1, "6f"],
  ["cap-too-small", 0, 5, 4, -1, ""],
  ["end-before-start", 3, 2, 8, -1, ""],
  ["end-past-length", 0, 12, 16, -1, ""],
  ["negative-start", -1, 2, 8, -1, ""],
];

const SLICE_TEXT = "hello world";

for (const [label, start, end, cap, expected, hex] of SLICE_CASES) {
  const l = put(A_BASE, SLICE_TEXT);
  for (let i = 0; i < 16; i += 1) {
    byteWrite(OUT_BASE + i, 0);
  }
  const got = sliceCopy(A_BASE, l, start, end, OUT_BASE, cap);
  check(got, expected, "str-slice-copy " + label);
  if (expected > 0) {
    check(readHex(OUT_BASE, expected), hex, "str-slice-copy bytes " + label);
  } else {
    check(readHex(OUT_BASE, 5), "0000000000", "str-slice-copy leaves the buffer " + label);
  }
  push(got);
}

const sliceExact = sliceCopy(A_BASE, 5, 0, 5, OUT_BASE, 5);
check(sliceExact, 5, "str-slice-copy accepts an exact capacity");
check(readText(OUT_BASE, 5), "hello", "str-slice-copy exact capacity bytes");
push(sliceExact);

// [label, left, right, cap, expected count, expected bytes as hex]
const CONCAT_CASES = [
  ["plain", "abc", "de", 8, 5, "6162636465"],
  ["empty-both", "", "", 4, 0, ""],
  ["empty-left", "", "de", 4, 2, "6465"],
  ["empty-right", "abc", "", 4, 3, "616263"],
  ["cap-too-small", "abc", "de", 4, -1, ""],
  ["exact-cap", "abc", "de", 5, 5, "6162636465"],
  ["utf8", bytes(0x63, 0x61, 0x66, 0xc3, 0xa9), bytes(0xe2, 0x82, 0xac), 16, 8,
    "636166c3a9e282ac"],
];

for (const [label, left, right, cap, expected, hex] of CONCAT_CASES) {
  const l1 = put(A_BASE, left);
  const l2 = put(B_BASE, right);
  for (let i = 0; i < 16; i += 1) {
    byteWrite(OUT_BASE + i, 0);
  }
  const got = concat(A_BASE, l1, B_BASE, l2, OUT_BASE, cap);
  check(got, expected, "str-concat " + label);
  if (expected > 0) {
    check(readHex(OUT_BASE, expected), hex, "str-concat bytes " + label);
  } else {
    check(readHex(OUT_BASE, 5), "0000000000", "str-concat leaves the buffer " + label);
  }
  push(got);
}

const concatNeg = concat(A_BASE, -1, B_BASE, 2, OUT_BASE, 16);
check(concatNeg, -1, "str-concat rejects a negative length");
push(concatNeg);

// --- utf8-validate and utf8-count -----------------------------------------------------

// [label, text, valid, scalar count]
const UTF8_CASES = [
  ["empty", "", 1, 0],
  ["ascii", "hello", 1, 5],
  ["ascii-controls", bytes(0x01, 0x02, 0x7f), 1, 3],
  ["2byte-cafe", bytes(0x63, 0x61, 0x66, 0xc3, 0xa9), 1, 4],
  ["2byte-min", bytes(0xc2, 0x80), 1, 1],
  ["2byte-max", bytes(0xdf, 0xbf), 1, 1],
  ["3byte-euro", bytes(0xe2, 0x82, 0xac), 1, 1],
  ["3byte-min", bytes(0xe0, 0xa0, 0x80), 1, 1],
  ["3byte-max", bytes(0xef, 0xbf, 0xbf), 1, 1],
  ["before-surrogates", bytes(0xed, 0x9f, 0xbf), 1, 1],
  ["4byte-min", bytes(0xf0, 0x90, 0x80, 0x80), 1, 1],
  ["4byte-emoji", bytes(0xf0, 0x9f, 0x98, 0x80), 1, 1],
  ["4byte-max", bytes(0xf4, 0x8f, 0xbf, 0xbf), 1, 1],
  ["mixed", bytes(0x61, 0xe2, 0x82, 0xac, 0xf0, 0x9f, 0x98, 0x80, 0xc3, 0xa9), 1, 4],
  ["overlong-2", bytes(0xc0, 0xaf), 0, -1],
  ["overlong-2-c1", bytes(0xc1, 0xbf), 0, -1],
  ["overlong-3", bytes(0xe0, 0x80, 0xaf), 0, -1],
  ["overlong-4", bytes(0xf0, 0x80, 0x80, 0xaf), 0, -1],
  ["surrogate-d800", bytes(0xed, 0xa0, 0x80), 0, -1],
  ["surrogate-dfff", bytes(0xed, 0xbf, 0xbf), 0, -1],
  ["above-10ffff", bytes(0xf4, 0x90, 0x80, 0x80), 0, -1],
  ["five-byte", bytes(0xf8, 0x88, 0x80, 0x80, 0x80), 0, -1],
  ["truncated-2", bytes(0xc3), 0, -1],
  ["truncated-3", bytes(0xe2, 0x82), 0, -1],
  ["truncated-4", bytes(0xf0, 0x9f, 0x98), 0, -1],
  ["stray-continuation", bytes(0x80), 0, -1],
  ["stray-after-valid", bytes(0xc3, 0xa9, 0x80), 0, -1],
  ["byte-ff", bytes(0xff), 0, -1],
  ["byte-fe", bytes(0xfe), 0, -1],
  ["ascii-then-truncated", bytes(0x61, 0x62, 0xe2, 0x82), 0, -1],
];

for (const [label, text, valid, count] of UTF8_CASES) {
  const l = put(A_BASE, text);
  const gotValid = utf8Validate(A_BASE, l);
  const gotCount = utf8Count(A_BASE, l);
  check(gotValid, valid, "utf8-validate " + label);
  check(gotCount, count, "utf8-count " + label);
  push(gotValid);
  push(gotCount);
}

const utf8NegValid = utf8Validate(A_BASE, -1);
const utf8NegCount = utf8Count(A_BASE, -3);
check(utf8NegValid, 0, "utf8-validate rejects a negative length");
check(utf8NegCount, -1, "utf8-count rejects a negative length");
push(utf8NegValid);
push(utf8NegCount);

// --- format-i32 -----------------------------------------------------------------------

const I32_CASES = [0, 1, -1, 9, 10, 123, -123, 2147483647, -2147483648, 1000000000];

for (const value of I32_CASES) {
  const written = formatI32(value, OUT_BASE, 24);
  check(written, String(value).length, "format-i32 length for " + value);
  check(readText(OUT_BASE, written), String(value), "format-i32 text for " + value);
  push(readText(OUT_BASE, written));
}

const i32Short = formatI32(12345, OUT_BASE, 3);
const i32OneByteShort = formatI32(-2147483648, OUT_BASE, 10);
const i32Exact = formatI32(-2147483648, OUT_BASE, 11);
const i32ZeroCap = formatI32(0, OUT_BASE, 0);
check(i32Short, -1, "format-i32 rejects a short buffer");
check(i32OneByteShort, -1, "format-i32 rejects a buffer short by one");
check(i32Exact, 11, "format-i32 accepts an exact buffer");
check(i32ZeroCap, -1, "format-i32 rejects a zero capacity");
push(i32Short);
push(i32OneByteShort);
push(i32Exact);
push(i32ZeroCap);

// --- format-i64 -----------------------------------------------------------------------

const I64_CASES = [0n, 1n, -1n, 9n, 10n, 123n, -123n, 9223372036854775807n,
  -9223372036854775808n, 1000000000000000000n, -1234567890123n];

for (const value of I64_CASES) {
  const written = formatI64(value, OUT_BASE, 32);
  const text = String(value);
  check(written, text.length, "format-i64 length for " + text);
  check(readText(OUT_BASE, written), text, "format-i64 text for " + text);
  push(readText(OUT_BASE, written));
}

const i64Short = formatI64(-9223372036854775808n, OUT_BASE, 19);
const i64OneByteShort = formatI64(9223372036854775807n, OUT_BASE, 18);
const i64Exact = formatI64(-9223372036854775808n, OUT_BASE, 20);
check(i64Short, -1, "format-i64 rejects a short buffer");
check(i64OneByteShort, -1, "format-i64 rejects a buffer short by one");
check(i64Exact, 20, "format-i64 accepts an exact buffer");
push(i64Short);
push(i64OneByteShort);
push(i64Exact);

// --- parse-i32 ------------------------------------------------------------------------

// [text, status, value]
const PARSE_OK_CASES = [
  ["0", 0],
  ["1", 1],
  ["-1", -1],
  ["123", 123],
  ["-123", -123],
  ["2147483647", 2147483647],
  ["-2147483648", -2147483648],
  ["+42", 42],
  ["-0", 0],
  ["+0", 0],
  ["1000000000", 1000000000],
];

for (const [text, value] of PARSE_OK_CASES) {
  const l = put(A_BASE, text);
  const code = parseI32(A_BASE, l, OUT_BASE);
  check(code, 0, "parse-i32 status for " + JSON.stringify(text));
  check(readI32(OUT_BASE), value, "parse-i32 value for " + JSON.stringify(text));
  push(code);
  push(readI32(OUT_BASE));
}

// [text, status] for a syntax error (1) or an out of range magnitude (2).
const PARSE_BAD_CASES = [
  ["", 1],
  ["-", 1],
  ["+", 1],
  ["01", 1],
  ["-01", 1],
  ["+01", 1],
  [" 1", 1],
  ["1 ", 1],
  ["12a", 1],
  ["abc", 1],
  ["1.5", 1],
  ["1e3", 1],
  ["0x10", 1],
  ["--1", 1],
  ["+-1", 1],
  ["++1", 1],
  ["2147483648", 2],
  ["-2147483649", 2],
  ["21474836470", 2],
  ["99999999999999999999", 2],
  ["-99999999999999999999", 2],
];

for (const [text, status] of PARSE_BAD_CASES) {
  const l = put(A_BASE, text);
  byteWrite(OUT_BASE, 0x39);
  byteWrite(OUT_BASE + 1, 0x30);
  byteWrite(OUT_BASE + 2, 0x00);
  byteWrite(OUT_BASE + 3, 0x00);
  const before = readI32(OUT_BASE);
  const code = parseI32(A_BASE, l, OUT_BASE);
  check(code, status, "parse-i32 status for " + JSON.stringify(text));
  check(readI32(OUT_BASE), before, "parse-i32 leaves the out value for " + JSON.stringify(text));
  push(code);
}

const parseNegLen = parseI32(A_BASE, -1, OUT_BASE);
check(parseNegLen, 1, "parse-i32 rejects a negative length");
push(parseNegLen);

console.log("WASM stdlib str exec tests passed: " + assertions + " assertions");
console.log("results: " + results.join(" "));
