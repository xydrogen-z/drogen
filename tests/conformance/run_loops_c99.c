/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/loops.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted loops.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped
 * by c99-safe-name, so sum-to becomes drg_fn_sum_x002dto.
 *
 * The same seven inputs and expected results are asserted in
 * tests/conformance/run_loops_wasm.mjs, so the Wasm and C99 backends are pinned to one
 * behavior for the loop and recur example of issue #46.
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
  DRG_CHECK(drg_fn_sum_x002dto(0), 0);
  DRG_CHECK(drg_fn_sum_x002dto(5), 15);
  DRG_CHECK(drg_fn_sum_x002dto(10), 55);

  DRG_CHECK(drg_fn_fact(0), 1);
  DRG_CHECK(drg_fn_fact(5), 120);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 loops exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 loops exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
