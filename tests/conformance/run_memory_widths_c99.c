/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/memory_widths.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted memory_widths.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so rt-i32 becomes drg_fn_rt_x002di32.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_memory_widths_wasm.mjs, so the Wasm and C99 backends are pinned
 * to one behaviour for every width of issue #65.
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

static void drg_check_u32(int line, const char *label, uint32_t actual, uint32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %u, got %u\n", line, label,
            (unsigned)expected, (unsigned)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_i64(int line, const char *label, int64_t actual, int64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %lld, got %lld\n", line, label,
            (long long)expected, (long long)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_u64(int line, const char *label, uint64_t actual, uint64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %llu, got %llu\n", line, label,
            (unsigned long long)expected, (unsigned long long)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_double(int line, const char *label, double actual, double expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %f, got %f\n", line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK_I32(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#define DRG_CHECK_U32(actual, expected) \
  drg_check_u32(__LINE__, #actual, (uint32_t)(actual), (uint32_t)(expected))

#define DRG_CHECK_I64(actual, expected) \
  drg_check_i64(__LINE__, #actual, (int64_t)(actual), (int64_t)(expected))

#define DRG_CHECK_U64(actual, expected) \
  drg_check_u64(__LINE__, #actual, (uint64_t)(actual), (uint64_t)(expected))

#define DRG_CHECK_DOUBLE(actual, expected) \
  drg_check_double(__LINE__, #actual, (double)(actual), (double)(expected))

int main(void) {
  /* A four byte signed integer round trips, including the most negative value. */
  DRG_CHECK_I32(drg_fn_rt_x002di32(0), 0);
  DRG_CHECK_I32(drg_fn_rt_x002di32(-123456789), -123456789);
  DRG_CHECK_I32(drg_fn_rt_x002di32(2147483647), 2147483647);
  DRG_CHECK_I32(drg_fn_rt_x002di32(INT32_MIN), INT32_MIN);

  /* A four byte unsigned integer round trips through the same four bytes. */
  DRG_CHECK_U32(drg_fn_rt_x002du32(0u), 0u);
  DRG_CHECK_U32(drg_fn_rt_x002du32(4294967295u), 4294967295u);
  DRG_CHECK_U32(drg_fn_rt_x002du32(305419896u), 305419896u);

  /* An eight byte signed integer round trips, including a value wider than 2^32. */
  DRG_CHECK_I64(drg_fn_rt_x002di64(0), 0);
  DRG_CHECK_I64(drg_fn_rt_x002di64(INT64_C(-1234567890123)), INT64_C(-1234567890123));
  DRG_CHECK_I64(drg_fn_rt_x002di64(INT64_MAX), INT64_MAX);
  DRG_CHECK_I64(drg_fn_rt_x002di64(INT64_MIN), INT64_MIN);

  /* An eight byte unsigned integer round trips, including the largest u64. */
  DRG_CHECK_U64(drg_fn_rt_x002du64(0u), 0u);
  DRG_CHECK_U64(drg_fn_rt_x002du64(UINT64_C(1234567890123456789)),
                UINT64_C(1234567890123456789));
  DRG_CHECK_U64(drg_fn_rt_x002du64(UINT64_MAX), UINT64_MAX);

  /* The float widths transfer the raw bit pattern, so a binary fraction is exact. */
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df32(0.0f), 0.0);
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df32(1.5f), 1.5);
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df32(-0.25f), -0.25);
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df64(0.0), 0.0);
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df64(-2.25), -2.25);
  DRG_CHECK_DOUBLE(drg_fn_rt_x002df64(1.5e300), 1.5e300);

  /* A single byte store keeps the low eight bits and a single byte load zero extends. */
  DRG_CHECK_U32(drg_fn_rt_x002du8(0u), 0u);
  DRG_CHECK_U32(drg_fn_rt_x002du8(255u), 255u);
  DRG_CHECK_U32(drg_fn_rt_x002du8(427u), 171u);
  DRG_CHECK_U32(drg_fn_rt_x002du8(256u), 0u);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 memory widths exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 memory widths exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
