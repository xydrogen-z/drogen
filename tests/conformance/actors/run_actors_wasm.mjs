// SPDX-License-Identifier: AGPL-3.0-or-later
// Node.js Wasm executor and C99 parity harness for isolated-arena actors (#187).

import fs from 'node:fs';

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error('usage: node run_actors_wasm.mjs <actors_demo.wasm>');
  process.exit(2);
}

const bytes = fs.readFileSync(wasmPath);
const mod = new WebAssembly.Module(bytes);

// Verify zero host imports for scheduling, zero threads, zero shared memory (AC-5).
const imports = WebAssembly.Module.imports(mod);
if (imports.length !== 0) {
  console.error(`ERROR: expected 0 Wasm imports, found ${imports.length}:`, imports);
  process.exit(1);
}

const EVENTS = [
  'spawn', 'run', 'yield', 'block', 'wake', 'send',
  'recv', 'close', 'stop', 'term', 'trap', 'quiet',
];

const SCHED_BASE = 57344;  // 0xE000
const TRACE_BASE = 59520;  // 0xE880

function runFresh(seed = 0, fuel = 65536, trace = 1) {
  const inst = new WebAssembly.Instance(mod, {});
  const mem = inst.exports.memory;
  if (!mem) {
    console.error('ERROR: module must export memory');
    process.exit(1);
  }
  const view = new DataView(mem.buffer);
  // Trigger lazy init via chan_len? Actually run a demo after setting init fields:
  // Zero 0x8000..0xFFFF and write initialized scheduler header.
  new Uint8Array(mem.buffer, 32768, 32768).fill(0);
  view.setInt32(SCHED_BASE + 0, 1, true);     // initialized = 1
  view.setInt32(SCHED_BASE + 4, 0, true);     // current_actor = 0
  view.setInt32(SCHED_BASE + 8, fuel, true);  // fuel
  view.setInt32(SCHED_BASE + 12, 1024, true); // quantum
  view.setInt32(SCHED_BASE + 16, seed, true); // seed
  view.setInt32(SCHED_BASE + 20, 0, true);    // step
  view.setInt32(SCHED_BASE + 24, 0, true);    // rq_head
  view.setInt32(SCHED_BASE + 28, 0, true);    // rq_len
  view.setInt32(SCHED_BASE + 32, 0, true);    // rq_dirty
  view.setInt32(SCHED_BASE + 36, 0, true);    // last_err
  view.setInt32(SCHED_BASE + 40, trace, true);// trace_enabled
  view.setInt32(SCHED_BASE + 44, 0, true);    // trace_count
  view.setInt32(SCHED_BASE + 48, 3, true);    // entry_count = 3
  return { inst, view };
}

function dumpTrace(view) {
  const count = view.getInt32(SCHED_BASE + 44, true);
  for (let i = 0; i < count; i++) {
    const base = TRACE_BASE + i * 20;
    const step = view.getInt32(base + 0, true);
    const evFlags = view.getInt32(base + 4, true);
    const actor = view.getInt32(base + 8, true);
    const fuel = view.getInt32(base + 12, true);
    const val = view.getInt32(base + 16, true);
    const name = EVENTS[evFlags & 0xff] ?? 'quiet';
    const hasVal = (evFlags & 0x100) !== 0;
    console.log(`${step} ${name} ${actor} ${fuel} ${hasVal ? val : '-'}`);
  }
}

{
  const { inst, view } = runFresh(0, 65536, 1);
  const r = inst.exports['demo-channel']();
  console.log(`channel=${r}`);
  console.log('TRACE channel');
  dumpTrace(view);
}
{
  const { inst, view } = runFresh(0, 65536, 1);
  const r = inst.exports['demo-spawn-join']();
  console.log(`spawn_join=${r}`);
  console.log('TRACE spawn_join');
  dumpTrace(view);
}
{
  const { inst, view } = runFresh(0, 65536, 1);
  const r = inst.exports['demo-multi-yield']();
  console.log(`multi_yield_s0=${r}`);
  console.log('TRACE multi_yield_s0');
  dumpTrace(view);
}
{
  const { inst, view } = runFresh(2, 65536, 1);
  const r = inst.exports['demo-multi-yield']();
  console.log(`multi_yield_s2=${r}`);
  console.log('TRACE multi_yield_s2');
  dumpTrace(view);
}
{
  const { inst, view } = runFresh(0, 65536, 1);
  const r = inst.exports['demo-deadlock']();
  console.log(`deadlock=${r}`);
  console.log('TRACE deadlock');
  dumpTrace(view);
}
{
  const { inst, view } = runFresh(0, 2, 1);
  inst.exports['demo-multi-yield']();
  console.log(`fuel_exhausted_last_err=${view.getInt32(SCHED_BASE + 36, true)}`);
}
{
  const { inst } = runFresh(0, 65536, 0);
  const r = inst.exports['demo-limit']();
  console.log(`limit=${r}`);
}
