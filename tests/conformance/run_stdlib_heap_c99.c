/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/heap.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted heap.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped
 * by c99-safe-name, so heap-new becomes drg_fn_heap_x002dnew and heap-push becomes
 * drg_fn_heap_x002dpush. A void function is called as a statement.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_heap_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the arena-backed binary min-heap module of issue #194:
 *
 *   heap  header [len @0, cap @4, data_ptr @8], growth doubles capacity in the arena
 *
 * Every documented trap of the module (a non positive constructor capacity, an empty
 * heap-peek, and an empty heap-pop) reaches drg_trap in this backend and aborts the
 * process, so those paths are pinned as WebAssembly.RuntimeError traps in the Wasm
 * harness and documented here instead of being executed. This harness pins growth past
 * the initial capacity, duplicate values, negative values, already-sorted, reverse-sorted,
 * and mixed insertion sequences popping in exact non-decreasing order, peek without
 * removal, and reuse after draining to empty.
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

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

int main(void) {
  /* ------------------------------------------------------------------------------------
   * Construction and growth
   * ---------------------------------------------------------------------------------- */

  /* A fresh heap owns no elements and reports the capacity it was created with. */
  int32_t h4 = drg_fn_heap_x002dnew(4);
  DRG_CHECK(drg_fn_heap_x002dlen(h4), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(h4), 4);
  int32_t h1 = drg_fn_heap_x002dnew(1);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 1);
  int32_t h3 = drg_fn_heap_x002dnew(3);
  DRG_CHECK(drg_fn_heap_x002dlen(h3), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(h3), 3);

  /* Grow past the initial capacity of one: every push past a full buffer doubles cap. */
  drg_fn_heap_x002dpush(h1, 5);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 1);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 1);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 5);
  drg_fn_heap_x002dpush(h1, 3);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 2);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 2);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 3);
  drg_fn_heap_x002dpush(h1, 9);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 3);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 3);
  drg_fn_heap_x002dpush(h1, 1);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 4);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 1);
  drg_fn_heap_x002dpush(h1, 7);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 5);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 8);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 1);

  /* Peek does not remove the minimum, and popping yields 1, 3, 5, 7, 9. */
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 1);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(h1), 1);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 3);
  DRG_CHECK(drg_fn_heap_x002dpop(h1), 3);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(h1), 5);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 7);
  DRG_CHECK(drg_fn_heap_x002dpop(h1), 7);
  DRG_CHECK(drg_fn_heap_x002dpeek(h1), 9);
  DRG_CHECK(drg_fn_heap_x002dpop(h1), 9);
  DRG_CHECK(drg_fn_heap_x002dlen(h1), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(h1), 8);

  /* ------------------------------------------------------------------------------------
   * Duplicates
   * ---------------------------------------------------------------------------------- */

  /* Equal keys are kept as separate elements and pop in non-decreasing order. */
  int32_t dup = drg_fn_heap_x002dnew(2);
  drg_fn_heap_x002dpush(dup, 5);
  drg_fn_heap_x002dpush(dup, 5);
  drg_fn_heap_x002dpush(dup, 5);
  DRG_CHECK(drg_fn_heap_x002dlen(dup), 3);
  DRG_CHECK(drg_fn_heap_x002dcap(dup), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(dup), 5);
  drg_fn_heap_x002dpush(dup, 1);
  drg_fn_heap_x002dpush(dup, 1);
  DRG_CHECK(drg_fn_heap_x002dlen(dup), 5);
  DRG_CHECK(drg_fn_heap_x002dcap(dup), 8);
  DRG_CHECK(drg_fn_heap_x002dpeek(dup), 1);
  DRG_CHECK(drg_fn_heap_x002dpop(dup), 1);
  DRG_CHECK(drg_fn_heap_x002dpeek(dup), 1);
  DRG_CHECK(drg_fn_heap_x002dpop(dup), 1);
  DRG_CHECK(drg_fn_heap_x002dpeek(dup), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(dup), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(dup), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(dup), 5);
  DRG_CHECK(drg_fn_heap_x002dlen(dup), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(dup), 8);

  /* ------------------------------------------------------------------------------------
   * Negative values and extremes
   * ---------------------------------------------------------------------------------- */

  /* Negative values compare and sift exactly like positive ones. */
  int32_t neg = drg_fn_heap_x002dnew(3);
  drg_fn_heap_x002dpush(neg, -5);
  DRG_CHECK(drg_fn_heap_x002dpeek(neg), -5);
  drg_fn_heap_x002dpush(neg, 0);
  DRG_CHECK(drg_fn_heap_x002dpeek(neg), -5);
  drg_fn_heap_x002dpush(neg, -10);
  DRG_CHECK(drg_fn_heap_x002dlen(neg), 3);
  DRG_CHECK(drg_fn_heap_x002dcap(neg), 3);
  DRG_CHECK(drg_fn_heap_x002dpeek(neg), -10);
  drg_fn_heap_x002dpush(neg, 7);
  DRG_CHECK(drg_fn_heap_x002dcap(neg), 6);
  DRG_CHECK(drg_fn_heap_x002dpeek(neg), -10);
  drg_fn_heap_x002dpush(neg, -10);
  drg_fn_heap_x002dpush(neg, -3);
  drg_fn_heap_x002dpush(neg, 2);
  DRG_CHECK(drg_fn_heap_x002dlen(neg), 7);
  DRG_CHECK(drg_fn_heap_x002dcap(neg), 12);
  DRG_CHECK(drg_fn_heap_x002dpeek(neg), -10);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), -10);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), -10);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), -5);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), -3);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), 0);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), 2);
  DRG_CHECK(drg_fn_heap_x002dpop(neg), 7);
  DRG_CHECK(drg_fn_heap_x002dlen(neg), 0);

  /* i32 minimum and maximum sift and compare without signed confusion. */
  int32_t ext = drg_fn_heap_x002dnew(1);
  drg_fn_heap_x002dpush(ext, INT32_MAX);
  DRG_CHECK(drg_fn_heap_x002dpeek(ext), INT32_MAX);
  drg_fn_heap_x002dpush(ext, INT32_MIN);
  DRG_CHECK(drg_fn_heap_x002dlen(ext), 2);
  DRG_CHECK(drg_fn_heap_x002dcap(ext), 2);
  DRG_CHECK(drg_fn_heap_x002dpeek(ext), INT32_MIN);
  drg_fn_heap_x002dpush(ext, 0);
  DRG_CHECK(drg_fn_heap_x002dlen(ext), 3);
  DRG_CHECK(drg_fn_heap_x002dcap(ext), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(ext), INT32_MIN);
  DRG_CHECK(drg_fn_heap_x002dpop(ext), INT32_MIN);
  DRG_CHECK(drg_fn_heap_x002dpeek(ext), 0);
  DRG_CHECK(drg_fn_heap_x002dpop(ext), 0);
  DRG_CHECK(drg_fn_heap_x002dpop(ext), INT32_MAX);
  DRG_CHECK(drg_fn_heap_x002dlen(ext), 0);

  /* ------------------------------------------------------------------------------------
   * Already sorted, reverse sorted, and mixed insertion sequences
   * ---------------------------------------------------------------------------------- */

  /* Already-sorted input: 1 through 8 pushed in ascending order. */
  int32_t sorted = drg_fn_heap_x002dnew(2);
  for (int v = 1; v <= 8; v += 1) {
    drg_fn_heap_x002dpush(sorted, v);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(sorted), 8);
  DRG_CHECK(drg_fn_heap_x002dcap(sorted), 8);
  for (int v = 1; v <= 8; v += 1) {
    DRG_CHECK(drg_fn_heap_x002dlen(sorted), 9 - v);
    DRG_CHECK(drg_fn_heap_x002dpeek(sorted), v);
    DRG_CHECK(drg_fn_heap_x002dlen(sorted), 9 - v);
    DRG_CHECK(drg_fn_heap_x002dpop(sorted), v);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(sorted), 0);

  /* Reverse-sorted input: 10 down to 1 pushed in descending order. */
  int32_t rev = drg_fn_heap_x002dnew(2);
  for (int v = 10; v >= 1; v -= 1) {
    drg_fn_heap_x002dpush(rev, v);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(rev), 10);
  DRG_CHECK(drg_fn_heap_x002dcap(rev), 16);
  for (int v = 1; v <= 10; v += 1) {
    DRG_CHECK(drg_fn_heap_x002dpeek(rev), v);
    DRG_CHECK(drg_fn_heap_x002dpop(rev), v);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(rev), 0);

  /* Mixed input: interleaved highs and lows force both sift-up and sift-down work. */
  int32_t mix = drg_fn_heap_x002dnew(2);
  static const int32_t mix_values[10] = {4, 1, 7, 3, 9, 2, 8, 5, 6, 0};
  for (int i = 0; i < 10; i += 1) {
    drg_fn_heap_x002dpush(mix, mix_values[i]);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 10);
  DRG_CHECK(drg_fn_heap_x002dcap(mix), 16);
  DRG_CHECK(drg_fn_heap_x002dpeek(mix), 0);
  for (int v = 0; v <= 9; v += 1) {
    DRG_CHECK(drg_fn_heap_x002dpeek(mix), v);
    DRG_CHECK(drg_fn_heap_x002dpop(mix), v);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 0);
  DRG_CHECK(drg_fn_heap_x002dcap(mix), 16);

  /* ------------------------------------------------------------------------------------
   * Reuse after draining to empty
   * ---------------------------------------------------------------------------------- */

  /* A drained heap keeps its capacity and accepts fresh values into slot 0 again. */
  drg_fn_heap_x002dpush(mix, 99);
  drg_fn_heap_x002dpush(mix, -7);
  drg_fn_heap_x002dpush(mix, 42);
  drg_fn_heap_x002dpush(mix, 0);
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 4);
  DRG_CHECK(drg_fn_heap_x002dcap(mix), 16);
  DRG_CHECK(drg_fn_heap_x002dpeek(mix), -7);
  DRG_CHECK(drg_fn_heap_x002dpop(mix), -7);
  DRG_CHECK(drg_fn_heap_x002dpop(mix), 0);
  DRG_CHECK(drg_fn_heap_x002dpop(mix), 42);
  DRG_CHECK(drg_fn_heap_x002dpop(mix), 99);
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 0);
  drg_fn_heap_x002dpush(mix, 13);
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 1);
  DRG_CHECK(drg_fn_heap_x002dpeek(mix), 13);
  DRG_CHECK(drg_fn_heap_x002dpop(mix), 13);
  DRG_CHECK(drg_fn_heap_x002dlen(mix), 0);

  /* A cap 4 heap accepts four elements without growing and grows on the fifth push. */
  int32_t h5 = drg_fn_heap_x002dnew(4);
  static const int32_t h5_values[4] = {40, 30, 20, 10};
  for (int i = 0; i < 4; i += 1) {
    drg_fn_heap_x002dpush(h5, h5_values[i]);
  }
  DRG_CHECK(drg_fn_heap_x002dlen(h5), 4);
  DRG_CHECK(drg_fn_heap_x002dcap(h5), 4);
  DRG_CHECK(drg_fn_heap_x002dpeek(h5), 10);
  drg_fn_heap_x002dpush(h5, 5);
  DRG_CHECK(drg_fn_heap_x002dlen(h5), 5);
  DRG_CHECK(drg_fn_heap_x002dcap(h5), 8);
  DRG_CHECK(drg_fn_heap_x002dpeek(h5), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(h5), 5);
  DRG_CHECK(drg_fn_heap_x002dpop(h5), 10);
  DRG_CHECK(drg_fn_heap_x002dpop(h5), 20);
  DRG_CHECK(drg_fn_heap_x002dpop(h5), 30);
  DRG_CHECK(drg_fn_heap_x002dpop(h5), 40);
  DRG_CHECK(drg_fn_heap_x002dlen(h5), 0);

  /* The traps on a non positive constructor capacity and on empty peek and pop are
   * pinned as WebAssembly.RuntimeError traps in the Wasm harness and documented here. */
  int32_t t = drg_fn_heap_x002dnew(1);
  drg_fn_heap_x002dpush(t, 42);
  DRG_CHECK(drg_fn_heap_x002dlen(t), 1);
  DRG_CHECK(drg_fn_heap_x002dpop(t), 42);
  DRG_CHECK(drg_fn_heap_x002dlen(t), 0);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib heap exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib heap exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
