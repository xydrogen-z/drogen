/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/mem_grow_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted mem_grow_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so page-count becomes drg_fn_page_x002dcount.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_mem_grow_demo_wasm.mjs, so the Wasm and C99 backends are pinned
 * to one behaviour for the dynamic linear memory growth of issue #107: a fresh memory is
 * one page, mem-grow returns the previous page count, a growth past the sixteen page
 * ceiling returns -1 and changes nothing, an allocation crosses the 64 KiB boundary
 * without losing the bytes an earlier allocation wrote, and an allocation that needs more
 * pages than the ceiling is a deterministic trap.
 *
 * The trap path aborts the process through drg_trap, so this harness catches the
 * SIGABRT that abort raises with a setjmp landing pad and asserts that the trapping call
 * reached it. Both signal and setjmp are ISO C99, so the assertion runs on every host.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <setjmp.h>
#include <signal.h>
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

/* The landing pad of the one expected trap. drg_trap reports through abort, which raises
 * SIGABRT, so a handler that longjmps back to the setjmp of drg_call_traps turns the
 * expected abort into an ordinary function result. */
static jmp_buf drg_trap_env;
static int drg_trap_armed = 0;

static void drg_trap_handler(int sig) {
  (void)sig;
  if (drg_trap_armed) {
    longjmp(drg_trap_env, 1);
  }
  _Exit(1);
}

/* Call FN and report whether it trapped. The handler is installed for SIGABRT only. */
static int drg_call_trapped(void (*fn)(void)) {
  void (*previous)(int) = signal(SIGABRT, drg_trap_handler);
  int trapped;
  if (setjmp(drg_trap_env) == 0) {
    drg_trap_armed = 1;
    fn();
    drg_trap_armed = 0;
    trapped = 0;
  } else {
    drg_trap_armed = 0;
    trapped = 1;
  }
  (void)signal(SIGABRT, previous);
  return trapped;
}

static void drg_call_alloc_too_big(void) {
  (void)drg_fn_alloc_x002dtoo_x002dbig();
}

int main(void) {
  /* A fresh linear memory is exactly one 64 KiB page. */
  DRG_CHECK_I32(drg_mem_size_pages(), 1);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 1);

  /* mem-grow returns the previous page count, so growing one page from one returns 1. */
  DRG_CHECK_I32(drg_fn_grow_x002dn(1), 1);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 2);
  /* A growth of zero pages succeeds and changes nothing. */
  DRG_CHECK_I32(drg_fn_grow_x002dn(0), 2);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 2);

  /* An address inside the second page round trips, which is what lifting the fixed
   * 64 KiB limit buys. */
  DRG_CHECK_I32(drg_fn_write_x002dread_x002dfar(12345), 12345);
  DRG_CHECK_I32(drg_mem_load_i32(65544), 12345);

  /* An allocation of 70000 bytes crosses the page boundary and leaves the eight bytes the
   * previous allocation wrote at offset 8 untouched. */
  DRG_CHECK_I32(drg_fn_alloc_x002dcross(), 333);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 2);

  /* Growing up to the sixteen page ceiling succeeds and returns the previous count. */
  DRG_CHECK_I32(drg_fn_grow_x002dn(14), 2);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 16);
  /* One page past the ceiling returns -1 and leaves the page count alone. */
  DRG_CHECK_I32(drg_fn_grow_x002dn(1), -1);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 16);
  DRG_CHECK_I32(drg_fn_grow_x002dn(-1), -1);
  DRG_CHECK_I32(drg_fn_page_x002dcount(), 16);
  /* Bytes written before the ceiling was reached are still there afterwards. */
  DRG_CHECK_I32(drg_mem_load_i32(65544), 12345);

  /* An allocation that needs more pages than the ceiling traps, and the page count is
   * still the ceiling afterwards. */
  DRG_CHECK_I32(drg_call_trapped(drg_call_alloc_too_big), 1);
  DRG_CHECK_I32(drg_mem_size_pages(), 16);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 mem_grow_demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 mem_grow_demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
