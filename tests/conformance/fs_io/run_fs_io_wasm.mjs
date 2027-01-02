// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of tests/conformance/fs_io/fs_io_demo.drg
// end-to-end against a host embedding implementing the 11 env.fs_* imports (#184).

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";
const wasmPath = path.join(dir, "fs_io_demo.wasm");

const IO_OK = 0;
const IO_NOTFOUND = 1;
const IO_EXISTS = 2;
const IO_DENIED = 3;
const IO_BADF = 5;
const IO_INVAL = 6;
const IO_RANGE = 8;
const IO_NOTDIR = 9;
const IO_ISDIR = 10;
const IO_NOTEMPTY = 11;
const IO_NAMETOOLONG = 12;
const IO_TOOMANY = 13;
const IO_IO = 14;
const IO_OOB = 18;

const O_READ = 1;
const O_WRITE = 2;
const O_APPEND = 4;
const O_CREATE = 8;
const O_TRUNCATE = 16;
const O_EXCLUSIVE = 32;
const O_DIRECTORY = 64;
const O_MASK = 127;

const SEEK_SET = 0;
const SEEK_CUR = 1;
const SEEK_END = 2;

const RM_FILE = 0;
const RM_RECURSIVE = 1;

const MAX_HANDLES = 64;
const FIRST_HANDLE = 4;
const PATH_MAX = 4096;

let assertions = 0;
function fail(msg) {
  console.error("FAIL: " + msg);
  process.exit(1);
}
function check(actual, expected, label) {
  assertions += 1;
  if (actual !== expected) {
    fail(label + ": expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual));
  }
}

const bytes = fs.readFileSync(wasmPath);
const module = new WebAssembly.Module(bytes);

const expectedImports = [
  "env.fs_open",
  "env.fs_read",
  "env.fs_write",
  "env.fs_seek",
  "env.fs_flush",
  "env.fs_close",
  "env.fs_stat",
  "env.fs_mkdir",
  "env.fs_readdir",
  "env.fs_rename",
  "env.fs_remove",
];
const actualImports = WebAssembly.Module.imports(module).map((e) => e.module + "." + e.name);
check(actualImports.join(","), expectedImports.join(","),
      "Import section has all 11 env.fs_* imports in canonical order");

const slots = Array.from({ length: MAX_HANDLES }, () => ({
  gen: 0,
  inUse: false,
  isDir: false,
  flags: 0,
  fd: -1,
  pos: 0,
  entries: [],
  entryIdx: 0,
}));

function makeHandle(slot, gen) {
  return ((gen & 0x01ffffff) << 6) | (slot & 0x3f);
}
function lookupSlot(word) {
  if (word <= 0) return null;
  const idx = word & 0x3f;
  const gen = (word >>> 6) & 0x01ffffff;
  if (idx < FIRST_HANDLE || idx >= MAX_HANDLES) return null;
  const s = slots[idx];
  if (!s.inUse || s.gen !== gen) return null;
  return { idx, s };
}
function allocSlot() {
  for (let i = FIRST_HANDLE; i < MAX_HANDLES; i += 1) {
    if (!slots[i].inUse) return i;
  }
  return -1;
}

function mapErrno(err) {
  const code = err && err.code;
  if (code === "ENOENT" || code === "ENXIO") return IO_NOTFOUND;
  if (code === "EEXIST") return IO_EXISTS;
  if (code === "EACCES" || code === "EPERM") return IO_DENIED;
  if (code === "EBADF") return IO_BADF;
  if (code === "EINVAL") return IO_INVAL;
  if (code === "ENOTDIR") return IO_NOTDIR;
  if (code === "EISDIR") return IO_ISDIR;
  if (code === "ENOTEMPTY") return IO_NOTEMPTY;
  if (code === "ENAMETOOLONG") return IO_NAMETOOLONG;
  if (code === "EMFILE" || code === "ENFILE") return IO_TOOMANY;
  return IO_IO;
}

let memory = null;
function inBounds(ptr, len) {
  return ptr >= 0 && len >= 0 && ptr + len <= memory.buffer.byteLength;
}
function memView() {
  return new Uint8Array(memory.buffer);
}
function writeI32(ptr, val) {
  new DataView(memory.buffer).setInt32(ptr, val, true);
}
function readI32(ptr) {
  return new DataView(memory.buffer).getInt32(ptr, true);
}
function copyPath(ptr, len) {
  if (len === 0) return { err: IO_INVAL };
  if (len > PATH_MAX) return { err: IO_NAMETOOLONG };
  const slice = memView().subarray(ptr, ptr + len);
  for (let i = 0; i < slice.length; i += 1) {
    if (slice[i] === 0) return { err: IO_INVAL };
  }
  return { err: IO_OK, value: path.join(dir, Buffer.from(slice).toString("utf8")) };
}

const env = {
  fs_open(pathPtr, pathLen, flags, resPtr) {
    if (!inBounds(resPtr, 4) || !inBounds(pathPtr, pathLen)) return IO_OOB;
    const p = copyPath(pathPtr, pathLen);
    if (p.err !== IO_OK) { writeI32(resPtr, 0); return p.err; }
    if ((flags & ~O_MASK) !== 0 || (flags & (O_READ | O_WRITE)) === 0) {
      writeI32(resPtr, 0); return IO_INVAL;
    }
    if ((flags & O_TRUNCATE) !== 0 && (flags & O_WRITE) === 0) {
      writeI32(resPtr, 0); return IO_INVAL;
    }
    if ((flags & O_EXCLUSIVE) !== 0 && (flags & O_CREATE) === 0) {
      writeI32(resPtr, 0); return IO_INVAL;
    }
    const idx = allocSlot();
    if (idx < 0) { writeI32(resPtr, 0); return IO_TOOMANY; }
    const s = slots[idx];
    if ((flags & O_DIRECTORY) !== 0) {
      if ((flags & (O_WRITE | O_APPEND | O_CREATE | O_TRUNCATE | O_EXCLUSIVE)) !== 0) {
        writeI32(resPtr, 0); return IO_INVAL;
      }
      try {
        const list = fs.readdirSync(p.value).filter((n) => n !== "." && n !== "..");
        s.inUse = true; s.isDir = true; s.flags = flags; s.fd = -1;
        s.entries = list; s.entryIdx = 0;
        writeI32(resPtr, makeHandle(idx, s.gen));
        return IO_OK;
      } catch (e) {
        writeI32(resPtr, 0); return mapErrno(e);
      }
    }
    let oflags = 0;
    if ((flags & O_READ) && (flags & O_WRITE)) oflags |= fs.constants.O_RDWR;
    else if (flags & O_WRITE) oflags |= fs.constants.O_WRONLY;
    else oflags |= fs.constants.O_RDONLY;
    if (flags & O_APPEND) oflags |= fs.constants.O_APPEND;
    if (flags & O_CREATE) oflags |= fs.constants.O_CREAT;
    if (flags & O_TRUNCATE) oflags |= fs.constants.O_TRUNC;
    if (flags & O_EXCLUSIVE) oflags |= fs.constants.O_EXCL;
    try {
      const fd = fs.openSync(p.value, oflags, 0o644);
      s.inUse = true; s.isDir = false; s.flags = flags; s.fd = fd; s.pos = 0;
      writeI32(resPtr, makeHandle(idx, s.gen));
      return IO_OK;
    } catch (e) {
      writeI32(resPtr, 0); return mapErrno(e);
    }
  },
  fs_read(handle, outPtr, outCap, resPtr) {
    if (!inBounds(resPtr, 4) || !inBounds(outPtr, outCap)) return IO_OOB;
    if (handle === 2 || handle === 3) { writeI32(resPtr, 0); return IO_BADF; }
    if (handle === 1) { writeI32(resPtr, 0); return IO_OK; }
    const hit = lookupSlot(handle);
    if (!hit || hit.s.isDir || (hit.s.flags & O_READ) === 0) {
      writeI32(resPtr, 0); return IO_BADF;
    }
    if (outCap === 0) { writeI32(resPtr, 0); return IO_OK; }
    try {
      const tmp = Buffer.alloc(outCap);
      const got = fs.readSync(hit.s.fd, tmp, 0, outCap, hit.s.pos);
      memView().set(tmp.subarray(0, got), outPtr);
      hit.s.pos += got;
      writeI32(resPtr, got);
      return IO_OK;
    } catch (e) {
      writeI32(resPtr, 0); return mapErrno(e);
    }
  },
  fs_write(handle, dataPtr, dataLen, resPtr) {
    if (!inBounds(resPtr, 4) || !inBounds(dataPtr, dataLen)) return IO_OOB;
    if (handle === 1) { writeI32(resPtr, 0); return IO_BADF; }
    if (handle === 2 || handle === 3) {
      writeI32(resPtr, dataLen);
      return IO_OK;
    }
    const hit = lookupSlot(handle);
    if (!hit || hit.s.isDir || (hit.s.flags & O_WRITE) === 0) {
      writeI32(resPtr, 0); return IO_BADF;
    }
    if (dataLen === 0) { writeI32(resPtr, 0); return IO_OK; }
    try {
      const buf = Buffer.from(memView().subarray(dataPtr, dataPtr + dataLen));
      let writePos = hit.s.pos;
      if (hit.s.flags & O_APPEND) {
        writePos = fs.fstatSync(hit.s.fd).size;
      }
      const put = fs.writeSync(hit.s.fd, buf, 0, dataLen, writePos);
      hit.s.pos = writePos + put;
      writeI32(resPtr, put);
      return IO_OK;
    } catch (e) {
      writeI32(resPtr, 0); return mapErrno(e);
    }
  },
  fs_seek(handle, off, whence, resPtr) {
    if (!inBounds(resPtr, 4)) return IO_OOB;
    if (handle === 1 || handle === 2 || handle === 3) {
      writeI32(resPtr, 0); return IO_RANGE;
    }
    const hit = lookupSlot(handle);
    if (!hit || hit.s.isDir) { writeI32(resPtr, 0); return IO_BADF; }
    let base = 0;
    if (whence === SEEK_SET) base = 0;
    else if (whence === SEEK_CUR) base = hit.s.pos;
    else if (whence === SEEK_END) {
      try { base = fs.fstatSync(hit.s.fd).size; } catch (e) { writeI32(resPtr, 0); return mapErrno(e); }
    } else { writeI32(resPtr, 0); return IO_INVAL; }
    const target = base + off;
    if (target < 0) { writeI32(resPtr, 0); return IO_RANGE; }
    hit.s.pos = target;
    writeI32(resPtr, target);
    return IO_OK;
  },
  fs_flush(handle) {
    if (handle === 1 || handle === 2 || handle === 3) return IO_OK;
    const hit = lookupSlot(handle);
    if (!hit || hit.s.isDir) return IO_BADF;
    if ((hit.s.flags & O_WRITE) === 0) return IO_OK;
    try { fs.fsyncSync(hit.s.fd); return IO_OK; } catch (e) { return mapErrno(e); }
  },
  fs_close(handle) {
    if (handle === 1 || handle === 2 || handle === 3) return IO_BADF;
    const hit = lookupSlot(handle);
    if (!hit) return IO_BADF;
    if (!hit.s.isDir) {
      try { fs.closeSync(hit.s.fd); } catch (e) { /* release slot */ }
    }
    hit.s.inUse = false; hit.s.isDir = false; hit.s.flags = 0; hit.s.fd = -1;
    hit.s.entries = []; hit.s.entryIdx = 0;
    hit.s.gen = (hit.s.gen + 1) & 0x01ffffff;
    return IO_OK;
  },
  fs_stat(pathPtr, pathLen, resPtr) {
    if (!inBounds(resPtr, 24) || !inBounds(pathPtr, pathLen)) return IO_OOB;
    const p = copyPath(pathPtr, pathLen);
    if (p.err !== IO_OK) { memView().fill(0, resPtr, resPtr + 24); return p.err; }
    try {
      const st = fs.statSync(p.value);
      const kind = st.isFile() ? 0 : st.isDirectory() ? 1 : 2;
      const mode = ((st.mode & 0o400) ? 1 : 0) | ((st.mode & 0o200) ? 2 : 0) | ((st.mode & 0o100) ? 4 : 0);
      const mtime = Math.floor(st.mtimeMs / 1000);
      writeI32(resPtr + 0, kind);
      writeI32(resPtr + 4, st.size & 0xffffffff);
      writeI32(resPtr + 8, Math.floor(st.size / 4294967296));
      writeI32(resPtr + 12, mode);
      writeI32(resPtr + 16, mtime & 0xffffffff);
      writeI32(resPtr + 20, Math.floor(mtime / 4294967296));
      return IO_OK;
    } catch (e) {
      memView().fill(0, resPtr, resPtr + 24);
      return mapErrno(e);
    }
  },
  fs_mkdir(pathPtr, pathLen, mode) {
    if (!inBounds(pathPtr, pathLen)) return IO_OOB;
    const p = copyPath(pathPtr, pathLen);
    if (p.err !== IO_OK) return p.err;
    let pm = 0o755;
    if ((mode & 7) !== 0) {
      pm = ((mode & 1) ? 0o444 : 0) | ((mode & 2) ? 0o200 : 0) | ((mode & 4) ? 0o111 : 0);
    }
    try { fs.mkdirSync(p.value, { mode: pm }); return IO_OK; } catch (e) { return mapErrno(e); }
  },
  fs_readdir(dirHandle, outPtr, outCap, resPtr) {
    if (!inBounds(resPtr, 4) || !inBounds(outPtr, outCap)) return IO_OOB;
    const hit = lookupSlot(dirHandle);
    if (!hit || !hit.s.isDir) { writeI32(resPtr, 0); return IO_BADF; }
    if (hit.s.entryIdx >= hit.s.entries.length) { writeI32(resPtr, 0); return IO_OK; }
    const name = Buffer.from(hit.s.entries[hit.s.entryIdx], "utf8");
    if (name.length > outCap) { writeI32(resPtr, 0); return IO_RANGE; }
    memView().set(name, outPtr);
    writeI32(resPtr, name.length);
    hit.s.entryIdx += 1;
    return IO_OK;
  },
  fs_rename(oldPtr, oldLen, newPtr, newLen) {
    if (!inBounds(oldPtr, oldLen) || !inBounds(newPtr, newLen)) return IO_OOB;
    const po = copyPath(oldPtr, oldLen);
    if (po.err !== IO_OK) return po.err;
    const pn = copyPath(newPtr, newLen);
    if (pn.err !== IO_OK) return pn.err;
    if (!fs.existsSync(po.value)) return IO_NOTFOUND;
    try {
      if (fs.existsSync(pn.value) && fs.statSync(pn.value).isDirectory()) return IO_EXISTS;
      fs.renameSync(po.value, pn.value);
      return IO_OK;
    } catch (e) {
      return mapErrno(e);
    }
  },
  fs_remove(pathPtr, pathLen, flags) {
    if (!inBounds(pathPtr, pathLen)) return IO_OOB;
    const p = copyPath(pathPtr, pathLen);
    if (p.err !== IO_OK) return p.err;
    if (flags === RM_RECURSIVE) {
      try { fs.rmSync(p.value, { recursive: true, force: false }); return IO_OK; } catch (e) { return mapErrno(e); }
    }
    if (flags !== RM_FILE) return IO_INVAL;
    try {
      const st = fs.statSync(p.value);
      if (st.isDirectory()) fs.rmdirSync(p.value);
      else fs.unlinkSync(p.value);
      return IO_OK;
    } catch (e) {
      return mapErrno(e);
    }
  },
};

const { instance } = await WebAssembly.instantiate(bytes, { env });
const api = instance.exports;
memory = api.memory;
if (!memory) fail("module exports no memory");

function putStr(ptr, str) {
  const b = Buffer.from(str, "utf8");
  for (let i = 0; i < b.length; i += 1) {
    api["mem-put-byte"](ptr + i, b[i]);
  }
  return b.length;
}

const pRoot = api["mem-alloc"](128);
const pA = api["mem-alloc"](128);
const pB = api["mem-alloc"](128);
const res = api["mem-alloc"](32);
const buf = api["mem-alloc"](256);

const root = "drg_fs_io_wasm_root";
const streamFile = root + "/stream.txt";
const appendFile = root + "/append.txt";
const renamed = root + "/renamed.txt";
const subDir = root + "/sub";
const subFile = root + "/sub/item.txt";

const lRoot = putStr(pRoot, root);
api["op-remove"](pRoot, lRoot, RM_RECURSIVE);

check(api["op-mkdir"](pRoot, lRoot, 7), IO_OK, "mkdir root");
check(api["op-mkdir"](pRoot, lRoot, 7), IO_EXISTS, "mkdir existing root");

let lA = putStr(pA, streamFile);
check(api["op-open"](pA, lA, O_READ | O_WRITE | O_CREATE | O_TRUNCATE, res), IO_OK, "first open");
const h0 = readI32(res);
check(h0, 4, "first handle is 4");
check(api["op-close"](h0), IO_OK, "close handle 4");
check(api["op-close"](h0), IO_BADF, "double close");
check(api["op-open"](pA, lA, O_READ, res), IO_OK, "reopen slot 4");
const hReused = readI32(res);
check(hReused !== h0, true, "reused slot bumps generation");
check(api["op-read"](h0, buf, 8, res), IO_BADF, "stale handle rejected");
check(api["op-close"](hReused), IO_OK, "close reused");

check(api["stream-demo"](pA, lA), 597, "stream-demo summary");

let lB = putStr(pB, appendFile);
check(api["op-open"](pB, lB, O_READ | O_WRITE | O_CREATE | O_TRUNCATE | O_APPEND, res), IO_OK, "open append");
const ha = readI32(res);
putStr(buf, "ab");
check(api["op-write"](ha, buf, 2, res), IO_OK, "append write 1");
check(api["op-seek"](ha, 0, SEEK_SET, res), IO_OK, "seek 0 before append");
putStr(buf, "cd");
check(api["op-write"](ha, buf, 2, res), IO_OK, "append write 2");
check(api["op-seek"](ha, 0, SEEK_SET, res), IO_OK, "seek 0 to read");
check(api["op-read"](ha, buf, 16, res), IO_OK, "read appended");
check(readI32(res), 4, "append byte count");
check(Buffer.from(memView().subarray(buf, buf + 4)).toString("utf8"), "abcd", "append content");
check(api["op-close"](ha), IO_OK, "close append");

check(api["op-stat"](pB, lB, res), IO_OK, "stat file");
check(readI32(res + 0), 0, "stat file kind");
check(readI32(res + 4), 4, "stat file size");

lA = putStr(pA, subDir);
check(api["op-mkdir"](pA, lA, 7), IO_OK, "mkdir sub");
lA = putStr(pA, subFile);
check(api["op-open"](pA, lA, O_WRITE | O_CREATE | O_EXCLUSIVE, res), IO_OK, "open excl");
check(api["op-close"](readI32(res)), IO_OK, "close excl");
check(api["op-open"](pA, lA, O_WRITE | O_CREATE | O_EXCLUSIVE, res), IO_EXISTS, "open excl exists");

check(api["op-open"](pRoot, lRoot, O_READ | O_DIRECTORY, res), IO_OK, "open dir");
const dh = readI32(res);
check(api["op-read"](dh, buf, 4, res), IO_BADF, "read on dir");
check(api["op-readdir"](dh, buf, 1, res), IO_RANGE, "readdir tiny buf");
const entries = [];
while (true) {
  check(api["op-readdir"](dh, buf, 63, res), IO_OK, "readdir ok");
  const n = readI32(res);
  if (n === 0) break;
  entries.push(Buffer.from(memView().subarray(buf, buf + n)).toString("utf8"));
}
check(api["op-close"](dh), IO_OK, "close dir");
entries.sort();
check(entries.join(","), "append.txt,stream.txt,sub", "sorted directory listing");

lA = putStr(pA, appendFile);
lB = putStr(pB, renamed);
check(api["op-rename"](pA, lA, pB, lB), IO_OK, "rename file");
check(api["op-stat"](pA, lA, res), IO_NOTFOUND, "old path gone");
lA = putStr(pA, subDir);
check(api["op-rename"](pB, lB, pA, lA), IO_EXISTS, "rename over dir");

check(api["op-remove"](pA, lA, RM_FILE), IO_NOTEMPTY, "non-empty dir remove");
check(api["op-close"](2), IO_BADF, "close stdout");
check(api["op-flush"](2), IO_OK, "flush stdout");
check(api["op-seek"](1, 0, 0, res), IO_RANGE, "seek stdin");
check(api["op-open"](-1, 4, O_READ, res), IO_OOB, "oob path");
check(api["op-stat"](pB, PATH_MAX + 1, res), IO_NAMETOOLONG, "nametoolong");

const openHandles = [];
for (let i = 0; i < MAX_HANDLES - FIRST_HANDLE; i += 1) {
  check(api["op-open"](pB, lB, O_READ, res), IO_OK, "exhaust open " + i);
  openHandles.push(readI32(res));
}
check(api["op-open"](pB, lB, O_READ, res), IO_TOOMANY, "toomany");
check(readI32(res), 0, "toomany zeroes res");
for (const h of openHandles) {
  check(api["op-close"](h), IO_OK, "close exhausted handle");
}

check(api["op-remove"](pRoot, lRoot, RM_RECURSIVE), IO_OK, "recursive remove");
check(api["op-stat"](pRoot, lRoot, res), IO_NOTFOUND, "root gone");

console.log("WASM fs_io conformance tests passed: " + assertions + " assertions");
