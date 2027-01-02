/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Link directly against the ELF64 .o produced by `drogen build --target native`
 * for examples/math_utils.drg and assert exact parity with Wasm and C99. */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern int32_t drg_fn_square(int32_t x);
extern int32_t drg_fn_clamp_x002dpositive(int32_t x);
extern int32_t drg_fn_sum_x002dof_x002dsquares(int32_t a, int32_t b);

void drg_native_trap(const char *msg) {
  fprintf(stderr, "drogen trap: %s\n", msg ? msg : "trap");
  exit(1);
}

static int checks = 0;
static int fails = 0;

static void check(const char *label, int32_t actual, int32_t expected) {
  checks += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: %s: expected %d, got %d\n", label, expected, actual);
    fails += 1;
  }
}

int main(void) {
  check("square(0)", drg_fn_square(0), 0);
  check("square(5)", drg_fn_square(5), 25);
  check("square(-4)", drg_fn_square(-4), 16);

  check("clamp-positive(-5)", drg_fn_clamp_x002dpositive(-5), 0);
  check("clamp-positive(0)", drg_fn_clamp_x002dpositive(0), 0);
  check("clamp-positive(9)", drg_fn_clamp_x002dpositive(9), 9);

  check("sum-of-squares(3,4)", drg_fn_sum_x002dof_x002dsquares(3, 4), 25);
  check("sum-of-squares(-2,5)", drg_fn_sum_x002dof_x002dsquares(-2, 5), 29);

  if (fails != 0) {
    fprintf(stderr, "native ELF64 math_utils failed: %d/%d\n", fails, checks);
    return 1;
  }
  printf("native ELF64 math_utils passed: %d assertions\n", checks);
  return 0;
}
