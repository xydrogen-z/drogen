/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/casts.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted casts.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so widen-s becomes drg_fn_widen_x002ds, wrap-i64 becomes
 * drg_fn_wrap_x002di64, and trunc-f64-i32 becomes drg_fn_trunc_x002df64_x002di32.
 *
 * The same input tuples and expected results are asserted in
 * tests/conformance/run_casts_wasm.mjs, so the Wasm and C99 backends are pinned to one
 * behavior for the explicit numeric conversions of #86.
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

static void drg_check_double(int line, const char *label, double actual, double expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %f, got %f\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int)(actual), (int)(expected))

#define DRG_CHECK64(actual, expected) \
  drg_check64(__LINE__, #actual, (int64_t)(actual), (int64_t)(expected))

#define DRG_CHECK_DOUBLE(actual, expected) \
  drg_check_double(__LINE__, #actual, (double)(actual), (double)(expected))

int main(void) {
  /* A signed widening conversion keeps the sign, so -1 stays -1. */
  DRG_CHECK64(drg_fn_widen_x002ds(-1), -1);
  DRG_CHECK64(drg_fn_widen_x002ds(INT32_MAX), 2147483647);
  DRG_CHECK64(drg_fn_widen_x002ds(INT32_MIN), -2147483648);

  /* An unsigned widening conversion reinterprets the bit pattern, so -1 is 2^32 - 1. */
  DRG_CHECK64(drg_fn_widen_x002du(-1), 4294967295);
  DRG_CHECK64(drg_fn_widen_x002du(0), 0);

  /* A wrap keeps the low 32 bits only. */
  DRG_CHECK(drg_fn_wrap_x002di64(INT64_C(0x10000002a)), 42);
  DRG_CHECK(drg_fn_wrap_x002di64(-1), -1);
  DRG_CHECK(drg_fn_wrap_x002di64(INT64_C(4294967296)), 0);

  /* An integer to float conversion is exact for small magnitudes. */
  DRG_CHECK_DOUBLE(drg_fn_int_x002dto_x002df64(-7), -7.0);
  DRG_CHECK_DOUBLE(drg_fn_int_x002dto_x002df64(0), 0.0);
  DRG_CHECK_DOUBLE(drg_fn_int_x002dto_x002df64(123456), 123456.0);

  /* A float width conversion never traps and is exact for binary fractions. */
  DRG_CHECK_DOUBLE(drg_fn_f64_x002dto_x002df32(1.5), 1.5);
  DRG_CHECK_DOUBLE(drg_fn_f64_x002dto_x002df32(-0.25), -0.25);
  DRG_CHECK_DOUBLE(drg_fn_f32_x002dto_x002df64(2.25f), 2.25);
  DRG_CHECK_DOUBLE(drg_fn_f32_x002dto_x002df64(-3.5f), -3.5);

  /* A truncation truncates toward zero, so -3.9 becomes -3 and 42.8 becomes 42. */
  DRG_CHECK(drg_fn_trunc_x002df64_x002di32(-3.9), -3);
  DRG_CHECK(drg_fn_trunc_x002df64_x002di32(42.8), 42);
  DRG_CHECK(drg_fn_trunc_x002df64_x002di32(0.0), 0);
  DRG_CHECK(drg_fn_trunc_x002df64_x002du32(123.7), 123);
  DRG_CHECK(drg_fn_trunc_x002df64_x002du32(0.9), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 casts exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 casts exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
