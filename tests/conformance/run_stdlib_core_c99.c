/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/core.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted core.c>. The emitted unit declares its
 * functions static, so the harness includes the unit directly instead of linking it, and
 * calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so i32-min becomes drg_fn_i32_x002dmin and is-pow2 becomes
 * drg_fn_is_x002dpow2. The i64 type maps to int64_t, the f64 type maps to double, and a
 * bool result is read as an int.
 *
 * The same input tuples and expected results are asserted in
 * tests/conformance/run_stdlib_core_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behavior for the pure core standard library of #73.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

static void drg_check(int line, const char *label, int actual, int expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

static void drg_check64(int line, const char *label, int64_t actual, int64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %lld, got %lld\n", line, label,
            (long long)expected, (long long)actual);
    drg_test_failures += 1;
  }
}

static void drg_checkf(int line, const char *label, double actual, double expected) {
  double diff = actual - expected;
  if (diff < 0.0) {
    diff = -diff;
  }
  drg_test_assertions += 1;
  if (!(diff < 1e-12)) {
    fprintf(stderr, "FAIL: line %d: %s: expected %.17g, got %.17g\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int)(actual), (int)(expected))

#define DRG_CHECK64(actual, expected) \
  drg_check64(__LINE__, #actual, (int64_t)(actual), (int64_t)(expected))

#define DRG_CHECKF(actual, expected) \
  drg_checkf(__LINE__, #actual, (double)(actual), (double)(expected))

int main(void) {
  /* i32-min and i32-max on negative, zero, positive, and the full range. */
  DRG_CHECK(drg_fn_i32_x002dmin(-5, 3), -5);
  DRG_CHECK(drg_fn_i32_x002dmin(3, 3), 3);
  DRG_CHECK(drg_fn_i32_x002dmin(0, -1), -1);
  DRG_CHECK(drg_fn_i32_x002dmin(INT32_MIN, INT32_MAX), INT32_MIN);
  DRG_CHECK(drg_fn_i32_x002dmax(-5, 3), 3);
  DRG_CHECK(drg_fn_i32_x002dmax(3, 3), 3);
  DRG_CHECK(drg_fn_i32_x002dmax(0, -1), 0);
  DRG_CHECK(drg_fn_i32_x002dmax(INT32_MIN, INT32_MAX), INT32_MAX);

  /* i32-abs wraps on INT32_MIN instead of trapping. */
  DRG_CHECK(drg_fn_i32_x002dabs(0), 0);
  DRG_CHECK(drg_fn_i32_x002dabs(7), 7);
  DRG_CHECK(drg_fn_i32_x002dabs(-7), 7);
  DRG_CHECK(drg_fn_i32_x002dabs(INT32_MAX), INT32_MAX);
  DRG_CHECK(drg_fn_i32_x002dabs(INT32_MIN), INT32_MIN);

  /* i32-clamp below, inside, above, and at the edges. */
  DRG_CHECK(drg_fn_i32_x002dclamp(-5, 0, 10), 0);
  DRG_CHECK(drg_fn_i32_x002dclamp(5, 0, 10), 5);
  DRG_CHECK(drg_fn_i32_x002dclamp(15, 0, 10), 10);
  DRG_CHECK(drg_fn_i32_x002dclamp(0, 0, 0), 0);
  DRG_CHECK(drg_fn_i32_x002dclamp(INT32_MIN, -1, 1), -1);

  /* i32-sign maps negative to -1, zero to 0, and positive to 1. */
  DRG_CHECK(drg_fn_i32_x002dsign(-9), -1);
  DRG_CHECK(drg_fn_i32_x002dsign(0), 0);
  DRG_CHECK(drg_fn_i32_x002dsign(9), 1);
  DRG_CHECK(drg_fn_i32_x002dsign(INT32_MIN), -1);
  DRG_CHECK(drg_fn_i32_x002dsign(INT32_MAX), 1);

  /* i64 helpers mirror the i32 ones, including the wrapping INT64_MIN negation. */
  DRG_CHECK64(drg_fn_i64_x002dmin(-5, 3), -5);
  DRG_CHECK64(drg_fn_i64_x002dmin(0, -1), -1);
  DRG_CHECK64(drg_fn_i64_x002dmin(INT64_MIN, INT64_MAX), INT64_MIN);
  DRG_CHECK64(drg_fn_i64_x002dmax(-5, 3), 3);
  DRG_CHECK64(drg_fn_i64_x002dmax(0, -1), 0);
  DRG_CHECK64(drg_fn_i64_x002dmax(INT64_MIN, INT64_MAX), INT64_MAX);
  DRG_CHECK64(drg_fn_i64_x002dabs(0), 0);
  DRG_CHECK64(drg_fn_i64_x002dabs(7), 7);
  DRG_CHECK64(drg_fn_i64_x002dabs(-7), 7);
  DRG_CHECK64(drg_fn_i64_x002dabs(INT64_MIN), INT64_MIN);
  DRG_CHECK64(drg_fn_i64_x002dclamp(-5, 0, 10), 0);
  DRG_CHECK64(drg_fn_i64_x002dclamp(5, 0, 10), 5);
  DRG_CHECK64(drg_fn_i64_x002dclamp(15, 0, 10), 10);
  DRG_CHECK64(drg_fn_i64_x002dclamp(0, 0, 0), 0);

  /* f64 helpers. */
  DRG_CHECKF(drg_fn_f64_x002dmin(-1.5, 2.5), -1.5);
  DRG_CHECKF(drg_fn_f64_x002dmin(2.5, -1.5), -1.5);
  DRG_CHECKF(drg_fn_f64_x002dmin(0.0, 0.0), 0.0);
  DRG_CHECKF(drg_fn_f64_x002dmax(-1.5, 2.5), 2.5);
  DRG_CHECKF(drg_fn_f64_x002dmax(2.5, -1.5), 2.5);
  DRG_CHECKF(drg_fn_f64_x002dmax(0.0, 0.0), 0.0);
  DRG_CHECKF(drg_fn_f64_x002dabs(0.0), 0.0);
  DRG_CHECKF(drg_fn_f64_x002dabs(3.5), 3.5);
  DRG_CHECKF(drg_fn_f64_x002dabs(-3.5), 3.5);
  DRG_CHECKF(drg_fn_f64_x002dclamp(-1.5, 0.0, 1.0), 0.0);
  DRG_CHECKF(drg_fn_f64_x002dclamp(0.5, 0.0, 1.0), 0.5);
  DRG_CHECKF(drg_fn_f64_x002dclamp(1.5, 0.0, 1.0), 1.0);

  /* bit-get reads one bit without sign extension, and the position is masked with 31. */
  DRG_CHECK(drg_fn_bit_x002dget(10, 0), 0);
  DRG_CHECK(drg_fn_bit_x002dget(10, 1), 1);
  DRG_CHECK(drg_fn_bit_x002dget(10, 3), 1);
  DRG_CHECK(drg_fn_bit_x002dget(-1, 31), 1);
  DRG_CHECK(drg_fn_bit_x002dget(INT32_MIN, 30), 0);
  DRG_CHECK(drg_fn_bit_x002dget(INT32_MIN, 31), 1);
  DRG_CHECK(drg_fn_bit_x002dget(10, 33), 1);

  /* bit-set, bit-clear, and bit-toggle on zero, populated, negative, and top bit inputs. */
  DRG_CHECK(drg_fn_bit_x002dset(0, 3), 8);
  DRG_CHECK(drg_fn_bit_x002dset(8, 3), 8);
  DRG_CHECK(drg_fn_bit_x002dset(-1, 0), -1);
  DRG_CHECK(drg_fn_bit_x002dset(0, 31), INT32_MIN);
  DRG_CHECK(drg_fn_bit_x002dset(0, 33), 2);
  DRG_CHECK(drg_fn_bit_x002dclear(-1, 0), -2);
  DRG_CHECK(drg_fn_bit_x002dclear(15, 2), 11);
  DRG_CHECK(drg_fn_bit_x002dclear(0, 5), 0);
  DRG_CHECK(drg_fn_bit_x002dclear(-1, 31), INT32_MAX);
  DRG_CHECK(drg_fn_bit_x002dtoggle(0, 0), 1);
  DRG_CHECK(drg_fn_bit_x002dtoggle(1, 0), 0);
  DRG_CHECK(drg_fn_bit_x002dtoggle(-1, 31), INT32_MAX);
  DRG_CHECK(drg_fn_bit_x002dtoggle(0, 31), INT32_MIN);

  /* is-pow2 is true only for a strictly positive single-bit value. */
  DRG_CHECK(drg_fn_is_x002dpow2(0), 0);
  DRG_CHECK(drg_fn_is_x002dpow2(1), 1);
  DRG_CHECK(drg_fn_is_x002dpow2(8), 1);
  DRG_CHECK(drg_fn_is_x002dpow2(6), 0);
  DRG_CHECK(drg_fn_is_x002dpow2(1073741824), 1);
  DRG_CHECK(drg_fn_is_x002dpow2(-8), 0);
  DRG_CHECK(drg_fn_is_x002dpow2(1073741823), 0);
  DRG_CHECK(drg_fn_is_x002dpow2(INT32_MIN), 0);
  DRG_CHECK(drg_fn_is_x002dpow2(INT32_MAX), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib core exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib core exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
