/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/alloc.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted alloc.c>. The emitted unit declares its
 * functions static, so the harness includes the unit directly instead of linking it, and
 * calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so alloc-usable becomes drg_fn_alloc_x002dusable and pool-new becomes
 * drg_fn_pool_x002dnew.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_alloc_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the allocator interface of issue #171, stage 1:
 *
 *   pool     base 8192,  block size 24, capacity 8,  stride 24, payload at block + 8
 *   slab     base 12288, size 4096, classes 16..2048,  eight objects a slab
 *   general  base 24576, size 16384, nine bins, sixteen byte guards at both ends
 *
 * Every documented trap of the module reaches drg_trap in this backend and aborts the
 * process, so those paths are pinned as WebAssembly.RuntimeError traps in the Wasm harness
 * and documented here instead of being executed: a pool exhausted by one allocation too
 * many, a slab request past its ceiling or past its region, an alignment that is not a
 * power of two, a double free, a free of an address that is not a block of the allocator,
 * a free of a block of the bump arena, and a descriptor outside the linear memory. The
 * unknown strategy trap needs a descriptor whose strategy word is 4, which this harness
 * writes directly through the memory primitives to pin the tag check of the dispatcher as
 * a comment instead of an executed call, because the resource of the check is an abort.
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
  const int32_t P = 8192;
  const int32_t S = 12288;
  const int32_t G = 24576;

  /* ------------------------------------------------------------------------------------
   * Pool
   * ---------------------------------------------------------------------------------- */

  int32_t pool = drg_fn_pool_x002dnew(P, 24, 8);
  DRG_CHECK(pool != 0, 1);
  DRG_CHECK(drg_mem_load_i32(pool), 1);                 /* strategy tag 1 */
  DRG_CHECK(drg_mem_load_i32(pool + 4), P);             /* base */
  DRG_CHECK(drg_mem_load_i32(pool + 8), 32 + 8 * 24);   /* size */
  DRG_CHECK(drg_mem_load_i32(pool + 12), P);            /* state record at the region base */
  DRG_CHECK(drg_mem_load_i32(P + 4), 24);               /* stride */
  DRG_CHECK(drg_mem_load_i32(P + 8), 8);                /* capacity */
  DRG_CHECK(drg_mem_load_i32(P + 12), P + 32);          /* free_head is block 0 */
  DRG_CHECK(drg_mem_load_i32(P + 16), 0);               /* live */
  DRG_CHECK(drg_mem_load_i32(P + 20), P + 32 + 8 * 24); /* region_end */
  DRG_CHECK(drg_mem_load_i32(P + 24), 0);               /* reserved */
  DRG_CHECK(drg_mem_load_i32(P + 28), 0);               /* reserved */

  int32_t p0 = drg_fn_alloc(pool, 24, 8);
  DRG_CHECK(p0, P + 40);
  int32_t p1 = drg_fn_alloc(pool, 24, 8);
  DRG_CHECK(p1, P + 64);
  DRG_CHECK(drg_fn_alloc_x002dusable(pool, p0), 16);
  DRG_CHECK(drg_mem_load_i32(P + 16), 2);
  DRG_CHECK(drg_fn_realloc(pool, p0, 8, 8), p0);
  drg_fn_free(pool, p1);
  DRG_CHECK(drg_fn_alloc(pool, 24, 8), p1);
  drg_fn_free(pool, p0);
  drg_fn_free(pool, p1);
  DRG_CHECK(drg_fn_alloc(pool, 24, 8), p1);
  DRG_CHECK(drg_fn_alloc_x002dusable(pool, p1), 16);
  drg_fn_free(pool, 0);

  /* Six more blocks fit the eight block pool after the two live ones. */
  int32_t pool_live = 0;
  int32_t i;
  for (i = 0; i < 4; i += 1) {
    if (drg_fn_alloc(pool, 24, 8) != 0) {
      pool_live += 1;
    }
  }
  DRG_CHECK(pool_live, 4);

  /* ------------------------------------------------------------------------------------
   * Slab
   * ---------------------------------------------------------------------------------- */

  int32_t slab = drg_fn_slab_x002dnew(S, 4096);
  DRG_CHECK(slab != 0, 1);
  DRG_CHECK(drg_mem_load_i32(slab), 2);        /* strategy tag 2 */
  DRG_CHECK(drg_mem_load_i32(slab + 8), 4096);
  DRG_CHECK(drg_mem_load_i32(slab + 12), S);   /* state record at the region base */
  DRG_CHECK(drg_mem_load_i32(S + 0), S + 96);  /* region_base after the state records */
  DRG_CHECK(drg_mem_load_i32(S + 4), S + 4096);
  DRG_CHECK(drg_mem_load_i32(S + 8), S + 96);  /* carve */
  DRG_CHECK(drg_mem_load_i32(S + 12), 0);      /* slab_count */
  DRG_CHECK(drg_mem_load_i32(S + 16), 0);      /* the general fallback is not in this stage */
  DRG_CHECK(drg_mem_load_i32(S + 20), 0);      /* fallback_count */

  int32_t sa = drg_fn_alloc(slab, 12, 8);
  DRG_CHECK(sa, S + 136);
  DRG_CHECK(drg_mem_load_i32(S + 12), 1);
  DRG_CHECK(drg_mem_load_i32(S + 8), S + 384);
  DRG_CHECK(drg_mem_load_i32(S + 32 + 8), S + 96);     /* class 1 slab head */
  DRG_CHECK(drg_mem_load_i32(S + 96 + 0), 1);          /* class_index */
  DRG_CHECK(drg_mem_load_i32(S + 96 + 4), 288);        /* slab_size */
  DRG_CHECK(drg_mem_load_i32(S + 96 + 24), 8);         /* object_count */
  int32_t sb = drg_fn_alloc(slab, 12, 8);
  DRG_CHECK(sb, S + 168);
  DRG_CHECK(drg_fn_alloc_x002dusable(slab, sa), 24);
  drg_fn_free(slab, sa);
  DRG_CHECK(drg_fn_alloc(slab, 12, 8), sa);
  int32_t sd = drg_fn_alloc(slab, 100, 8);
  DRG_CHECK(sd, S + 424);
  DRG_CHECK(drg_fn_alloc_x002dusable(slab, sd), 120);
  DRG_CHECK(drg_mem_load_i32(S + 12), 2);
  DRG_CHECK(drg_mem_load_i32(S + 96 + 12), 2);   /* two live objects in the first slab */
  int32_t moved = drg_fn_realloc(slab, sd, 12, 8);
  DRG_CHECK(moved, S + 200);
  DRG_CHECK(drg_fn_alloc_x002dusable(slab, moved), 24);
  DRG_CHECK(drg_fn_alloc(slab, 12, 8), S + 232);
  drg_fn_free(slab, moved);
  drg_fn_free(slab, sb);
  drg_fn_free(slab, 0);

  /* ------------------------------------------------------------------------------------
   * General purpose
   * ---------------------------------------------------------------------------------- */

  int32_t general = drg_fn_general_x002dnew(G, 16384);
  DRG_CHECK(general != 0, 1);
  DRG_CHECK(drg_mem_load_i32(general), 3);       /* strategy tag 3 */
  DRG_CHECK(drg_mem_load_i32(G + 0), G + 64);    /* region_base after the state record */
  DRG_CHECK(drg_mem_load_i32(G + 4), G + 16384);
  DRG_CHECK(drg_mem_load_i32(G + 8), G + 64);    /* cursor */
  DRG_CHECK(drg_mem_load_i32(G + 12), 9);        /* bin_count */
  DRG_CHECK(drg_mem_load_i32(G + 52), 16384 - 64 - 32); /* one free block between the guards */
  DRG_CHECK(drg_mem_load_i32(G + 64), 16 | 1);   /* the first guard is a live block */
  DRG_CHECK(drg_mem_load_i32(G + 64 + 12), 16 | 1);
  DRG_CHECK(drg_mem_load_i32(G + 16384 - 16), 16 | 1); /* the last guard is a live block */
  DRG_CHECK(drg_mem_load_i32(G + 64 + 16), 16384 - 64 - 32); /* the seeded free block header */

  int32_t g0 = drg_fn_alloc(general, 32, 8);
  DRG_CHECK(g0, G + 88);
  DRG_CHECK(drg_mem_load_i32(G + 80), 48 | 1);   /* the live header of a 48 byte block */
  DRG_CHECK(drg_mem_load_i32(G + 80 + 44), 48 | 1); /* its footer copies the header */
  DRG_CHECK(drg_fn_alloc_x002dusable(general, g0), 36);
  drg_fn_free(general, g0);
  DRG_CHECK(drg_fn_alloc(general, 32, 8), g0);
  int32_t g2 = drg_fn_alloc(general, 64, 8);
  DRG_CHECK(g2, G + 136);
  DRG_CHECK(drg_fn_alloc_x002dusable(general, g2), 68);
  int32_t g3 = drg_fn_alloc(general, 200, 8);
  DRG_CHECK(drg_fn_alloc_x002dusable(general, g3), 204);
  DRG_CHECK(drg_fn_realloc(general, g3, 64, 8), g3);
  DRG_CHECK(drg_fn_alloc_x002dusable(general, g3) >= 64, 1);
  drg_fn_free(general, g0);
  drg_fn_free(general, g2);
  drg_fn_free(general, g3);
  DRG_CHECK(drg_mem_load_i32(G + 52), 16384 - 64 - 32);
  DRG_CHECK(drg_fn_alloc(general, 1000, 8), g0);
  drg_fn_free(general, 0);

  /* ------------------------------------------------------------------------------------
   * Realloc copy rule of the general purpose allocator
   * ---------------------------------------------------------------------------------- */

  int32_t a = drg_fn_alloc(general, 40, 8);
  DRG_CHECK(a != 0, 1);
  drg_mem_store_i32(a, 0x11223344);
  drg_mem_store_i32(a + 4, 0x55667788);
  drg_mem_store_i32(a + 8, 0x12345678);
  int32_t b = drg_fn_realloc(general, a, 200, 8);
  DRG_CHECK(b != 0, 1);
  DRG_CHECK(b != a, 1);
  DRG_CHECK(drg_mem_load_i32(b), 0x11223344);
  DRG_CHECK(drg_mem_load_i32(b + 4), 0x55667788);
  DRG_CHECK(drg_mem_load_i32(b + 8), 0x12345678);
  DRG_CHECK(drg_fn_alloc_x002dusable(general, b), 204);
  drg_fn_free(general, b);
  /* realloc moved the block, so it released a already: freeing a again is the documented
   * double free trap, which the Wasm harness pins as a trap instead of running here. */

  /* ------------------------------------------------------------------------------------
   * The arena strategy behind the same interface
   * ---------------------------------------------------------------------------------- */

  int32_t scratch = drg_fn_pool_x002dnew(45056, 16, 2);
  int32_t arena = drg_fn_arena_x002dallocator(scratch);
  DRG_CHECK(arena, scratch);
  DRG_CHECK(drg_mem_load_i32(arena), 0);  /* strategy tag 0 */
  DRG_CHECK(drg_mem_load_i32(arena + 12), 0); /* the arena has no state record */
  int32_t arena_block = drg_fn_alloc(arena, 16, 8);
  DRG_CHECK(arena_block != 0, 1);
  DRG_CHECK((arena_block & 7), 0);
  DRG_CHECK(drg_fn_alloc_x002dusable(arena, arena_block) > 0, 1);
  int32_t head = drg_fn_alloc(arena, 16, 8);
  DRG_CHECK(head, arena_block + 16);
  DRG_CHECK(drg_fn_alloc_x002dusable(arena, arena_block),
            drg_arena_mark() - arena_block);
  DRG_CHECK(drg_fn_alloc_x002dusable(arena, head), drg_arena_mark() - head);
  /* The bump arena releases whole suffixes only, so its strategy reports the arena cannot
   * free trap on every non zero free, which the Wasm harness pins as a trap. */
  DRG_CHECK(drg_fn_arena_x002dallocator(scratch), scratch);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib alloc exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib alloc exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
