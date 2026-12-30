/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Differential Wasm-vs-C99 execution oracle, C99 side (issue #98).
 *
 * This file is the native half of tests/conformance/run_differential.mjs. It is compiled
 * once per generated unit, so the four emitted modules never share a translation unit:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude -I. \
 *     -DDRG_DIFF_MODE=1 -DDRG_UNIT='"build/diff/math_utils.c"' \
 *     -o build/diff/runner1 tests/conformance/run_differential_c99.c
 *
 *   mode 1: math_utils     (square, clamp-positive, sum-of-squares)
 *   mode 2: bitwise_ops    (bit-mix, shl-masked, shr-signed, shr-unsigned,
 *                           rem-signed, rem-unsigned, bool-combo, i64-rem-shift)
 *   mode 3: casts          (widen-s, widen-u, wrap-i64, int-to-f64, trunc-f64-i32,
 *                           trunc-f64-u32, f64-to-f32, f32-to-f64)
 *   mode 4: stdlib_core    (i32-min, i32-max, i32-abs, i32-clamp, is-pow2)
 *
 * The vector stream comes from the xorshift32 generator below with the fixed seed
 * 0xD06E1234. The JavaScript driver carries the same generator and the same vector
 * loop, so both sides feed identical inputs to identical functions. Every vector prints
 * one canonical line:
 *
 *   <function>:<vector-index>=<result>
 *
 * An i32 result prints as eight lowercase hex digits of its bit pattern, an i64 result
 * as sixteen, an f64 result as sixteen, an f32 result as eight, a NaN result prints the
 * token "nan" so the NaN class matches strictly while -0.0 keeps its sign bit, and a
 * bool result prints 0 or 1. The driver compares the stdout line sets bit for bit.
 *
 * Trap edges stay out of the vector stream on purpose: a remainder by zero and a float
 * to integer truncation that is out of range abort the C99 process and trap in
 * WebAssembly. The generator therefore never feeds a remainder a zero divisor, and the
 * truncation vectors pass through a deterministic range guard that both sides apply.
 */

#include "drogen_rt.h"

#ifndef DRG_DIFF_MODE
#error "compile with -DDRG_DIFF_MODE=1 (math_utils), 2 (bitwise_ops), 3 (casts), or 4 (stdlib_core)"
#endif

#ifndef DRG_UNIT
#error "compile with -DDRG_UNIT='\"path/to/emitted_unit.c\"'"
#endif

#include DRG_UNIT

#include <inttypes.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* ---------------------------------------------------------------------------------------
 * Deterministic generator, fixed seed 0xD06E1234
 * ------------------------------------------------------------------------------------- */

#define DRG_DIFF_SEED UINT32_C(0xD06E1234)

#define DRG_DIFF_EDGE_RANDOM 12
#define DRG_DIFF_PAIR_RANDOM 14
#define DRG_DIFF_TRIPLE_RANDOM 12
#define DRG_DIFF_BOOL_RANDOM 16
#define DRG_DIFF_I64_RANDOM 12
#define DRG_DIFF_F64_RANDOM 12
#define DRG_DIFF_F32_RANDOM 12
#define DRG_DIFF_TRUNC_RANDOM 12

static uint32_t drg_diff_state = DRG_DIFF_SEED;

static uint32_t drg_diff_next(void) {
  uint32_t s = drg_diff_state;
  s ^= s << 13;
  s ^= s >> 17;
  s ^= s << 5;
  drg_diff_state = s;
  return s;
}

static int64_t drg_diff_random_i64(void) {
  uint64_t hi = (uint64_t)drg_diff_next();
  uint64_t lo = (uint64_t)drg_diff_next();
  return (int64_t)((hi << 32) | lo);
}

static double drg_diff_random_f64(void) {
  uint64_t hi = (uint64_t)drg_diff_next();
  uint64_t lo = (uint64_t)drg_diff_next();
  uint64_t bits = (hi << 32) | lo;
  double v;
  memcpy(&v, &bits, sizeof v);
  return v;
}

static double drg_diff_f64_from_bits(uint64_t bits) {
  double v;
  memcpy(&v, &bits, sizeof v);
  return v;
}

static float drg_diff_f32_from_bits(uint32_t bits) {
  float v;
  memcpy(&v, &bits, sizeof v);
  return v;
}

/* ---------------------------------------------------------------------------------------
 * Canonical result lines
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static void drg_diff_emit_i32(const char *fn, int idx, int32_t v) {
  printf("%s:%d=%08" PRIx32 "\n", fn, idx, (uint32_t)v);
}

DRG_MAYBE_UNUSED static void drg_diff_emit_i64(const char *fn, int idx, int64_t v) {
  printf("%s:%d=%016" PRIx64 "\n", fn, idx, (uint64_t)v);
}

DRG_MAYBE_UNUSED static void drg_diff_emit_f64(const char *fn, int idx, double v) {
  uint64_t bits;
  if (isnan(v)) {
    printf("%s:%d=nan\n", fn, idx);
    return;
  }
  memcpy(&bits, &v, sizeof bits);
  printf("%s:%d=%016" PRIx64 "\n", fn, idx, bits);
}

DRG_MAYBE_UNUSED static void drg_diff_emit_f32(const char *fn, int idx, float v) {
  uint32_t bits;
  if (isnan(v)) {
    printf("%s:%d=nan\n", fn, idx);
    return;
  }
  memcpy(&bits, &v, sizeof bits);
  printf("%s:%d=%08" PRIx32 "\n", fn, idx, bits);
}

DRG_MAYBE_UNUSED static void drg_diff_emit_bool(const char *fn, int idx, int32_t v) {
  printf("%s:%d=%d\n", fn, idx, v != 0 ? 1 : 0);
}

/* ---------------------------------------------------------------------------------------
 * Edge tables, mirrored byte for byte by the JavaScript driver
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static const int32_t drg_diff_i32_edges[] = {
  0, 1, -1, 2, -2, 7, -7, 8, -8, 10, -10, 90, 255, 309,
  31, 32, 33, 60, 63, 64, 65,
  1073741823, 1073741824, 2147483646, INT32_MAX, -INT32_MAX, INT32_MIN
};

DRG_MAYBE_UNUSED static const int32_t drg_diff_i32_pairs[][2] = {
  { 0, 0 }, { 1, 1 }, { -1, 1 }, { 1, -1 }, { -1, -1 },
  { 7, 3 }, { -7, 3 }, { 7, -3 }, { -7, -3 },
  { 309, 10 }, { 255, 4 },
  { 1, 31 }, { 1, 32 }, { 1, 33 },
  { -1, 31 }, { -1, 32 }, { -1, 63 }, { -1, 64 },
  { -16, 2 }, { -16, 34 },
  { INT32_MIN, -1 }, { INT32_MAX, 1 },
  { INT32_MIN, 31 }, { INT32_MAX, 31 },
  { 1073741824, 1 }, { 1073741823, 31 }
};

DRG_MAYBE_UNUSED static const int32_t drg_diff_i32_triples[][3] = {
  { 0, 0, 0 }, { 5, 0, 10 }, { -5, 0, 10 }, { 15, 0, 10 },
  { INT32_MIN, -1, 1 }, { INT32_MAX, -1, 1 },
  { INT32_MAX, INT32_MIN, INT32_MAX }, { INT32_MIN, INT32_MIN, INT32_MAX },
  { 10, 10, 10 }, { 10, 11, 20 }, { 0, -1, 0 }, { 7, 7, 3 }
};

DRG_MAYBE_UNUSED static const int64_t drg_diff_i64_edges[] = {
  INT64_C(0), INT64_C(1), INT64_C(-1), INT64_C(42), INT64_C(-42),
  INT64_C(4294967295), INT64_C(4294967296), INT64_C(4294967297),
  INT64_C(-4294967296), INT64_C(68719476778),
  INT64_C(2147483647), INT64_C(-2147483648), INT64_C(2147483648),
  INT64_C(-2147483649), INT64_MAX, INT64_MIN
};

DRG_MAYBE_UNUSED static const int64_t drg_diff_i64_triples[][3] = {
  { INT64_C(-11), INT64_C(4), INT64_C(65) },
  { INT64_MIN, INT64_C(-1), INT64_C(1) },
  { INT64_MAX, INT64_C(1), INT64_C(63) },
  { INT64_C(-1), INT64_C(2), INT64_C(64) },
  { INT64_C(0), INT64_C(1), INT64_C(0) },
  { INT64_C(0), INT64_C(5), INT64_C(63) },
  { INT64_MAX, INT64_C(-1), INT64_C(0) },
  { INT64_MIN, INT64_C(2), INT64_C(63) },
  { INT64_C(1234567890123), INT64_C(1000000007), INT64_C(33) },
  { INT64_C(-1234567890123), INT64_C(1000000007), INT64_C(33) },
  { INT64_MIN, INT64_C(-1), INT64_C(63) },
  { INT64_C(7), INT64_C(-3), INT64_C(64) }
};

/* f64 edge values as raw bit patterns so the exact pattern reaches both backends. */
DRG_MAYBE_UNUSED static const uint64_t drg_diff_f64_edges_bits[] = {
  UINT64_C(0x0000000000000000), /* +0.0 */
  UINT64_C(0x8000000000000000), /* -0.0 */
  UINT64_C(0x3FF0000000000000), /* 1.0 */
  UINT64_C(0xBFF0000000000000), /* -1.0 */
  UINT64_C(0x3FE0000000000000), /* 0.5 */
  UINT64_C(0xBFE0000000000000), /* -0.5 */
  UINT64_C(0x3FF8000000000000), /* 1.5 */
  UINT64_C(0xBFD0000000000000), /* -0.25 */
  UINT64_C(0x3FB999999999999A), /* 0.1 */
  UINT64_C(0x47EFFFFFE0000000), /* FLT_MAX widened */
  UINT64_C(0x47F0000000000000), /* 3.5e38, overflows f32 to infinity */
  UINT64_C(0xC7F0000000000000), /* -3.5e38, overflows f32 to -infinity */
  UINT64_C(0x36A0000000000000), /* smallest f32 subnormal widened */
  UINT64_C(0x36A0000000000001), /* next f32 subnormal step */
  UINT64_C(0x380FFFFFE0000000), /* just below the smallest f32 normal */
  UINT64_C(0x3810000000000000), /* smallest f32 normal */
  UINT64_C(0x7FEFFFFFFFFFFFFF), /* DBL_MAX */
  UINT64_C(0xFFEFFFFFFFFFFFFF), /* -DBL_MAX */
  UINT64_C(0x41DFFFFFFFC00000), /* 2147483647.0 */
  UINT64_C(0xC1E0000000000000), /* -2147483648.0 */
  UINT64_C(0x41DFFFFFFFD00000), /* 2147483647.5 */
  UINT64_C(0x7FF0000000000000), /* positive infinity */
  UINT64_C(0xFFF0000000000000), /* negative infinity */
  UINT64_C(0x7FF8000000000000), /* quiet NaN */
  UINT64_C(0x7FF8000000000001), /* quiet NaN with payload */
  UINT64_C(0x7FF0000000000001)  /* signaling NaN */
};

/* f32 edge values as raw bit patterns. */
DRG_MAYBE_UNUSED static const uint32_t drg_diff_f32_edges_bits[] = {
  UINT32_C(0x00000000), UINT32_C(0x80000000), UINT32_C(0x3F800000),
  UINT32_C(0xBF800000), UINT32_C(0x3FC00000), UINT32_C(0xBFD00000),
  UINT32_C(0x3DCCCCCD), UINT32_C(0x7F7FFFFF), UINT32_C(0xFF7FFFFF),
  UINT32_C(0x00000001), UINT32_C(0x80000001), UINT32_C(0x00800000),
  UINT32_C(0x80800000), UINT32_C(0x7F800000), UINT32_C(0xFF800000),
  UINT32_C(0x7FC00000), UINT32_C(0x7F800001), UINT32_C(0x42F6E979),
  UINT32_C(0x4B000000), UINT32_C(0x4F000000)
};

/* Truncation-safe f64 edge values, all exact in binary so both languages read the same
 * double from the same literal. */
DRG_MAYBE_UNUSED static const double drg_diff_f64_safe_edges[] = {
  0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 3.9, -3.9, 42.8, -42.8,
  123.7, -123.7, 0.9, -0.9, 1e-9, -1e-9,
  2147483647.0, -2147483648.0, 2147483647.5, -2147483647.5,
  4294967295.0, 4294967295.9, -0.5, 4294967295.5
};

/* Deterministic range guards that keep the truncation vectors inside the trap-free
 * range of both backends. NaN fails both comparisons and maps to 0.0. */
static double drg_diff_guard_i32(double x) {
  if (!(x >= -2147483648.0 && x < 2147483648.0)) {
    return 0.0;
  }
  return x;
}

static double drg_diff_guard_u32(double x) {
  if (!(x > -1.0 && x < 4294967296.0)) {
    return 0.0;
  }
  return x;
}

/* ---------------------------------------------------------------------------------------
 * Vector loops, mirrored by the JavaScript driver
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static void drg_diff_i32_to_i32(const char *fn, int32_t (*f)(int32_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_edges / sizeof drg_diff_i32_edges[0]; i++) {
    drg_diff_emit_i32(fn, idx, f(drg_diff_i32_edges[i]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_EDGE_RANDOM; i++) {
    drg_diff_emit_i32(fn, idx, f((int32_t)drg_diff_next()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i32_to_bool(const char *fn, int32_t (*f)(int32_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_edges / sizeof drg_diff_i32_edges[0]; i++) {
    drg_diff_emit_bool(fn, idx, f(drg_diff_i32_edges[i]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_EDGE_RANDOM; i++) {
    drg_diff_emit_bool(fn, idx, f((int32_t)drg_diff_next()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i32_to_i64(const char *fn, int64_t (*f)(int32_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_edges / sizeof drg_diff_i32_edges[0]; i++) {
    drg_diff_emit_i64(fn, idx, f(drg_diff_i32_edges[i]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_EDGE_RANDOM; i++) {
    drg_diff_emit_i64(fn, idx, f((int32_t)drg_diff_next()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i32_to_f64(const char *fn, double (*f)(int32_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_edges / sizeof drg_diff_i32_edges[0]; i++) {
    drg_diff_emit_f64(fn, idx, f(drg_diff_i32_edges[i]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_EDGE_RANDOM; i++) {
    drg_diff_emit_f64(fn, idx, f((int32_t)drg_diff_next()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i32_pair(const char *fn, int32_t (*f)(int32_t, int32_t),
                                               int nonzero_b) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_pairs / sizeof drg_diff_i32_pairs[0]; i++) {
    int32_t a = drg_diff_i32_pairs[i][0];
    int32_t b = drg_diff_i32_pairs[i][1];
    if (nonzero_b != 0 && b == 0) {
      b = 1;
    }
    drg_diff_emit_i32(fn, idx, f(a, b));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_PAIR_RANDOM; i++) {
    int32_t a = (int32_t)drg_diff_next();
    int32_t b = (int32_t)drg_diff_next();
    if (nonzero_b != 0 && b == 0) {
      b = 1;
    }
    drg_diff_emit_i32(fn, idx, f(a, b));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i32_triple(const char *fn,
                                                 int32_t (*f)(int32_t, int32_t, int32_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i32_triples / sizeof drg_diff_i32_triples[0]; i++) {
    drg_diff_emit_i32(fn, idx,
                      f(drg_diff_i32_triples[i][0], drg_diff_i32_triples[i][1],
                        drg_diff_i32_triples[i][2]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_TRIPLE_RANDOM; i++) {
    int32_t a = (int32_t)drg_diff_next();
    int32_t b = (int32_t)drg_diff_next();
    int32_t c = (int32_t)drg_diff_next();
    drg_diff_emit_i32(fn, idx, f(a, b, c));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_bool_pair(const char *fn, int32_t (*f)(int32_t, int32_t)) {
  size_t i;
  int idx = 0;
  static const int32_t combos[4][2] = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 1, 1 } };
  for (i = 0; i < 4u; i++) {
    drg_diff_emit_bool(fn, idx, f(combos[i][0], combos[i][1]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_BOOL_RANDOM; i++) {
    int32_t a = (int32_t)(drg_diff_next() & 1u);
    int32_t b = (int32_t)(drg_diff_next() & 1u);
    drg_diff_emit_bool(fn, idx, f(a, b));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i64_to_i32(const char *fn, int32_t (*f)(int64_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i64_edges / sizeof drg_diff_i64_edges[0]; i++) {
    drg_diff_emit_i32(fn, idx, f(drg_diff_i64_edges[i]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_I64_RANDOM; i++) {
    drg_diff_emit_i32(fn, idx, f(drg_diff_random_i64()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_i64_triple_rem(const char *fn,
                                                     int64_t (*f)(int64_t, int64_t, int64_t)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_i64_triples / sizeof drg_diff_i64_triples[0]; i++) {
    drg_diff_emit_i64(fn, idx,
                      f(drg_diff_i64_triples[i][0], drg_diff_i64_triples[i][1],
                        drg_diff_i64_triples[i][2]));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_TRIPLE_RANDOM; i++) {
    int64_t a = drg_diff_random_i64();
    int64_t b = drg_diff_random_i64();
    int64_t s = drg_diff_random_i64();
    if (b == 0) {
      b = 1;
    }
    drg_diff_emit_i64(fn, idx, f(a, b, s));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_f64_to_f32(const char *fn, float (*f)(double)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_f64_edges_bits / sizeof drg_diff_f64_edges_bits[0]; i++) {
    drg_diff_emit_f32(fn, idx, f(drg_diff_f64_from_bits(drg_diff_f64_edges_bits[i])));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_F64_RANDOM; i++) {
    drg_diff_emit_f32(fn, idx, f(drg_diff_random_f64()));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_f32_to_f64(const char *fn, double (*f)(float)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_f32_edges_bits / sizeof drg_diff_f32_edges_bits[0]; i++) {
    drg_diff_emit_f64(fn, idx, f(drg_diff_f32_from_bits(drg_diff_f32_edges_bits[i])));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_F32_RANDOM; i++) {
    drg_diff_emit_f64(fn, idx, f(drg_diff_f32_from_bits(drg_diff_next())));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_f64_to_i32(const char *fn, int32_t (*f)(double)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_f64_safe_edges / sizeof drg_diff_f64_safe_edges[0]; i++) {
    drg_diff_emit_i32(fn, idx, f(drg_diff_guard_i32(drg_diff_f64_safe_edges[i])));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_TRUNC_RANDOM; i++) {
    drg_diff_emit_i32(fn, idx, f(drg_diff_guard_i32(drg_diff_random_f64())));
    idx += 1;
  }
}

DRG_MAYBE_UNUSED static void drg_diff_f64_to_u32(const char *fn, uint32_t (*f)(double)) {
  size_t i;
  int idx = 0;
  for (i = 0; i < sizeof drg_diff_f64_safe_edges / sizeof drg_diff_f64_safe_edges[0]; i++) {
    drg_diff_emit_i32(fn, idx, (int32_t)f(drg_diff_guard_u32(drg_diff_f64_safe_edges[i])));
    idx += 1;
  }
  for (i = 0; i < (size_t)DRG_DIFF_TRUNC_RANDOM; i++) {
    drg_diff_emit_i32(fn, idx, (int32_t)f(drg_diff_guard_u32(drg_diff_random_f64())));
    idx += 1;
  }
}

/* ---------------------------------------------------------------------------------------
 * Mode dispatch
 * ------------------------------------------------------------------------------------- */

int main(void) {
#if DRG_DIFF_MODE == 1
  drg_diff_i32_to_i32("square", drg_fn_square);
  drg_diff_i32_to_i32("clamp-positive", drg_fn_clamp_x002dpositive);
  drg_diff_i32_pair("sum-of-squares", drg_fn_sum_x002dof_x002dsquares, 0);
#elif DRG_DIFF_MODE == 2
  drg_diff_i32_pair("bit-mix", drg_fn_bit_x002dmix, 0);
  drg_diff_i32_pair("shl-masked", drg_fn_shl_x002dmasked, 0);
  drg_diff_i32_pair("shr-signed", drg_fn_shr_x002dsigned, 0);
  drg_diff_i32_pair("shr-unsigned", drg_fn_shr_x002dunsigned, 0);
  drg_diff_i32_pair("rem-signed", drg_fn_rem_x002dsigned, 1);
  drg_diff_i32_pair("rem-unsigned", drg_fn_rem_x002dunsigned, 1);
  drg_diff_bool_pair("bool-combo", drg_fn_bool_x002dcombo);
  drg_diff_i64_triple_rem("i64-rem-shift", drg_fn_i64_x002drem_x002dshift);
#elif DRG_DIFF_MODE == 3
  drg_diff_i32_to_i64("widen-s", drg_fn_widen_x002ds);
  drg_diff_i32_to_i64("widen-u", drg_fn_widen_x002du);
  drg_diff_i64_to_i32("wrap-i64", drg_fn_wrap_x002di64);
  drg_diff_i32_to_f64("int-to-f64", drg_fn_int_x002dto_x002df64);
  drg_diff_f64_to_f32("f64-to-f32", drg_fn_f64_x002dto_x002df32);
  drg_diff_f32_to_f64("f32-to-f64", drg_fn_f32_x002dto_x002df64);
  drg_diff_f64_to_i32("trunc-f64-i32", drg_fn_trunc_x002df64_x002di32);
  drg_diff_f64_to_u32("trunc-f64-u32", drg_fn_trunc_x002df64_x002du32);
#elif DRG_DIFF_MODE == 4
  drg_diff_i32_pair("i32-min", drg_fn_i32_x002dmin, 0);
  drg_diff_i32_pair("i32-max", drg_fn_i32_x002dmax, 0);
  drg_diff_i32_to_i32("i32-abs", drg_fn_i32_x002dabs);
  drg_diff_i32_triple("i32-clamp", drg_fn_i32_x002dclamp);
  drg_diff_i32_to_bool("is-pow2", drg_fn_is_x002dpow2);
#else
#error "DRG_DIFF_MODE must be 1, 2, 3, or 4"
#endif
  return 0;
}
