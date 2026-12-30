/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/bitwise_ops.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted bitwise_ops.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so bit-mix becomes drg_fn_bit_x002dmix, shr-signed
 * becomes drg_fn_shr_x002dsigned, and i64-rem-shift becomes
 * drg_fn_i64_x002drem_x002dshift.
 *
 * The same input tuples and expected results are asserted in
 * tests/conformance/run_bitwise_ops_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behavior for the bitwise, shift, remainder, and boolean operators of #85.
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

static void drg_check64(int line, const char *label, int64_t actual, int64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %lld, got %lld\n", line, label,
            (long long)expected, (long long)actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int)(actual), (int)(expected))

#define DRG_CHECK64(actual, expected) \
  drg_check64(__LINE__, #actual, (int64_t)(actual), (int64_t)(expected))

int main(void) {
  /* and, or, shl, xor in one expression: ((0x135 & 255) | (10 << 4)) ^ 90 == 0xEF. */
  DRG_CHECK(drg_fn_bit_x002dmix(0x135, 0x0a), 239);

  /* A shift count is masked with width - 1, so 33 becomes 1. */
  DRG_CHECK(drg_fn_shl_x002dmasked(1, 33), 2);

  /* An arithmetic right shift keeps the sign bit and masks its count too. */
  DRG_CHECK(drg_fn_shr_x002dsigned(-16, 2), -4);
  DRG_CHECK(drg_fn_shr_x002dsigned(-16, 34), -4);

  /* A logical right shift fills with zeros and masks its count too. */
  DRG_CHECK(drg_fn_shr_x002dunsigned(-1, 28), 15);
  DRG_CHECK(drg_fn_shr_x002dunsigned(-1, 60), 15);

  /* A signed remainder keeps the sign of the dividend, and MIN % -1 is zero. */
  DRG_CHECK(drg_fn_rem_x002dsigned(-7, 3), -1);
  DRG_CHECK(drg_fn_rem_x002dsigned(7, -3), 1);
  DRG_CHECK(drg_fn_rem_x002dsigned(INT32_MIN, -1), 0);

  /* An unsigned remainder reinterprets the dividend: 0xFFFFFFFF % 10 == 5. */
  DRG_CHECK(drg_fn_rem_x002dunsigned(-1, 10), 5);

  /* (a or b) and not (a and b) is exclusive or. */
  DRG_CHECK(drg_fn_bool_x002dcombo(0, 0), 0);
  DRG_CHECK(drg_fn_bool_x002dcombo(1, 0), 1);
  DRG_CHECK(drg_fn_bool_x002dcombo(0, 1), 1);
  DRG_CHECK(drg_fn_bool_x002dcombo(1, 1), 0);

  /* -11 % 4 is -3, the count 65 masks to 1, and -3 << 1 is -6. */
  DRG_CHECK64(drg_fn_i64_x002drem_x002dshift(-11, 4, 65), -6);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 bitwise_ops exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 bitwise_ops exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
