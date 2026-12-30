/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/globals_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted globals_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so limit-value becomes drg_fn_limit_x002dvalue.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_globals_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the module level constants and the explicitly effected mutable global
 * of issue #89. The emitted unit declares every immutable def-const as a static const
 * variable and the mutable def-global as a plain static one, both named drg_g_<name>.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

static void drg_check(int line, const char *label, int32_t actual, int32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

static void drg_check_i64(int line, const char *label, int64_t actual, int64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %lld, got %lld\n",
            line, label, (long long)expected, (long long)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_f64(int line, const char *label, double actual, double expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %.17g, got %.17g\n",
            line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK_I32(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#define DRG_CHECK_I64(actual, expected) \
  drg_check_i64(__LINE__, #actual, (int64_t)(actual), (int64_t)(expected))

#define DRG_CHECK_F64(actual, expected) \
  drg_check_f64(__LINE__, #actual, (double)(actual), (double)(expected))

int main(void) {
  /* The five immutable def-const globals, one per scalar type, read by pure functions. */
  DRG_CHECK_I32(drg_fn_limit_x002dvalue(1), 43);
  DRG_CHECK_I32(drg_fn_limit_x002dvalue(-42), 0);
  DRG_CHECK_I64(drg_fn_big_x002dvalue(2), INT64_C(9000000002));
  DRG_CHECK_F64(drg_fn_ratio_x002dvalue(0.5), 2.0);
  DRG_CHECK_I32(drg_fn_flag_x002dvalue(1), 1);
  DRG_CHECK_I32(drg_fn_flag_x002dvalue(0), 0);
  DRG_CHECK_I32((int32_t)drg_fn_wide_x002dvalue(1), 8);

  /* The mutable def-global starts at zero and is only changed by counter-add. */
  DRG_CHECK_I32(drg_fn_counter_x002dvalue(5), 5);
  DRG_CHECK_I32(drg_fn_counter_x002dadd(3), 3);
  DRG_CHECK_I32(drg_fn_counter_x002dadd(4), 7);
  DRG_CHECK_I32(drg_fn_counter_x002dvalue(0), 7);
  DRG_CHECK_I32(drg_fn_counter_x002dadd(-7), 0);
  DRG_CHECK_I32(drg_fn_counter_x002dvalue(0), 0);

  /* The arena global and the module globals share one Global section: this function
   * allocates from the arena, stores a module constant plus n, reads it back, resets the
   * arena, and returns the loaded value plus the distance between the two marks, zero. */
  DRG_CHECK_I32(drg_fn_arena_x002dand_x002dconst(1), 43);
  DRG_CHECK_I32(drg_fn_arena_x002dand_x002dconst(100), 142);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 globals demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 globals demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
