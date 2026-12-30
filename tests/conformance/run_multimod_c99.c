/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/multimod/app.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted multimod.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. The
 * imported math_lib.drg helpers are mangled to <module>__<name> and kept internal, so the
 * only callable entry points are the exports of app.drg.
 *
 * The same tuples and expected results are asserted in run_multimod_wasm.mjs, so the Wasm
 * and C99 backends are pinned to one behavior for the multi-module program of #69.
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
  DRG_CHECK(drg_fn_answer(3, 4), 25);
  DRG_CHECK(drg_fn_answer(-2, 5), 29);

  DRG_CHECK(drg_fn_double_x002dsquare(5), 50);
  DRG_CHECK(drg_fn_double_x002dsquare(-4), 32);

  DRG_CHECK(drg_fn_cube_x002dplus_x002done(3), 28);
  DRG_CHECK(drg_fn_cube_x002dplus_x002done(-2), -7);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 multimod exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 multimod exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
