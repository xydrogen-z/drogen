// SPDX-License-Identifier: AGPL-3.0-or-later

// Differential and determinism conformance harness for the self-hosted Core IR checker and
// WebAssembly emitter (issue #109, docs/SELF_HOSTING.md milestones M2 and M3).
//
// Usage:
//   node tests/conformance/run_selfhost_stage2.mjs [<artifact-dir>] [<c-runner>]
//        [--cli <drogen>]
//
// <artifact-dir> holds reader.wasm, checker.wasm, and wasm.wasm and defaults to
// build/selfhost. <c-runner> is the compiled tests/conformance/run_selfhost_stage2_c99.c
// binary; when it is given its stdout lines are compared with the lines this script
// computes from the WebAssembly pipeline. --cli names the stage-0 drogen CLI used as the
// bootstrap oracle; without it the script looks at $DROGEN_CLI, build/drogen.exe,
// build/drogen, and /tmp/drogen in that order.
//
// The inputs are, in this order:
//   1. the positive fixtures pos-add, pos-branch, pos-call and the negative fixtures
//      neg-type-mismatch, neg-pure-io, neg-unbound;
//   2. the inline cases INLINE_CASES below, which pin pure let/arithmetic, comparison and
//      if, i64 arithmetic, and the effect diagnostics for print-i32 without io, i32.div-s
//      without panic, mem-load-i32 without alloc, and a call arity mismatch.
//
// For one positive input the harness runs selfhost/reader.drg -> selfhost/checker.drg ->
// selfhost/wasm.drg twice in fresh WebAssembly instances, requires the checker status to
// be 0, requires WebAssembly.validate to accept the emitted bytes, executes the emitted
// module and compares every result with the stage-0 SBCL-compiled module on the same
// arguments, and requires the two runs to be byte-identical and SHA-256 identical. For one
// negative input it requires the checker status to equal the numeric part of the stage-0
// diagnostic code, and its diagnostic line and column to equal the stage-0 span start.
//
// Memory map inside the single 64 KiB page of docs/ABI.md section 3.3:
//   0x0000 - 0x7FFF   reader arena (node table and decoded payloads)
//   0x8000 - 0x9FFF   source input buffer (8192 bytes)
//   0xA000 - 0xDFFF   emitted WebAssembly output buffer (16384 bytes)
//   0xE000 - 0xEFFF   checker function and scope tables
//   0xF000 - 0xFBFF   emitter function table and scratch buffers
//   0xFC00 - 0xFCFF   emitter context (selfhost/wasm.drg)
//   0xFD00 - 0xFDFF   checker context (selfhost/checker.drg)
//   0xFE00 - 0xFE0F   printer context (selfhost/printer.drg)
//   0xFF00 - 0xFF6B   reader context (selfhost/reader.drg)

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..");

const IN = 0x8000;
const OUT = 0xa000;
const CAP = 16384;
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
    fail(label + ": expected " + expected.length + " bytes, got " + actual.length);
  }
}

const FIXTURES = [
  "tests/conformance/fixtures/pos-add.drg",
  "tests/conformance/fixtures/pos-branch.drg",
  "tests/conformance/fixtures/pos-call.drg",
  "tests/conformance/fixtures/neg-type-mismatch.drg",
  "tests/conformance/fixtures/neg-pure-io.drg",
  "tests/conformance/fixtures/neg-unbound.drg",
];

const INLINE_CASES = [
  ["case/letadd", `(ir-module example/letadd
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn calc
      (params (a i32) (b i32))
      (ret i32)
      (effects pure)
      (locals (t i32))
      (body
        (let t i32 (i32.add a b))
        (return t))))
  (exports (calc)))
`],
  ["case/lt", `(ir-module example/lt
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn min
      (params (a i32) (b i32))
      (ret i32)
      (effects pure)
      (locals (c bool))
      (body
        (let c bool (i32.lt-s a b))
        (if c
          (then
            (return a))
          (else
            (return b))))))
  (exports (min)))
`],
  ["case/i64", `(ir-module example/i64
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn inc
      (params (x i64))
      (ret i64)
      (effects pure)
      (locals)
      (body
        (return (i64.add x 1i64)))))
  (exports (inc)))
`],
  ["case/io", `(ir-module example/io
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn shout
      (params (n i32))
      (ret unit)
      (effects pure)
      (locals)
      (body
        (print-i32 n)
        (return #unit))))
  (exports))
`],
  ["case/panic", `(ir-module example/panic
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn divide
      (params (a i32) (b i32))
      (ret i32)
      (effects pure)
      (locals)
      (body
        (return (i32.div-s a b)))))
  (exports))
`],
  ["case/alloc", `(ir-module example/alloc
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn fetch
      (params (addr i32))
      (ret i32)
      (effects pure)
      (locals)
      (body
        (return (mem-load-i32 addr)))))
  (exports))
`],
  ["case/arity", `(ir-module example/arity
  (version "0.1")
  (imports)
  (globals)
  (types)
  (fns
    (ir-fn helper
      (params (x i32))
      (ret i32)
      (effects pure)
      (locals)
      (body
        (return x)))
    (ir-fn main
      (params)
      (ret i32)
      (effects pure)
      (locals)
      (body
        (return (call helper 1i32 2i32)))))
  (exports))
`],
];

// Execution vectors per positive input, mirrored for the C99 runner which only compares
// emitted bytes. Arguments and results are plain numbers except i64 which uses BigInt.
const RUN_VECTORS = {
  "tests/conformance/fixtures/pos-add.drg": {
    exportName: "add",
    calls: [[3, 4], [123, -5], [0, 0]],
  },
  "tests/conformance/fixtures/pos-branch.drg": {
    exportName: "max",
    calls: [[1, 10, 20], [0, 10, 20], [1, -3, 7]],
  },
  "tests/conformance/fixtures/pos-call.drg": {
    exportName: "entry",
    calls: [[0], [42], [-7]],
  },
  "case/letadd": {
    exportName: "calc",
    calls: [[3, 4], [-5, 9]],
  },
  "case/lt": {
    exportName: "min",
    calls: [[3, 4], [9, 4], [-1, -2]],
  },
  "case/i64": {
    exportName: "inc",
    calls: [[0n], [41n], [-1n]],
  },
};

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

function loadModule(bytes, label) {
  try {
    return new WebAssembly.Module(bytes);
  } catch (error) {
    fail("cannot compile " + label + ": " + error.message);
  }
  return null;
}

function runPipeline(modules, source) {
  const reader = new WebAssembly.Instance(modules.reader, {}).exports;
  for (let i = 0; i < source.length; i += 1) {
    reader["sh-poke"](IN + i, source[i]);
  }
  reader["sh-read-init"]();
  const readStatus = reader["sh-read-source"](IN, source.length);
  if (readStatus !== 0) {
    return {
      readStatus,
      checkStatus: 0,
      diagLine: reader["sh-diag-line"](),
      diagCol: reader["sh-diag-col"](),
      bytes: null,
    };
  }
  const checker = new WebAssembly.Instance(modules.checker, {}).exports;
  for (let addr = 0; addr < PAGE; addr += 1) {
    checker["sh-check-poke"](addr, reader["sh-peek"](addr));
  }
  checker["sh-check-bind"](reader["sh-node-table"](), reader["sh-root-head"](), IN);
  const checkStatus = checker["sh-check-module"]();
  const diagLine = checker["sh-check-diag-line"]();
  const diagCol = checker["sh-check-diag-col"]();
  if (checkStatus !== 0) {
    return { readStatus, checkStatus, diagLine, diagCol, bytes: null };
  }
  const emitter = new WebAssembly.Instance(modules.wasm, {}).exports;
  for (let addr = 0; addr < PAGE; addr += 1) {
    emitter["sh-wasm-poke"](addr, reader["sh-peek"](addr));
  }
  emitter["sh-wasm-bind"](reader["sh-node-table"](), reader["sh-root-head"](), IN);
  const written = emitter["sh-wasm-emit"](OUT, CAP);
  if (written < 0) {
    fail("selfhost emitter returned " + written);
  }
  const bytes = Buffer.alloc(written);
  for (let i = 0; i < written; i += 1) {
    bytes[i] = emitter["sh-wasm-peek"](OUT + i);
  }
  return { readStatus, checkStatus, diagLine, diagCol, bytes };
}

function hexOf(bytes) {
  let text = "";
  for (let i = 0; i < bytes.length; i += 1) {
    text += bytes[i].toString(16).padStart(2, "0");
  }
  return text;
}

function sha256Of(bytes) {
  return crypto.createHash("sha256").update(bytes).digest("hex");
}

function resultLine(name, result) {
  if (result.readStatus !== 0) {
    return name + "|err|reader=" + result.readStatus + "|code=0|line=" +
      result.diagLine + "|col=" + result.diagCol;
  }
  if (result.checkStatus !== 0) {
    return name + "|err|reader=0|code=" + result.checkStatus + "|line=" +
      result.diagLine + "|col=" + result.diagCol;
  }
  return name + "|ok|reader=0|code=0|line=0|col=0|wasm=" + hexOf(result.bytes);
}

function invoke(bytes, exportName, args) {
  const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes), {});
  return instance.exports[exportName](...args);
}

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

const modules = {
  reader: loadModule(fs.readFileSync(path.join(artifactDir, "reader.wasm")), "reader.wasm"),
  checker: loadModule(fs.readFileSync(path.join(artifactDir, "checker.wasm")), "checker.wasm"),
  wasm: loadModule(fs.readFileSync(path.join(artifactDir, "wasm.wasm")), "wasm.wasm"),
};

const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "drogen-selfhost-stage2-"));
const lines = [];

function runInput(name, source, absPath, expectedPath, relArg) {
  const first = runPipeline(modules, source);
  const second = runPipeline(modules, source);
  check(first.readStatus, 0, name + " reader status");
  check(second.readStatus, 0, name + " second reader status");
  const line = resultLine(name, first);
  check(resultLine(name, second), line, name + " two selfhost runs agree");
  if (first.bytes !== null) {
    check(second.bytes !== null, true, name + " second run emitted bytes");
    checkBytes(second.bytes, first.bytes, name + " selfhost run determinism");
    check(sha256Of(second.bytes), sha256Of(first.bytes), name + " selfhost run sha256");
  }

  // Stage-0 oracle: build a positive input and compare execution, or read the diagnostic
  // code and span start of a negative input.
  const stage0Build = runCli(cli, ["build", absPath, "--target", "wasm", "--no-cache",
    "-o", path.join(tempDir, name.replace(/[^a-z0-9]/gi, "_") + ".wasm")]);
  if (stage0Build.status === 0) {
    check(first.checkStatus, 0, name + " selfhost checker status");
    check(first.bytes !== null, true, name + " selfhost emitted bytes");
    check(WebAssembly.validate(first.bytes), true, name + " WebAssembly.validate");
    const stage0Bytes = fs.readFileSync(path.join(tempDir,
      name.replace(/[^a-z0-9]/gi, "_") + ".wasm"));
    const vectors = RUN_VECTORS[name];
    check(vectors !== undefined, true, name + " run vectors present");
    for (const args of vectors.calls) {
      const mine = invoke(first.bytes, vectors.exportName, args);
      const theirs = invoke(stage0Bytes, vectors.exportName, args);
      check(String(mine), String(theirs), name + " output for " + args.join(","));
    }
  } else {
    const checked = runCli(cli, ["check", absPath, "--diag-format", "json"]);
    let envelope;
    try {
      envelope = JSON.parse(checked.stdout.toString("utf8"));
    } catch (error) {
      fail("bootstrap check output for " + name + " is not JSON: " + error.message);
    }
    const diagnostic = envelope.diagnostics[0];
    if (!diagnostic) fail("bootstrap reported no diagnostic for " + name);
    const codeText = diagnostic.code;
    assertions += 1;
    if (!/^DRG-E300[1-4]$/.test(codeText)) {
      fail("unexpected checker diagnostic code " + codeText + " for " + name);
    }
    if (expectedPath && fs.existsSync(expectedPath)) {
      check(codeText, fs.readFileSync(expectedPath, "utf8").trim(), name + " .expected code");
    }
    const wanted = Number(codeText.slice(5));
    check(first.checkStatus, wanted, name + " diagnostic code");
    check(first.diagLine, diagnostic.span.line_start, name + " diagnostic line");
    check(first.diagCol, diagnostic.span.col_start, name + " diagnostic col");
    check(first.bytes, null, name + " rejected input emits no wasm");
  }
  lines.push(line);
}

try {
  for (const rel of FIXTURES) {
    const abs = path.join(repo, rel);
    const source = fs.readFileSync(abs);
    runInput(rel, source, abs, abs.replace(/\.drg$/, ".expected"), rel);
  }
  for (let i = 0; i < INLINE_CASES.length; i += 1) {
    const [name, text] = INLINE_CASES[i];
    const source = Buffer.from(text, "utf8");
    const abs = path.join(tempDir, "inline_" + i + ".drg");
    fs.writeFileSync(abs, source);
    runInput(name, source, abs, null, name);
  }

  if (cRunner !== null) {
    const run = spawnSync(cRunner, [repo].concat(FIXTURES), { maxBuffer: 1 << 24 });
    if (run.status !== 0) {
      const detail = run.stderr ? run.stderr.toString("utf8") : String(run.error);
      fail("C99 runner " + cRunner + " exited with status " + run.status + "\n" + detail);
    }
    const cLines = run.stdout.toString("utf8").split(/\r?\n/).filter((line) => line !== "");
    check(cLines.length, lines.length, "C99 runner result line count");
    for (let i = 0; i < lines.length; i += 1) {
      check(cLines[i], lines[i], "Wasm-vs-C99 result line for " + lines[i].split("|")[0]);
    }
  }
} finally {
  fs.rmSync(tempDir, { recursive: true, force: true });
}

for (const line of lines) {
  console.log(line);
}
console.log("SELFHOST stage2 conformance passed: " + assertions + " assertions, " +
  lines.length + " inputs" + (cRunner === null ? "" : ", Wasm and C99 agree"));
