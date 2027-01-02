/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Drogen C99 native backend runtime header (v0.1 MVP).
 *
 * Cleanroom original work. No third-party source, tables, or runtime code.
 *
 * The emitted translation unit of the C99 backend includes this header for two things:
 *
 *   1. Wrapping two's complement integer helpers, so that signed overflow never happens in
 *      the generated code and the emitter never relies on host undefined behaviour.
 *   2. The drg_trap helper, the single point where generated code reports a trap.
 *
 * Every helper is `static inline`, so a project that compiles several generated units in
 * one link step has no duplicate symbols. Every helper also carries DRG_MAYBE_UNUSED, so
 * compiling with -Wall -Wextra -Werror never fails on an unused helper.
 */

#ifndef DROGEN_RT_H
#define DROGEN_RT_H

/* The fs and env shims of issue #75 reach the host through fopen and getenv, which the
 * Microsoft CRT marks deprecated in favour of its own non portable *_s variants. Defining
 * this macro before the first system header keeps the portable spelling clean there, while
 * a strict ISO C99 compiler elsewhere needs nothing at all. */
#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include <stdint.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

#if defined(__GNUC__) || defined(__clang__)
#define DRG_MAYBE_UNUSED __attribute__((unused))
#else
#define DRG_MAYBE_UNUSED
#endif

/* ---------------------------------------------------------------------------------------
 * Trap
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline void drg_trap(const char *msg) {
  fprintf(stderr, "drogen trap: %s\n", msg == NULL ? "trap" : msg);
  abort();
}

/* ---------------------------------------------------------------------------------------
 * Growable linear memory (issue #107)
 *
 * A generated unit reaches linear memory only through the drg_mem_store_* and
 * drg_mem_load_* helpers, so a unit that never uses the memory primitives of Core IR never
 * touches the buffer. Linear memory is a sequence of 64 KiB pages, exactly like the
 * WebAssembly linear memory the Wasm backend emits, and it starts at one page:
 *
 *   drg_mem_size_pages()  the page count the memory currently holds
 *   drg_mem_grow(delta)   the previous page count, or -1 when the request would pass the
 *                         configured ceiling drg_mem_max_pages or the host cannot get the
 *                         memory. A request that succeeds exposes new pages that are
 *                         zero filled, and a request that fails changes nothing.
 *
 * Every access is bounds checked against the current page count and traps through
 * drg_trap when the bytes it needs are not inside it, so an out of bounds access is
 * always a deterministic trap and never undefined behaviour. The transfer itself goes
 * through memcpy in both directions, so the emitter never performs an unaligned access
 * and never violates strict aliasing.
 *
 * The first page lives in a file scope buffer and drg_mem starts out pointing at it, so
 * drg_mem is a valid pointer from the very first statement of the program: a generated
 * unit, or a harness that indexes drg_mem directly, never sees a null pointer and never
 * needs a start-up hook. The first successful growth copies that page into a heap buffer
 * that later growth resizes with realloc.
 * ------------------------------------------------------------------------------------- */

#define DRG_PAGE_SIZE 65536u

/* The size of one page keeps its original name, so every unit and every harness that was
 * written against the single 64 KiB page of issue #54 keeps compiling. */
#define DRG_MEM_SIZE DRG_PAGE_SIZE

/* The default page ceiling is 16 pages, one MiB, which is the same ceiling the WebAssembly
 * emitter declares as the maximum of its Memory section. A unit may raise or lower it by
 * defining DRG_MEM_MAX_PAGES before it includes this header. */
#ifndef DRG_MEM_MAX_PAGES
#define DRG_MEM_MAX_PAGES 16u
#endif

/* The largest linear memory this configuration can address. */
#define DRG_MEM_BYTES ((size_t)DRG_PAGE_SIZE * (size_t)DRG_MEM_MAX_PAGES)

DRG_MAYBE_UNUSED static uint8_t drg_mem_page0[DRG_PAGE_SIZE];
DRG_MAYBE_UNUSED static uint8_t *drg_mem = drg_mem_page0;
DRG_MAYBE_UNUSED static uint32_t drg_mem_pages = 1u;
DRG_MAYBE_UNUSED static uint32_t drg_mem_max_pages = DRG_MEM_MAX_PAGES;

/* The byte size of the pages the memory currently holds. */
DRG_MAYBE_UNUSED static inline size_t drg_mem_bytes(void) {
  return (size_t)drg_mem_pages * (size_t)DRG_PAGE_SIZE;
}

/* The mem-pages primitive of issue #107: the current page count. */
DRG_MAYBE_UNUSED static inline int32_t drg_mem_size_pages(void) {
  return (int32_t)drg_mem_pages;
}

/* The mem-grow primitive of issue #107: grow the memory by delta_pages pages and return
 * the previous page count, or -1 when the request is negative, when it would pass the
 * configured ceiling, or when the host cannot allocate the pages. */
DRG_MAYBE_UNUSED static inline int32_t drg_mem_grow(int32_t delta_pages) {
  uint32_t prev = drg_mem_pages;
  uint32_t want;
  uint8_t *grown;
  if (delta_pages < 0) {
    return -1;
  }
  if (drg_mem_pages > drg_mem_max_pages) {
    return -1;
  }
  if ((uint32_t)delta_pages > drg_mem_max_pages - drg_mem_pages) {
    return -1;
  }
  want = prev + (uint32_t)delta_pages;
  if (want == prev) {
    return (int32_t)prev;
  }
  if (drg_mem == drg_mem_page0) {
    grown = (uint8_t *)calloc((size_t)want * (size_t)DRG_PAGE_SIZE, 1u);
    if (grown == NULL) {
      return -1;
    }
    memcpy(grown, drg_mem_page0, (size_t)DRG_PAGE_SIZE);
  } else {
    grown = (uint8_t *)realloc(drg_mem, (size_t)want * (size_t)DRG_PAGE_SIZE);
    if (grown == NULL) {
      return -1;
    }
    /* The pages this growth adds start out zero filled, the rule the WebAssembly memory.grow
     * instruction follows. */
    memset(grown + (size_t)prev * (size_t)DRG_PAGE_SIZE, 0,
           (size_t)(want - prev) * (size_t)DRG_PAGE_SIZE);
  }
  drg_mem = grown;
  drg_mem_pages = want;
  return (int32_t)prev;
}

/* The bump pointer of the deterministic arena of issue #66. Addresses 0..7 are the null
 * sentinel of docs/ABI.md, so the heap pointer starts at 8 and every allocation is eight
 * byte aligned inside the linear memory the memory primitives address. */

#define DRG_HEAP_BASE 8u

DRG_MAYBE_UNUSED static uint32_t drg_heap_ptr = DRG_HEAP_BASE;

/* The base of the allocatable region. It is DRG_HEAP_BASE for a module without static
 * data, and a module with literals raises it above the static data region at start-up
 * through its own module local init helper, so an arena allocation can never overwrite a
 * string or bytes literal. */

DRG_MAYBE_UNUSED static uint32_t drg_heap_base = DRG_HEAP_BASE;

DRG_MAYBE_UNUSED static inline void drg_mem_store_i32(int32_t addr, int32_t val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-i32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline int32_t drg_mem_load_i32(int32_t addr) {
  int32_t val = 0;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-i32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

/* The remaining widths of issue #65 follow the same shape as the i32 pair above: one
 * bounds check against the 64 KiB page, one memcpy in each direction, and the raw bit
 * pattern preserved for the float widths. The single byte pair carries a uint32_t value
 * at the Core IR surface, so the store writes the low eight bits and the load zero
 * extends the byte it reads into the range 0..255. */

DRG_MAYBE_UNUSED static inline void drg_mem_store_u32(int32_t addr, uint32_t val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-u32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u32(int32_t addr) {
  uint32_t val = 0u;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-u32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_i64(int32_t addr, int64_t val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-i64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline int64_t drg_mem_load_i64(int32_t addr) {
  int64_t val = 0;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-i64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u64(int32_t addr, uint64_t val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-u64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline uint64_t drg_mem_load_u64(int32_t addr) {
  uint64_t val = 0u;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-u64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f32(int32_t addr, float val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-f32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline float drg_mem_load_f32(int32_t addr) {
  float val = 0.0f;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-f32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f64(int32_t addr, double val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-f64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline double drg_mem_load_f64(int32_t addr) {
  double val = 0.0;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-f64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u8(int32_t addr, uint32_t val) {
  uint8_t byte = (uint8_t)(val & 0xFFu);
  if (addr < 0 || (size_t)addr + 1u > drg_mem_bytes()) {
    drg_trap("mem-store-u8 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &byte, 1u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u8(int32_t addr) {
  if (addr < 0 || (size_t)addr + 1u > drg_mem_bytes()) {
    drg_trap("mem-load-u8 OOB");
  }
  return (uint32_t)drg_mem[(size_t)addr];
}

/* ---------------------------------------------------------------------------------------
 * Capability gated io hooks (issue #74)
 *
 * The emitted translation unit reaches these five hooks only when the module declares the
 * io effect and carries the io capability token, so the set of hooks a unit touches can be
 * enumerated by scanning the generated text. Every hook writes one line to stdout and
 * returns, except drg_proc_exit, which terminates the host process with the exact code it
 * was handed:
 *
 *   drg_io_print_i32(v)   printf("%d\n") of the i32 value          (print-i32)
 *   drg_print_str(p, l)   the l bytes at offset p, then a newline  (print-str)
 *   drg_print_i64(v)      printf("%" PRId64 "\n") of the value     (print-i64)
 *   drg_print_f64(v)      printf("%.6f\n") of the value            (print-f64)
 *   drg_proc_exit(code)   exit((int)code)                          (proc-exit)
 *
 * drg_print_f64 always writes exactly six digits after the decimal point, which is the
 * same deterministic rendering the WebAssembly harness produces with toFixed(6).
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline void drg_io_print_i32(int32_t v) {
  printf("%d\n", (int)v);
}

DRG_MAYBE_UNUSED static inline void drg_print_str(int32_t ptr, int32_t len) {
  int32_t i;
  if (ptr < 0 || len < 0 || (size_t)ptr + (size_t)len > drg_mem_bytes()) {
    drg_trap("print-str OOB");
  }
  for (i = 0; i < len; i += 1) {
    fputc((int)drg_mem[(size_t)(ptr + i)], stdout);
  }
  fputc('\n', stdout);
}

DRG_MAYBE_UNUSED static inline void drg_print_i64(int64_t v) {
  printf("%" PRId64 "\n", v);
}

DRG_MAYBE_UNUSED static inline void drg_print_f64(double v) {
  printf("%.6f\n", v);
}

DRG_MAYBE_UNUSED static inline void drg_proc_exit(int32_t code) {
  exit((int)code);
}

/* ---------------------------------------------------------------------------------------
 * Capability gated fs and env host shims (issue #75)
 *
 * The five shims of docs/CAPABILITIES.md are the C99 side of the host boundary of issue
 * #75. Every shim returns the number of bytes it transferred, or -1 when the operation
 * failed or the resource does not exist, so a caller can react instead of trapping. A
 * buffer argument of the generated unit is one (offset, length) pair of word offsets into
 * the linear memory of the module, and every shim bounds checks its range against
 * drg_mem_bytes() before it reads or writes a single byte: an out of range pair is -1 and
 * never a trap, because the shim is the boundary where the host has to stay defensive.
 *
 *   drg_fs_read_file(p, l, out, cap)   the file at the l bytes at p, at most cap bytes
 *   drg_fs_write_file(p, l, d, n)      the n bytes at d, written to the file at p
 *   drg_env_argc()                     the number of host arguments
 *   drg_env_get_arg(i, out, cap)       the i-th host argument, at most cap bytes
 *   drg_env_get_var(p, l, out, cap)    the value of the variable named at p, at most cap
 *
 * The host argument vector is empty until the embedding program hands one over with
 * drg_set_argv(argc, argv), so a unit that is never given arguments reports argc 0 and
 * every env-get-arg of it returns -1. The path and variable name of a shim are copied
 * into a fixed host buffer of DRG_HOST_PATH_MAX bytes, so a name is never read past the
 * end of the linear memory it lives in.
 * ------------------------------------------------------------------------------------- */

#define DRG_HOST_PATH_MAX 4096

DRG_MAYBE_UNUSED static int drg_host_argc = 0;
DRG_MAYBE_UNUSED static char **drg_host_argv = NULL;

DRG_MAYBE_UNUSED static inline void drg_set_argv(int argc, char **argv) {
  drg_host_argc = argc;
  drg_host_argv = argv;
}

/* Copy the len bytes of linear memory at ptr into the host buffer out as a NUL terminated
 * string. Returns 1 on success and 0 when the range leaves the memory or does not fit. */
DRG_MAYBE_UNUSED static inline int drg_host_path_buffer(int32_t ptr, int32_t len, char *out,
                                                       size_t cap) {
  if (ptr < 0 || len < 0) {
    return 0;
  }
  if ((size_t)len + 1u > cap) {
    return 0;
  }
  if ((size_t)ptr + (size_t)len > drg_mem_bytes()) {
    return 0;
  }
  if (len > 0) {
    memcpy(out, &drg_mem[(size_t)ptr], (size_t)len);
  }
  out[(size_t)len] = '\0';
  return 1;
}

/* True when the out_ptr and out_cap pair names a byte range inside the linear memory. */
DRG_MAYBE_UNUSED static inline int drg_host_out_buffer(int32_t ptr, int32_t cap) {
  return !(ptr < 0 || cap < 0 || (size_t)ptr + (size_t)cap > drg_mem_bytes());
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_read_file(int32_t path_ptr, int32_t path_len,
                                                        int32_t out_ptr, int32_t out_cap) {
  char path[DRG_HOST_PATH_MAX];
  FILE *handle;
  size_t got;
  if (!drg_host_path_buffer(path_ptr, path_len, path, sizeof path)) {
    return -1;
  }
  if (!drg_host_out_buffer(out_ptr, out_cap)) {
    return -1;
  }
  handle = fopen(path, "rb");
  if (handle == NULL) {
    return -1;
  }
  got = fread(&drg_mem[(size_t)out_ptr], 1u, (size_t)out_cap, handle);
  fclose(handle);
  return (int32_t)got;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_write_file(int32_t path_ptr, int32_t path_len,
                                                         int32_t data_ptr, int32_t data_len) {
  char path[DRG_HOST_PATH_MAX];
  FILE *handle;
  size_t put;
  if (!drg_host_path_buffer(path_ptr, path_len, path, sizeof path)) {
    return -1;
  }
  if (data_ptr < 0 || data_len < 0 ||
      (size_t)data_ptr + (size_t)data_len > drg_mem_bytes()) {
    return -1;
  }
  handle = fopen(path, "wb");
  if (handle == NULL) {
    return -1;
  }
  put = 0u;
  if (data_len > 0) {
    put = fwrite(&drg_mem[(size_t)data_ptr], 1u, (size_t)data_len, handle);
  }
  if (fclose(handle) != 0) {
    return -1;
  }
  return (int32_t)put;
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_argc(void) {
  return (int32_t)drg_host_argc;
}

/* Copy min(strlen(value), cap) bytes of one host string into the linear memory at out_ptr.
 * Returns the number of bytes copied, or -1 when the range is outside the memory. */
DRG_MAYBE_UNUSED static inline int32_t drg_host_store_string(const char *value, int32_t out_ptr,
                                                            int32_t out_cap) {
  size_t len;
  size_t n;
  if (value == NULL || !drg_host_out_buffer(out_ptr, out_cap)) {
    return -1;
  }
  len = strlen(value);
  n = len < (size_t)out_cap ? len : (size_t)out_cap;
  if (n > 0u) {
    memcpy(&drg_mem[(size_t)out_ptr], value, n);
  }
  return (int32_t)n;
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_get_arg(int32_t index, int32_t out_ptr,
                                                       int32_t out_cap) {
  if (index < 0 || index >= drg_host_argc || drg_host_argv == NULL) {
    return -1;
  }
  return drg_host_store_string(drg_host_argv[index], out_ptr, out_cap);
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_get_var(int32_t name_ptr, int32_t name_len,
                                                        int32_t out_ptr, int32_t out_cap) {
  char name[DRG_HOST_PATH_MAX];
  if (!drg_host_path_buffer(name_ptr, name_len, name, sizeof name)) {
    return -1;
  }
  return drg_host_store_string(getenv(name), out_ptr, out_cap);
}

/* ---------------------------------------------------------------------------------------
 * Wrapping two's complement arithmetic
 *
 * Signed overflow is undefined behaviour in C99, so every arithmetic helper performs the
 * operation on the matching unsigned type and converts the bit pattern back. Division is
 * the only operation that can trap, and the division helpers check the two cases C leaves
 * undefined before the division runs.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_i32_add(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a + (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_sub(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a - (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_mul(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a * (uint32_t)b);
}

/* The element address of one fixed-size array of docs/ABI.md section 4.2. The bound check
 * 0 <= idx < len runs before any address arithmetic reaches memory, so an index of -1 or
 * of len traps deterministically through drg_trap instead of reading outside the array.
 * The element stride is the one the shared ir-array-layout helper of the checker fixes,
 * and the byte offset is computed on the unsigned carrier so it never depends on signed
 * overflow. The result is passed straight to the matching drg_mem_load_ or drg_mem_store_
 * helper, which keeps its own bounds check against the 64 KiB page. */

DRG_MAYBE_UNUSED static inline int32_t drg_array_addr(int32_t ptr, int32_t idx,
                                                      uint32_t len, uint32_t stride) {
  if (idx < 0 || (uint32_t)idx >= len) {
    drg_trap("array index out of bounds");
  }
  return drg_i32_add(ptr, (int32_t)((uint32_t)idx * stride));
}

/* ---------------------------------------------------------------------------------------
 * Fat pointer view helpers (issue #67)
 *
 * A str, bytes, or (slice T) value is the address of an eight byte fat pointer descriptor
 * in the static data region of docs/ABI.md section 5: the payload offset is a little
 * endian u32 at byte 0 and the length is a little endian u32 at byte 4. Every helper
 * bounds checks the descriptor itself through the memory primitives and traps on an
 * out of range index before any address arithmetic reaches memory.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline uint32_t drg_fat_len(int32_t fat) {
  return drg_mem_load_u32(drg_i32_add(fat, 4));
}

DRG_MAYBE_UNUSED static inline uint32_t drg_bytes_get(int32_t fat, int32_t idx) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  if (idx < 0 || (uint32_t)idx >= len) {
    drg_trap("bytes-get: index out of bounds");
  }
  return drg_mem_load_u8(drg_i32_add(ptr, idx));
}

DRG_MAYBE_UNUSED static inline int32_t drg_slice_addr(int32_t fat, int32_t idx,
                                                      uint32_t stride) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  return drg_array_addr(ptr, idx, len, stride);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_div_s(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.div: division by zero");
  }
  if (a == INT32_MIN && b == -1) {
    drg_trap("i32.div: signed division overflow");
  }
  return a / b;
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_div_u(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.div_u: division by zero");
  }
  return (int32_t)((uint32_t)a / (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_add(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a + (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_sub(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a - (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_mul(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a * (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_div_s(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.div: division by zero");
  }
  if (a == INT64_MIN && b == -1) {
    drg_trap("i64.div: signed division overflow");
  }
  return a / b;
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_div_u(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.div_u: division by zero");
  }
  return (int64_t)((uint64_t)a / (uint64_t)b);
}

/* ---------------------------------------------------------------------------------------
 * Remainder and portable shift helpers (issue #85)
 *
 * Remainder traps on a zero divisor. The signed remainder of the most negative value
 * divided by minus one is zero, which is the WebAssembly rule, so the helper never lets
 * C99 evaluate that undefined expression. Right shift of a negative value through the
 * `>>` operator is implementation defined in C99, so the signed right shift helpers build
 * the arithmetic bit pattern from an unsigned shift and an explicit sign fill.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_i32_rem_s(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.rem: division by zero");
  }
  if (a == INT32_MIN && b == -1) {
    return 0;
  }
  return a % b;
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_rem_u(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.rem_u: division by zero");
  }
  return (int32_t)((uint32_t)a % (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_rem_s(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.rem: division by zero");
  }
  if (a == INT64_MIN && b == -1) {
    return 0;
  }
  return a % b;
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_rem_u(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.rem_u: division by zero");
  }
  return (int64_t)((uint64_t)a % (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_shr_s(int32_t a, int32_t b) {
  uint32_t u = (uint32_t)a;
  uint32_t s = (uint32_t)b & 31u;
  if (s == 0u) {
    return a;
  }
  if ((u & 0x80000000u) != 0u) {
    return (int32_t)((u >> s) | (~0u << (32u - s)));
  }
  return (int32_t)(u >> s);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_shr_s(int64_t a, int64_t b) {
  uint64_t u = (uint64_t)a;
  uint64_t s = (uint64_t)b & UINT64_C(63);
  if (s == UINT64_C(0)) {
    return a;
  }
  if ((u & UINT64_C(0x8000000000000000)) != UINT64_C(0)) {
    return (int64_t)((u >> s) | (~UINT64_C(0) << (64u - s)));
  }
  return (int64_t)(u >> s);
}

/* ---------------------------------------------------------------------------------------
 * Explicit numeric conversions (issue #86)
 *
 * A widening or narrowing integer conversion and every integer to float conversion are
 * plain C casts in the emitted expression, so they need no helper here. The eight float
 * to integer truncations can trap, because the truncated value may not fit the result
 * type, so each one is a bounds checked helper that reports through drg_trap and then
 * truncates toward zero exactly once. isnan comes from math.h and is a compiler builtin
 * on every supported target, so no math library is needed at link time.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_f32_to_i32_trunc_s(float x) {
  if (isnan(x) || x < -2147483648.0f || x >= 2147483648.0f) {
    drg_trap("f32.to-i32-trunc-s: value out of range");
  }
  return (int32_t)x;
}

DRG_MAYBE_UNUSED static inline uint32_t drg_f32_to_u32_trunc_u(float x) {
  if (isnan(x) || x <= -1.0f || x >= 4294967296.0f) {
    drg_trap("f32.to-u32-trunc-u: value out of range");
  }
  return (uint32_t)x;
}

DRG_MAYBE_UNUSED static inline int64_t drg_f32_to_i64_trunc_s(float x) {
  if (isnan(x) || x < -9223372036854775808.0f || x >= 9223372036854775808.0f) {
    drg_trap("f32.to-i64-trunc-s: value out of range");
  }
  return (int64_t)x;
}

DRG_MAYBE_UNUSED static inline uint64_t drg_f32_to_u64_trunc_u(float x) {
  if (isnan(x) || x <= -1.0f || x >= 18446744073709551616.0f) {
    drg_trap("f32.to-u64-trunc-u: value out of range");
  }
  return (uint64_t)x;
}

DRG_MAYBE_UNUSED static inline int32_t drg_f64_to_i32_trunc_s(double x) {
  if (isnan(x) || x <= -2147483649.0 || x >= 2147483648.0) {
    drg_trap("f64.to-i32-trunc-s: value out of range");
  }
  return (int32_t)x;
}

DRG_MAYBE_UNUSED static inline uint32_t drg_f64_to_u32_trunc_u(double x) {
  if (isnan(x) || x <= -1.0 || x >= 4294967296.0) {
    drg_trap("f64.to-u32-trunc-u: value out of range");
  }
  return (uint32_t)x;
}

DRG_MAYBE_UNUSED static inline int64_t drg_f64_to_i64_trunc_s(double x) {
  if (isnan(x) || x < -9223372036854775808.0 || x >= 9223372036854775808.0) {
    drg_trap("f64.to-i64-trunc-s: value out of range");
  }
  return (int64_t)x;
}

DRG_MAYBE_UNUSED static inline uint64_t drg_f64_to_u64_trunc_u(double x) {
  if (isnan(x) || x <= -1.0 || x >= 18446744073709551616.0) {
    drg_trap("f64.to-u64-trunc-u: value out of range");
  }
  return (uint64_t)x;
}

/* ---------------------------------------------------------------------------------------
 * Bump pointer arena
 *
 * The arena is an explicit, caller owned buffer. Allocation never touches the host heap,
 * never depends on the host alignment rules, and reports exhaustion through drg_trap.
 * ------------------------------------------------------------------------------------- */

typedef struct drg_arena {
  uint8_t *buf;
  size_t cap;
  size_t off;
} drg_arena;

#define DRG_ARENA_ALIGNMENT 8u

/* ---------------------------------------------------------------------------------------
 * Deterministic arena bump allocator (issue #66 and issue #107)
 *
 * The three helpers below are the runtime half of the alloc-bytes, arena-mark, and
 * arena-reset primitives of Core IR. They bump one file scope pointer inside the same
 * linear memory the memory primitives address, they align every allocation up to eight
 * bytes, and they report a negative request through drg_trap, so an allocation failure is
 * always a deterministic trap. These three helpers bump one file scope pointer, so the
 * arena needs no caller owned descriptor: the caller owns only the returned offsets, and
 * arena-reset hands a whole suffix of the memory back to the next allocation.
 *
 * Issue #107 lifts the fixed 64 KiB limit: an allocation that does not fit the pages the
 * memory currently holds grows the memory through drg_mem_grow for exactly the pages it
 * needs, so the bump pointer walks across page boundaries without ever losing a byte, and
 * the allocation traps only when the growth would pass the configured ceiling.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_arena_alloc_bytes(int32_t size) {
  uint32_t aligned;
  uint32_t next;
  uint32_t need_pages;
  if (size < 0) {
    drg_trap("alloc-bytes: negative size");
  }
  aligned = (drg_heap_ptr + 7u) & ~(uint32_t)7u;
  next = aligned + (uint32_t)size;
  if (next < aligned) {
    drg_trap("alloc-bytes: out of memory");
  }
  /* The pages the whole allocation needs, rounded up. The sum is computed in uint64_t so a
   * request near the top of the address space cannot wrap the page count back down. */
  need_pages = (uint32_t)(((uint64_t)next + (uint64_t)(DRG_PAGE_SIZE - 1u)) /
                          (uint64_t)DRG_PAGE_SIZE);
  if (need_pages > drg_mem_pages) {
    if (drg_mem_grow((int32_t)(need_pages - drg_mem_pages)) < 0) {
      drg_trap("alloc-bytes: out of memory");
    }
  }
  drg_heap_ptr = next;
  return (int32_t)aligned;
}

DRG_MAYBE_UNUSED static inline int32_t drg_arena_mark(void) {
  return (int32_t)drg_heap_ptr;
}

DRG_MAYBE_UNUSED static inline void drg_arena_reset(int32_t mark) {
  if (mark < (int32_t)drg_heap_base || (uint32_t)mark > drg_heap_ptr) {
    drg_trap("arena-reset: mark out of range");
  }
  drg_heap_ptr = (uint32_t)mark;
}

/* -------------------------------------------------------------------------------------
 * Tagged union constructors (issue #64)
 *
 * An (opt T) value and a (res T E) value are the tagged unions of docs/ABI.md section 4.3:
 * an i32 discriminant at offset 0 and a payload at the deterministic payload offset. The
 * four constructors of issue #64 allocate one value from the same bump arena, write the
 * tag, write the payload when the variant carries one, and hand the address back. They are
 * pure memory writes with no hidden control flow, so a failing variant is propagated by an
 * ordinary early return that the emitted body states explicitly.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_unit(int32_t size, int32_t tag) {
  int32_t address = drg_arena_alloc_bytes(size);
  drg_mem_store_i32(drg_i32_add(address, 0), tag);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_i32(int32_t size, int32_t tag,
                                                           int32_t offset, int32_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_i32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_u32(int32_t size, int32_t tag,
                                                           int32_t offset, uint32_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_u32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_i64(int32_t size, int32_t tag,
                                                           int32_t offset, int64_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_i64(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_u64(int32_t size, int32_t tag,
                                                           int32_t offset, uint64_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_u64(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_f32(int32_t size, int32_t tag,
                                                           int32_t offset, float value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_f32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_f64(int32_t size, int32_t tag,
                                                           int32_t offset, double value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_f64(drg_i32_add(address, offset), value);
  return address;
}

/* -------------------------------------------------------------------------------------
 * Typed pointers (issue #169)
 *
 * A (ptr T) and a (mut-ptr T) value of docs/ABI.md section 5.1 is one int32_t byte offset
 * into linear memory. drg_ptr_addr enforces the alignment invariant of that section before
 * any byte of an access is transferred, and the drg_ptr_make_ helpers build the value that
 * addr-of produces: one eight byte aligned arena slot of the size of the pointee holding a
 * copy of the place, handed back as the int32_t address of that slot. The extent trap of a
 * read or a write is the one the matching drg_mem_load_ or drg_mem_store_ helper already
 * reports, so the C99 backend and the WebAssembly backend trap on the same address.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_addr(int32_t addr, uint32_t align) {
  if (align > 1u && (((uint32_t)addr) & (align - 1u)) != 0u) {
    drg_trap("ptr: misaligned address");
  }
  return addr;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_i32(int32_t value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_i32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_u32(uint32_t value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_u32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_i64(int64_t value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_i64(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_u64(uint64_t value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_u64(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_f32(float value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_f32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_f64(double value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_f64(address, value);
  return address;
}

/* -------------------------------------------------------------------------------------
 * Pointer arithmetic and slice sub-ranging (issue #172)
 *
 * docs/POINTER_ARITH.md section 2 fixes the element stride step(T) = size-of(T) and
 * section 3.3 fixes the width of the address arithmetic: one offset is computed once in
 * 64 bit signed arithmetic and is only narrowed to the int32_t carrier after the range
 * check of section 2.3 has passed. The narrow step is the unsigned conversion to uint32_t
 * and back, so the emitted unit contains no signed overflow. Each helper below traps
 * before it produces a value and reports the message of section 3.2.
 * ------------------------------------------------------------------------------------- */

#define DRG_PTR_MEM_GUARD 0x0008

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_offset(int32_t addr, int32_t count,
                                                      uint32_t step) {
  int64_t computed = (int64_t)addr + (int64_t)count * (int64_t)step;
  if (computed < (int64_t)DRG_PTR_MEM_GUARD || computed > (int64_t)DRG_MEM_SIZE) {
    drg_trap("ptr-add: out of bounds");
  }
  return (int32_t)(uint32_t)computed;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_sub(int32_t addr, int32_t count,
                                                   uint32_t step) {
  int64_t computed = (int64_t)addr - (int64_t)count * (int64_t)step;
  if (computed < (int64_t)DRG_PTR_MEM_GUARD || computed > (int64_t)DRG_MEM_SIZE) {
    drg_trap("ptr-sub: out of bounds");
  }
  return (int32_t)(uint32_t)computed;
}

DRG_MAYBE_UNUSED static inline int64_t drg_ptr_diff(int32_t a, int32_t b, uint32_t step) {
  int64_t delta = (int64_t)a - (int64_t)b;
  if (step == 0u || (delta % (int64_t)step) != 0) {
    drg_trap("ptr-diff: not a whole number of elements");
  }
  return delta / (int64_t)step;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slice_sub(int32_t fat, int32_t start,
                                                     int32_t end, uint32_t step) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  int64_t base;
  int32_t address;
  if (start < 0 || end < 0 || start > end || (uint32_t)end > len) {
    drg_trap("slice-sub: range out of bounds");
  }
  base = (int64_t)ptr + (int64_t)start * (int64_t)step;
  if (base < (int64_t)DRG_PTR_MEM_GUARD || base > (int64_t)DRG_MEM_SIZE) {
    drg_trap("slice-sub: range out of bounds");
  }
  address = drg_arena_alloc_bytes(8);
  drg_mem_store_i32(address, (int32_t)(uint32_t)base);
  drg_mem_store_u32(drg_i32_add(address, 4), (uint32_t)end - (uint32_t)start);
  return address;
}

DRG_MAYBE_UNUSED static inline void *drg_arena_alloc(drg_arena *arena, size_t size) {
  size_t mask = (size_t)(DRG_ARENA_ALIGNMENT - 1u);
  size_t aligned;
  if (arena == NULL) {
    drg_trap("arena: null arena");
  }
  if (size == 0u) {
    size = 1u;
  }
  aligned = (arena->off + mask) & ~mask;
  if (aligned < arena->off || aligned > arena->cap || size > arena->cap - aligned) {
    drg_trap("arena: out of memory");
  }
  arena->off = aligned + size;
  return (void *)(arena->buf + aligned);
}

/* ---------------------------------------------------------------------------------------
 * Shadow stack (issue #170)
 *
 * docs/ABI.md section 5.2 places a stack aggregate in the shadow stack frame of the
 * function that created it. The shadow stack is the top of the first 64 KiB page and it
 * grows down: drg_stack_pointer starts at DRG_STACK_TOP and the frame reservation of a
 * function prologue subtracts the frame size from it and rounds the result down to eight,
 * so every frame address is eight byte aligned and inside the page. The release of a
 * function exit adds the frame size back, which restores exactly the pointer the caller
 * left behind. A trap ends the whole computation, so it never has to release anything.
 *
 * The offets inside a frame are the deterministic ones of the emitted unit, so
 * drg_stack_addr is the one place the emitted code turns a frame offset into an address.
 * No heap byte and no arena byte is touched by any of these helpers.
 * ------------------------------------------------------------------------------------- */

#define DRG_STACK_TOP DRG_MEM_SIZE

DRG_MAYBE_UNUSED static int32_t drg_stack_pointer = (int32_t)DRG_STACK_TOP;

/* Reserve one frame of size bytes and return its base address. */
DRG_MAYBE_UNUSED static inline int32_t drg_stack_enter(uint32_t size) {
  uint32_t next = (uint32_t)drg_stack_pointer - size;
  next = next & (uint32_t)~(uint32_t)7u;
  drg_stack_pointer = (int32_t)next;
  return drg_stack_pointer;
}

/* Release one frame of size bytes, restoring the pointer of the caller. */
DRG_MAYBE_UNUSED static inline void drg_stack_leave(uint32_t size) {
  drg_stack_pointer = (int32_t)((uint32_t)drg_stack_pointer + size);
}

/* The address of the frame offset offset inside the current frame. */
DRG_MAYBE_UNUSED static inline int32_t drg_stack_addr(int32_t offset) {
  return (int32_t)((uint32_t)drg_stack_pointer + (uint32_t)offset);
}

/* ---------------------------------------------------------------------------------------
 * Allocator interface (issue #171, stage 1)
 *
 * docs/ALLOCATORS.md sections 2 and 3 specify one allocator descriptor of sixteen bytes
 * and four entry points, alloc, realloc, free, and alloc-usable, over three policies: a
 * fixed size pool, a slab allocator with size classes, and a segregated free list
 * general purpose allocator. The bump arena of issue #66 is reachable through the same
 * interface as strategy tag 0 and keeps every invariant it has today; nothing in this
 * section changes a byte of it.
 *
 * Every helper below reaches the linear memory through drg_mem_load_i32, drg_mem_store_i32,
 * drg_mem_load_u8, and drg_mem_store_u8 only, so an allocator keeps its whole state inside
 * the region it was constructed over, never calls the host heap, and never grows the
 * memory. Every failure is a deterministic drg_trap with one of the messages of
 * docs/ALLOCATORS.md section 5.1 and every check runs before any byte of the state is
 * written. The three constructors allocate only the sixteen byte descriptor itself from
 * the bump arena, which is what docs/ALLOCATORS.md section 2.7 allows.
 *
 * The layout this runtime fixes, shared byte for byte with stdlib/alloc.drg, is:
 *
 *   allocator descriptor, 16 bytes, four i32 words
 *     +0  strategy  0 arena, 1 pool, 2 slab, 3 general purpose
 *     +4  base      first byte the allocator may hand out, eight byte aligned
 *     +8  size      byte length of the region that starts at base
 *     +12 state     byte offset of the state record, or 0 when the strategy has none
 *
 *   arena (strategy 0), the file scope bump arena of issue #66
 *     no state record; alloc is drg_arena_alloc_bytes, and a free of a non zero block
 *     traps with arena: cannot free, because the bump arena releases whole suffixes only.
 *     alloc-usable of a live block reports the suffix that arena-reset would release.
 *
 *   pool (strategy 1), state record of 32 bytes at base, blocks from base + 32
 *     state  +0 block_size, +4 stride, +8 capacity, +12 free_head, +16 live,
 *            +20 region_end, +24 and +28 reserved and explicitly zero
 *     block  i at base + 32 + i * stride, +0 next, +4 live, payload at block + 8
 *     stride align-up(max(block_size, 8), 8), so a block is at least eight bytes
 *
 *   slab (strategy 2), state record of 96 bytes at base: 32 state words and a 64 byte
 *     class table, because each of the eight classes holds two words
 *     state  +0 region_base, +4 region_end, +8 carve, +12 slab_count, +16 general,
 *            +20 fallback_count, +24 and +28 reserved and zero
 *     table  +32 + 8 * class class_head, +36 + 8 * class class_free
 *     slab   header of 32 bytes at s: +0 class_index, +4 slab_size, +8 free_head,
 *            +12 live, +16 prev_slab, +20 next_slab, +24 object_count, +28 reserved
 *     object j of a slab lives at s + 32 + j * class_size with the same two word object
 *            header as a pool block, next at +0 and live at +4, payload at object + 8
 *     classes 16, 32, 64, 128, 256, 512, 1024, 2048, ceiling 2048, eight objects a slab
 *
 *   general purpose (strategy 3), state record of 64 bytes at base
 *     state  +0 region_base, +4 region_end, +8 cursor, +12 bin_count,
 *            +16 .. +48 the nine bin heads, +52 free_bytes, +56 and +60 reserved and zero
 *     block  +0 size word with the low bit set while live, +4 the first link word,
 *            payload at block + 8, footer at block + size - 4, so the usable size of a
 *            block is size - 12, the smallest block is 16 bytes, and a payload is always
 *            eight byte aligned, which satisfies every align of 1..8 at once
 *     bins   bin 0 up to 32 bytes, bin 1 up to 64, doubling to bin 7 up to 4096, and
 *            bin 8 for every larger block, each ordered by address and doubly linked
 *            through the two link words of a free block
 *     guard  the first and the last sixteen bytes of the region hold a live block, so a
 *            coalesce never reads outside the region
 *
 * Section 2.4 of docs/ALLOCATORS.md asks for an alignment of 1..8 on every returned
 * address. Every strategy of this runtime returns a base or block offset that is eight byte
 * aligned, which satisfies each of those alignments and is the strictly more aligned
 * address section 2.4 permits.
 * ------------------------------------------------------------------------------------- */

#define DRG_ALLOC_STRATEGY_ARENA 0
#define DRG_ALLOC_STRATEGY_POOL 1
#define DRG_ALLOC_STRATEGY_SLAB 2
#define DRG_ALLOC_STRATEGY_GENERAL 3

#define DRG_ALLOC_MAX_ALIGN 8
#define DRG_ALLOC_DESCRIPTOR_BYTES 16
#define DRG_ALLOC_WORD_BYTES 4
#define DRG_ALLOC_MIN_BLOCK 16
#define DRG_ALLOC_MIN_ALIGN 8

/* docs/ALLOCATORS.md section 2.1: the C99 spelling of the sixteen byte descriptor. A
 * runtime helper never dereferences the record directly, because every read and write of
 * the linear memory goes through the memory primitives, so the struct is the documented
 * shape of the record and the address the four entry points take. */

typedef struct drg_allocator {
  int32_t strategy;
  int32_t base;
  int32_t size;
  int32_t state;
} drg_allocator;

#define DRG_POOL_HEADER_BYTES 32
#define DRG_SLAB_STATE_BYTES 32
#define DRG_SLAB_CLASS_COUNT 8
#define DRG_SLAB_TABLE_BYTES 64
#define DRG_SLAB_HEADER_BYTES 96
#define DRG_SLAB_SLAB_HEADER_BYTES 32
#define DRG_SLAB_OBJECTS_PER_SLAB 8
#define DRG_SLAB_CEILING 2048
#define DRG_GENERAL_HEADER_BYTES 64
#define DRG_GENERAL_BIN_COUNT 9
#define DRG_GENERAL_GUARD_BYTES 16

/* Round n up to a multiple of the power of two a. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_align_up(int32_t n, int32_t a) {
  uint32_t ua = (uint32_t)a;
  return (int32_t)(((uint32_t)n + (ua - 1u)) & ~(ua - 1u));
}

/* The alignment rule of docs/ALLOCATORS.md section 2.4: zero means one, a power of two in
 * 1..8 is accepted, and anything else is the deterministic trap alloc: bad alignment. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_check_align(int32_t align) {
  if (align == 0) {
    return 1;
  }
  if (align < 1 || align > DRG_ALLOC_MAX_ALIGN) {
    drg_trap("alloc: bad alignment");
  }
  if ((align & (align - 1)) != 0) {
    drg_trap("alloc: bad alignment");
  }
  return align;
}

/* A region is valid when it starts at an eight byte aligned offset, has a non negative
 * length, and ends inside the linear memory. A descriptor or a state record outside the
 * memory is the alloc: bad region trap of docs/ALLOCATORS.md section 5.1. */
DRG_MAYBE_UNUSED static inline void drg_alloc_check_region(int32_t base, int32_t size) {
  if (base < 0 || size < 0 || (base & (DRG_ALLOC_MIN_ALIGN - 1)) != 0) {
    drg_trap("alloc: bad region");
  }
  if ((size_t)base + (size_t)size > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
}

/* The byte offset of a descriptor the caller addresses with a host pointer. The pointer is
 * turned into an integer before it is compared, so a pointer outside the linear memory
 * never takes part in a subtraction of unrelated pointers. */
DRG_MAYBE_UNUSED static inline int32_t drg_allocator_offset(const void *p) {
  uintptr_t origin = (uintptr_t)(const void *)drg_mem;
  uintptr_t here = (uintptr_t)p;
  if (p == NULL || here < origin || here > origin + drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  if (here - origin + (uintptr_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  return (int32_t)(here - origin);
}

/* The strategy tag of the descriptor at a, with the descriptor itself and its region
 * validated. docs/ALLOCATORS.md section 5.4 fixes this order of the checks. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_strategy(int32_t a) {
  int32_t strategy;
  if (a < 0 || (size_t)a + (size_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  strategy = drg_mem_load_i32(a);
  if (strategy < DRG_ALLOC_STRATEGY_ARENA || strategy > DRG_ALLOC_STRATEGY_GENERAL) {
    drg_trap("alloc: unknown strategy");
  }
  drg_alloc_check_region(drg_mem_load_i32(a + 4), drg_mem_load_i32(a + 8));
  return strategy;
}

/* Copy n bytes from src to dst through the memory primitives, whole words first and single
 * bytes after them, so the copy is bit exact on both backends. */
DRG_MAYBE_UNUSED static inline void drg_alloc_copy_bytes(int32_t dst, int32_t src, int32_t n) {
  int32_t remaining = n;
  int32_t to = dst;
  int32_t from = src;
  while (remaining >= DRG_ALLOC_WORD_BYTES) {
    drg_mem_store_i32(to, drg_mem_load_i32(from));
    to += DRG_ALLOC_WORD_BYTES;
    from += DRG_ALLOC_WORD_BYTES;
    remaining -= DRG_ALLOC_WORD_BYTES;
  }
  while (remaining > 0) {
    drg_mem_store_u8(to, drg_mem_load_u8(from));
    to += 1;
    from += 1;
    remaining -= 1;
  }
}

/* ---------------------------------------------------------------------------------------
 * Strategy 0: the bump arena, and the zero byte rule of docs/ALLOCATORS.md section 2.5
 * ------------------------------------------------------------------------------------- */

/* A zero byte request consumes one byte, so two requests never share an address. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_arena_alloc(int32_t size) {
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  return drg_arena_alloc_bytes(size < 1 ? 1 : size);
}

/* The bump arena releases whole suffixes only, so a free of a non zero block is the
 * arena: cannot free trap of docs/ALLOCATORS.md section 3.5. */
DRG_MAYBE_UNUSED static inline void drg_alloc_arena_free(int32_t p) {
  if (p == 0) {
    return;
  }
  drg_trap("arena: cannot free");
}

/* The suffix a reset would release: the bytes between p and the bump pointer. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_arena_usable(int32_t p) {
  if (p < (int32_t)drg_heap_base || (uint32_t)p >= drg_heap_ptr) {
    drg_trap("alloc: invalid usable");
  }
  return (int32_t)(drg_heap_ptr - (uint32_t)p);
}

/* ---------------------------------------------------------------------------------------
 * Strategy 1: the fixed size pool of docs/ALLOCATORS.md section 3.1
 * ------------------------------------------------------------------------------------- */

/* The constructor writes the 32 byte state record at base, threads the whole block array
 * once in increasing index order, and returns the descriptor offset it took from the bump
 * arena. The block array of a fresh pool therefore hands out block 0 first. */
DRG_MAYBE_UNUSED static inline int32_t drg_pool_new(int32_t base, int32_t block_size,
                                                    int32_t capacity) {
  int32_t stride;
  int32_t total;
  int32_t i;
  int32_t descriptor;
  if (block_size < 0 || capacity < 0) {
    drg_trap("alloc: bad region");
  }
  stride = drg_alloc_align_up(block_size < 8 ? 8 : block_size, DRG_ALLOC_MIN_ALIGN);
  if (capacity > 0 &&
      stride > (INT32_MAX - DRG_POOL_HEADER_BYTES - DRG_ALLOC_MIN_ALIGN) / capacity) {
    drg_trap("alloc: bad region");
  }
  total = DRG_POOL_HEADER_BYTES + capacity * stride;
  drg_alloc_check_region(base, total);
  drg_mem_store_i32(base + 0, block_size);
  drg_mem_store_i32(base + 4, stride);
  drg_mem_store_i32(base + 8, capacity);
  drg_mem_store_i32(base + 12, capacity > 0 ? base + DRG_POOL_HEADER_BYTES : 0);
  drg_mem_store_i32(base + 16, 0);
  drg_mem_store_i32(base + 20, base + total);
  drg_mem_store_i32(base + 24, 0);
  drg_mem_store_i32(base + 28, 0);
  for (i = 0; i < capacity; i += 1) {
    int32_t block = base + DRG_POOL_HEADER_BYTES + i * stride;
    drg_mem_store_i32(block, i + 1 < capacity ? block + stride : 0);
    drg_mem_store_i32(block + 4, 0);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_POOL);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, total);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

/* The block offset of a pool payload, or 0 when p is not a payload of this pool. The check
 * is the arithmetic of docs/ALLOCATORS.md section 3.1: a payload of block i is
 * base + 32 + i * stride + 8. */
DRG_MAYBE_UNUSED static inline int32_t drg_pool_block_of(int32_t state, int32_t p) {
  int32_t stride = drg_mem_load_i32(state + 4);
  int32_t region_end = drg_mem_load_i32(state + 20);
  int32_t block;
  int32_t rel;
  if (p == 0 || stride < DRG_ALLOC_MIN_BLOCK) {
    return 0;
  }
  block = p - 8;
  rel = block - (state + DRG_POOL_HEADER_BYTES);
  if (rel < 0 || block + 8 > region_end) {
    return 0;
  }
  if ((rel % stride) != 0) {
    return 0;
  }
  return block;
}

DRG_MAYBE_UNUSED static inline int32_t drg_pool_alloc(int32_t state, int32_t size,
                                                      int32_t align) {
  int32_t stride = drg_mem_load_i32(state + 4);
  int32_t head = drg_mem_load_i32(state + 12);
  int32_t next;
  (void)align;
  (void)size;
  if (stride < DRG_ALLOC_MIN_BLOCK) {
    drg_trap("alloc: bad region");
  }
  if (head == 0) {
    drg_trap("pool: out of memory");
  }
  next = drg_mem_load_i32(head);
  drg_mem_store_i32(head + 4, 1);
  drg_mem_store_i32(state + 12, next);
  drg_mem_store_i32(state + 16, drg_mem_load_i32(state + 16) + 1);
  return head + 8;
}

DRG_MAYBE_UNUSED static inline void drg_pool_free(int32_t state, int32_t p) {
  int32_t block;
  if (p == 0) {
    return;
  }
  block = drg_pool_block_of(state, p);
  if (block == 0) {
    drg_trap("pool: invalid free");
  }
  if (drg_mem_load_i32(block + 4) == 0) {
    drg_trap("alloc: double free");
  }
  drg_mem_store_i32(block + 0, drg_mem_load_i32(state + 12));
  drg_mem_store_i32(block + 4, 0);
  drg_mem_store_i32(state + 12, block);
  drg_mem_store_i32(state + 16, drg_mem_load_i32(state + 16) - 1);
}

DRG_MAYBE_UNUSED static inline int32_t drg_pool_usable(int32_t state, int32_t p) {
  int32_t block = drg_pool_block_of(state, p);
  if (block == 0 || drg_mem_load_i32(block + 4) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return drg_mem_load_i32(state + 4) - 8;
}

/* ---------------------------------------------------------------------------------------
 * Strategy 2: the slab allocator of docs/ALLOCATORS.md section 3.2
 * ------------------------------------------------------------------------------------- */

/* The class index of a request that needs need bytes, of which eight are the object
 * header, or -1 when the request passes the 2048 byte ceiling. The class sizes are the
 * eight powers of two from 16 to 2048. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_class_of(int32_t need) {
  int32_t index = 0;
  int32_t size = 16;
  while (index < DRG_SLAB_CLASS_COUNT) {
    if (need <= size) {
      return index;
    }
    index += 1;
    size *= 2;
  }
  return -1;
}

/* The byte offset of object j of the slab at s in class c. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_object_at(int32_t s, int32_t j, int32_t c) {
  return s + DRG_SLAB_SLAB_HEADER_BYTES + j * (16 << c);
}

/* The slab of class c that holds the payload address p, or 0 when no slab of that class
 * holds a payload there. A slab chain is walked only when a free or a usable check needs
 * it, so an alloc of a class that has a free object stays O(1). */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_slab_of(int32_t state, int32_t p, int32_t c) {
  int32_t class_size = 16 << c;
  int32_t s = drg_mem_load_i32(state + 32 + c * 8);
  while (s != 0) {
    int32_t slab_size = drg_mem_load_i32(s + 4);
    if (p >= s + DRG_SLAB_SLAB_HEADER_BYTES && p < s + slab_size) {
      int32_t rel = p - (s + DRG_SLAB_SLAB_HEADER_BYTES);
      if (class_size > 8 && (rel % class_size) == 8) {
        return s;
      }
      return 0;
    }
    s = drg_mem_load_i32(s + 20);
  }
  return 0;
}

/* The slab that holds the payload address p, across the eight class chains, or 0. The
 * class that matched is written to class_out when the caller asks for it. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_find(int32_t state, int32_t p,
                                                     int32_t *class_out) {
  int32_t c;
  for (c = 0; c < DRG_SLAB_CLASS_COUNT; c += 1) {
    int32_t s = drg_slab_slab_of(state, p, c);
    if (s != 0) {
      if (class_out != NULL) {
        *class_out = c;
      }
      return s;
    }
  }
  return 0;
}

/* Carve one whole slab of class c at carve when the class has no free object, thread its
 * eight objects in increasing index order, push it at the head of its class chain, and
 * return the offset of its first free object. A carve that does not fit before region_end
 * traps with slab: out of memory. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_carve(int32_t state, int32_t c) {
  int32_t slab_size = DRG_SLAB_SLAB_HEADER_BYTES +
                      DRG_SLAB_OBJECTS_PER_SLAB * (16 << c);
  int32_t carve = drg_mem_load_i32(state + 8);
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t j;
  if (slab_size <= 0 || region_end < slab_size || carve > region_end - slab_size) {
    drg_trap("slab: out of memory");
  }
  drg_mem_store_i32(carve + 0, c);
  drg_mem_store_i32(carve + 4, slab_size);
  drg_mem_store_i32(carve + 8, carve + DRG_SLAB_SLAB_HEADER_BYTES);
  drg_mem_store_i32(carve + 12, 0);
  drg_mem_store_i32(carve + 16, 0);
  drg_mem_store_i32(carve + 20, drg_mem_load_i32(state + 32 + c * 8));
  drg_mem_store_i32(carve + 24, DRG_SLAB_OBJECTS_PER_SLAB);
  drg_mem_store_i32(carve + 28, 0);
  for (j = 0; j < DRG_SLAB_OBJECTS_PER_SLAB; j += 1) {
    int32_t object = drg_slab_object_at(carve, j, c);
    drg_mem_store_i32(object + 0, j + 1 < DRG_SLAB_OBJECTS_PER_SLAB
                                     ? drg_slab_object_at(carve, j + 1, c)
                                     : 0);
    drg_mem_store_i32(object + 4, 0);
  }
  drg_mem_store_i32(state + 32 + c * 8, carve);
  drg_mem_store_i32(state + 36 + c * 8, carve + DRG_SLAB_SLAB_HEADER_BYTES);
  drg_mem_store_i32(state + 8, carve + slab_size);
  drg_mem_store_i32(state + 12, drg_mem_load_i32(state + 12) + 1);
  return carve + DRG_SLAB_SLAB_HEADER_BYTES;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_alloc(int32_t state, int32_t size,
                                                      int32_t align) {
  int32_t c;
  int32_t object;
  int32_t next;
  int32_t slab;
  (void)align;
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  c = drg_slab_class_of((size < 1 ? 1 : size) + 8);
  if (c < 0) {
    drg_trap("alloc: out of memory");
  }
  object = drg_mem_load_i32(state + 36 + c * 8);
  if (object == 0) {
    object = drg_slab_carve(state, c);
  }
  next = drg_mem_load_i32(object + 0);
  drg_mem_store_i32(object + 4, 1);
  drg_mem_store_i32(state + 36 + c * 8, next);
  slab = drg_slab_slab_of(state, object + 8, c);
  if (slab != 0) {
    drg_mem_store_i32(slab + 12, drg_mem_load_i32(slab + 12) + 1);
  }
  return object + 8;
}

/* Push the object at p back at the head of the free list of its class, and reclaim the
 * whole slab when it is the most recent slab of its class and its end equals carve. */
DRG_MAYBE_UNUSED static inline void drg_slab_free(int32_t state, int32_t p) {
  int32_t c = 0;
  int32_t slab;
  if (p == 0) {
    return;
  }
  slab = drg_slab_find(state, p, &c);
  if (slab == 0) {
    drg_trap("alloc: invalid free");
  }
  if (drg_mem_load_i32(p - 4) == 0) {
    drg_trap("alloc: double free");
  }
  drg_mem_store_i32(p - 8, drg_mem_load_i32(state + 36 + c * 8));
  drg_mem_store_i32(p - 4, 0);
  drg_mem_store_i32(state + 36 + c * 8, p - 8);
  drg_mem_store_i32(slab + 12, drg_mem_load_i32(slab + 12) - 1);
  if (drg_mem_load_i32(slab + 12) == 0 &&
      drg_mem_load_i32(state + 32 + c * 8) == slab &&
      drg_mem_load_i32(state + 36 + c * 8) == 0 &&
      slab + drg_mem_load_i32(slab + 4) == drg_mem_load_i32(state + 8)) {
    drg_mem_store_i32(state + 32 + c * 8, drg_mem_load_i32(slab + 20));
    drg_mem_store_i32(state + 8, slab);
    drg_mem_store_i32(state + 12, drg_mem_load_i32(state + 12) - 1);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_usable(int32_t state, int32_t p) {
  int32_t c = 0;
  int32_t slab;
  if (p == 0) {
    drg_trap("alloc: invalid usable");
  }
  slab = drg_slab_find(state, p, &c);
  if (slab == 0 || drg_mem_load_i32(p - 4) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return (16 << c) - 8;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_new(int32_t base, int32_t size) {
  int32_t c;
  int32_t descriptor;
  if (base < 0 || size < DRG_SLAB_HEADER_BYTES) {
    drg_trap("alloc: bad region");
  }
  drg_alloc_check_region(base, size);
  drg_mem_store_i32(base + 0, base + DRG_SLAB_HEADER_BYTES);
  drg_mem_store_i32(base + 4, base + size);
  drg_mem_store_i32(base + 8, base + DRG_SLAB_HEADER_BYTES);
  drg_mem_store_i32(base + 12, 0);
  drg_mem_store_i32(base + 16, 0);
  drg_mem_store_i32(base + 20, 0);
  drg_mem_store_i32(base + 24, 0);
  drg_mem_store_i32(base + 28, 0);
  for (c = 0; c < DRG_SLAB_CLASS_COUNT; c += 1) {
    drg_mem_store_i32(base + 32 + c * 8, 0);
    drg_mem_store_i32(base + 36 + c * 8, 0);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_SLAB);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, size);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

/* ---------------------------------------------------------------------------------------
 * Strategy 3: the general purpose segregated free list allocator of section 3.3
 * ------------------------------------------------------------------------------------- */

/* The bin of a block size: bin 0 holds blocks up to 32 bytes, bin 1 up to 64, doubling to
 * bin 7 up to 4096, and bin 8 holds every larger block. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_bin_of(int32_t size) {
  int32_t bin = 0;
  int32_t limit = 32;
  while (bin < DRG_GENERAL_BIN_COUNT - 1) {
    if (size <= limit) {
      return bin;
    }
    bin += 1;
    limit *= 2;
  }
  return DRG_GENERAL_BIN_COUNT - 1;
}

/* Write the block header and footer of a block of size bytes at block. The low bit of
 * both words is the live flag. */
DRG_MAYBE_UNUSED static inline void drg_general_tag(int32_t block, int32_t size,
                                                    int32_t live) {
  int32_t word = live != 0 ? (size | 1) : size;
  drg_mem_store_i32(block, word);
  drg_mem_store_i32(block + size - DRG_ALLOC_WORD_BYTES, word);
}

/* Insert a free block of size bytes into its bin, in address order. The two link words of
 * the block are the two words after its header. */
DRG_MAYBE_UNUSED static inline void drg_general_insert(int32_t state, int32_t block,
                                                        int32_t size) {
  int32_t bin = drg_general_bin_of(size);
  int32_t head = drg_mem_load_i32(state + 16 + bin * 4);
  int32_t prev = 0;
  int32_t cur = head;
  while (cur != 0 && cur < block) {
    prev = cur;
    cur = drg_mem_load_i32(cur + 8);
  }
  drg_mem_store_i32(block + 4, prev);
  drg_mem_store_i32(block + 8, cur);
  if (cur != 0) {
    drg_mem_store_i32(cur + 4, block);
  }
  if (prev != 0) {
    drg_mem_store_i32(prev + 8, block);
  } else {
    drg_mem_store_i32(state + 16 + bin * 4, block);
  }
}

/* Unlink a free block of size bytes from its bin. */
DRG_MAYBE_UNUSED static inline void drg_general_unlink(int32_t state, int32_t block,
                                                       int32_t size) {
  int32_t bin = drg_general_bin_of(size);
  int32_t prev = drg_mem_load_i32(block + 4);
  int32_t next = drg_mem_load_i32(block + 8);
  if (prev != 0) {
    drg_mem_store_i32(prev + 8, next);
  } else {
    drg_mem_store_i32(state + 16 + bin * 4, next);
  }
  if (next != 0) {
    drg_mem_store_i32(next + 4, prev);
  }
  drg_mem_store_i32(block + 4, 0);
  drg_mem_store_i32(block + 8, 0);
}

/* The first free block of at least rsize bytes whose start is no lower than pos, from bin
 * bin upward, or 0 when no bin holds one. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_search(int32_t state, int32_t bin,
                                                           int32_t rsize, int32_t pos) {
  int32_t bi;
  for (bi = bin; bi < DRG_GENERAL_BIN_COUNT; bi += 1) {
    int32_t cur = drg_mem_load_i32(state + 16 + bi * 4);
    while (cur != 0) {
      if (cur >= pos && drg_mem_load_i32(cur) >= rsize) {
        return cur;
      }
      cur = drg_mem_load_i32(cur + 8);
    }
  }
  return 0;
}

/* The block start of a live payload p, validated against the region and its own boundary
 * tags, or 0 when p is not a live block of this allocator. The header word the validation
 * read is reported through header_out so the caller does not read it twice. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_live_block(int32_t state, int32_t p,
                                                             int32_t *header_out) {
  int32_t region_base = drg_mem_load_i32(state + 0);
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t block;
  int32_t word;
  int32_t size;
  if (p == 0 || (p & (DRG_ALLOC_MIN_ALIGN - 1)) != 0) {
    return 0;
  }
  block = p - 8;
  if (block < region_base + DRG_GENERAL_GUARD_BYTES) {
    return 0;
  }
  if (block > region_end - DRG_ALLOC_MIN_BLOCK) {
    return 0;
  }
  word = drg_mem_load_i32(block);
  size = word & ~(int32_t)1;
  if (size < DRG_ALLOC_MIN_BLOCK || block + size > region_end) {
    return 0;
  }
  if (drg_mem_load_i32(block + size - DRG_ALLOC_WORD_BYTES) != word) {
    return 0;
  }
  if (header_out != NULL) {
    *header_out = word;
  }
  return block;
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_new(int32_t base, int32_t size) {
  int32_t region_base;
  int32_t region_end;
  int32_t inner_start;
  int32_t inner_size;
  int32_t bin;
  int32_t descriptor;
  if (base < 0 || size < DRG_GENERAL_HEADER_BYTES + 2 * DRG_GENERAL_GUARD_BYTES) {
    drg_trap("alloc: bad region");
  }
  drg_alloc_check_region(base, size);
  region_base = base + DRG_GENERAL_HEADER_BYTES;
  region_end = base + size;
  drg_mem_store_i32(base + 0, region_base);
  drg_mem_store_i32(base + 4, region_end);
  drg_mem_store_i32(base + 8, region_base);
  drg_mem_store_i32(base + 12, DRG_GENERAL_BIN_COUNT);
  for (bin = 0; bin < DRG_GENERAL_BIN_COUNT; bin += 1) {
    drg_mem_store_i32(base + 16 + bin * 4, 0);
  }
  drg_mem_store_i32(base + 52, 0);
  drg_mem_store_i32(base + 56, 0);
  drg_mem_store_i32(base + 60, 0);
  drg_general_tag(region_base, DRG_GENERAL_GUARD_BYTES, 1);
  drg_general_tag(region_end - DRG_GENERAL_GUARD_BYTES, DRG_GENERAL_GUARD_BYTES, 1);
  /* The whole space between the two guards starts as one free block, which is the block a
   * first allocation takes its bytes from. */
  inner_start = region_base + DRG_GENERAL_GUARD_BYTES;
  inner_size = region_end - DRG_GENERAL_GUARD_BYTES - inner_start;
  if (inner_size >= DRG_ALLOC_MIN_BLOCK) {
    drg_general_tag(inner_start, inner_size, 0);
    drg_general_insert(base, inner_start, inner_size);
    drg_mem_store_i32(base + 52, inner_size);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_GENERAL);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, size);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_alloc(int32_t state, int32_t size,
                                                         int32_t align) {
  int32_t n = size < 1 ? 1 : size;
  int32_t rsize;
  int32_t block;
  int32_t blocksize;
  (void)align;
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  rsize = drg_alloc_align_up(n + 12 < DRG_ALLOC_MIN_BLOCK ? DRG_ALLOC_MIN_BLOCK : n + 12,
                             DRG_ALLOC_MIN_ALIGN);
  block = drg_general_search(state, drg_general_bin_of(rsize), rsize,
                             drg_mem_load_i32(state + 8));
  if (block == 0) {
    block = drg_general_search(state, drg_general_bin_of(rsize), rsize,
                               drg_mem_load_i32(state + 0));
  }
  if (block == 0) {
    drg_trap("alloc: out of memory");
  }
  blocksize = drg_mem_load_i32(block);
  drg_general_unlink(state, block, blocksize);
  drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - blocksize);
  if (blocksize - rsize >= DRG_ALLOC_MIN_BLOCK) {
    drg_general_tag(block, rsize, 1);
    drg_general_tag(block + rsize, blocksize - rsize, 0);
    drg_general_insert(state, block + rsize, blocksize - rsize);
    drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + (blocksize - rsize));
  } else {
    drg_general_tag(block, blocksize, 1);
  }
  drg_mem_store_i32(state + 8, block);
  return block + 8;
}

DRG_MAYBE_UNUSED static inline void drg_general_free(int32_t state, int32_t p) {
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t header = 0;
  int32_t block;
  int32_t size;
  if (p == 0) {
    return;
  }
  block = drg_general_live_block(state, p, &header);
  if (block == 0) {
    drg_trap("alloc: invalid free");
  }
  if ((header & 1) == 0) {
    drg_trap("alloc: double free");
  }
  size = header & ~(int32_t)1;
  drg_mem_store_i32(block, size);
  drg_mem_store_i32(block + size - DRG_ALLOC_WORD_BYTES, size);
  if (block > drg_mem_load_i32(state + 0)) {
    int32_t before = drg_mem_load_i32(block - DRG_ALLOC_WORD_BYTES);
    if ((before & 1) == 0 && before >= DRG_ALLOC_MIN_BLOCK) {
      int32_t previous = block - before;
      drg_general_unlink(state, previous, before);
      drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - before);
      size += before;
      block = previous;
    }
  }
  if (block + size < region_end) {
    int32_t after = drg_mem_load_i32(block + size);
    if ((after & 1) == 0 && after >= DRG_ALLOC_MIN_BLOCK) {
      drg_general_unlink(state, block + size, after);
      drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - after);
      size += after;
    }
  }
  drg_general_tag(block, size, 0);
  drg_general_insert(state, block, size);
  drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + size);
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_usable(int32_t state, int32_t p) {
  int32_t header = 0;
  int32_t block = drg_general_live_block(state, p, &header);
  if (block == 0 || (header & 1) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return (header & ~(int32_t)1) - 12;
}

/* ---------------------------------------------------------------------------------------
 * The four entry points of docs/ALLOCATORS.md section 2.2
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_alloc(drg_allocator *a, int32_t size,
                                                        int32_t align) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state;
  drg_alloc_check_align(align);
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  state = drg_mem_load_i32(offset + 12);
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    return drg_alloc_arena_alloc(size);
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    return drg_pool_alloc(state, size, align);
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    return drg_slab_alloc(state, size, align);
  }
  return drg_general_alloc(state, size, align);
}

DRG_MAYBE_UNUSED static inline void drg_alloc_free(drg_allocator *a, int32_t p) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  if (p == 0) {
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    drg_alloc_arena_free(p);
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    drg_pool_free(state, p);
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    drg_slab_free(state, p);
    return;
  }
  drg_general_free(state, p);
}

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_usable(drg_allocator *a, int32_t p) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    return drg_alloc_arena_usable(p);
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    return drg_pool_usable(state, p);
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    return drg_slab_usable(state, p);
  }
  return drg_general_usable(state, p);
}

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_realloc(drg_allocator *a, int32_t p,
                                                         int32_t size, int32_t align) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  int32_t old_usable;
  int32_t fresh;
  int32_t copy;
  drg_alloc_check_align(align);
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  if (size == 0) {
    drg_alloc_free(a, p);
    return 0;
  }
  if (p == 0) {
    return drg_alloc_alloc(a, size, align);
  }
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    old_usable = drg_alloc_arena_usable(p);
    fresh = drg_alloc_arena_alloc(size);
    copy = old_usable < size ? old_usable : size;
    drg_alloc_copy_bytes(fresh, p, copy);
    return fresh;
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    /* A pool has one size by construction, so a live block keeps its address and reports
     * the stride it owns through drg_alloc_usable. The check rejects a dead block. */
    (void)drg_pool_usable(state, p);
    return p;
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    /* The class of the request decides: a request of the same class keeps the object. */
    int32_t new_class;
    old_usable = drg_slab_usable(state, p);
    new_class = drg_slab_class_of(size + 8);
    if (new_class >= 0 && (16 << new_class) - 8 == old_usable) {
      return p;
    }
    fresh = drg_slab_alloc(state, size, align);
    copy = old_usable < size ? old_usable : size;
    drg_alloc_copy_bytes(fresh, p, copy);
    drg_slab_free(state, p);
    return fresh;
  }
  old_usable = drg_general_usable(state, p);
  {
    int32_t block = p - 8;
    int32_t blocksize = drg_mem_load_i32(block) & ~(int32_t)1;
    int32_t want = drg_alloc_align_up(size + 12 < DRG_ALLOC_MIN_BLOCK
                                          ? DRG_ALLOC_MIN_BLOCK
                                          : size + 12,
                                      DRG_ALLOC_MIN_ALIGN);
    if (want <= blocksize) {
      if (blocksize - want >= DRG_ALLOC_MIN_BLOCK) {
        drg_general_tag(block, want, 1);
        drg_general_tag(block + want, blocksize - want, 0);
        drg_general_insert(state, block + want, blocksize - want);
        drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + (blocksize - want));
      }
      return p;
    }
  }
  fresh = drg_general_alloc(state, size, align);
  copy = old_usable < size ? old_usable : size;
  drg_alloc_copy_bytes(fresh, p, copy);
  drg_general_free(state, p);
  return fresh;
}

/* The arena constructor of docs/ALLOCATORS.md section 3.5. The descriptor already carries
 * the region of the bump arena; the constructor only stamps the strategy tag and the empty
 * state word, so the arena and the three other policies sit behind one interface. */
DRG_MAYBE_UNUSED static inline int32_t drg_arena_allocator(int32_t a) {
  if (a < 0 || (size_t)a + (size_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  drg_mem_store_i32(a + 0, DRG_ALLOC_STRATEGY_ARENA);
  drg_mem_store_i32(a + 12, 0);
  return a;
}

/* -------------------------------------------------------------------------------------
 * Extended FFI helpers: view descriptors, NUL copy, and nullable pointers (#182)
 *
 * Implements the C99 runtime side of docs/FFI.md section 9 and docs/ABI.md section 5:
 *   - drg_fat_ptr is the two-word { u32 ptr, u32 len } view descriptor (size 8, align 4).
 *   - drg_utf8_valid checks strict RFC 3629 UTF-8 byte sequences.
 *   - drg_cstr_from_str copies exactly len bytes into a fresh arena buffer and appends a
 *     terminating NUL byte; a zero-length string yields a one-byte buffer holding '\0'.
 *   - drg_cstr_free validates the explicit release of a buffer returned by
 *     drg_cstr_from_str.
 *   - drg_opt_ptr_is_some / drg_opt_ptr_unwrap read (opt (ptr T)) values following the
 *     tagged union layout of docs/ABI.md section 4.4 and the alignment and non-null
 *     invariants of docs/ABI.md section 5.1.
 * ------------------------------------------------------------------------------------- */

typedef struct drg_fat_ptr {
  uint32_t ptr;
  uint32_t len;
} drg_fat_ptr;

DRG_MAYBE_UNUSED static inline int drg_utf8_valid(const uint8_t *bytes, size_t len) {
  size_t i = 0u;
  while (i < len) {
    uint8_t b0 = bytes[i];
    if (b0 <= 0x7Fu) {
      i += 1u;
    } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
      if (i + 1u >= len) {
        return 0;
      }
      if ((bytes[i + 1u] & 0xC0u) != 0x80u) {
        return 0;
      }
      i += 2u;
    } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
      uint8_t b1;
      uint8_t b2;
      if (i + 2u >= len) {
        return 0;
      }
      b1 = bytes[i + 1u];
      b2 = bytes[i + 2u];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) {
        return 0;
      }
      if (b0 == 0xE0u && b1 < 0xA0u) {
        return 0;
      }
      if (b0 == 0xEDu && b1 >= 0xA0u) {
        return 0;
      }
      i += 3u;
    } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
      uint8_t b1;
      uint8_t b2;
      uint8_t b3;
      if (i + 3u >= len) {
        return 0;
      }
      b1 = bytes[i + 1u];
      b2 = bytes[i + 2u];
      b3 = bytes[i + 3u];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) {
        return 0;
      }
      if (b0 == 0xF0u && b1 < 0x90u) {
        return 0;
      }
      if (b0 == 0xF4u && b1 >= 0x90u) {
        return 0;
      }
      i += 4u;
    } else {
      return 0;
    }
  }
  return 1;
}

DRG_MAYBE_UNUSED static inline drg_fat_ptr drg_fat_ptr_read(int32_t fat) {
  drg_fat_ptr desc;
  desc.ptr = drg_mem_load_u32(fat);
  desc.len = drg_mem_load_u32(drg_i32_add(fat, 4));
  if (desc.len > 0u) {
    if (desc.ptr == 0u || (uint64_t)desc.ptr + (uint64_t)desc.len > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: view descriptor out of bounds");
    }
  }
  return desc;
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_write(int32_t fat, drg_fat_ptr desc) {
  drg_mem_store_u32(fat, desc.ptr);
  drg_mem_store_u32(drg_i32_add(fat, 4), desc.len);
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_validate_str(drg_fat_ptr desc) {
  if (desc.len > 0u) {
    if (desc.ptr == 0u || (uint64_t)desc.ptr + (uint64_t)desc.len > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: str descriptor out of bounds");
    }
    if (!drg_utf8_valid(&drg_mem[(size_t)desc.ptr], (size_t)desc.len)) {
      drg_trap("ffi: str descriptor contains invalid UTF-8");
    }
  }
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_validate_slice(drg_fat_ptr desc, uint32_t stride) {
  if (desc.len > 0u) {
    uint64_t extent = (uint64_t)desc.len * (uint64_t)stride;
    if (desc.ptr == 0u || extent > (uint64_t)drg_mem_bytes() ||
        (uint64_t)desc.ptr + extent > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: slice descriptor out of bounds");
    }
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_cstr_from_str(int32_t fat) {
  drg_fat_ptr desc = drg_fat_ptr_read(fat);
  int32_t out_addr;
  drg_fat_ptr_validate_str(desc);
  if (desc.len >= UINT32_MAX || (uint64_t)desc.len + 1u > (uint64_t)INT32_MAX) {
    drg_trap("ffi: drg_cstr_from_str length overflow");
  }
  out_addr = drg_arena_alloc_bytes((int32_t)(desc.len + 1u));
  if (desc.len > 0u) {
    memcpy(&drg_mem[(size_t)out_addr], &drg_mem[(size_t)desc.ptr], (size_t)desc.len);
  }
  drg_mem[(size_t)out_addr + (size_t)desc.len] = 0u;
  return out_addr;
}

DRG_MAYBE_UNUSED static inline void drg_cstr_free(int32_t ptr) {
  if (ptr == 0 || ptr < (int32_t)DRG_HEAP_BASE || (size_t)ptr >= drg_mem_bytes()) {
    drg_trap("ffi: drg_cstr_free invalid pointer");
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_opt_ptr_is_some(int32_t opt_addr) {
  int32_t tag = drg_mem_load_i32(opt_addr);
  if (tag != 0 && tag != 1) {
    drg_trap("ffi: invalid opt pointer tag");
  }
  return tag;
}

DRG_MAYBE_UNUSED static inline int32_t drg_opt_ptr_unwrap(int32_t opt_addr, uint32_t align) {
  int32_t tag = drg_opt_ptr_is_some(opt_addr);
  int32_t ptr;
  if (tag == 0) {
    drg_trap("ffi: unwrap of none opt pointer");
  }
  ptr = drg_mem_load_i32(drg_i32_add(opt_addr, 4));
  if (ptr == 0 || ptr < (int32_t)DRG_HEAP_BASE || (size_t)ptr >= drg_mem_bytes()) {
    drg_trap("ffi: opt pointer payload is null or out of bounds");
  }
  return drg_ptr_addr(ptr, align);
}

#endif /* DROGEN_RT_H */
