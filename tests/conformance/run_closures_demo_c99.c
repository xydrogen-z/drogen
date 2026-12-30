/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/closures_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted closures_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so make-adder becomes drg_fn_make_x002dadder.
 *
 * A closure of issue #88 is the int32_t byte offset of one environment record in linear
 * memory, so a closure value crosses the module boundary as an ordinary int32_t argument
 * and the harness can build one, keep it, and pass it to a caller declared with the
 * matching closure type.
 *
 * The same inputs and expected values are asserted in
 * tests/conformance/run_closures_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behavior for the closures example.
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
  /* make-adder captures one i32 binding at offset 4 of its environment record. */
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002dadder(7), 5), 12);
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002dadder(0), 0), 0);
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002dadder(-4), 4), 0);

  /* make-affine captures two i32 bindings at offsets 4 and 8 of its environment record. */
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002daffine(2, 3), 4), 11);
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002daffine(1, 0), -5), -5);
  DRG_CHECK(drg_fn_apply_x002dclosure(drg_fn_make_x002daffine(-3, 10), 2), 4);

  /* A different closure value is a different record, so two of them never share captures. */
  int32_t seven = drg_fn_make_x002dadder(7);
  int32_t ten = drg_fn_make_x002dadder(10);
  DRG_CHECK(drg_fn_apply_x002dclosure(seven, 1), 8);
  DRG_CHECK(drg_fn_apply_x002dclosure(ten, 1), 11);

  /* apply-twice-closure reads one environment record twice. */
  DRG_CHECK(drg_fn_apply_x002dtwice_x002dclosure(seven, 5), 19);
  DRG_CHECK(drg_fn_apply_x002dtwice_x002dclosure(drg_fn_make_x002daffine(2, 3), 4), 25);
  DRG_CHECK(drg_fn_apply_x002dtwice_x002dclosure(drg_fn_make_x002dadder(0), 3), 3);

  /* adder-sum builds a closure and calls it inside one function. */
  DRG_CHECK(drg_fn_adder_x002dsum(7, 5, 8), 20);
  DRG_CHECK(drg_fn_adder_x002dsum(0, 1, 2), 3);
  DRG_CHECK(drg_fn_adder_x002dsum(-1, -2, -3), -6);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 closures_demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 closures_demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
