// SPDX-License-Identifier: AGPL-3.0-or-later

// Differential conformance harness for the stage-1 self-hosted reader and printer (issue
// #108, docs/SELF_HOSTING.md milestone M1).
//
// Usage:
//   node tests/conformance/run_selfhost_reader_printer.mjs [<artifact-dir>] [<c-runner>]
//        [--cli <drogen>]
//
// <artifact-dir> holds the emitted reader.wasm and printer.wasm and defaults to
// build/selfhost. <c-runner> is the compiled
// tests/conformance/run_selfhost_reader_printer_c99.c binary; when it is given its stdout
// lines are compared with the lines this script computes, exactly like the Wasm-vs-C99
// oracle of tests/conformance/run_differential.mjs. --cli names the stage-0 drogen CLI
// used as the bootstrap oracle; without it the script looks at $DROGEN_CLI,
// build/drogen.exe, build/drogen, and /tmp/drogen in that order.
//
// The inputs are, in this order:
//
//   1. every tests/conformance/fixtures/*.drg fixture in sorted order, then
//      examples/math_utils.drg, examples/loops.drg, and stdlib/core.drg, read from the
//      repository;
//   2. the token parity vectors CASES and BYTE_CASES below, which cover every reader
//      diagnostic DRG-E1001 .. DRG-E1006 and every literal, comment, and symbol spelling
//      the reader accepts. They are written to a temporary directory so the stage-0 CLI
//      can be asked for their canonical text or diagnostic.
//
// For one input the script
//
//   1. runs the stage-0 CLI `format` on the input. A zero exit gives the expected
//      canonical bytes; a non-zero exit gives the expected first diagnostic from `check
//      --diag-format json`, and a sibling <file>.expected pins the code text as well.
//   2. writes the input bytes into reader.wasm at 0xA000, runs sh-read-init(0xFF00) and
//      sh-read-source(0xA000, len), and compares the returned status and the diagnostic
//      code, line, column, and byte offset of sh-diag-* with the bootstrap.
//   3. on a successful read copies the whole 64 KiB page into printer.wasm (sh-peek and
//      sh-print-poke), binds the node table, the root head, and the source address with
//      sh-print-bind, runs sh-print-program(0xE000, 6144), and requires the printed bytes
//      to equal the stage-0 `format` output byte for byte.
//   4. re-reads the printed bytes at 0xC000 with the same reader instance (no
//      sh-read-init, so the first node table survives), compares the two trees node by
//      node (kind, payload bytes, first-child, next-sibling, root head, root count), and
//      re-prints the second tree to require identical output bytes.
//
// Memory map used by the harness, inside the single 64 KiB page of docs/ABI.md section 3.3:
//
//   0x0000 - 0x9FFF   arena (node tables and decoded payloads)
//   0xA000 - 0xBFFF   input buffer of the first read (8192 bytes)
//   0xC000 - 0xDFFF   input buffer of the round-trip read (8192 bytes)
//   0xE000 - 0xF7FF   output buffer of the printer (6144 bytes)
//   0xFE00 - 0xFE0F   printer binding cells (see selfhost/printer.drg)
//   0xFF00 - 0xFF67   reader context block (see selfhost/reader.drg)
//
// One result line is produced per input:
//
//   <name>|ok|nodes=<n>|roots=<r>|rt=<0|1>|idem=<0|1>|<hex of the printed bytes>
//   <name>|err|code=<c>|line=<l>|col=<k>|byte=<b>
//
// The same lines, the same memory map, the same token parity vectors, and the same checks
// live in tests/conformance/run_selfhost_reader_printer_c99.c, so the two backends are
// pinned to one behaviour.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..");

const IN = 0xa000;
const IN2 = 0xc000;
const OUT = 0xe000;
const CAP = 6144;
const PAGE = 65536;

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
  if (actual.length !== expected.length || Buffer.compare(actual, expected) !== 0) {
    fail(label + ": expected " + expected.length + " bytes, got " + actual.length +
      "\n  expected: " + JSON.stringify(expected.toString("utf8").slice(0, 160)) +
      "\n  actual  : " + JSON.stringify(actual.toString("utf8").slice(0, 160)));
  }
}

// ---------------------------------------------------------------------------------------
// Token parity vectors, mirrored in tests/conformance/run_selfhost_reader_printer_c99.c
// ---------------------------------------------------------------------------------------

const CASES = [
  ["empty", ""],
  ["atom", "foo"],
  ["dotted", "(i32.add x 1i32)"],
  ["qualified", "(mod/fn a)"],
  ["qualified-three", "(a/b/c a)"],
  ["punct", "(-> !)"],
  ["keyword", "(:a :b-c)"],
  ["bool-unit", "(#t #f #unit)"],
  ["bytes", "(#b[0 1 255] #b[])"],
  ["bytes-leading-zero", "#b[007 0]"],
  ["ints", "(0i32 -0i32 -2147483648i32 2147483647i32 -9223372036854775808i64" +
    " 9223372036854775807i64 4294967295u32 18446744073709551615u64)"],
  ["floats", "(1.5f64 2.0f32 -3.0e-2f64 1.0E+10f32 0.0f64 -0.0f64)"],
  ["strings", '("a b" "q\\"b\\\\c" "t\\tn\\nr\\r" "" "\\u{41}" "\\u{1f600}")'],
  ["brackets", "([a] [[b []]] (c [d]))"],
  ["comments", ";; lead\n(a ;; tail\n b)\n;; end"],
  ["deep", "(".repeat(12) + "x" + ")".repeat(12)],
  ["whitespace", "(\r\n\ta  \f b)"],
  ["underscore", "(_ _a a_b-c.d)"],
  ["unicode-string", "(x \"caf\u00e9\")"],
  ["err-unmatched-open", "(a b"],
  ["err-unmatched-bracket", "[a b"],
  ["err-unmatched-close", "a)"],
  ["err-unmatched-bracket-close", "a]"],
  ["err-mismatch", "(a]"],
  ["err-mismatch-reverse", "[a)"],
  ["err-unterminated-string", "(a \"bc"],
  ["err-unterminated-escape", "\"abc\\"],
  ["err-bad-escape", "\"a\\qb\""],
  ["err-unicode-no-brace", "\"\\u0041\""],
  ["err-unicode-empty", "\"\\u{}\""],
  ["err-unicode-long", "\"\\u{1234567}\""],
  ["err-unicode-range", "\"\\u{110000}\""],
  ["err-unicode-surrogate", "\"\\u{D800}\""],
  ["err-unicode-unterminated", "\"\\u{41"],
  ["err-bare-int", "(return 42)"],
  ["err-leading-zero", "007i32"],
  ["err-int-range", "2147483648i32"],
  ["err-int-range-neg", "-2147483649i32"],
  ["err-unsigned-negative", "-1u32"],
  ["err-u64-overflow", "18446744073709551616u64"],
  ["err-float-no-tail", "1.f64"],
  ["err-float-no-expo", "1.0ef64"],
  ["err-float-no-dot", "5f32"],
  ["err-single-semicolon", "(a ; b\n)"],
  ["err-quote", "'(a b)"],
  ["err-comma", "(a ,b)"],
  ["err-hash-unknown", "#(1 2)"],
  ["err-hash-b-no-bracket", "#b 1"],
  ["err-hash-eof", "#"],
  ["err-byte-value", "#b[256]"],
  ["err-byte-token", "#b[abc]"],
  ["err-byte-unterminated", "#b[1 2"],
  ["err-keyword-missing", ":"],
  ["err-keyword-bad", ":Foo"],
  ["err-symbol-uppercase", "(Foo)"],
  ["err-symbol-trailing-dash", "(foo-)"],
  ["err-symbol-trailing-dot", "(foo.)"],
  ["err-symbol-double-dash", "(a--b)"],
  ["err-symbol-double-dot", "(a..b)"],
  ["err-symbol-three-slashes", "(a/b/c/d)"],
  ["err-symbol-empty-segment", "(a//b)"],
  ["err-symbol-no-prefix", "(/b)"],
  ["err-symbol-leading-dot", "(.a)"],
];

// Raw byte vectors: byte sequences that are not valid UTF-8 at all. The stage-0 CLI reads
// a source file with a UTF-8 external format and refuses these files with exit code 2
// before the reader sees them, so their expectation is stated here instead of being asked
// of the CLI. Both values are the first diagnostic of the stage-0 reader entry point
// read-source-bytes of src/reader/reader.lisp for the same octets, with the sorting rule
// of (byte-start, byte-end, code) applied.
const BYTE_CASES = [
  ["err-invalid-utf8", [0x28, 0x22, 0x61, 0xff, 0x62, 0x22, 0x29], 1001, 1, 4, 3],
  ["err-invalid-utf8-truncated", [0x28, 0x22, 0xe2, 0x82, 0x22, 0x29], 1001, 1, 3, 2],
];

// ---------------------------------------------------------------------------------------
// Inputs and bootstrap oracle
// ---------------------------------------------------------------------------------------

function fixtureInputs() {
  const fixtureDir = path.join(repo, "tests", "conformance", "fixtures");
  const fixtures = fs.readdirSync(fixtureDir)
    .filter((name) => name.endsWith(".drg"))
    .sort()
    .map((name) => "tests/conformance/fixtures/" + name);
  return fixtures.concat(["examples/math_utils.drg", "examples/loops.drg", "stdlib/core.drg"]);
}

function resolveCli(flag) {
  const candidates = [];
  if (flag) candidates.push(flag);
  if (process.env.DROGEN_CLI) candidates.push(process.env.DROGEN_CLI);
  candidates.push("build/drogen.exe", "build/drogen", "/tmp/drogen");
  for (const candidate of candidates) {
    const full = path.isAbsolute(candidate) ? candidate : path.join(repo, candidate);
    if (fs.existsSync(full)) return full;
  }
  fail("no stage-0 drogen CLI found; pass --cli <path> or set DROGEN_CLI");
  return "";
}

function runCli(cli, args) {
  const result = spawnSync(cli, args, { maxBuffer: 1 << 24 });
  return {
    status: result.status,
    stdout: result.stdout === undefined ? Buffer.alloc(0) : result.stdout,
    stderr: result.stderr === undefined ? Buffer.alloc(0) : result.stderr,
  };
}

function bootstrapOracle(cli, abs, expectedPath) {
  const formatted = runCli(cli, ["format", abs]);
  if (formatted.status === 0) {
    return { ok: true, bytes: formatted.stdout };
  }
  const checked = runCli(cli, ["check", abs, "--diag-format", "json"]);
  let envelope;
  try {
    envelope = JSON.parse(checked.stdout.toString("utf8"));
  } catch (error) {
    fail("bootstrap check output for " + abs + " is not JSON: " + error.message);
  }
  const diagnostic = envelope.diagnostics[0];
  if (!diagnostic || diagnostic.stage !== "reader") {
    fail("bootstrap did not report a reader diagnostic for " + abs);
  }
  const codeText = diagnostic.code;
  assertions += 1;
  if (!/^DRG-E100[1-6]$/.test(codeText)) {
    fail("unexpected reader diagnostic code " + codeText + " for " + abs);
  }
  if (expectedPath && fs.existsSync(expectedPath)) {
    const wanted = fs.readFileSync(expectedPath, "utf8").trim();
    check(codeText, wanted, abs + " sibling .expected code");
  }
  return {
    ok: false,
    code: Number(codeText.slice(5)),
    line: diagnostic.span.line_start,
    col: diagnostic.span.col_start,
    byte: diagnostic.span.byte_start,
  };
}

// ---------------------------------------------------------------------------------------
// Wasm driver
// ---------------------------------------------------------------------------------------

function loadInstance(bytes, label) {
  try {
    return new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports;
  } catch (error) {
    fail("cannot instantiate " + label + ": " + error.message);
  }
  return null;
}

function stageSource(reader, at, source) {
  for (let i = 0; i < source.length; i += 1) {
    reader["sh-poke"](at + i, source[i]);
  }
}

function printWith(reader, printer) {
  for (let addr = 0; addr < PAGE; addr += 1) {
    printer["sh-print-poke"](addr, reader["sh-peek"](addr));
  }
  printer["sh-print-bind"](reader["sh-node-table"](), reader["sh-root-head"](), IN);
  const written = printer["sh-print-program"](OUT, CAP);
  if (written < 0) return { written, bytes: Buffer.alloc(0) };
  const bytes = Buffer.alloc(written);
  for (let i = 0; i < written; i += 1) {
    bytes[i] = printer["sh-print-peek"](OUT + i);
  }
  return { written, bytes };
}

function hexOf(bytes) {
  let text = "";
  for (let i = 0; i < bytes.length; i += 1) {
    text += bytes[i].toString(16).padStart(2, "0");
  }
  return text;
}

// The structural identity of a tree: for every node its kind, its payload bytes, its first
// child, and its next sibling, plus the root head and the root count. Spans and line
// numbers are left out on purpose: the printed text is canonically spaced, so a re-read
// tree has different offsets but must have the same structure and payloads.
function treeDigest(reader) {
  const count = reader["sh-node-count"]();
  const parts = [reader["sh-root-head"](), reader["sh-root-count"](), count];
  for (let i = 0; i < count; i += 1) {
    const ptr = reader["sh-node-payload-ptr"](i);
    const len = reader["sh-node-payload-len"](i);
    const payload = [];
    for (let k = 0; k < len; k += 1) {
      payload.push(reader["sh-peek"](ptr + k));
    }
    parts.push(reader["sh-node-kind"](i));
    parts.push(reader["sh-node-first-child"](i));
    parts.push(reader["sh-node-next-sibling"](i));
    parts.push(payload.join(","));
  }
  return parts.join(";");
}

function wasmCase(name, source, expect, reader, printer) {
  stageSource(reader, IN, source);
  reader["sh-read-init"]();
  const status = reader["sh-read-source"](IN, source.length);
  if (!expect.ok) {
    check(status, expect.code, name + " reader status");
    check(reader["sh-diag-code"](), expect.code, name + " sh-diag-code");
    check(reader["sh-diag-line"](), expect.line, name + " sh-diag-line");
    check(reader["sh-diag-col"](), expect.col, name + " sh-diag-col");
    check(reader["sh-diag-byte"](), expect.byte, name + " sh-diag-byte");
    return name + "|err|code=" + expect.code + "|line=" + expect.line + "|col=" + expect.col +
      "|byte=" + expect.byte;
  }
  check(status, 0, name + " reader status");
  check(reader["sh-diag-code"](), 0, name + " sh-diag-code");
  const nodes = reader["sh-node-count"]();
  const roots = reader["sh-root-count"]();
  const first = treeDigest(reader);

  const printed = printWith(reader, printer);
  check(printed.written, expect.bytes.length, name + " printed length");
  checkBytes(printed.bytes, expect.bytes, name + " printed bytes");

  // Round trip: read the printed bytes again in the same instance without sh-read-init, so
  // the first node table is still intact and both trees can be compared.
  stageSource(reader, IN2, printed.bytes);
  const again = reader["sh-read-source"](IN2, printed.bytes.length);
  check(again, 0, name + " round-trip status");
  const second = treeDigest(reader);
  const rt = second === first ? 1 : 0;
  check(rt, 1, name + " round-trip tree equality");

  const reprinted = printWith(reader, printer);
  check(reprinted.written, printed.bytes.length, name + " re-printed length");
  checkBytes(reprinted.bytes, printed.bytes, name + " re-printed bytes");
  const idem = reprinted.bytes.equals(printed.bytes) ? 1 : 0;
  check(idem, 1, name + " printed idempotence");

  return name + "|ok|nodes=" + nodes + "|roots=" + roots + "|rt=" + rt + "|idem=" + idem +
    "|" + hexOf(printed.bytes);
}

// ---------------------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------------------

function parseArgs(argv) {
  const rest = [];
  let cli = null;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--cli") {
      cli = argv[i + 1];
      i += 1;
    } else {
      rest.push(argv[i]);
    }
  }
  return { rest, cli };
}

const { rest, cli: cliFlag } = parseArgs(process.argv.slice(2));
const artifactDir = path.resolve(repo, rest[0] || "build/selfhost");
const cRunner = rest[1] ? path.resolve(repo, rest[1]) : null;
const cli = resolveCli(cliFlag);

const readerBytes = fs.readFileSync(path.join(artifactDir, "reader.wasm"));
const printerBytes = fs.readFileSync(path.join(artifactDir, "printer.wasm"));
const reader = loadInstance(readerBytes, "reader.wasm");
const printer = loadInstance(printerBytes, "printer.wasm");

const inputs = [];
const lines = [];

for (const rel of fixtureInputs()) {
  const abs = path.join(repo, rel);
  const source = fs.readFileSync(abs);
  const expect = bootstrapOracle(cli, abs, abs.replace(/\.drg$/, ".expected"));
  inputs.push(rel);
  lines.push(wasmCase(rel, source, expect, reader, printer));
}

const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "drogen-selfhost-"));
try {
  for (let i = 0; i < CASES.length; i += 1) {
    const [token, text] = CASES[i];
    const source = Buffer.from(text, "utf8");
    const abs = path.join(tempDir, "case_" + i + ".drg");
    fs.writeFileSync(abs, source);
    const expect = bootstrapOracle(cli, abs, null);
    inputs.push(token);
    lines.push(wasmCase("case/" + token, source, expect, reader, printer));
  }
  for (const [token, bytes, code, line, col, byte] of BYTE_CASES) {
    const expect = { ok: false, code, line, col, byte };
    inputs.push(token);
    lines.push(wasmCase("case/" + token, Buffer.from(bytes), expect, reader, printer));
  }
} finally {
  fs.rmSync(tempDir, { recursive: true, force: true });
}

if (cRunner !== null) {
  const run = spawnSync(cRunner, [repo].concat(fixtureInputs()), { maxBuffer: 1 << 24 });
  if (run.status !== 0) {
    fail("C99 runner " + cRunner + " exited with status " + run.status + "\n" +
      run.stderr.toString("utf8"));
  }
  // The C99 runner writes LF line endings; a Windows text mode stdout may put CR before
  // each LF, so the line split accepts both forms and drops the carriage return.
  const cLines = run.stdout.toString("utf8").split(/\r?\n/).filter((line) => line !== "");
  check(cLines.length, lines.length, "C99 runner result line count");
  for (let i = 0; i < lines.length; i += 1) {
    check(cLines[i], lines[i], "Wasm-vs-C99 result line for " + lines[i].split("|")[0]);
  }
}

for (const line of lines) {
  console.log(line);
}
console.log("SELFHOST reader/printer conformance passed: " + assertions + " assertions, " +
  lines.length + " inputs" + (cRunner === null ? "" : ", Wasm and C99 agree"));
