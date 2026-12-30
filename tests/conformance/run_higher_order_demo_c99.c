/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/higher_order_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted higher_order_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so apply-twice becomes drg_fn_apply_x002dtwice.
 *
 * The function reference table of issue #70 gives the referenced functions the slots they
 * take in declaration order: add-one is 0, double is 1, i32-add is 2, and i32-mul is 3.
 * A function reference is an int32_t slot, and the exported helpers take that slot as
 * their first argument, so the harness can pass a callback by reference from outside.
 *
 * The same inputs and expected values are asserted in
 * tests/conformance/run_higher_order_demo_wasm.mjs, so the Wasm and C99 backends are
 * pinned to one behavior for the higher order example.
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
  /* The direct wrappers pass the callbacks by name inside the unit. */
  DRG_CHECK(drg_fn_twice_x002dadd_x002done(0), 2);
  DRG_CHECK(drg_fn_twice_x002dadd_x002done(5), 7);
  DRG_CHECK(drg_fn_twice_x002dadd_x002done(-1), 1);
  DRG_CHECK(drg_fn_twice_x002ddouble(0), 0);
  DRG_CHECK(drg_fn_twice_x002ddouble(5), 20);
  DRG_CHECK(drg_fn_twice_x002ddouble(-3), -12);

  DRG_CHECK(drg_fn_fold_x002dadd(1, 5, 0), 10);
  DRG_CHECK(drg_fn_fold_x002dadd(0, 4, 10), 16);
  DRG_CHECK(drg_fn_fold_x002dadd(4, 4, 7), 7);
  DRG_CHECK(drg_fn_fold_x002dmul(1, 5, 1), 24);
  DRG_CHECK(drg_fn_fold_x002dmul(2, 5, 1), 24);
  DRG_CHECK(drg_fn_fold_x002dmul(3, 6, 1), 60);

  /* The exported helpers take the table slot of the callback, so the harness passes the
     four slots by number. */
  DRG_CHECK(drg_fn_apply_x002dtwice(0, 5), 7);
  DRG_CHECK(drg_fn_apply_x002dtwice(1, 5), 20);
  DRG_CHECK(drg_fn_fold_x002drange(2, 0, 1, 5), 10);
  DRG_CHECK(drg_fn_fold_x002drange(3, 1, 1, 5), 24);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 higher_order_demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 higher_order_demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
