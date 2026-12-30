/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/errors_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted errors_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so div-score becomes drg_fn_div_x002dscore.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_errors_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the opt, res, and try support of issue #64: the tagged union layout of
 * docs/ABI.md section 4.3 with none and some for an (opt T) value and err and ok for a
 * (res T E) value, the four constructors, the exhaustive match over both types, and the
 * explicit propagation of the failing variant through (try ...).
 *
 * A score function reads a value through a match and reports 1000 + payload for a res err
 * arm, 100 + payload for a res ok arm, -1 for an opt none arm, and the payload itself for
 * an opt some arm, so a wrong tag or a wrong payload offset changes the reported number.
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

/* The discriminant of the two opt variants and of the two res variants, packed as
 * none + 2 * some + 4 * err + 8 * ok. */
#define DRG_TAG_PACK 10

/* The byte size of an (opt i32) plus the byte size of a (res i32 i64). */
#define DRG_SIZE_SUM 24

int main(void) {
  /* enum-tag and enum-size accept an (opt T) and a (res T E) type node. */
  DRG_CHECK_I32(drg_fn_variant_x002dtags(), DRG_TAG_PACK);
  DRG_CHECK_I32(drg_fn_variant_x002dsizes(), DRG_SIZE_SUM);

  /* enum-payload reads the payload of a built value through an (opt i32) type node. */
  DRG_CHECK_I32(drg_fn_some_x002dpayload(), 42);

  /* The res value of safe-div, read through an exhaustive match. */
  DRG_CHECK_I32(drg_fn_div_x002dscore(9, 3), 100 + 3);
  DRG_CHECK_I32(drg_fn_div_x002dscore(7, 0), 1000 + 7);
  DRG_CHECK_I32(drg_fn_div_x002dscore(-8, 2), 100 + -4);
  DRG_CHECK_I32(drg_fn_div_x002dscore(0, 5), 100 + 0);

  /* The propagated value of div-plus-one: the ok payload is the quotient plus one and the
   * err payload is the error 7 that was propagated. */
  DRG_CHECK_I32(drg_fn_div_x002dplus_x002done_x002dscore(9, 3), 100 + 4);
  DRG_CHECK_I32(drg_fn_div_x002dplus_x002done_x002dscore(7, 0), 1000 + 7);

  /* The twice propagated value of div-chain: the first failure returns at once and the
   * second failure returns the error of the second division. */
  DRG_CHECK_I32(drg_fn_div_x002dchain_x002dscore(100, 10), 100 + 101);
  DRG_CHECK_I32(drg_fn_div_x002dchain_x002dscore(100, 7), 100 + 102);
  DRG_CHECK_I32(drg_fn_div_x002dchain_x002dscore(100, 0), 1000 + 7);

  /* The opt value of maybe-half, read through the match of opt-score. */
  DRG_CHECK_I32(drg_fn_opt_x002dscore(4), 4);
  DRG_CHECK_I32(drg_fn_opt_x002dscore(5), -1);
  DRG_CHECK_I32(drg_fn_opt_x002dscore(0), 0);

  /* The propagated opt value of half-or-zero. */
  DRG_CHECK_I32(drg_fn_half_x002dor_x002dzero_x002dscore(8), 4);
  DRG_CHECK_I32(drg_fn_half_x002dor_x002dzero_x002dscore(7), -1);
  DRG_CHECK_I32(drg_fn_half_x002dor_x002dzero_x002dscore(0), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 errors demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 errors demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
