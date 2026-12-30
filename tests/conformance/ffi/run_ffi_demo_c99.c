/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/ffi/ffi_demo.drg and link it with
 * the C implementation in ffi_helper.c. Build with -DDRG_UNIT=<quoted path of the emitted
 * ffi_demo.c>. The emitted unit declares its functions static, so the harness includes the
 * unit directly and calls the generated function by its emitted drg_fn_ name, exactly like
 * tests/conformance/run_io_demo_c99.c.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>

int main(void) {
  int assert_count = 0;
  int failures = 0;
  int32_t got;

  got = drg_fn_mix(2, 3);
  assert_count += 1;
  if (got != 9) {
    fprintf(stderr, "FAIL: mix(2, 3) expected 9, got %d\n", (int)got);
    failures += 1;
  }

  got = drg_fn_mix((int32_t)-4, (int32_t)5);
  assert_count += 1;
  if (got != -7) {
    fprintf(stderr, "FAIL: mix(-4, 5) expected -7, got %d\n", (int)got);
    failures += 1;
  }

  got = drg_fn_mix(10, (int32_t)-1);
  assert_count += 1;
  if (got != 29) {
    fprintf(stderr, "FAIL: mix(10, -1) expected 29, got %d\n", (int)got);
    failures += 1;
  }

  if (failures != 0) {
    return 1;
  }
  printf("C99 ffi demo exec tests passed: %d assertions\n", assert_count);
  return 0;
}
