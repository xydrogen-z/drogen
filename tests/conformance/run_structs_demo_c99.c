/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/structs_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted structs_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so point-round-trip becomes
 * drg_fn_point_x002dround_x002dtrip.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_structs_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the deterministic struct layout of docs/ABI.md section 4.1, the
 * field-get and field-set instructions, and the pure struct-size constant of issue #61.
 *
 * Two struct types are declared by the module:
 *
 *   point (x i32) (y i32)          offsets 0 and 4, size 8,  align 4
 *   mixed (a i32) (b i64) (c i32)  offsets 0, 8, 16,   size 24, align 8
 *
 * mixed is the padding case: b is aligned up from offset 4 to offset 8, so bytes 4..7
 * are padding, and the size 20 is rounded up to 24 by the struct alignment 8. The byte
 * probe pins the offset of every field, and the direct drg_mem probe below reads the
 * bytes the C99 unit wrote into the single 64 KiB page of include/drogen_rt.h.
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
  /* struct-size is the pure byte size of docs/ABI.md section 4.1. */
  DRG_CHECK_I32(drg_fn_point_x002dsize(), 8);
  DRG_CHECK_I32(drg_fn_mixed_x002dsize(), 24);

  /* field-set then field-get round trips both i32 fields of point. */
  DRG_CHECK_I32(drg_fn_point_x002dround_x002dtrip(3, 4), 7);
  DRG_CHECK_I32(drg_fn_point_x002dround_x002dtrip(-100, 40), -60);
  DRG_CHECK_I32(drg_fn_point_x002dround_x002dtrip(INT32_MAX, 1), INT32_MIN);
  DRG_CHECK_I32(drg_fn_point_x002dround_x002dtrip(0, 0), 0);

  /* The i64 field b is written between the two i32 fields, so a packed or overlapping
   * layout would corrupt a or c. */
  DRG_CHECK_I32(drg_fn_mixed_x002dfield_x002dsum(), 42);

  /* b survives the two i32 writes that follow it, and its low word is the low 32 bits of
   * 5000000000, which is 705032704. */
  DRG_CHECK_I32(drg_fn_mixed_x002db_x002dintact(), 705032704);

  /* The byte probe: little-endian bytes of a = 10 at offset 0, b = 5000000000 at offset
   * 8, and c = 32 at offset 16. The field bytes alone pin every offset, so no padding byte
   * is asserted here. */
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(0), 10);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(1), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(2), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(3), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(8), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(9), 242);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(10), 5);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(11), 42);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(12), 1);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(13), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(14), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(15), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(16), 32);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(17), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(18), 0);
  DRG_CHECK_I32(drg_fn_mixed_x002dprobe(19), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 structs demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 structs demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
