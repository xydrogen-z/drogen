// SPDX-License-Identifier: AGPL-3.0-or-later

// Wasm oracle driver for tests/conformance/native_elf64/native_demo.drg.

import fs from "node:fs";

const wasmPath = process.argv[2];
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, {});
const ex = instance.exports;

console.log(ex["add2"](17, 25));
console.log(ex["safe-div"](-43, 5));
console.log(ex["safe-rem"](-2147483648, -1));
console.log(ex["shift-mix"](-16, 34));
console.log(ex["sum-to"](10));
console.log(ex["mem-roundtrip"](64, -123456));
console.log(ex["mem-byte"](80, 0x1AB) >>> 0);
console.log(ex["point-dot"](128, 3, 4));
console.log(ex["bump"](5));
console.log(ex["bump"](7));
console.log(ex["via-indirect"](21));
