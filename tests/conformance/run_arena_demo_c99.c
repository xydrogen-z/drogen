/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/arena_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted arena_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so alloc-pair-sum becomes drg_fn_alloc_x002dpair_x002dsum.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_arena_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the deterministic arena bump allocator of issue #66. The two trap
 * paths, a negative size and a request that does not fit in the 64 KiB page, are asserted
 * by the Wasm harness: on this side they reach drg_trap in include/drogen_rt.h, which
 * aborts the process, so they cannot run in process here.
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
  /* The mark of a fresh arena is the heap base 8 of docs/ABI.md. */
  DRG_CHECK_I32(drg_fn_cur_x002dmark(), DRG_HEAP_BASE);

  /* Two four byte allocations are eight bytes apart, and the pair round trips a and b. */
  DRG_CHECK_I32(drg_fn_alloc_x002dpair_x002dsum(3, 4), 7);
  DRG_CHECK_I32(drg_fn_alloc_x002dpair_x002dsum(-100, 40), -60);
  DRG_CHECK_I32(drg_fn_alloc_x002dpair_x002dsum(INT32_MAX, 1), INT32_MIN);
  /* Every one of them reset the arena to the mark it took. */
  DRG_CHECK_I32(drg_fn_cur_x002dmark(), DRG_HEAP_BASE);

  /* The distance between two allocations is always a multiple of eight. */
  DRG_CHECK_I32(drg_fn_check_x002dalignment(0), 0);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(1), 8);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(4), 8);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(8), 8);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(9), 16);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(12), 16);
  DRG_CHECK_I32(drg_fn_check_x002dalignment(16), 16);
  DRG_CHECK_I32(drg_fn_cur_x002dmark(), DRG_HEAP_BASE);

  /* arena-reset hands the whole suffix of the page back to the next allocation. */
  DRG_CHECK_I32(drg_fn_check_x002dreset_x002dreuse(), 0);
  DRG_CHECK_I32(drg_fn_cur_x002dmark(), DRG_HEAP_BASE);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 arena demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 arena demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
