/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/pointer_arith_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted pointer_arith_demo.c>. The emitted
 * unit declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so step-distance becomes drg_fn_step_x002ddistance.
 *
 * The same inputs and expected results for the checked primitives are asserted in
 * tests/conformance/run_pointer_arith_demo_wasm.mjs, so the Wasm and C99 backends are
 * pinned to one behaviour for the element stride step(T) = size-of(T) of
 * docs/POINTER_ARITH.md section 2.2, the signed element distance of section 2.5, the half
 * open range of slice-sub in section 4.2, and the modulo 2^32 wrap of the unchecked forms
 * in section 2.7.
 *
 * Every distance is measured with ptr-diff against the pointer the cursor started from,
 * so the expected value is a small element count that does not depend on the address the
 * arena handed out.
 *
 * The trapping fixtures of the demo (a step past the byte size of the linear memory, a
 * step below the guard of 0x0008, a reversed half open range, and an end bound past the
 * element count) reach drg_trap of include/drogen_rt.h, which writes one line to standard
 * error and calls abort(). The Wasm harness pins those four traps; in this harness the
 * valid accesses are asserted and the trap cases are documented in the emitted helpers.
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
  int32_t slice;

  /* One ptr-add step of an (mut-ptr i32) is one whole element, whatever the address. */
  DRG_CHECK_I32(drg_fn_step_x002ddistance(7), 1);
  DRG_CHECK_I32(drg_fn_step_x002ddistance(0), 1);

  /* The same step backwards with ptr-sub is -1, so the element count is signed. */
  DRG_CHECK_I32(drg_fn_back_x002ddistance(7), -1);
  DRG_CHECK_I32(drg_fn_back_x002ddistance(0), -1);

  /* ptr-sub then ptr-add returns the address it started from, so both slots are read. */
  DRG_CHECK_I32(drg_fn_cross_x002dsum(3, 4), 7);
  DRG_CHECK_I32(drg_fn_cross_x002dsum(-100, 40), -60);

  /* slice-sub narrows the four element view to [1, 3): two elements and no copies. */
  slice = drg_fn_make_x002dslice(10, 20, 30, 40);
  DRG_CHECK_I32(drg_fn_sub_x002dlen(slice), 2);
  DRG_CHECK_I32(drg_fn_sub_x002dfirst(slice), 20);

  /* The empty half open range [2, 2) is legal and never traps. */
  DRG_CHECK_I32(drg_fn_sub_x002dempty(slice), 0);

  /* The unchecked form inside an unsafe block measures the same element step. */
  DRG_CHECK_I32(drg_fn_unsafe_x002ddistance(7), 1);

  /* The unchecked form wraps modulo 2^32: 536870912 elements is 2^31 bytes, so the
   * carrier lands 2^31 bytes below the base and the distance back is -536870912. */
  DRG_CHECK_I32(drg_fn_unsafe_x002dwrap(7), -536870912);

  /* slice-sub never modified the source descriptor, so it still narrows to two. */
  DRG_CHECK_I32(drg_fn_sub_x002dlen(slice), 2);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 pointer arithmetic demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 pointer arithmetic demo exec tests passed: %d assertions\n",
         drg_test_assertions);
  return 0;
}
