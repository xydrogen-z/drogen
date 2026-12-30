/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/math.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted math.c>. The emitted unit declares its
 * functions static, so the harness includes the unit directly instead of linking it, and
 * calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so f64-min becomes drg_fn_f64_x002dmin and f64-approx-eq becomes
 * drg_fn_f64_x002dapprox_x002deq. The f64 type maps to double, the f32 type maps to float,
 * and a bool result travels as int32_t 0 or 1.
 *
 * Every call pins the exact value and the sign bit with ==, signbit, and isnan, which is
 * the C99 equivalent of Object.is and Number.isNaN in
 * tests/conformance/run_stdlib_math_wasm.mjs. The same tuples are asserted in both files,
 * so the Wasm and C99 backends are pinned to one IEEE-754 edge policy for stdlib/math.drg
 * of issue #94: NaN propagation, signed zero, infinities, and the pure comparison
 * helpers agree on both backends.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <math.h>
#include <stdio.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

/* Exact value and sign bit, which distinguishes +0.0 from -0.0 and never accepts NaN. */
static void drg_check(int line, const char *label, double actual, double expected) {
  int actual_neg = signbit(actual) != 0;
  int expected_neg = signbit(expected) != 0;
  drg_test_assertions += 1;
  if (!(actual == expected) || actual_neg != expected_neg) {
    fprintf(stderr,
            "FAIL: line %d: %s: expected %.17g (signbit %d), got %.17g (signbit %d)\n",
            line, label, expected, expected_neg, actual, actual_neg);
    drg_test_failures += 1;
  }
}

static void drg_check_bool(int line, const char *label, int32_t actual, int32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n",
            line, label, (int)expected, (int)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_nan(int line, const char *label, double actual) {
  drg_test_assertions += 1;
  if (!isnan(actual)) {
    fprintf(stderr, "FAIL: line %d: %s: expected NaN, got %.17g\n", line, label, actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (double)(actual), (double)(expected))

#define DRG_CHECK_BOOL(actual, expected) \
  drg_check_bool(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#define DRG_CHECK_NAN(actual) \
  drg_check_nan(__LINE__, #actual, (double)(actual))

int main(void) {
  const double POS_ZERO = 0.0;
  const double NEG_ZERO = -0.0;
  const double INF = (double)INFINITY;
  const double NAN_VALUE = (double)NAN;

  /* f64-abs: normal values, both zeros, both infinities, and NaN. */
  DRG_CHECK(drg_fn_f64_x002dabs(3.5), 3.5);
  DRG_CHECK(drg_fn_f64_x002dabs(-3.5), 3.5);
  DRG_CHECK(drg_fn_f64_x002dabs(POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dabs(NEG_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dabs(INF), INF);
  DRG_CHECK(drg_fn_f64_x002dabs(-INF), INF);
  DRG_CHECK_NAN(drg_fn_f64_x002dabs(NAN_VALUE));

  /* f64-neg: the sign bit flips, including on both zeros. */
  DRG_CHECK(drg_fn_f64_x002dneg(3.5), -3.5);
  DRG_CHECK(drg_fn_f64_x002dneg(-3.5), 3.5);
  DRG_CHECK(drg_fn_f64_x002dneg(POS_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dneg(NEG_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dneg(INF), -INF);
  DRG_CHECK(drg_fn_f64_x002dneg(-INF), INF);
  DRG_CHECK_NAN(drg_fn_f64_x002dneg(NAN_VALUE));

  /* f64-min on normal values. */
  DRG_CHECK(drg_fn_f64_x002dmin(2.5, -1.5), -1.5);
  DRG_CHECK(drg_fn_f64_x002dmin(-1.5, 2.5), -1.5);
  DRG_CHECK(drg_fn_f64_x002dmin(3.0, 3.0), 3.0);
  DRG_CHECK(drg_fn_f64_x002dmin(-2.0, -1.0), -2.0);
  DRG_CHECK(drg_fn_f64_x002dmin(1.0, 2.0), 1.0);
  DRG_CHECK(drg_fn_f64_x002dmin(1e308, 5.0), 5.0);

  /* f64-min signed zero: the negative zero wins in either argument order. */
  DRG_CHECK(drg_fn_f64_x002dmin(POS_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmin(NEG_ZERO, POS_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmin(NEG_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmin(POS_ZERO, POS_ZERO), POS_ZERO);

  /* f64-min infinities and NaN propagation. */
  DRG_CHECK(drg_fn_f64_x002dmin(-INF, 1.0), -INF);
  DRG_CHECK(drg_fn_f64_x002dmin(1.0, -INF), -INF);
  DRG_CHECK(drg_fn_f64_x002dmin(INF, -INF), -INF);
  DRG_CHECK(drg_fn_f64_x002dmin(-INF, -INF), -INF);
  DRG_CHECK(drg_fn_f64_x002dmin(INF, INF), INF);
  DRG_CHECK_NAN(drg_fn_f64_x002dmin(NAN_VALUE, 1.0));
  DRG_CHECK_NAN(drg_fn_f64_x002dmin(1.0, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f64_x002dmin(NAN_VALUE, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f64_x002dmin(NAN_VALUE, -INF));

  /* f64-max on normal values. */
  DRG_CHECK(drg_fn_f64_x002dmax(2.5, -1.5), 2.5);
  DRG_CHECK(drg_fn_f64_x002dmax(-1.5, 2.5), 2.5);
  DRG_CHECK(drg_fn_f64_x002dmax(3.0, 3.0), 3.0);
  DRG_CHECK(drg_fn_f64_x002dmax(-2.0, -1.0), -1.0);
  DRG_CHECK(drg_fn_f64_x002dmax(1.0, 2.0), 2.0);
  DRG_CHECK(drg_fn_f64_x002dmax(-1e308, -5.0), -5.0);

  /* f64-max signed zero: the positive zero wins in either argument order. */
  DRG_CHECK(drg_fn_f64_x002dmax(POS_ZERO, NEG_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmax(NEG_ZERO, POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmax(NEG_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dmax(POS_ZERO, POS_ZERO), POS_ZERO);

  /* f64-max infinities and NaN propagation. */
  DRG_CHECK(drg_fn_f64_x002dmax(INF, 1.0), INF);
  DRG_CHECK(drg_fn_f64_x002dmax(1.0, INF), INF);
  DRG_CHECK(drg_fn_f64_x002dmax(-INF, INF), INF);
  DRG_CHECK(drg_fn_f64_x002dmax(INF, INF), INF);
  DRG_CHECK(drg_fn_f64_x002dmax(-INF, -INF), -INF);
  DRG_CHECK_NAN(drg_fn_f64_x002dmax(NAN_VALUE, 1.0));
  DRG_CHECK_NAN(drg_fn_f64_x002dmax(1.0, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f64_x002dmax(NAN_VALUE, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f64_x002dmax(NAN_VALUE, INF));

  /* f64-clamp below, inside, above, signed zero, infinities, and NaN. */
  DRG_CHECK(drg_fn_f64_x002dclamp(-1.5, POS_ZERO, 1.0), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dclamp(0.5, POS_ZERO, 1.0), 0.5);
  DRG_CHECK(drg_fn_f64_x002dclamp(1.5, POS_ZERO, 1.0), 1.0);
  DRG_CHECK(drg_fn_f64_x002dclamp(POS_ZERO, POS_ZERO, 1.0), POS_ZERO);
  DRG_CHECK(drg_fn_f64_x002dclamp(-1.0, NEG_ZERO, 1.0), NEG_ZERO);
  DRG_CHECK(drg_fn_f64_x002dclamp(-INF, -1.0, 1.0), -1.0);
  DRG_CHECK(drg_fn_f64_x002dclamp(INF, -1.0, 1.0), 1.0);
  DRG_CHECK_NAN(drg_fn_f64_x002dclamp(NAN_VALUE, POS_ZERO, 1.0));
  DRG_CHECK_NAN(drg_fn_f64_x002dclamp(0.5, NAN_VALUE, 1.0));
  DRG_CHECK_NAN(drg_fn_f64_x002dclamp(0.5, POS_ZERO, NAN_VALUE));

  /* f64-is-nan. */
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(NAN_VALUE), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(POS_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(NEG_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(INF), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(-INF), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dnan(1.5), 0);

  /* f64-is-inf. */
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(INF), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(-INF), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(POS_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(NEG_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(1.5), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dinf(NAN_VALUE), 0);

  /* f64-is-finite. */
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(1.5), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(-1.5), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(POS_ZERO), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(NEG_ZERO), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(1e308), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(INF), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(-INF), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dis_x002dfinite(NAN_VALUE), 0);

  /* f64-approx-eq on normal values, zeros, infinities, NaN, and eps edges. */
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 1.0, 1e-9), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 1.0000000001, 1e-9), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 1.1, 1e-9), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(-1.0, -1.0, POS_ZERO), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(POS_ZERO, NEG_ZERO, POS_ZERO), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(NEG_ZERO, POS_ZERO, POS_ZERO), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(INF, INF, 1.0), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(INF, -INF, 1.0), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(NAN_VALUE, NAN_VALUE, 1.0), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(NAN_VALUE, 1.0, 100.0), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 2.0, INF), 1);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 1.0, -1.0), 0);
  DRG_CHECK_BOOL(drg_fn_f64_x002dapprox_x002deq(1.0, 2.0, -INF), 0);

  /* f32-abs: normal values, both zeros, both infinities, and NaN. */
  DRG_CHECK(drg_fn_f32_x002dabs(3.5f), 3.5);
  DRG_CHECK(drg_fn_f32_x002dabs(-3.5f), 3.5);
  DRG_CHECK(drg_fn_f32_x002dabs(POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dabs(NEG_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dabs(INF), INF);
  DRG_CHECK(drg_fn_f32_x002dabs(-INF), INF);
  DRG_CHECK_NAN(drg_fn_f32_x002dabs(NAN_VALUE));

  /* f32-min on normal values, signed zero, infinities, and NaN. */
  DRG_CHECK(drg_fn_f32_x002dmin(2.5f, -1.5f), -1.5);
  DRG_CHECK(drg_fn_f32_x002dmin(-1.5f, 2.5f), -1.5);
  DRG_CHECK(drg_fn_f32_x002dmin(3.0f, 3.0f), 3.0);
  DRG_CHECK(drg_fn_f32_x002dmin(POS_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmin(NEG_ZERO, POS_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmin(NEG_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmin(POS_ZERO, POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmin(-INF, 0.5f), -INF);
  DRG_CHECK(drg_fn_f32_x002dmin(0.5f, -INF), -INF);
  DRG_CHECK(drg_fn_f32_x002dmin(-INF, -INF), -INF);
  DRG_CHECK(drg_fn_f32_x002dmin(INF, INF), INF);
  DRG_CHECK_NAN(drg_fn_f32_x002dmin(NAN_VALUE, 1.0));
  DRG_CHECK_NAN(drg_fn_f32_x002dmin(1.0, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f32_x002dmin(NAN_VALUE, NAN_VALUE));

  /* f32-max on normal values, signed zero, infinities, and NaN. */
  DRG_CHECK(drg_fn_f32_x002dmax(2.5f, -1.5f), 2.5);
  DRG_CHECK(drg_fn_f32_x002dmax(-1.5f, 2.5f), 2.5);
  DRG_CHECK(drg_fn_f32_x002dmax(3.0f, 3.0f), 3.0);
  DRG_CHECK(drg_fn_f32_x002dmax(POS_ZERO, NEG_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmax(NEG_ZERO, POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmax(NEG_ZERO, NEG_ZERO), NEG_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmax(POS_ZERO, POS_ZERO), POS_ZERO);
  DRG_CHECK(drg_fn_f32_x002dmax(INF, 0.5f), INF);
  DRG_CHECK(drg_fn_f32_x002dmax(0.5f, INF), INF);
  DRG_CHECK(drg_fn_f32_x002dmax(-INF, INF), INF);
  DRG_CHECK(drg_fn_f32_x002dmax(INF, INF), INF);
  DRG_CHECK(drg_fn_f32_x002dmax(-INF, -INF), -INF);
  DRG_CHECK_NAN(drg_fn_f32_x002dmax(NAN_VALUE, 1.0));
  DRG_CHECK_NAN(drg_fn_f32_x002dmax(1.0, NAN_VALUE));
  DRG_CHECK_NAN(drg_fn_f32_x002dmax(NAN_VALUE, NAN_VALUE));

  /* f32-is-nan. */
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(NAN_VALUE), 1);
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(POS_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(NEG_ZERO), 0);
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(INF), 0);
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(-INF), 0);
  DRG_CHECK_BOOL(drg_fn_f32_x002dis_x002dnan(1.5f), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib math exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib math exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
