/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/math_utils.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted math_utils.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so clamp-positive becomes drg_fn_clamp_x002dpositive and
 * sum-of-squares becomes drg_fn_sum_x002dof_x002dsquares.
 *
 * The same eight input tuples and expected results are asserted in
 * tests/conformance/run_math_utils_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behavior for the i32 math example of #44.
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

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int)(actual), (int)(expected))

int main(void) {
  DRG_CHECK(drg_fn_square(0), 0);
  DRG_CHECK(drg_fn_square(5), 25);
  DRG_CHECK(drg_fn_square(-4), 16);

  DRG_CHECK(drg_fn_clamp_x002dpositive(-5), 0);
  DRG_CHECK(drg_fn_clamp_x002dpositive(0), 0);
  DRG_CHECK(drg_fn_clamp_x002dpositive(9), 9);

  DRG_CHECK(drg_fn_sum_x002dof_x002dsquares(3, 4), 25);
  DRG_CHECK(drg_fn_sum_x002dof_x002dsquares(-2, 5), 29);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 math_utils exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 math_utils exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
