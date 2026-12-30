/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 conformance fixtures end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted .c file> plus exactly one of
 * -DDRG_TEST_POS_ADD, -DDRG_TEST_POS_BRANCH, or -DDRG_TEST_POS_CALL. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names.
 *
 * The input tuples and expected results are the same as in
 * tests/conformance/run_wasm_exec.mjs, so the Wasm and C99 backends are pinned to one
 * behavior.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>

#define DRG_I32_MIN (-2147483647 - 1)
#define DRG_I32_MAX 2147483647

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
#if defined(DRG_TEST_POS_ADD)
  /* pos-add.drg exports add(a: i32, b: i32) -> i32, whose body returns a. */
  DRG_CHECK(drg_fn_add(3, 4), 3);
  DRG_CHECK(drg_fn_add(0, 0), 0);
  DRG_CHECK(drg_fn_add(-7, 5), -7);
  DRG_CHECK(drg_fn_add(DRG_I32_MAX, -1), DRG_I32_MAX);
  DRG_CHECK(drg_fn_add(DRG_I32_MIN, 1), DRG_I32_MIN);
#elif defined(DRG_TEST_POS_BRANCH)
  /* pos-branch.drg exports max(c: bool, a: i32, b: i32) -> i32, which returns a when c is
   * true and b when c is false. */
  DRG_CHECK(drg_fn_max(1, -5, 9), -5);
  DRG_CHECK(drg_fn_max(0, -5, 9), 9);
  DRG_CHECK(drg_fn_max(1, 0, 0), 0);
  DRG_CHECK(drg_fn_max(0, DRG_I32_MAX, DRG_I32_MIN), DRG_I32_MIN);
  DRG_CHECK(drg_fn_max(1, 42, -42), 42);
#elif defined(DRG_TEST_POS_CALL)
  /* pos-call.drg exports entry(n: i32) -> i32, which forwards n to the helper declared
   * later in the module. */
  DRG_CHECK(drg_fn_entry(0), 0);
  DRG_CHECK(drg_fn_entry(7), 7);
  DRG_CHECK(drg_fn_entry(-1), -1);
  DRG_CHECK(drg_fn_entry(DRG_I32_MAX), DRG_I32_MAX);
  DRG_CHECK(drg_fn_entry(DRG_I32_MIN), DRG_I32_MIN);
#else
#error "define exactly one of DRG_TEST_POS_ADD, DRG_TEST_POS_BRANCH, or DRG_TEST_POS_CALL"
#endif

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
