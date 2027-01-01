/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/btree.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted btree.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so btree-new becomes drg_fn_btree_x002dnew, btree-get-or becomes
 * drg_fn_btree_x002dget_x002dor, and btree-min-key becomes
 * drg_fn_btree_x002dmin_x002dkey. A bool result is read as an int32_t 0 or 1.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_btree_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the arena-backed B-tree ordered map standard library of issue #194.
 * The layout under test is a 2-3-4 tree with minimum degree T = 2:
 *
 *   tree header  [root @0, len @4]                                    8 bytes
 *   node         [count @0, is-leaf @4, keys @8..19, vals @20..31,
 *                 children @32..47]                                  48 bytes
 *
 * Three insert schedules force multi-level splits: ascending 1..50, descending 50..1, and
 * fifty negative keys in a coprime stride order. Existing keys are then updated without
 * changing len. Every documented trap of the module (btree-min-key and btree-max-key on an
 * empty tree) reaches drg_trap in this backend and aborts the process, so those paths are
 * pinned as WebAssembly.RuntimeError traps in the Wasm harness and documented here instead
 * of being executed.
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
   * empty tree
   * ---------------------------------------------------------------------------------- */

  int32_t empty = drg_fn_btree_x002dnew();
  DRG_CHECK(drg_fn_btree_x002dlen(empty), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(empty, 0), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(empty, 42), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(empty, -7), 0);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(empty, 42, -99), -99);

  /* ------------------------------------------------------------------------------------
   * single element
   * ---------------------------------------------------------------------------------- */

  int32_t one = drg_fn_btree_x002dnew();
  DRG_CHECK(drg_fn_btree_x002dset(one, 42, 99), 1);
  DRG_CHECK(drg_fn_btree_x002dlen(one), 1);
  DRG_CHECK(drg_fn_btree_x002dhas(one, 42), 1);
  DRG_CHECK(drg_fn_btree_x002dhas(one, 41), 0);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(one, 42, -1), 99);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(one, 41, -1), -1);
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(one), 42);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(one), 42);
  DRG_CHECK(drg_fn_btree_x002dset(one, 42, 7), 0);
  DRG_CHECK(drg_fn_btree_x002dlen(one), 1);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(one, 42, -1), 7);

  /* ------------------------------------------------------------------------------------
   * ascending inserts 1..50
   * ---------------------------------------------------------------------------------- */

  int32_t asc = drg_fn_btree_x002dnew();
  for (int32_t k = 1; k <= 50; k += 1) {
    DRG_CHECK(drg_fn_btree_x002dset(asc, k, k * 10 + 1), 1);
    DRG_CHECK(drg_fn_btree_x002dlen(asc), k);
  }
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(asc), 1);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(asc), 50);
  for (int32_t k = 1; k <= 50; k += 1) {
    DRG_CHECK(drg_fn_btree_x002dhas(asc, k), 1);
    DRG_CHECK(drg_fn_btree_x002dget_x002dor(asc, k, -1), k * 10 + 1);
  }
  DRG_CHECK(drg_fn_btree_x002dhas(asc, 0), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(asc, 51), 0);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(asc, 51, -5), -5);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(asc, -3, -5), -5);

  const int32_t asc_updates[5] = {1, 10, 25, 49, 50};
  for (int p = 0; p < 5; p += 1) {
    int32_t k = asc_updates[p];
    DRG_CHECK(drg_fn_btree_x002dset(asc, k, -k), 0);
    DRG_CHECK(drg_fn_btree_x002dlen(asc), 50);
    DRG_CHECK(drg_fn_btree_x002dget_x002dor(asc, k, 0), -k);
  }
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(asc), 1);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(asc), 50);

  /* ------------------------------------------------------------------------------------
   * descending inserts 50..1
   * ---------------------------------------------------------------------------------- */

  int32_t desc = drg_fn_btree_x002dnew();
  for (int32_t k = 50; k >= 1; k -= 1) {
    DRG_CHECK(drg_fn_btree_x002dset(desc, k, k * 100 + 7), 1);
    DRG_CHECK(drg_fn_btree_x002dlen(desc), 51 - k);
  }
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(desc), 1);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(desc), 50);
  for (int32_t k = 1; k <= 50; k += 1) {
    DRG_CHECK(drg_fn_btree_x002dhas(desc, k), 1);
    DRG_CHECK(drg_fn_btree_x002dget_x002dor(desc, k, -1), k * 100 + 7);
  }
  DRG_CHECK(drg_fn_btree_x002dhas(desc, 0), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(desc, 51), 0);
  DRG_CHECK(drg_fn_btree_x002dset(desc, 30, 1234), 0);
  DRG_CHECK(drg_fn_btree_x002dlen(desc), 50);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(desc, 30, -1), 1234);

  /* ------------------------------------------------------------------------------------
   * mixed negative keys in a coprime stride order
   * ---------------------------------------------------------------------------------- */

  int32_t mixed = drg_fn_btree_x002dnew();
  for (int32_t i = 0; i < 50; i += 1) {
    int32_t k = ((i * 17) % 50) - 25;
    DRG_CHECK(drg_fn_btree_x002dset(mixed, k, k * 3 + 5), 1);
    DRG_CHECK(drg_fn_btree_x002dlen(mixed), i + 1);
  }
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(mixed), -25);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(mixed), 24);
  for (int32_t k = -25; k <= 24; k += 1) {
    DRG_CHECK(drg_fn_btree_x002dhas(mixed, k), 1);
    DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, k, -1), k * 3 + 5);
  }
  DRG_CHECK(drg_fn_btree_x002dhas(mixed, -26), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(mixed, 25), 0);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, -26, 777), 777);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, 25, 777), 777);
  DRG_CHECK(drg_fn_btree_x002dset(mixed, -25, 9001), 0);
  DRG_CHECK(drg_fn_btree_x002dset(mixed, 24, 9002), 0);
  DRG_CHECK(drg_fn_btree_x002dset(mixed, 0, 9003), 0);
  DRG_CHECK(drg_fn_btree_x002dlen(mixed), 50);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, -25, -1), 9001);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, 24, -1), 9002);
  DRG_CHECK(drg_fn_btree_x002dget_x002dor(mixed, 0, -1), 9003);
  DRG_CHECK(drg_fn_btree_x002dmin_x002dkey(mixed), -25);
  DRG_CHECK(drg_fn_btree_x002dmax_x002dkey(mixed), 24);

  /* A separate tree keeps independent state. */
  int32_t other = drg_fn_btree_x002dnew();
  DRG_CHECK(drg_fn_btree_x002dlen(other), 0);
  DRG_CHECK(drg_fn_btree_x002dhas(other, -25), 0);
  DRG_CHECK(drg_fn_btree_x002dlen(mixed), 50);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib btree exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib btree exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
