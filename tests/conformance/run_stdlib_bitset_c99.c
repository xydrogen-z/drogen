/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/bitset.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted bitset.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so bitset-new becomes drg_fn_bitset_x002dnew and bitset-clear-all becomes
 * drg_fn_bitset_x002dclear_x002dall. A void function is called as a statement and a bool
 * result is read as an int32_t 0 or 1.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_bitset_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the arena-backed bitset standard library of issue #194. The layout
 * under test is:
 *
 *   bitset header [nbits @0, nwords @4, data_ptr @8], then nwords i32 words
 *   nwords = (nbits + 31) / 32, computed with the unsigned shift of the module
 *
 * Bit indices are probed on both sides of every word boundary of a 100 bit set: 0, 1, 31,
 * 32, 63, 64, 95, and 99, so a wrong word index or a wrong bit mask shows up immediately.
 * Every documented trap of the module (a non positive length in bitset-new, and a negative
 * or too large index in bitset-set, bitset-clear, bitset-toggle, and bitset-get) reaches
 * drg_trap in this backend and aborts the process, so those paths are pinned as
 * WebAssembly.RuntimeError traps in the Wasm harness and documented here instead of being
 * executed.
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

/* Whether idx is one of the eight word boundary probes of the 100 bit set. */
static int drg_bitset_probe(int idx) {
  return idx == 0 || idx == 1 || idx == 31 || idx == 32 || idx == 63 || idx == 64 ||
         idx == 95 || idx == 99;
}

int main(void) {
  /* ------------------------------------------------------------------------------------
   * construction and length
   * ---------------------------------------------------------------------------------- */

  /* A fresh bitset reports the length it was created with and owns no set bit. */
  int32_t b1 = drg_fn_bitset_x002dnew(1);
  DRG_CHECK(drg_fn_bitset_x002dlen(b1), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b1), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b1, 0), 0);

  int32_t b32 = drg_fn_bitset_x002dnew(32);
  DRG_CHECK(drg_fn_bitset_x002dlen(b32), 32);
  DRG_CHECK(drg_fn_bitset_x002dcount(b32), 0);

  int32_t b33 = drg_fn_bitset_x002dnew(33);
  DRG_CHECK(drg_fn_bitset_x002dlen(b33), 33);
  DRG_CHECK(drg_fn_bitset_x002dcount(b33), 0);

  /* 100 bits spans four words: 32 + 32 + 32 + 4. */
  int32_t b100 = drg_fn_bitset_x002dnew(100);
  DRG_CHECK(drg_fn_bitset_x002dlen(b100), 100);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 0), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 31), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 32), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 63), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 64), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 99), 0);

  /* ------------------------------------------------------------------------------------
   * set and get across word boundaries
   * ---------------------------------------------------------------------------------- */

  /* Every probe sits on a word boundary or at the last bit of the set, so a wrong word
   * index or a wrong bit offset cannot hide. */
  const int probes[8] = {0, 1, 31, 32, 63, 64, 95, 99};
  for (int p = 0; p < 8; p += 1) {
    drg_fn_bitset_x002dset(b100, probes[p]);
    DRG_CHECK(drg_fn_bitset_x002dget(b100, probes[p]), 1);
  }

  /* Exactly the eight probed bits are set, and no neighbour picked one up. */
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 8);
  for (int i = 0; i < 100; i += 1) {
    DRG_CHECK(drg_fn_bitset_x002dget(b100, i), drg_bitset_probe(i));
  }

  /* Setting the same bit twice leaves the count unchanged. */
  drg_fn_bitset_x002dset(b100, 64);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 64), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 8);

  /* Neighbour isolation inside one word: bits 32 and 34 set, bit 33 clear. */
  int32_t bWords = drg_fn_bitset_x002dnew(64);
  drg_fn_bitset_x002dset(bWords, 32);
  drg_fn_bitset_x002dset(bWords, 34);
  DRG_CHECK(drg_fn_bitset_x002dget(bWords, 32), 1);
  DRG_CHECK(drg_fn_bitset_x002dget(bWords, 33), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(bWords, 34), 1);
  DRG_CHECK(drg_fn_bitset_x002dget(bWords, 31), 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(bWords), 2);

  /* ------------------------------------------------------------------------------------
   * clear and toggle
   * ---------------------------------------------------------------------------------- */

  drg_fn_bitset_x002dclear(b100, 31);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 31), 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 7);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 32), 1);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 0), 1);

  /* Clearing an already clear bit is a no-op. */
  drg_fn_bitset_x002dclear(b100, 31);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 31), 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 7);

  /* Toggling flips the bit whichever way it currently sits. */
  drg_fn_bitset_x002dtoggle(b100, 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 0), 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 6);
  drg_fn_bitset_x002dtoggle(b100, 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 0), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 7);
  drg_fn_bitset_x002dtoggle(b100, 31);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 31), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 8);
  drg_fn_bitset_x002dtoggle(b100, 99);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 99), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 95), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 7);

  /* ------------------------------------------------------------------------------------
   * clear-all
   * ---------------------------------------------------------------------------------- */

  drg_fn_bitset_x002dclear_x002dall(b100);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 0);
  DRG_CHECK(drg_fn_bitset_x002dlen(b100), 100);
  for (int p = 0; p < 8; p += 1) {
    DRG_CHECK(drg_fn_bitset_x002dget(b100, probes[p]), 0);
  }

  /* A cleared bitset is fully usable again. */
  drg_fn_bitset_x002dset(b100, 99);
  DRG_CHECK(drg_fn_bitset_x002dget(b100, 99), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 1);
  drg_fn_bitset_x002dclear_x002dall(b100);
  DRG_CHECK(drg_fn_bitset_x002dcount(b100), 0);

  /* clear-all on a single bit set. */
  int32_t bOne = drg_fn_bitset_x002dnew(1);
  drg_fn_bitset_x002dset(bOne, 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(bOne), 1);
  drg_fn_bitset_x002dclear_x002dall(bOne);
  DRG_CHECK(drg_fn_bitset_x002dcount(bOne), 0);
  DRG_CHECK(drg_fn_bitset_x002dget(bOne, 0), 0);

  /* A 33 bit set spans two words, and the last word carries exactly one live bit. */
  DRG_CHECK(drg_fn_bitset_x002dlen(b33), 33);
  drg_fn_bitset_x002dset(b33, 32);
  DRG_CHECK(drg_fn_bitset_x002dget(b33, 32), 1);
  DRG_CHECK(drg_fn_bitset_x002dget(b33, 31), 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b33), 1);
  drg_fn_bitset_x002dset(b33, 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b33), 2);
  drg_fn_bitset_x002dclear_x002dall(b33);
  DRG_CHECK(drg_fn_bitset_x002dcount(b33), 0);

  /* A 32 bit set is exactly one word: the top bit 31 is the last live bit. */
  drg_fn_bitset_x002dset(b32, 31);
  DRG_CHECK(drg_fn_bitset_x002dget(b32, 31), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(b32), 1);
  drg_fn_bitset_x002dset(b32, 0);
  DRG_CHECK(drg_fn_bitset_x002dcount(b32), 2);
  DRG_CHECK(drg_fn_bitset_x002dget(b32, 0), 1);
  drg_fn_bitset_x002dclear(b32, 31);
  DRG_CHECK(drg_fn_bitset_x002dcount(b32), 1);
  DRG_CHECK(drg_fn_bitset_x002dget(b32, 31), 0);

  /* The trap paths of bitset-new, bitset-set, bitset-clear, bitset-toggle, and bitset-get
   * abort through drg_trap in this backend and are pinned as WebAssembly.RuntimeError traps
   * in the Wasm harness. The last valid index still behaves, and the state around a failed
   * call stays intact. */
  int32_t bz = drg_fn_bitset_x002dnew(4);
  drg_fn_bitset_x002dset(bz, 3);
  DRG_CHECK(drg_fn_bitset_x002dget(bz, 3), 1);
  DRG_CHECK(drg_fn_bitset_x002dcount(bz), 1);
  DRG_CHECK(drg_fn_bitset_x002dlen(bz), 4);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib bitset exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib bitset exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
