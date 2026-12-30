/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the metered C99 build of examples/fuel_demo.drg end-to-end (issue #96).
 *
 * The unit under test is the metered one:
 *
 *   drogen build examples/fuel_demo.drg --target c --max-fuel 1000 -o fuel_demo.c
 *
 * Build the harness with -DDRG_UNIT=<quoted path of the emitted fuel_demo.c>. The emitted
 * unit declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens are
 * escaped by c99-safe-name, so sum-loop becomes drg_fn_sum_x002dloop.
 *
 * Two halves of the metering contract are pinned here, exactly as in
 * tests/conformance/run_fuel_demo_wasm.mjs:
 *
 *   ./run_fuel_demo_c99                 the finite loop and the finite recursion return the
 *                                       exact answer they return without metering
 *   ./run_fuel_demo_c99 trap            spin never returns: the unit traps through
 *                                       drg_trap and aborts the process
 *   ./run_fuel_demo_c99 trap-recursion  a recursion past the budget traps the same way
 *
 * The trap modes are separate invocations on purpose: the fuel global is module state, so
 * the budget of one process is spent by whatever the process did before it. The CI step
 * runs both trap modes under `timeout 5`, so a meter that did not charge the budget would
 * hang the step instead of passing it.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>
#include <string.h>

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

int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "trap") == 0) {
    /* The loop that never ends has to trap instead of hanging. */
    drg_fn_spin(1);
    printf("FAIL: spin returned instead of trapping\n");
    return 2;
  }

  if (argc > 1 && strcmp(argv[1], "trap-recursion") == 0) {
    /* A recursion past the budget is metered by the same counter the loop charges. */
    drg_fn_sum_x002dcalls(2000);
    printf("FAIL: sum-calls(2000) returned instead of trapping\n");
    return 2;
  }

  /* The finite loop finishes inside the budget of 1000 ticks. */
  DRG_CHECK_I32(drg_fn_sum_x002dloop(0), 0);
  DRG_CHECK_I32(drg_fn_sum_x002dloop(5), 15);
  DRG_CHECK_I32(drg_fn_sum_x002dloop(10), 55);

  /* The finite recursion finishes inside the same budget. */
  DRG_CHECK_I32(drg_fn_sum_x002dcalls(0), 0);
  DRG_CHECK_I32(drg_fn_sum_x002dcalls(5), 15);
  DRG_CHECK_I32(drg_fn_sum_x002dcalls(10), 55);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 fuel metering exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 fuel metering exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
