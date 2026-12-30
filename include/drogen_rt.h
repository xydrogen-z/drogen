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
 * Default linear memory
 *
 * A generated unit reaches linear memory only through the drg_mem_store_* and
 * drg_mem_load_* helpers, so a unit that never uses the memory primitives of Core IR never
 * touches the buffer. The buffer is one 64 KiB page, which matches the single page of
 * minimum one that the WebAssembly emitter declares in the Memory section. Every access
 * is bounds checked against that page and traps through drg_trap when the bytes it needs
 * are not inside it, so an out of bounds access is always a deterministic trap and never
 * undefined behaviour. The transfer itself goes through memcpy in both directions,
 * so the emitter never performs an unaligned access and never violates strict aliasing.
 * ------------------------------------------------------------------------------------- */

#define DRG_MEM_SIZE 65536u

DRG_MAYBE_UNUSED static uint8_t drg_mem[DRG_MEM_SIZE];

/* The bump pointer of the deterministic arena of issue #66. Addresses 0..7 are the null
 * sentinel of docs/ABI.md, so the heap pointer starts at 8 and every allocation is eight
 * byte aligned inside the same 64 KiB page the memory primitives address. */

#define DRG_HEAP_BASE 8u

DRG_MAYBE_UNUSED static uint32_t drg_heap_ptr = DRG_HEAP_BASE;

/* The base of the allocatable region. It is DRG_HEAP_BASE for a module without static
 * data, and a module with literals raises it above the static data region at start-up
 * through its own module local init helper, so an arena allocation can never overwrite a
 * string or bytes literal. */

DRG_MAYBE_UNUSED static uint32_t drg_heap_base = DRG_HEAP_BASE;

DRG_MAYBE_UNUSED static inline void drg_mem_store_i32(int32_t addr, int32_t val) {
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-i32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline int32_t drg_mem_load_i32(int32_t addr) {
  int32_t val = 0;
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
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
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-u32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u32(int32_t addr) {
  uint32_t val = 0u;
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-load-u32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_i64(int32_t addr, int64_t val) {
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-i64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline int64_t drg_mem_load_i64(int32_t addr) {
  int64_t val = 0;
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-load-i64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u64(int32_t addr, uint64_t val) {
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-u64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline uint64_t drg_mem_load_u64(int32_t addr) {
  uint64_t val = 0u;
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-load-u64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f32(int32_t addr, float val) {
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-f32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline float drg_mem_load_f32(int32_t addr) {
  float val = 0.0f;
  if (addr < 0 || (size_t)addr + 4u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-load-f32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f64(int32_t addr, double val) {
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-f64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline double drg_mem_load_f64(int32_t addr) {
  double val = 0.0;
  if (addr < 0 || (size_t)addr + 8u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-load-f64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u8(int32_t addr, uint32_t val) {
  uint8_t byte = (uint8_t)(val & 0xFFu);
  if (addr < 0 || (size_t)addr + 1u > (size_t)DRG_MEM_SIZE) {
    drg_trap("mem-store-u8 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &byte, 1u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u8(int32_t addr) {
  if (addr < 0 || (size_t)addr + 1u > (size_t)DRG_MEM_SIZE) {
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
  if (ptr < 0 || len < 0 || (size_t)ptr + (size_t)len > (size_t)DRG_MEM_SIZE) {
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
 * Deterministic arena bump allocator (issue #66)
 *
 * The three helpers below are the runtime half of the alloc-bytes, arena-mark, and
 * arena-reset primitives of Core IR. They bump one file scope pointer inside the same
 * 64 KiB page the memory primitives address, they align every allocation up to eight
 * bytes, and they report both a negative request and an exhausted page through drg_trap,
 * so an allocation failure is always a deterministic trap. These three helpers bump one
 * file scope pointer, so the arena needs no caller owned descriptor: the caller owns only
 * the returned offsets, and arena-reset hands a whole suffix of the page back to the next
 * allocation.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_arena_alloc_bytes(int32_t size) {
  uint32_t aligned;
  uint32_t next;
  if (size < 0) {
    drg_trap("alloc-bytes: negative size");
  }
  aligned = (drg_heap_ptr + 7u) & ~(uint32_t)7u;
  if (aligned > DRG_MEM_SIZE || (uint32_t)size > DRG_MEM_SIZE - aligned) {
    drg_trap("alloc-bytes: out of memory");
  }
  next = aligned + (uint32_t)size;
  if (next < aligned) {
    drg_trap("alloc-bytes: out of memory");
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

#endif /* DROGEN_RT_H */
