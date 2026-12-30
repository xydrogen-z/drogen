/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/strings_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted strings_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names.
 *
 * The same inputs and expected values for the valid accesses appear in
 * tests/conformance/run_strings_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the static data layout of docs/ABI.md section 5: the str, bytes, and
 * slice primitives of issue #67, literal deduplication, the UTF-8 multibyte bytes, and the
 * arena heap base above the static data region. The Wasm harness also pins the out of
 * bounds traps on byte and slice indices; in this harness the valid accesses are asserted
 * and the out of bounds cases are documented in the emitted runtime helpers.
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
  /* Literal lengths. */
  DRG_CHECK_I32(drg_fn_hellolen(0), 5);
  DRG_CHECK_I32(drg_fn_utf8len(0), 5);
  DRG_CHECK_I32(drg_fn_duplen(0), 12);
  DRG_CHECK_I32(drg_fn_bytelen(0), 4);

  /* Byte contents, including the high byte 255. */
  DRG_CHECK_I32(drg_fn_byteat(0), 1);
  DRG_CHECK_I32(drg_fn_byteat(1), 2);
  DRG_CHECK_I32(drg_fn_byteat(2), 3);
  DRG_CHECK_I32(drg_fn_byteat(3), 255);

  /* Slice indexing through the fat pointer descriptor built in the arena. */
  {
    int32_t slice = drg_fn_slicebuild(0);
    DRG_CHECK_I32(drg_fn_slicesum(slice), 63);
    DRG_CHECK_I32(drg_fn_sliceat(slice, 0), 10);
    DRG_CHECK_I32(drg_fn_sliceat(slice, 1), 20);
    DRG_CHECK_I32(drg_fn_sliceat(slice, 2), 30);
  }

  /* The bump heap base sits above the static data region, so an arena allocation can
   * never overwrite a string or bytes literal. */
  if (drg_fn_heapmark(0) <= 8) {
    fprintf(stderr, "FAIL: the arena heap base is not above the static data region\n");
    drg_test_failures += 1;
  }
  DRG_CHECK_I32(drg_fn_heapsafe(0), 8);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 strings demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 strings demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
