// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/regex.drg end-to-end.
//
// The script reads regex.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of the
// linear-time Thompson NFA regular expression matcher of issue #194: regex-compile,
// regex-is-valid, regex-match, and regex-find-start, through the regex-alloc,
// regex-byte-write and regex-byte-read accessors a standalone Wasm build needs because it
// does not export linear memory.
//
// The same inputs and expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_regex_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour: literals, the any-byte dot, the three quantifiers, alternation, grouping,
// backslash escapes, the start and end anchors, invalid patterns that compile to the zero
// handle, and the byte offset regex-find-start reports.
//
// On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a negative pattern length in regex-compile, and the zero
// handle or a negative text length in regex-match and regex-find-start. It also pins the
// linear-time promise of the Thompson simulation with the classic catastrophic pattern
// (a+)+b against thirty a bytes, which must answer instead of hanging.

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
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
  }
}

function expectTrap(fn, label) {
  assertions += 1;
  let trapped = false;
  try {
    fn();
  } catch (error) {
    if (error instanceof WebAssembly.RuntimeError) {
      trapped = true;
    } else {
      fail(label + ": expected a WebAssembly.RuntimeError, got " + error);
    }
  }
  if (!trapped) {
    fail(label + ": expected a trap, but the call returned");
  }
}

const file = path.join(dir, "regex.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let regex;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  regex = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const regexCompile = regex["regex-compile"];
const regexIsValid = regex["regex-is-valid"];
const regexMatch = regex["regex-match"];
const regexFindStart = regex["regex-find-start"];
const regexAlloc = regex["regex-alloc"];
const regexByteWrite = regex["regex-byte-write"];
const regexByteRead = regex["regex-byte-read"];

for (const [name, fn] of [
  ["regex-compile", regexCompile],
  ["regex-is-valid", regexIsValid],
  ["regex-match", regexMatch],
  ["regex-find-start", regexFindStart],
  ["regex-alloc", regexAlloc],
  ["regex-byte-write", regexByteWrite],
  ["regex-byte-read", regexByteRead],
]) {
  check(typeof fn, "function", "stdlib/regex export " + name);
}

// ---------------------------------------------------------------------------------------
// harness buffers
// ---------------------------------------------------------------------------------------

// One scratch region carries every pattern and every text, so the arena growth stays
// small and the two buffers can never alias an allocation of the matcher.
const PATTERN_AT = regexAlloc(1024);
const TEXT_AT = regexAlloc(1024);

function put(addr, text) {
  for (let i = 0; i < text.length; i += 1) {
    regexByteWrite(addr + i, text.charCodeAt(i) & 0xFF);
  }
  return text.length;
}

function compile(pattern) {
  const len = put(PATTERN_AT, pattern);
  return regexCompile(PATTERN_AT, len) | 0;
}

function findStart(pattern, text) {
  const rx = compile(pattern);
  if (rx === 0) {
    fail("pattern " + JSON.stringify(pattern) + " should compile");
  }
  const len = put(TEXT_AT, text);
  return regexFindStart(rx, TEXT_AT, len) | 0;
}

// ---------------------------------------------------------------------------------------
// the scratch buffers round-trip their bytes
// ---------------------------------------------------------------------------------------

check(put(PATTERN_AT, "abc"), 3, "the pattern scratch holds three bytes");
check(regexByteRead(PATTERN_AT) >>> 0, 97, "regex-byte-read returns the first pattern byte");
check(regexByteRead(PATTERN_AT + 2) >>> 0, 99, "regex-byte-read returns the last pattern byte");
regexByteWrite(PATTERN_AT, 200);
check(regexByteRead(PATTERN_AT) >>> 0, 200, "regex-byte-write stores a high byte");
regexByteWrite(PATTERN_AT, 97);
check(regexByteRead(PATTERN_AT) >>> 0, 97, "regex-byte-write restores the first byte");

// ---------------------------------------------------------------------------------------
// literals, the dot, and the three quantifiers
// ---------------------------------------------------------------------------------------

const shared = [
  // literals
  ["abc", "abc", 0],
  ["abc", "xxabcyy", 2],
  ["abc", "ab", -1],
  ["b", "aab", 2],
  ["zz", "aaaaaaaa", -1],
  // the dot matches any byte except newline
  ["a.c", "abc", 0],
  ["a.c", "a\nc", -1],
  [".", "\n", -1],
  [".", "q", 0],
  // star
  ["ab*c", "ac", 0],
  ["ab*c", "abbbc", 0],
  ["b*", "", 0],
  ["a*", "bbb", 0],
  // plus
  ["ab+c", "ac", -1],
  ["ab+c", "abc", 0],
  ["ab+c", "abbbc", 0],
  // question mark
  ["ab?c", "ac", 0],
  ["ab?c", "abc", 0],
  ["ab?c", "abbc", -1],
  // alternation, grouping, and the leftmost rule
  ["a|b", "b", 0],
  ["cat|dog", "hotdog", 3],
  ["a|ab", "xab", 1],
  ["(ab)+", "ababab", 0],
  ["(ab)+", "aba", 0],
  ["(ab)+", "zzabab", 2],
  ["((a|b)c)*", "acbcac", 0],
  ["(ab|cd)+e?", "xxabcde", 2],
  // escapes match the escaped byte literally
  ["a\\.c", "a.c", 0],
  ["a\\.c", "abc", -1],
  ["\\*", "a*b", 1],
  ["\\\\", "\\", 0],
  ["\\(", "x((", 1],
  // anchors
  ["^abc", "abc", 0],
  ["^abc", "xabc", -1],
  ["abc$", "abc", 0],
  ["abc$", "abcd", -1],
  ["^$", "", 0],
  ["^$", "a", -1],
  ["^a$", "a", 0],
  ["^a$", "aa", -1],
  ["^a|b$", "xb", 1],
  // brackets carry no special meaning and match themselves
  ["[a]", "x[a]y", 1],
];

for (const [pattern, text, expected] of shared) {
  check(findStart(pattern, text), expected,
        "regex-find-start(" + JSON.stringify(pattern) + ", " + JSON.stringify(text) + ")");
  const rx = compile(pattern);
  const len = put(TEXT_AT, text);
  check(regexMatch(rx, TEXT_AT, len) | 0, expected >= 0 ? 1 : 0,
        "regex-match(" + JSON.stringify(pattern) + ", " + JSON.stringify(text) + ")");
}

// ---------------------------------------------------------------------------------------
// handles
// ---------------------------------------------------------------------------------------

const okRx = compile("a");
check(regexIsValid(okRx) | 0, 1, "regex-is-valid is true for a compiled pattern");
check(regexIsValid(0) | 0, 0, "regex-is-valid is false for the zero handle");

const badPatterns = ["", "(", ")", "()", "(a", "a**", "a|", "\\"];
for (const pattern of badPatterns) {
  check(compile(pattern), 0,
        "regex-compile rejects the invalid pattern " + JSON.stringify(pattern));
}

// A pattern past the 65535 byte ceiling is rejected without reading its bytes.
const huge = regexAlloc(65536);
check(regexCompile(huge, 65536), 0, "regex-compile rejects a 65536 byte pattern");
check(regexCompile(huge, 70000), 0, "regex-compile rejects a 70000 byte pattern");

// ---------------------------------------------------------------------------------------
// linear time on the classic catastrophic pattern
// ---------------------------------------------------------------------------------------

const as30 = "a".repeat(30);
check(findStart("(a+)+b", as30), -1, "(a+)+b has no match in thirty a bytes");
check(findStart("(a+)+b", as30 + "b"), 0, "(a+)+b matches thirty a bytes then b");
check(findStart("(a|aa)+$", "a".repeat(30)), 0, "(a|aa)+$ matches thirty a bytes");

// ---------------------------------------------------------------------------------------
// documented traps
// ---------------------------------------------------------------------------------------

const emptyRx = compile("a");
const emptyLen = put(TEXT_AT, "");

expectTrap(() => regexCompile(PATTERN_AT, -1), "regex-compile with a negative length traps");
expectTrap(() => regexCompile(PATTERN_AT, -1000), "regex-compile(-1000) traps");
expectTrap(() => regexMatch(0, TEXT_AT, emptyLen), "regex-match with the zero handle traps");
expectTrap(() => regexFindStart(0, TEXT_AT, emptyLen),
           "regex-find-start with the zero handle traps");
expectTrap(() => regexMatch(emptyRx, TEXT_AT, -1), "regex-match with a negative length traps");
expectTrap(() => regexFindStart(emptyRx, TEXT_AT, -1),
           "regex-find-start with a negative length traps");

// A valid handle survives the failed calls around it.
check(findStart("a", "a"), 0, "the matcher still works after the trapped calls");

console.log("WASM stdlib regex exec tests passed: " + assertions + " assertions");
