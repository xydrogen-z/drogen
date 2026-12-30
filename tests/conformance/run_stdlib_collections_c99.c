/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/collections.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted collections.c>. The emitted unit
 * declares its functions static, so the harness includes the unit directly instead of
 * linking it, and calls the generated functions by their emitted drg_fn_ names. Hyphens
 * are escaped by c99-safe-name, so vec-new becomes drg_fn_vec_x002dnew and map-get-or
 * becomes drg_fn_map_x002dget_x002dor. A void function is called as a statement and a bool
 * result is read as an int32_t 0 or 1.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_collections_wasm.mjs, so the Wasm and C99 backends are
 * pinned to one behaviour for the pure arena-backed collections standard library of
 * issue #92: vec, ring-buffer, and hash-map.
 *
 *   vec         header [len @0, cap @4, data_ptr @8], growth doubles capacity in the arena
 *   ring-buffer header [head @0, tail @4, len @8, cap @12, data_ptr @16], wraparound indices
 *   hash-map    header [len @0, cap @4, states @8, keys @12, vals @16], states 0/1/2
 *
 * Every documented trap of the module (a non positive constructor capacity, an out of
 * bounds vec-get or vec-set, an empty vec-pop, and an empty ring-pop or ring-peek) reaches
 * drg_trap in this backend and aborts the process, so those paths are pinned as
 * WebAssembly.RuntimeError traps in the Wasm harness and documented here instead of being
 * executed. This harness pins vec growth past the initial capacity, ring wraparound across
 * a full lap of the buffer, collision chains of keys that share a bucket modulo cap,
 * tombstone delete plus re-insert plus lookup of a key behind a tombstone, and the full
 * table policy of map-set.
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
   * vec
   * ---------------------------------------------------------------------------------- */

  /* A fresh vector owns no elements and reports the capacity it was created with. */
  int32_t v4 = drg_fn_vec_x002dnew(4);
  DRG_CHECK(drg_fn_vec_x002dlen(v4), 0);
  DRG_CHECK(drg_fn_vec_x002dcap(v4), 4);
  int32_t v1 = drg_fn_vec_x002dnew(1);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 0);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 1);
  int32_t v3 = drg_fn_vec_x002dnew(3);
  DRG_CHECK(drg_fn_vec_x002dlen(v3), 0);
  DRG_CHECK(drg_fn_vec_x002dcap(v3), 3);

  /* Grow past the initial capacity of one: every push past a full buffer doubles cap. */
  drg_fn_vec_x002dpush(v1, 10);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 1);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 1);
  drg_fn_vec_x002dpush(v1, 20);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 2);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 2);
  drg_fn_vec_x002dpush(v1, 30);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 3);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 4);
  drg_fn_vec_x002dpush(v1, 40);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 4);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 4);
  drg_fn_vec_x002dpush(v1, 50);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 5);
  DRG_CHECK(drg_fn_vec_x002dcap(v1), 8);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 0), 10);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 1), 20);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 2), 30);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 3), 40);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 4), 50);

  /* vec-set updates one slot in place without changing len or the neighbouring slots. */
  drg_fn_vec_x002dset(v1, 2, 99);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 2), 99);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 0), 10);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 4), 50);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 5);

  /* vec-pop removes from the back, and a later push reuses slot 0 after it empties. */
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 50);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 4);
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 40);
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 99);
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 20);
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 10);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 0);
  drg_fn_vec_x002dpush(v1, 77);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 1);
  DRG_CHECK(drg_fn_vec_x002dget(v1, 0), 77);
  DRG_CHECK(drg_fn_vec_x002dpop(v1), 77);
  DRG_CHECK(drg_fn_vec_x002dlen(v1), 0);

  /* Ten pushes into a cap 1 vector grow through 2, 4, 8, and 16 and preserve every value. */
  int32_t run = drg_fn_vec_x002dnew(1);
  for (int i = 1; i <= 10; i += 1) {
    drg_fn_vec_x002dpush(run, i * 3);
  }
  DRG_CHECK(drg_fn_vec_x002dlen(run), 10);
  DRG_CHECK(drg_fn_vec_x002dcap(run), 16);
  for (int i = 0; i < 10; i += 1) {
    DRG_CHECK(drg_fn_vec_x002dget(run, i), (i + 1) * 3);
  }
  DRG_CHECK(drg_fn_vec_x002dpop(run), 30);
  DRG_CHECK(drg_fn_vec_x002dlen(run), 9);
  drg_fn_vec_x002dpush(run, 99);
  DRG_CHECK(drg_fn_vec_x002dlen(run), 10);
  DRG_CHECK(drg_fn_vec_x002dcap(run), 16);
  DRG_CHECK(drg_fn_vec_x002dget(run, 9), 99);

  /* A cap 4 vector accepts four elements without growing and grows on the fifth push. */
  int32_t v5 = drg_fn_vec_x002dnew(4);
  for (int i = 0; i < 4; i += 1) {
    drg_fn_vec_x002dpush(v5, 100 + i);
  }
  DRG_CHECK(drg_fn_vec_x002dcap(v5), 4);
  drg_fn_vec_x002dpush(v5, 104);
  DRG_CHECK(drg_fn_vec_x002dcap(v5), 8);
  DRG_CHECK(drg_fn_vec_x002dlen(v5), 5);
  DRG_CHECK(drg_fn_vec_x002dget(v5, 0), 100);
  DRG_CHECK(drg_fn_vec_x002dget(v5, 4), 104);
  drg_fn_vec_x002dset(v5, 4, 555);
  DRG_CHECK(drg_fn_vec_x002dget(v5, 4), 555);

  /* ------------------------------------------------------------------------------------
   * ring-buffer
   * ---------------------------------------------------------------------------------- */

  int32_t r4 = drg_fn_ring_x002dnew(4);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 0);
  DRG_CHECK(drg_fn_ring_x002dcap(r4), 4);
  int32_t r1 = drg_fn_ring_x002dnew(1);
  DRG_CHECK(drg_fn_ring_x002dlen(r1), 0);
  DRG_CHECK(drg_fn_ring_x002dcap(r1), 1);

  /* FIFO order: the oldest element is peeked and popped first. */
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 10), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 1);
  DRG_CHECK(drg_fn_ring_x002dpeek(r4), 10);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 20), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 2);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 30), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 3);
  DRG_CHECK(drg_fn_ring_x002dpeek(r4), 10);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 10);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 2);
  DRG_CHECK(drg_fn_ring_x002dpeek(r4), 20);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 20);
  DRG_CHECK(drg_fn_ring_x002dpeek(r4), 30);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 30);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 0);

  /* Full policy: ring-push returns 0 when the buffer is full and leaves it intact. */
  int32_t r3 = drg_fn_ring_x002dnew(3);
  DRG_CHECK(drg_fn_ring_x002dpush(r3, 1), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r3, 2), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r3, 3), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r3, 4), 0);
  DRG_CHECK(drg_fn_ring_x002dlen(r3), 3);
  DRG_CHECK(drg_fn_ring_x002dpeek(r3), 1);
  DRG_CHECK(drg_fn_ring_x002dpop(r3), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r3, 4), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r3), 3);
  DRG_CHECK(drg_fn_ring_x002dpop(r3), 2);
  DRG_CHECK(drg_fn_ring_x002dpop(r3), 3);
  DRG_CHECK(drg_fn_ring_x002dpop(r3), 4);
  DRG_CHECK(drg_fn_ring_x002dlen(r3), 0);

  /* Wraparound: head and tail lap the end of the cap 4 buffer. */
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 1), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 2), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 3), 1);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 1);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 2);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 4), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 5), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 3);
  DRG_CHECK(drg_fn_ring_x002dpeek(r4), 3);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 3);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 4);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 5);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 0);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 6), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 7), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 8), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r4, 9), 1);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 4);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 6);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 7);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 8);
  DRG_CHECK(drg_fn_ring_x002dpop(r4), 9);
  DRG_CHECK(drg_fn_ring_x002dlen(r4), 0);

  /* Capacity one: every push and pop wraps at index 1. */
  DRG_CHECK(drg_fn_ring_x002dpush(r1, 7), 1);
  DRG_CHECK(drg_fn_ring_x002dpush(r1, 8), 0);
  DRG_CHECK(drg_fn_ring_x002dlen(r1), 1);
  DRG_CHECK(drg_fn_ring_x002dpeek(r1), 7);
  DRG_CHECK(drg_fn_ring_x002dpop(r1), 7);
  DRG_CHECK(drg_fn_ring_x002dlen(r1), 0);
  DRG_CHECK(drg_fn_ring_x002dpush(r1, 8), 1);
  DRG_CHECK(drg_fn_ring_x002dpeek(r1), 8);
  DRG_CHECK(drg_fn_ring_x002dpop(r1), 8);

  /* ------------------------------------------------------------------------------------
   * map-hash
   * ---------------------------------------------------------------------------------- */

  /* The pinned 32 bit FNV-1a plus avalanche values: identical in the Wasm harness. */
  DRG_CHECK(drg_fn_map_x002dhash(0), 1234692987);
  DRG_CHECK(drg_fn_map_x002dhash(1), 1647799542);
  DRG_CHECK(drg_fn_map_x002dhash(-1), 650290018);
  DRG_CHECK(drg_fn_map_x002dhash(2), 1550700578);
  DRG_CHECK(drg_fn_map_x002dhash(42), 1693960512);
  DRG_CHECK(drg_fn_map_x002dhash(123456), 254541150);
  DRG_CHECK(drg_fn_map_x002dhash(INT32_MAX), 1242204975);
  DRG_CHECK(drg_fn_map_x002dhash(INT32_MIN), 143881274);

  /* ------------------------------------------------------------------------------------
   * hash-map
   * ---------------------------------------------------------------------------------- */

  int32_t m1 = drg_fn_map_x002dnew(8);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 0);
  DRG_CHECK(drg_fn_map_x002dcap(m1), 8);
  DRG_CHECK(drg_fn_map_x002dhas(m1, 5), 0);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 5, 777), 777);
  DRG_CHECK(drg_fn_map_x002ddelete(m1, 5), 0);

  /* Insert, lookup, and update. */
  DRG_CHECK(drg_fn_map_x002dset(m1, 1, 100), 1);
  DRG_CHECK(drg_fn_map_x002dset(m1, 2, 200), 1);
  DRG_CHECK(drg_fn_map_x002dset(m1, 3, 300), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 3);
  DRG_CHECK(drg_fn_map_x002dhas(m1, 1), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 1, -1), 100);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 3, -1), 300);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 4, -1), -1);
  DRG_CHECK(drg_fn_map_x002dset(m1, 2, 222), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 3);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 2, -1), 222);
  DRG_CHECK(drg_fn_map_x002dhas(m1, 2), 1);

  /* Delete writes a tombstone and a second delete reports the key is gone. */
  DRG_CHECK(drg_fn_map_x002ddelete(m1, 2), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 2);
  DRG_CHECK(drg_fn_map_x002dhas(m1, 2), 0);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 2, -1), -1);
  DRG_CHECK(drg_fn_map_x002ddelete(m1, 2), 0);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 2);
  DRG_CHECK(drg_fn_map_x002dset(m1, 2, 999), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m1), 3);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m1, 2, -1), 999);
  DRG_CHECK(drg_fn_map_x002dhas(m1, 2), 1);

  /* Collision chain: keys 0, 9, 10, 16, 19, and 38 all hash to bucket 3 modulo 8. */
  int32_t m2 = drg_fn_map_x002dnew(8);
  DRG_CHECK(drg_fn_map_x002dset(m2, 0, 700), 1);
  DRG_CHECK(drg_fn_map_x002dset(m2, 9, 709), 1);
  DRG_CHECK(drg_fn_map_x002dset(m2, 10, 710), 1);
  DRG_CHECK(drg_fn_map_x002dset(m2, 16, 716), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m2), 4);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 0), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 9), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 10), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 16), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 0, -1), 700);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 9, -1), 709);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 10, -1), 710);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 16, -1), 716);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 38), 0);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 38, -5), -5);

  /* Delete the second key in the chain: keys behind the tombstone stay reachable, an
   * update behind the tombstone finds the existing slot, and a new colliding key reuses
   * the tombstone. */
  DRG_CHECK(drg_fn_map_x002ddelete(m2, 9), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m2), 3);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 9), 0);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 10), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 10, -1), 710);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 16), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 0), 1);
  DRG_CHECK(drg_fn_map_x002dset(m2, 10, 1110), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m2), 3);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 10, -1), 1110);
  DRG_CHECK(drg_fn_map_x002dset(m2, 38, 738), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m2), 4);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 38), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 38, -1), 738);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 16), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(m2, 16, -1), 716);
  DRG_CHECK(drg_fn_map_x002ddelete(m2, 38), 1);
  DRG_CHECK(drg_fn_map_x002dset(m2, 19, 719), 1);
  DRG_CHECK(drg_fn_map_x002dlen(m2), 4);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 0), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 10), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 16), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 19), 1);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 9), 0);
  DRG_CHECK(drg_fn_map_x002dhas(m2, 38), 0);

  /* Probe wraparound across the end of the table: keys -88, -79, -65, and -62 all hash to
   * bucket 7 modulo 8, so the chain starts at the last slot and continues at slots 0, 1. */
  int32_t mWrap = drg_fn_map_x002dnew(8);
  DRG_CHECK(drg_fn_map_x002dset(mWrap, -88, 100), 1);
  DRG_CHECK(drg_fn_map_x002dset(mWrap, -79, 200), 1);
  DRG_CHECK(drg_fn_map_x002dset(mWrap, -65, 300), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mWrap), 3);
  DRG_CHECK(drg_fn_map_x002dhas(mWrap, -88), 1);
  DRG_CHECK(drg_fn_map_x002dhas(mWrap, -79), 1);
  DRG_CHECK(drg_fn_map_x002dhas(mWrap, -65), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -88, -1), 100);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -79, -1), 200);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -65, -1), 300);
  DRG_CHECK(drg_fn_map_x002ddelete(mWrap, -79), 1);
  DRG_CHECK(drg_fn_map_x002dhas(mWrap, -65), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -65, -1), 300);
  DRG_CHECK(drg_fn_map_x002dset(mWrap, -65, 333), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mWrap), 2);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -65, -1), 333);
  DRG_CHECK(drg_fn_map_x002dset(mWrap, -62, 400), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mWrap), 3);
  DRG_CHECK(drg_fn_map_x002dhas(mWrap, -62), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -62, -1), 400);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mWrap, -65, -1), 333);

  /* Full table and tombstone reuse: for cap 2, keys 0, 9, 13, and 19 all hash to bucket
   * 1, so a full table rejects a colliding insert until a delete opens a tombstone. */
  int32_t mFull = drg_fn_map_x002dnew(2);
  DRG_CHECK(drg_fn_map_x002dset(mFull, 0, 10), 1);
  DRG_CHECK(drg_fn_map_x002dset(mFull, 9, 20), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mFull), 2);
  DRG_CHECK(drg_fn_map_x002dset(mFull, 13, 30), 0);
  DRG_CHECK(drg_fn_map_x002dlen(mFull), 2);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 13), 0);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mFull, 0, -1), 10);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mFull, 9, -1), 20);
  DRG_CHECK(drg_fn_map_x002ddelete(mFull, 0), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mFull), 1);
  DRG_CHECK(drg_fn_map_x002dset(mFull, 13, 30), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mFull), 2);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 0), 0);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 9), 1);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 13), 1);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mFull, 9, -1), 20);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mFull, 13, -1), 30);
  DRG_CHECK(drg_fn_map_x002dset(mFull, 19, 40), 0);
  DRG_CHECK(drg_fn_map_x002ddelete(mFull, 19), 0);
  DRG_CHECK(drg_fn_map_x002ddelete(mFull, 9), 1);
  DRG_CHECK(drg_fn_map_x002ddelete(mFull, 13), 1);
  DRG_CHECK(drg_fn_map_x002dlen(mFull), 0);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 9), 0);
  DRG_CHECK(drg_fn_map_x002dhas(mFull, 13), 0);
  DRG_CHECK(drg_fn_map_x002dget_x002dor(mFull, 13, -1), -1);

  /* A vector emptied by pops still owns slot 0 for a re-push, and a ring emptied by pops
   * reaches empty len again. The pop and peek traps on those emptied states are pinned as
   * WebAssembly.RuntimeError traps in the Wasm harness and documented here. */
  int32_t vp = drg_fn_vec_x002dnew(1);
  drg_fn_vec_x002dpush(vp, 42);
  DRG_CHECK(drg_fn_vec_x002dpop(vp), 42);
  int32_t re = drg_fn_ring_x002dnew(2);
  DRG_CHECK(drg_fn_ring_x002dpush(re, 5), 1);
  DRG_CHECK(drg_fn_ring_x002dpop(re), 5);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib collections exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib collections exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
