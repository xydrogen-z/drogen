/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/float_math.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted float_math.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so fma-f64 becomes drg_fn_fma_x002df64 and lerp-f64
 * becomes drg_fn_lerp_x002df64. The f64 type maps to C double.
 *
 * The same four input tuples and expected results are asserted in
 * tests/conformance/run_float_math_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behavior for the f64 example of #53.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

static void drg_check(int line, const char *label, double actual, double expected) {
  double diff = actual - expected;
  if (diff < 0.0) {
    diff = -diff;
  }
  drg_test_assertions += 1;
  if (!(diff < 1e-9)) {
    fprintf(stderr, "FAIL: line %d: %s: expected %.17g, got %.17g\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (double)(actual), (double)(expected))

int main(void) {
  DRG_CHECK(drg_fn_fma_x002df64(2.0, 3.0, 4.0), 10.0);
  DRG_CHECK(drg_fn_fma_x002df64(1.5, 4.0, -1.0), 5.0);

  DRG_CHECK(drg_fn_lerp_x002df64(0.0, 10.0, 0.25), 2.5);
  DRG_CHECK(drg_fn_lerp_x002df64(10.0, 20.0, 0.5), 15.0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 float_math exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 float_math exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
