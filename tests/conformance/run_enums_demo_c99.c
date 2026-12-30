/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/enums_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted enums_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so shape-area becomes drg_fn_shape_x002darea.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_enums_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the tagged union layout of docs/ABI.md section 4.3, the enum-set,
 * enum-is, and enum-payload instructions, the pure enum-size and enum-tag constants, and
 * the exhaustive match of issue #63.
 *
 * One enum type is declared by the module:
 *
 *   shape  (enum (empty) (square i32) (rectwide i64))  tag 0, payload offset 8, size 16
 *
 * Every enum access reaches the very same drg_mem_load_i32, drg_mem_load_i64,
 * drg_mem_store_i32, and drg_mem_store_i64 helpers of include/drogen_rt.h a struct or an
 * array reaches, and a tag that no match arm covers traps through drg_trap.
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

#define DRG_CHECK_I32(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

int main(void) {
  /* enum-size and enum-tag are the pure constants of docs/ABI.md section 4.3. */
  DRG_CHECK_I32(drg_fn_shape_x002dsize(), 16);
  DRG_CHECK_I32(drg_fn_empty_x002dtag(), 0);
  DRG_CHECK_I32(drg_fn_square_x002dtag(), 1);
  DRG_CHECK_I32(drg_fn_rectwide_x002dtag(), 2);

  /* An exhaustive match reads each of the three variants. */
  DRG_CHECK_I32(drg_fn_shape_x002darea(0, 5), 0);
  DRG_CHECK_I32(drg_fn_shape_x002darea(1, 5), 105);
  DRG_CHECK_I32(drg_fn_shape_x002darea(2, 5), 1005);

  /* The same three variants through a match whose arms return instead of assigning. */
  DRG_CHECK_I32(drg_fn_shape_x002dweight(0, 5), 0);
  DRG_CHECK_I32(drg_fn_shape_x002dweight(1, 5), 105);
  DRG_CHECK_I32(drg_fn_shape_x002dweight(2, 5), 1005);

  /* enum-is compares the tag at offset 0 with the discriminant of the named variant. */
  DRG_CHECK_I32(drg_fn_is_x002dsquare(0), 0);
  DRG_CHECK_I32(drg_fn_is_x002dsquare(1), 1);
  DRG_CHECK_I32(drg_fn_is_x002dsquare(2), 0);

  /* enum-payload reads the payload only after its tag agrees with the named variant. */
  DRG_CHECK_I32(drg_fn_square_x002dpayload(), 42);

  /* A payload written into the eight byte payload area round trips. */
  DRG_CHECK_I32(drg_fn_shape_x002darea(1, 1234), 1334);
  DRG_CHECK_I32(drg_fn_shape_x002darea(2, 1234), 2234);
  DRG_CHECK_I32(drg_fn_shape_x002dweight(1, 0), 100);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 enums demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 enums demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
