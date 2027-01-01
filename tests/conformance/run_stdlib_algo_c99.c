/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/algo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted algo.c>. The emitted unit declares its
 * functions static, so the harness includes the unit directly instead of linking it, and
 * calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so algo-is-sorted becomes drg_fn_algo_x002dis_x002dsorted and
 * algo-sort-i32 becomes drg_fn_algo_x002dsort_x002di32.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_algo_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the deterministic i32 sorting and search standard library of issue
 * #194:
 *
 *   algo-is-sorted     #t when n <= 1 or every a[i] <= a[i+1]
 *   algo-sort-i32      deterministic in place heapsort, ascending
 *   algo-lower-bound   smallest index i in [0, n] with a[i] >= target, or n
 *   algo-binary-search the first index of target, or -1 when it is absent
 *   algo-reverse       the array in reverse order
 *   algo-sum-i32       the wrapping i32 sum
 *   algo-count-lt      the count of elements strictly less than the pivot
 *
 * The helpers take their array by pointer and length, so the harness carves one scratch
 * buffer of sixteen words out of the runtime arena of include/drogen_rt.h and lays every
 * input array into it through drg_mem_store_i32. A negative length reaches drg_trap in
 * this backend and aborts the process, so those paths are pinned as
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

/* Lay n words into the scratch array at base and hand back n, so a test case reads as one
 * call. The words are copied one at a time through the memory primitive of the runtime,
 * exactly the bytes the emitted unit reads back with mem-load-i32. */
static int32_t algo_load(int32_t base, const int32_t *words, int32_t n) {
  int32_t i;
  for (i = 0; i < n; i += 1) {
    drg_mem_store_i32(base + i * 4, words[i]);
  }
  return n;
}

#define ALGO_LOAD(base, literal) \
  algo_load((base), (literal), (int32_t)(sizeof(literal) / sizeof((literal)[0])))

/* Compare every word of the scratch array with the expected array. The label carries the
 * element index, so a mismatch names the exact slot. */
static void algo_expect_words(int line, int32_t base, const char *label,
                              const int32_t *expected, int32_t n) {
  int32_t i;
  for (i = 0; i < n; i += 1) {
    int32_t actual = drg_mem_load_i32(base + i * 4);
    drg_test_assertions += 1;
    if (actual != expected[i]) {
      fprintf(stderr, "FAIL: line %d: %s element %d: expected %d, got %d\n",
              line, label, (int)i, (int)expected[i], (int)actual);
      drg_test_failures += 1;
    }
  }
}

#define ALGO_EXPECT_WORDS(base, label, literal) \
  algo_expect_words(__LINE__, (base), (label), (literal), \
                    (int32_t)(sizeof(literal) / sizeof((literal)[0])))

int main(void) {
  /* One scratch array of sixteen i32 words for every test case. */
  int32_t base = drg_arena_alloc_bytes(64);

  /* ------------------------------------------------------------------------------------
   * algo-word-write and algo-word-read
   * ---------------------------------------------------------------------------------- */

  drg_fn_algo_x002dword_x002dwrite(base, 123456789);
  DRG_CHECK(drg_fn_algo_x002dword_x002dread(base), 123456789);
  drg_fn_algo_x002dword_x002dwrite(base, INT32_MIN);
  DRG_CHECK(drg_fn_algo_x002dword_x002dread(base), INT32_MIN);
  drg_fn_algo_x002dword_x002dwrite(base, INT32_MAX);
  DRG_CHECK(drg_fn_algo_x002dword_x002dread(base), INT32_MAX);
  drg_fn_algo_x002dword_x002dwrite(base, 0);
  DRG_CHECK(drg_fn_algo_x002dword_x002dread(base), 0);

  /* ------------------------------------------------------------------------------------
   * algo-is-sorted
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t descending[5] = {5, 4, 3, 2, 1};
    static const int32_t tail_inverted[5] = {1, 2, 3, 5, 4};
    static const int32_t head_inverted[5] = {2, 1, 3, 4, 5};
    static const int32_t equal[4] = {4, 4, 4, 4};
    static const int32_t duplicated[6] = {1, 1, 2, 3, 3, 3};
    static const int32_t extreme_sorted[5] = {INT32_MIN, -5, -1, 0, INT32_MAX};
    static const int32_t extreme_unsorted[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    static const int32_t zero_then_minus_one[2] = {0, -1};
    static const int32_t minus_one_then_zero[2] = {-1, 0};
    int32_t n;

    n = algo_load(base, empty, 0);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, one);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, ascending);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, descending);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 0);
    n = ALGO_LOAD(base, tail_inverted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 0);
    n = ALGO_LOAD(base, head_inverted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 0);
    n = ALGO_LOAD(base, equal);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, duplicated);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, extreme_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
    n = ALGO_LOAD(base, extreme_unsorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 0);
    n = ALGO_LOAD(base, zero_then_minus_one);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 0);
    n = ALGO_LOAD(base, minus_one_then_zero);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
  }

  /* ------------------------------------------------------------------------------------
   * algo-sort-i32
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t one_sorted[1] = {7};
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t ascending_sorted[5] = {1, 2, 3, 4, 5};
    static const int32_t descending[5] = {5, 4, 3, 2, 1};
    static const int32_t duplicated[6] = {3, 1, 3, 1, 2, 3};
    static const int32_t duplicated_sorted[6] = {1, 1, 2, 3, 3, 3};
    static const int32_t equal[4] = {4, 4, 4, 4};
    static const int32_t equal_sorted[4] = {4, 4, 4, 4};
    static const int32_t extreme[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    static const int32_t extreme_sorted[5] = {INT32_MIN, -5, -1, 0, INT32_MAX};
    static const int32_t sixteen[16] = {17, -3, 42, 0, INT32_MIN, INT32_MAX, 17, 5,
                                        -9, 8, 42, 1, 0, -500, 999, 7};
    static const int32_t sixteen_sorted[16] = {INT32_MIN, -500, -9, -3, 0, 0, 1, 5,
                                               7, 8, 17, 17, 42, 42, 999, INT32_MAX};
    int32_t n;

    /* A zero length sort writes nothing at all: the sentinel word stays put. */
    drg_mem_store_i32(base, 555);
    n = algo_load(base, empty, 0);
    drg_fn_algo_x002dsort_x002di32(base, n);
    DRG_CHECK(drg_mem_load_i32(base), 555);

    n = ALGO_LOAD(base, one);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of a single element", one_sorted);

    n = ALGO_LOAD(base, ascending);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of an ascending array", ascending_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);

    n = ALGO_LOAD(base, descending);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of a descending array", ascending_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);

    n = ALGO_LOAD(base, duplicated);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of an array with duplicates", duplicated_sorted);

    n = ALGO_LOAD(base, equal);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of an all equal array", equal_sorted);

    n = ALGO_LOAD(base, extreme);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of the extreme words", extreme_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);

    n = ALGO_LOAD(base, sixteen);
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 of sixteen elements", sixteen_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);

    /* Sorting an already sorted heap result again leaves it unchanged. */
    drg_fn_algo_x002dsort_x002di32(base, n);
    ALGO_EXPECT_WORDS(base, "sort-i32 is idempotent", sixteen_sorted);
    DRG_CHECK(drg_fn_algo_x002dis_x002dsorted(base, n), 1);
  }

  /* ------------------------------------------------------------------------------------
   * algo-lower-bound
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t duplicated[6] = {1, 1, 2, 3, 3, 3};
    static const int32_t extreme[5] = {INT32_MIN, -5, -1, 0, INT32_MAX};
    int32_t n;

    n = ALGO_LOAD(base, ascending);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 3), 2);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 5), 4);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 0), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 6), 5);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, INT32_MIN), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, INT32_MAX), 5);

    n = algo_load(base, empty, 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 5), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 0), 0);

    n = ALGO_LOAD(base, one);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 7), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 6), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 8), 1);

    n = ALGO_LOAD(base, duplicated);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 2), 2);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 3), 3);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 0), 0);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 4), 6);

    n = ALGO_LOAD(base, extreme);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, -1), 2);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, -6), 1);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, 0), 3);
    DRG_CHECK(drg_fn_algo_x002dlower_x002dbound(base, n, INT32_MAX - 1), 4);
  }

  /* ------------------------------------------------------------------------------------
   * algo-binary-search
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t duplicated[6] = {1, 1, 2, 3, 3, 3};
    static const int32_t extreme[5] = {INT32_MIN, -5, -1, 0, INT32_MAX};
    static const int32_t extreme_again[5] = {INT32_MIN, -5, -1, 0, INT32_MAX};
    int32_t n;

    n = ALGO_LOAD(base, ascending);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 3), 2);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 5), 4);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 0), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 6), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, INT32_MIN), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, INT32_MAX), -1);

    n = algo_load(base, empty, 0);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 5), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 0), -1);

    n = ALGO_LOAD(base, one);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 7), 0);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 6), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 8), -1);

    n = ALGO_LOAD(base, duplicated);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 2), 2);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 3), 3);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 4), -1);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, 0), -1);

    n = ALGO_LOAD(base, extreme);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, INT32_MIN), 0);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, -1), 2);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, INT32_MAX), 4);
    DRG_CHECK(drg_fn_algo_x002dbinary_x002dsearch(base, n, -6), -1);

    /* The search only reads the array: every word of the last loaded array is still there. */
    ALGO_EXPECT_WORDS(base, "binary-search leaves the array untouched", extreme_again);
  }

  /* ------------------------------------------------------------------------------------
   * algo-reverse
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t one_reversed[1] = {7};
    static const int32_t odd[5] = {1, 2, 3, 4, 5};
    static const int32_t odd_reversed[5] = {5, 4, 3, 2, 1};
    static const int32_t even[4] = {1, 2, 3, 4};
    static const int32_t even_reversed[4] = {4, 3, 2, 1};
    static const int32_t equal[4] = {4, 4, 4, 4};
    static const int32_t duplicated[6] = {3, 1, 3, 1, 2, 3};
    static const int32_t duplicated_reversed[6] = {3, 2, 1, 3, 1, 3};
    static const int32_t extreme[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    static const int32_t extreme_reversed[5] = {-1, INT32_MAX, INT32_MIN, 0, -5};
    static const int32_t extreme_again[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    int32_t n;

    /* A zero length reversal writes nothing at all: the sentinel word stays put. */
    drg_mem_store_i32(base, 555);
    n = algo_load(base, empty, 0);
    drg_fn_algo_x002dreverse(base, n);
    DRG_CHECK(drg_mem_load_i32(base), 555);

    n = ALGO_LOAD(base, one);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of a single element", one_reversed);

    n = ALGO_LOAD(base, odd);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of an odd length array", odd_reversed);

    n = ALGO_LOAD(base, even);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of an even length array", even_reversed);

    n = ALGO_LOAD(base, equal);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of an all equal array", equal);

    n = ALGO_LOAD(base, duplicated);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of an array with duplicates", duplicated_reversed);

    n = ALGO_LOAD(base, extreme);
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse of the extreme words", extreme_reversed);

    /* Reversing twice restores the original array. */
    drg_fn_algo_x002dreverse(base, n);
    ALGO_EXPECT_WORDS(base, "reverse is its own inverse", extreme_again);
  }

  /* ------------------------------------------------------------------------------------
   * algo-sum-i32
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t empty[1] = {0};
    static const int32_t one[1] = {7};
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t duplicated[6] = {3, 1, 3, 1, 2, 3};
    static const int32_t equal[4] = {4, 4, 4, 4};
    static const int32_t extreme[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    static const int32_t sixteen[16] = {17, -3, 42, 0, INT32_MIN, INT32_MAX, 17, 5,
                                        -9, 8, 42, 1, 0, -500, 999, 7};
    static const int32_t wrap_up[2] = {INT32_MAX, 1};
    static const int32_t wrap_down[2] = {INT32_MIN, -1};
    static const int32_t wrap_both[4] = {INT32_MAX, INT32_MAX, INT32_MIN, INT32_MIN};
    int32_t n;

    n = algo_load(base, empty, 0);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 0);
    n = ALGO_LOAD(base, one);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 7);
    n = ALGO_LOAD(base, ascending);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 15);
    n = ALGO_LOAD(base, duplicated);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 13);
    n = ALGO_LOAD(base, equal);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 16);
    n = ALGO_LOAD(base, extreme);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), -7);
    n = ALGO_LOAD(base, sixteen);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), 625);

    /* The sum wraps with the two's-complement add rule instead of trapping. */
    n = ALGO_LOAD(base, wrap_up);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), INT32_MIN);
    n = ALGO_LOAD(base, wrap_down);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), INT32_MAX);
    n = ALGO_LOAD(base, wrap_both);
    DRG_CHECK(drg_fn_algo_x002dsum_x002di32(base, n), -2);
  }

  /* ------------------------------------------------------------------------------------
   * algo-count-lt
   * ---------------------------------------------------------------------------------- */

  {
    static const int32_t empty[1] = {0};
    static const int32_t ascending[5] = {1, 2, 3, 4, 5};
    static const int32_t duplicated[6] = {3, 1, 3, 1, 2, 3};
    static const int32_t extreme[5] = {-5, 0, INT32_MIN, INT32_MAX, -1};
    int32_t n;

    n = algo_load(base, empty, 0);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 0), 0);

    n = ALGO_LOAD(base, ascending);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 3), 2);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 4), 3);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 6), 5);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, INT32_MIN), 0);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, INT32_MAX), 5);

    n = ALGO_LOAD(base, duplicated);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 1), 0);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 2), 2);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 3), 3);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 4), 6);

    n = ALGO_LOAD(base, extreme);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 0), 3);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, -1), 2);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, 5), 4);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, INT32_MIN), 0);
    DRG_CHECK(drg_fn_algo_x002dcount_x002dlt(base, n, INT32_MAX), 4);
  }

  /* Every documented trap of the module (a negative length on any of the seven algorithmic
   * helpers) reaches drg_trap in this backend and aborts the process, so those paths are
   * pinned as WebAssembly.RuntimeError traps in the Wasm harness and documented here. */

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib algo exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib algo exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
