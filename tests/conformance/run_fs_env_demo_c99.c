/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/fs_env_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted fs_env_demo.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so round-trip becomes drg_fn_round_x002dtrip.
 *
 * The harness runs in a scratch directory (the CI step starts it from /tmp) and is given
 * DRG_DEMO=hello in the environment, so the same three host arguments and the same present
 * and absent variables the Wasm harness of tests/conformance/run_fs_env_demo_wasm.mjs
 * asserts are asserted here:
 *
 *   drg_set_argv(3, {"drogen-demo", "alpha", "beta"})   the argument vector of the module
 *   DRG_DEMO=hello                                      the present variable
 *   DRG_NOPE                                            never set
 *
 * The two backends are pinned to one behaviour of the five fs and env shims of issue #75:
 * the same summaries, the same file contents, and the same -1 answers.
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

/* The contents of the file the round trip wrote, read back through the C library so the
 * bytes the fs-write-file shim produced are checked independently of the module. */
static void drg_check_file(const char *path, const char *expected) {
  FILE *handle = fopen(path, "rb");
  char buffer[16];
  size_t got = 0;
  drg_test_assertions += 1;
  if (handle == NULL) {
    fprintf(stderr, "FAIL: cannot open %s for reading\n", path);
    drg_test_failures += 1;
    return;
  }
  got = fread(buffer, 1u, sizeof buffer - 1u, handle);
  fclose(handle);
  buffer[got] = '\0';
  if (strcmp(buffer, expected) != 0) {
    fprintf(stderr, "FAIL: %s holds \"%s\" where \"%s\" was expected\n", path, buffer, expected);
    drg_test_failures += 1;
  }
}

int main(void) {
  static char arg0[] = "drogen-demo";
  static char arg1[] = "alpha";
  static char arg2[] = "beta";
  char *host_argv[3];

  host_argv[0] = arg0;
  host_argv[1] = arg1;
  host_argv[2] = arg2;
  drg_set_argv(3, host_argv);

  /* A stale artifact of an earlier run must never make the write path look correct. */
  remove("drg.tmp");

  /* write-file then read-file: written 5, read 5, first byte 104 ('h') of "hello". */
  DRG_CHECK_I32(drg_fn_round_x002dtrip(0), 50604);
  drg_check_file("drg.tmp", "hello");

  /* A missing file is the ordinary value -1, never a trap. */
  DRG_CHECK_I32(drg_fn_read_x002dmissing(0), -1);

  /* The host argument vector of the harness: {"drogen-demo", "alpha", "beta"}. */
  DRG_CHECK_I32(drg_fn_argc(0), 3);
  DRG_CHECK_I32(drg_fn_arg(0), 11100);
  DRG_CHECK_I32(drg_fn_arg(1), 5097);
  DRG_CHECK_I32(drg_fn_arg(2), 4098);
  DRG_CHECK_I32(drg_fn_arg(99), -1);
  DRG_CHECK_I32(drg_fn_arg(-1), -1);

  /* DRG_DEMO holds the five bytes "hello" and DRG_NOPE is never set. */
  if (getenv("DRG_DEMO") == NULL) {
    fprintf(stderr, "FAIL: the harness must be invoked with DRG_DEMO=hello\n");
    return 1;
  }
  DRG_CHECK_I32(drg_fn_var(0), 5104);
  DRG_CHECK_I32(drg_fn_var_x002dabsent(0), -1);

  remove("drg.tmp");

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 fs_env demo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 fs_env demo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
