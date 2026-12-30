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
#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>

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
 * Capability gated io hooks
 *
 * The print_i32 shim is the only io hook the v0.1 backends lower. The emitted
 * translation unit reaches it only when the module declares the io effect and carries the
 * io capability token, so the set of hooks a unit touches can be enumerated by scanning
 * the generated text.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline void drg_io_print_i32(int32_t v) {
  printf("%d\n", (int)v);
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
