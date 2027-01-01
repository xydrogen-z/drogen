// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/bufio.drg end-to-end.
//
// The script reads bufio.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of the
// deterministic arena-backed buffered reader and writer standard library of issue #194:
// bw-new, bw-len, bw-cap, bw-remaining, bw-write-byte, bw-write-bytes, bw-flush-to,
// bw-flushed-total, br-new, br-remaining, br-read-byte, br-peek-byte, br-read-bytes, and
// br-read-line.
//
// Source and destination byte ranges are carved out of scratch writers allocated through
// the module itself, so the harness only touches the exported linear memory to read raw
// header fields and verify the bytes on either side of a copy. The same inputs and
// expected values for every non-trapping operation appear in
// tests/conformance/run_stdlib_bufio_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour. On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a non-positive capacity in bw-new, a negative length in
// bw-write-bytes, a negative destination cap in bw-flush-to, a negative length in br-new,
// and a negative destination cap in br-read-bytes and br-read-line.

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

function checkBytes(actual, expected, label) {
  assertions += 1;
  if (actual.length !== expected.length) {
    fail(label + ": expected " + String(expected.length) + " bytes, got " + String(actual.length));
  }
  for (let i = 0; i < expected.length; i += 1) {
    if (actual[i] !== expected[i]) {
      fail(label + ": byte " + String(i) + ": expected " + String(expected[i]) + ", got " + String(actual[i]));
    }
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

const file = path.join(dir, "bufio.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let bufio;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  bufio = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

let memory = null;
for (const key of Object.keys(bufio)) {
  if (bufio[key] instanceof WebAssembly.Memory) {
    memory = bufio[key];
  }
}
if (memory === null) {
  fail("bufio.wasm does not export a WebAssembly.Memory");
}

// The exports keep their surface names, including the hyphens.
const bwNew = bufio["bw-new"];
const bwLen = bufio["bw-len"];
const bwCap = bufio["bw-cap"];
const bwRemaining = bufio["bw-remaining"];
const bwWriteByte = bufio["bw-write-byte"];
const bwWriteBytes = bufio["bw-write-bytes"];
const bwFlushTo = bufio["bw-flush-to"];
const bwFlushedTotal = bufio["bw-flushed-total"];
const brNew = bufio["br-new"];
const brRemaining = bufio["br-remaining"];
const brReadByte = bufio["br-read-byte"];
const brPeekByte = bufio["br-peek-byte"];
const brReadBytes = bufio["br-read-bytes"];
const brReadLine = bufio["br-read-line"];

for (const [name, fn] of [
  ["bw-new", bwNew],
  ["bw-len", bwLen],
  ["bw-cap", bwCap],
  ["bw-remaining", bwRemaining],
  ["bw-write-byte", bwWriteByte],
  ["bw-write-bytes", bwWriteBytes],
  ["bw-flush-to", bwFlushTo],
  ["bw-flushed-total", bwFlushedTotal],
  ["br-new", brNew],
  ["br-remaining", brRemaining],
  ["br-read-byte", brReadByte],
  ["br-peek-byte", brPeekByte],
  ["br-read-bytes", brReadBytes],
  ["br-read-line", brReadLine],
]) {
  check(typeof fn, "function", "stdlib/bufio export " + name);
}

// ---------------------------------------------------------------------------------------
// linear memory helpers
// ---------------------------------------------------------------------------------------

function mem() {
  return new Uint8Array(memory.buffer);
}

function memGet(addr) {
  return mem()[addr];
}

function memSet(addr, value) {
  mem()[addr] = value & 0xFF;
}

function readI32(addr) {
  const m = mem();
  return (m[addr] | (m[addr + 1] << 8) | (m[addr + 2] << 16) | (m[addr + 3] << 24)) >>> 0;
}

function writeBytes(addr, values) {
  for (let i = 0; i < values.length; i += 1) {
    memSet(addr + i, values[i]);
  }
}

function readBytes(addr, count) {
  const out = [];
  for (let i = 0; i < count; i += 1) {
    out.push(memGet(addr + i));
  }
  return out;
}

function fillBytes(addr, count, value) {
  for (let i = 0; i < count; i += 1) {
    memSet(addr + i, value);
  }
}

// Carve a readable source range out of a scratch writer buffer without touching the
// writer byte path, so later writer assertions cannot hide behind the helper.
function makeSrc(values) {
  const cap = values.length > 0 ? values.length : 1;
  const holder = bwNew(cap);
  const ptr = readI32(holder);
  writeBytes(ptr, values);
  return { ptr, len: values.length };
}

// Carve an empty destination range out of a scratch writer buffer.
function makeDst(cap) {
  const holder = bwNew(cap);
  return readI32(holder);
}

const SRC_S = [
  104, 101, 108, 108, 111, 10,
  119, 111, 114, 108, 100, 10,
  10,
  108, 97, 115, 116, 108, 105, 110, 101,
];
const SRC_T = [97, 98, 99, 100, 101, 102, 10, 103, 104, 105, 10];
const SRC_U = [0, 1, 127, 128, 200, 255];
const SRC_EL = [10];
const SRC_HELLO = [104, 101, 108, 108, 111];
const SRC_HEX = [88, 89, 90];
const SRC_ALPHA = [97, 98, 99, 100, 101, 102];

const srcS = makeSrc(SRC_S);
const srcT = makeSrc(SRC_T);
const srcU = makeSrc(SRC_U);
const srcEL = makeSrc(SRC_EL);
const srcHello = makeSrc(SRC_HELLO);
const srcHex = makeSrc(SRC_HEX);
const srcAlpha = makeSrc(SRC_ALPHA);

// ---------------------------------------------------------------------------------------
// buf-writer: construction, fill, overflow, low eight bit truncation
// ---------------------------------------------------------------------------------------

const W1 = bwNew(4);
check(bwLen(W1), 0, "w1 len starts at 0");
check(bwCap(W1), 4, "w1 cap is 4");
check(bwRemaining(W1), 4, "w1 remaining starts at 4");
check(bwFlushedTotal(W1), 0, "w1 flushed starts at 0");
const w1Buf = readI32(W1);
checkBytes(readBytes(w1Buf, 4), [0, 0, 0, 0], "w1 buffer is zero-initialised");

check(bwWriteByte(W1, 97), 1, "w1 write-byte 97 appends");
check(bwWriteByte(W1, 98), 1, "w1 write-byte 98 appends");
check(bwWriteByte(W1, 99), 1, "w1 write-byte 99 appends");
check(bwLen(W1), 3, "w1 len is 3 after three bytes");
check(bwRemaining(W1), 1, "w1 remaining is 1 after three bytes");

check(bwWriteByte(W1, 511), 1, "w1 write-byte 511 appends its low eight bits");
check(bwLen(W1), 4, "w1 len is full at 4");
check(bwRemaining(W1), 0, "w1 remaining is 0 when full");
check(bwWriteByte(W1, 100), 0, "w1 write-byte on a full writer returns 0");
check(bwLen(W1), 4, "w1 len stays 4 on overflow");
checkBytes(readBytes(w1Buf, 4), [97, 98, 99, 255], "w1 buffer holds four bytes with low eight bit truncation");
check(bwFlushedTotal(W1), 0, "w1 flushed stays 0 before any flush");

// ---------------------------------------------------------------------------------------
// buf-writer: partial flush, full flush, empty flush, flushed total
// ---------------------------------------------------------------------------------------

const D1 = makeDst(4);
fillBytes(D1, 4, 170);
check(bwFlushTo(W1, D1, 2), 2, "w1 partial flush returns 2");
checkBytes(readBytes(D1, 4), [97, 98, 170, 170], "w1 partial flush writes only two bytes");
check(bwLen(W1), 2, "w1 len is 2 after partial flush");
check(bwRemaining(W1), 2, "w1 remaining is 2 after partial flush");
check(bwFlushedTotal(W1), 2, "w1 flushed is 2 after partial flush");
checkBytes(readBytes(w1Buf, 2), [99, 255], "w1 remaining bytes shift down after partial flush");

check(bwFlushTo(W1, D1, 10), 2, "w1 flush with a large cap returns the remaining length");
checkBytes(readBytes(D1, 4), [99, 255, 170, 170], "w1 full flush writes only the remaining bytes");
check(bwLen(W1), 0, "w1 len is 0 after full flush");
check(bwRemaining(W1), 4, "w1 remaining returns to 4 after full flush");
check(bwFlushedTotal(W1), 4, "w1 flushed is 4 after full flush");

check(bwFlushTo(W1, D1, 3), 0, "w1 flush on an empty writer returns 0");
check(bwFlushedTotal(W1), 4, "w1 flushed stays 4 on an empty flush");
checkBytes(readBytes(D1, 4), [99, 255, 170, 170], "w1 empty flush leaves destination untouched");

// ---------------------------------------------------------------------------------------
// buf-writer: write-bytes fill, overflow, refill after partial flush
// ---------------------------------------------------------------------------------------

const W2 = bwNew(5);
const w2Buf = readI32(W2);
check(bwWriteBytes(W2, srcHello.ptr, 5), 5, "w2 write-bytes copies hello");
check(bwLen(W2), 5, "w2 len is 5 after write-bytes");
check(bwRemaining(W2), 0, "w2 remaining is 0 after write-bytes");
check(bwFlushedTotal(W2), 0, "w2 flushed starts at 0");
check(bwWriteByte(W2, 65), 0, "w2 write-byte on a full writer returns 0");
checkBytes(readBytes(w2Buf, 5), [104, 101, 108, 108, 111], "w2 buffer holds hello");

const D2 = makeDst(2);
check(bwFlushTo(W2, D2, 2), 2, "w2 partial flush returns 2");
checkBytes(readBytes(D2, 2), [104, 101], "w2 partial flush writes he");
check(bwLen(W2), 3, "w2 len is 3 after partial flush");
check(bwRemaining(W2), 2, "w2 remaining is 2 after partial flush");
check(bwFlushedTotal(W2), 2, "w2 flushed is 2 after partial flush");
checkBytes(readBytes(w2Buf, 3), [108, 108, 111], "w2 shifts llo down after partial flush");

check(bwWriteBytes(W2, srcHex.ptr, 3), 2, "w2 write-bytes truncates to remaining");
check(bwLen(W2), 5, "w2 len is 5 after refill");
check(bwRemaining(W2), 0, "w2 remaining is 0 after refill");
checkBytes(readBytes(w2Buf, 5), [108, 108, 111, 88, 89], "w2 buffer holds llo plus XY");
check(bwWriteBytes(W2, srcHex.ptr, 3), 0, "w2 write-bytes on a full writer returns 0");

const D3 = makeDst(5);
check(bwFlushTo(W2, D3, 5), 5, "w2 full flush returns 5");
checkBytes(readBytes(D3, 5), [108, 108, 111, 88, 89], "w2 full flush writes lloXY");
check(bwLen(W2), 0, "w2 len is 0 after full flush");
check(bwRemaining(W2), 5, "w2 remaining is 5 after full flush");
check(bwFlushedTotal(W2), 7, "w2 flushed total is 7 after partial plus full flush");
check(bwWriteBytes(W2, srcHex.ptr, 0), 0, "w2 write-bytes with zero length returns 0");
check(bwLen(W2), 0, "w2 len stays 0 after zero length write-bytes");

// write-bytes truncates when the source is longer than the whole buffer.
const W3 = bwNew(3);
check(bwWriteBytes(W3, srcAlpha.ptr, 6), 3, "w3 write-bytes truncates at capacity");
check(bwLen(W3), 3, "w3 len is 3 after truncated write-bytes");
const D4 = makeDst(4);
fillBytes(D4, 4, 170);
check(bwFlushTo(W3, D4, 4), 3, "w3 flush returns 3");
checkBytes(readBytes(D4, 4), [97, 98, 99, 170], "w3 flush writes abc only");
check(bwFlushedTotal(W3), 3, "w3 flushed is 3");

// A one byte writer accepts exactly one byte before reporting full.
const W4 = bwNew(1);
check(bwWriteByte(W4, 65), 1, "w4 first write-byte appends");
check(bwWriteByte(W4, 66), 0, "w4 second write-byte overflows");
const D5 = makeDst(1);
check(bwFlushTo(W4, D5, 1), 1, "w4 flush returns 1");
check(memGet(D5), 65, "w4 flush wrote A");
check(bwFlushedTotal(W4), 1, "w4 flushed is 1");

// ---------------------------------------------------------------------------------------
// buf-reader: peek, read-byte, read-bytes, read-line, empty line, no trailing newline
// ---------------------------------------------------------------------------------------

const RA = brNew(srcS.ptr, srcS.len);
check(brRemaining(RA), 21, "ra remaining starts at 21");
check(brPeekByte(RA), 104, "ra peek at start is h");
check(brRemaining(RA), 21, "ra peek does not advance");
check(brReadByte(RA), 104, "ra read-byte is h");
check(brRemaining(RA), 20, "ra remaining is 20 after h");
check(brReadByte(RA), 101, "ra read-byte is e");
check(brRemaining(RA), 19, "ra remaining is 19 after e");
check(brPeekByte(RA), 108, "ra peek is l");
check(brRemaining(RA), 19, "ra peek still does not advance");

const D6 = makeDst(8);
fillBytes(D6, 8, 170);
check(brReadBytes(RA, D6, 2), 2, "ra read-bytes returns 2");
checkBytes(readBytes(D6, 2), [108, 108], "ra read-bytes copies ll");
check(memGet(D6 + 2), 170, "ra read-bytes leaves the byte past count untouched");
check(brRemaining(RA), 17, "ra remaining is 17 after read-bytes");
check(brReadByte(RA), 111, "ra read-byte is o");
check(brRemaining(RA), 16, "ra remaining is 16 after o");

const L1 = makeDst(16);
fillBytes(L1, 16, 170);
check(brReadLine(RA, L1, 16), 0, "ra read-line at newline returns 0");
check(memGet(L1), 170, "ra empty line writes no byte at the head");
check(memGet(L1 + 15), 170, "ra empty line writes no byte at the tail");
check(brRemaining(RA), 15, "ra remaining is 15 after empty line newline is consumed");

const L2 = makeDst(16);
check(brReadLine(RA, L2, 16), 5, "ra read-line returns 5 for world");
checkBytes(readBytes(L2, 5), [119, 111, 114, 108, 100], "ra read-line copies world");
check(brRemaining(RA), 9, "ra remaining is 9 after world");
check(brPeekByte(RA), 10, "ra peek sees the second empty line newline");

const L3 = makeDst(16);
check(brReadLine(RA, L3, 16), 0, "ra read-line returns 0 for the blank second line");
check(brRemaining(RA), 8, "ra remaining is 8 after the blank second line");

const L4 = makeDst(16);
check(brReadLine(RA, L4, 16), 8, "ra read-line returns 8 for lastline without trailing newline");
checkBytes(readBytes(L4, 8), [108, 97, 115, 116, 108, 105, 110, 101], "ra read-line copies lastline");
check(brRemaining(RA), 0, "ra remaining is 0 at EOF");
check(brPeekByte(RA), -1, "ra peek at EOF returns -1");
check(brReadByte(RA), -1, "ra read-byte at EOF returns -1");
check(brReadBytes(RA, D6, 4), 0, "ra read-bytes at EOF returns 0");
check(brReadLine(RA, L4, 16), -1, "ra read-line at EOF returns -1");

// read-bytes respects dst-cap smaller than the remaining source.
const RB = brNew(srcS.ptr, srcS.len);
check(brRemaining(RB), 21, "rb remaining starts at 21");
const D7 = makeDst(8);
check(brReadBytes(RB, D7, 0), 0, "rb read-bytes with cap 0 returns 0");
check(brRemaining(RB), 21, "rb read-bytes with cap 0 leaves position");
check(brReadBytes(RB, D7, 4), 4, "rb read-bytes cap 4 returns 4");
checkBytes(readBytes(D7, 4), [104, 101, 108, 108], "rb read-bytes copies hell");
check(brRemaining(RB), 17, "rb remaining is 17 after hell");
check(brReadBytes(RB, D7, 2), 2, "rb read-bytes cap 2 returns 2");
checkBytes(readBytes(D7, 2), [111, 10], "rb read-bytes copies o and newline");
check(brRemaining(RB), 15, "rb remaining is 15 after o and newline");
check(brPeekByte(RB), 119, "rb peek sees w");

// read-line stops at dst-cap without consuming the newline, and resumes cleanly.
const RC = brNew(srcT.ptr, srcT.len);
check(brRemaining(RC), 11, "rc remaining starts at 11");
const L5 = makeDst(12);
fillBytes(L5, 12, 170);
check(brReadLine(RC, L5, 3), 3, "rc read-line with cap 3 returns 3");
checkBytes(readBytes(L5, 3), [97, 98, 99], "rc read-line cap 3 copies abc");
check(brRemaining(RC), 8, "rc remaining is 8 after abc");
check(brPeekByte(RC), 100, "rc peek sees d because the newline was not consumed");
check(brReadLine(RC, L5, 10), 3, "rc read-line resumes and returns 3 for def");
checkBytes(readBytes(L5, 3), [100, 101, 102], "rc read-line resume copies def");
check(brRemaining(RC), 4, "rc remaining is 4 after def");
check(brReadLine(RC, L5, 0), 0, "rc read-line with cap 0 returns 0");
check(brRemaining(RC), 4, "rc read-line with cap 0 leaves input");
check(brPeekByte(RC), 103, "rc peek sees g after cap 0 line");
check(brReadLine(RC, L5, 10), 3, "rc read-line copies the final line and consumes its newline");
checkBytes(readBytes(L5, 3), [103, 104, 105], "rc read-line copies ghi");
check(brRemaining(RC), 0, "rc remaining is 0 after ghi");
check(brReadLine(RC, L5, 10), -1, "rc read-line at EOF returns -1");

// A source that is exactly one newline yields one empty line and then EOF.
const RE = brNew(srcEL.ptr, 1);
check(brRemaining(RE), 1, "re remaining starts at 1");
const LE = makeDst(4);
fillBytes(LE, 4, 170);
check(brReadLine(RE, LE, 4), 0, "re read-line on a bare newline returns 0");
check(memGet(LE), 170, "re read-line writes no byte for a bare newline");
check(brRemaining(RE), 0, "re remaining is 0 after the bare newline");
check(brReadLine(RE, LE, 4), -1, "re read-line after the bare newline returns -1");

// Unsigned bytes 0..255 survive read-byte and peek-byte without sign extension.
const RU = brNew(srcU.ptr, 6);
check(brRemaining(RU), 6, "ru remaining starts at 6");
for (let i = 0; i < 6; i += 1) {
  check(brPeekByte(RU), SRC_U[i], "ru peek unsigned byte " + String(i));
  check(brReadByte(RU), SRC_U[i], "ru read unsigned byte " + String(i));
}
check(brRemaining(RU), 0, "ru remaining is 0 after all bytes");
check(brPeekByte(RU), -1, "ru peek at EOF returns -1");
check(brReadByte(RU), -1, "ru read-byte at EOF returns -1");

// ---------------------------------------------------------------------------------------
// documented traps
// ---------------------------------------------------------------------------------------

expectTrap(() => bwNew(0), "bw-new(0) traps");
expectTrap(() => bwNew(-1), "bw-new(-1) traps");
expectTrap(() => bwNew(-1000), "bw-new(-1000) traps");

const WT = bwNew(4);
check(bwWriteByte(WT, 65), 1, "trap probe writer accepts A");
const trapScratch = makeDst(8);
fillBytes(trapScratch, 8, 170);

expectTrap(() => bwWriteBytes(WT, srcHex.ptr, -1), "bw-write-bytes negative length traps");
check(bwLen(WT), 1, "failed bw-write-bytes leaves len unchanged");
check(bwFlushedTotal(WT), 0, "failed bw-write-bytes leaves flushed unchanged");

expectTrap(() => bwFlushTo(WT, trapScratch, -1), "bw-flush-to negative dst-cap traps");
check(bwLen(WT), 1, "failed bw-flush-to leaves len unchanged");
check(bwFlushedTotal(WT), 0, "failed bw-flush-to leaves flushed unchanged");
check(memGet(trapScratch), 170, "failed bw-flush-to leaves destination untouched");

expectTrap(() => brNew(srcS.ptr, -1), "br-new negative length traps");

const RT = brNew(srcS.ptr, srcS.len);
expectTrap(() => brReadBytes(RT, trapScratch, -1), "br-read-bytes negative dst-cap traps");
check(brRemaining(RT), 21, "failed br-read-bytes leaves remaining unchanged");
check(memGet(trapScratch), 170, "failed br-read-bytes leaves destination untouched");

expectTrap(() => brReadLine(RT, trapScratch, -1), "br-read-line negative dst-cap traps");
check(brRemaining(RT), 21, "failed br-read-line leaves remaining unchanged");
check(memGet(trapScratch), 170, "failed br-read-line leaves destination untouched");

console.log("WASM stdlib bufio exec tests passed: " + assertions + " assertions");
