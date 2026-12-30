/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/arrays_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted arrays_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so vec4-sum becomes drg_fn_vec4_x002dsum.
 *
 * The same inputs and expected results for the valid accesses are asserted in
 * tests/conformance/run_arrays_demo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the fixed-size array layout of docs/ABI.md section 4.2, the array-get
 * and array-set instructions, and the pure array-size and array-len constants of
 * issue #62.
 *
 * Two array types are declared by the module:
 *
 *   vec4   (array i32 4)  stride 4, size 16, align 4
 *   pairs  (array f64 2)  stride 8, size 16, align 8
 *
 * Every access reaches drg_array_addr of include/drogen_rt.h, which traps through
 * drg_trap when the index is outside 0 <= idx < len before any address arithmetic reaches
 * memory. The Wasm harness pins the out of bounds traps on idx = -1 and idx = N; in this
 * harness the valid accesses are asserted and the out of bounds cases are documented in
 * the emitted helper.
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
  /* array-size and array-len are the pure constants of docs/ABI.md section 4.2. */
  DRG_CHECK_I32(drg_fn_vec4_x002dsize(), 16);
  DRG_CHECK_I32(drg_fn_vec4_x002dlen(), 4);
  DRG_CHECK_I32(drg_fn_pairs_x002dsize(), 16);
  DRG_CHECK_I32(drg_fn_pairs_x002dlen(), 2);

  /* array-set then array-get round trips every element of the i32 array at stride 4. */
  DRG_CHECK_I32(drg_fn_vec4_x002dsum(), 100);
  /* array-set then array-get round trips the f64 array at stride 8 and truncates the sum. */
  DRG_CHECK_I32(drg_fn_pairs_x002dsum(), 4);

  /* Every in range index of vec4 reads and writes the element at offset idx * 4. */
  DRG_CHECK_I32(drg_fn_vec4_x002dget_x002dat(2), 77);
  DRG_CHECK_I32(drg_fn_vec4_x002dset_x002dat(0, 55), 55);
  DRG_CHECK_I32(drg_fn_vec4_x002dset_x002dat(3, 66), 66);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 arrays demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 arrays demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
