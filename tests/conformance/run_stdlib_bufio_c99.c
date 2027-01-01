/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/bufio.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted bufio.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so bw-new becomes drg_fn_bw_x002dnew and bw-write-byte becomes
 * drg_fn_bw_x002dwrite_x002dbyte.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_bufio_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the deterministic arena-backed buffered reader and writer of issue
 * #194. Source and destination byte ranges are carved out of scratch writers allocated
 * through the module itself, so the harness only uses the runtime linear memory helpers to
 * read raw header fields and verify copied bytes.
 *
 * Every documented trap of the module (a non-positive capacity in bw-new, a negative
 * length in bw-write-bytes, a negative destination cap in bw-flush-to, a negative length
 * in br-new, and a negative destination cap in br-read-bytes and br-read-line) reaches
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
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n", line, label,
            (int)expected, (int)actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

static void drg_check_bytes(int line, const char *label, int32_t addr,
                            const unsigned char *expected, int count) {
  drg_test_assertions += 1;
  for (int i = 0; i < count; i += 1) {
    int32_t actual = (int32_t)drg_mem_load_u8(addr + i);
    if (actual != (int32_t)expected[i]) {
      fprintf(stderr, "FAIL: line %d: %s: byte %d: expected %d, got %d\n", line, label,
              i, (int)expected[i], (int)actual);
      drg_test_failures += 1;
      return;
    }
  }
}

#define DRG_CHECK_BYTES(addr, expected) \
  drg_check_bytes(__LINE__, #expected, (addr), (expected), (int)(sizeof(expected)))

/* ----------------------------------------------------------------------------------------
 * shared scenarios
 * -------------------------------------------------------------------------------------- */

static const unsigned char SRC_S[] = {
  104, 101, 108, 108, 111, 10,
  119, 111, 114, 108, 100, 10,
  10,
  108, 97, 115, 116, 108, 105, 110, 101
};
static const unsigned char SRC_T[] = {97, 98, 99, 100, 101, 102, 10, 103, 104, 105, 10};
static const unsigned char SRC_U[] = {0, 1, 127, 128, 200, 255};
static const unsigned char SRC_EL[] = {10};
static const unsigned char SRC_HELLO[] = {104, 101, 108, 108, 111};
static const unsigned char SRC_HEX[] = {88, 89, 90};
static const unsigned char SRC_ALPHA[] = {97, 98, 99, 100, 101, 102};

static const unsigned char EXP_ZERO4[] = {0, 0, 0, 0};
static const unsigned char EXP_W1BUF[] = {97, 98, 99, 255};
static const unsigned char EXP_PARTIAL[] = {97, 98, 170, 170};
static const unsigned char EXP_SHIFT2[] = {99, 255};
static const unsigned char EXP_FULL[] = {99, 255, 170, 170};
static const unsigned char EXP_HELLO[] = {104, 101, 108, 108, 111};
static const unsigned char EXP_D2[] = {104, 101};
static const unsigned char EXP_LLO[] = {108, 108, 111};
static const unsigned char EXP_LLOXY[] = {108, 108, 111, 88, 89};
static const unsigned char EXP_ALPHA4[] = {97, 98, 99, 170};
static const unsigned char EXP_LL[] = {108, 108};
static const unsigned char EXP_WORLD[] = {119, 111, 114, 108, 100};
static const unsigned char EXP_LASTLINE[] = {108, 97, 115, 116, 108, 105, 110, 101};
static const unsigned char EXP_HELL[] = {104, 101, 108, 108};
static const unsigned char EXP_O_NL[] = {111, 10};
static const unsigned char EXP_ABC[] = {97, 98, 99};
static const unsigned char EXP_DEF[] = {100, 101, 102};
static const unsigned char EXP_GHI[] = {103, 104, 105};

/* ----------------------------------------------------------------------------------------
 * linear memory and scratch helpers
 * -------------------------------------------------------------------------------------- */

static int32_t bufio_test_read_i32(int32_t addr) {
  return drg_mem_load_i32(addr);
}

static int32_t bufio_test_mem_get(int32_t addr) {
  return (int32_t)drg_mem_load_u8(addr);
}

static void bufio_test_mem_set(int32_t addr, int32_t value) {
  drg_mem_store_u8(addr, (uint32_t)(value & 0xFF));
}

static void bufio_test_fill(int32_t addr, int count, int32_t value) {
  for (int i = 0; i < count; i += 1) {
    bufio_test_mem_set(addr + i, value);
  }
}

/* Carve a readable source range out of a scratch writer buffer without touching the
 * writer byte path, so later writer assertions cannot hide behind the helper. */
static int32_t bufio_test_make_src(const unsigned char *values, int count) {
  int32_t holder = drg_fn_bw_x002dnew(count > 0 ? (int32_t)count : 1);
  int32_t ptr = bufio_test_read_i32(holder);
  for (int i = 0; i < count; i += 1) {
    bufio_test_mem_set(ptr + i, (int32_t)values[i]);
  }
  return ptr;
}

/* Carve an empty destination range out of a scratch writer buffer. */
static int32_t bufio_test_make_dst(int32_t cap) {
  int32_t holder = drg_fn_bw_x002dnew(cap);
  return bufio_test_read_i32(holder);
}

int main(void) {
  int32_t srcS = bufio_test_make_src(SRC_S, (int)sizeof(SRC_S));
  int32_t srcT = bufio_test_make_src(SRC_T, (int)sizeof(SRC_T));
  int32_t srcU = bufio_test_make_src(SRC_U, (int)sizeof(SRC_U));
  int32_t srcEL = bufio_test_make_src(SRC_EL, (int)sizeof(SRC_EL));
  int32_t srcHello = bufio_test_make_src(SRC_HELLO, (int)sizeof(SRC_HELLO));
  int32_t srcHex = bufio_test_make_src(SRC_HEX, (int)sizeof(SRC_HEX));
  int32_t srcAlpha = bufio_test_make_src(SRC_ALPHA, (int)sizeof(SRC_ALPHA));

  /* --------------------------------------------------------------------------------------
   * buf-writer: construction, fill, overflow, low eight bit truncation
   * ------------------------------------------------------------------------------------ */

  int32_t W1 = drg_fn_bw_x002dnew(4);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 0);
  DRG_CHECK(drg_fn_bw_x002dcap(W1), 4);
  DRG_CHECK(drg_fn_bw_x002dremaining(W1), 4);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W1), 0);
  int32_t w1Buf = bufio_test_read_i32(W1);
  DRG_CHECK_BYTES(w1Buf, EXP_ZERO4);

  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W1, 97), 1);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W1, 98), 1);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W1, 99), 1);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 3);
  DRG_CHECK(drg_fn_bw_x002dremaining(W1), 1);

  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W1, 511), 1);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 4);
  DRG_CHECK(drg_fn_bw_x002dremaining(W1), 0);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W1, 100), 0);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 4);
  DRG_CHECK_BYTES(w1Buf, EXP_W1BUF);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W1), 0);

  /* --------------------------------------------------------------------------------------
   * buf-writer: partial flush, full flush, empty flush, flushed total
   * ------------------------------------------------------------------------------------ */

  int32_t D1 = bufio_test_make_dst(4);
  bufio_test_fill(D1, 4, 170);
  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W1, D1, 2), 2);
  DRG_CHECK_BYTES(D1, EXP_PARTIAL);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 2);
  DRG_CHECK(drg_fn_bw_x002dremaining(W1), 2);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W1), 2);
  DRG_CHECK_BYTES(w1Buf, EXP_SHIFT2);

  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W1, D1, 10), 2);
  DRG_CHECK_BYTES(D1, EXP_FULL);
  DRG_CHECK(drg_fn_bw_x002dlen(W1), 0);
  DRG_CHECK(drg_fn_bw_x002dremaining(W1), 4);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W1), 4);

  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W1, D1, 3), 0);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W1), 4);
  DRG_CHECK_BYTES(D1, EXP_FULL);

  /* --------------------------------------------------------------------------------------
   * buf-writer: write-bytes fill, overflow, refill after partial flush
   * ------------------------------------------------------------------------------------ */

  int32_t W2 = drg_fn_bw_x002dnew(5);
  int32_t w2Buf = bufio_test_read_i32(W2);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbytes(W2, srcHello, 5), 5);
  DRG_CHECK(drg_fn_bw_x002dlen(W2), 5);
  DRG_CHECK(drg_fn_bw_x002dremaining(W2), 0);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W2), 0);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W2, 65), 0);
  DRG_CHECK_BYTES(w2Buf, EXP_HELLO);

  int32_t D2 = bufio_test_make_dst(2);
  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W2, D2, 2), 2);
  DRG_CHECK_BYTES(D2, EXP_D2);
  DRG_CHECK(drg_fn_bw_x002dlen(W2), 3);
  DRG_CHECK(drg_fn_bw_x002dremaining(W2), 2);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W2), 2);
  DRG_CHECK_BYTES(w2Buf, EXP_LLO);

  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbytes(W2, srcHex, 3), 2);
  DRG_CHECK(drg_fn_bw_x002dlen(W2), 5);
  DRG_CHECK(drg_fn_bw_x002dremaining(W2), 0);
  DRG_CHECK_BYTES(w2Buf, EXP_LLOXY);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbytes(W2, srcHex, 3), 0);

  int32_t D3 = bufio_test_make_dst(5);
  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W2, D3, 5), 5);
  DRG_CHECK_BYTES(D3, EXP_LLOXY);
  DRG_CHECK(drg_fn_bw_x002dlen(W2), 0);
  DRG_CHECK(drg_fn_bw_x002dremaining(W2), 5);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W2), 7);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbytes(W2, srcHex, 0), 0);
  DRG_CHECK(drg_fn_bw_x002dlen(W2), 0);

  /* write-bytes truncates when the source is longer than the whole buffer. */
  int32_t W3 = drg_fn_bw_x002dnew(3);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbytes(W3, srcAlpha, 6), 3);
  DRG_CHECK(drg_fn_bw_x002dlen(W3), 3);
  int32_t D4 = bufio_test_make_dst(4);
  bufio_test_fill(D4, 4, 170);
  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W3, D4, 4), 3);
  DRG_CHECK_BYTES(D4, EXP_ALPHA4);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W3), 3);

  /* A one byte writer accepts exactly one byte before reporting full. */
  int32_t W4 = drg_fn_bw_x002dnew(1);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W4, 65), 1);
  DRG_CHECK(drg_fn_bw_x002dwrite_x002dbyte(W4, 66), 0);
  int32_t D5 = bufio_test_make_dst(1);
  DRG_CHECK(drg_fn_bw_x002dflush_x002dto(W4, D5, 1), 1);
  DRG_CHECK(bufio_test_mem_get(D5), 65);
  DRG_CHECK(drg_fn_bw_x002dflushed_x002dtotal(W4), 1);

  /* --------------------------------------------------------------------------------------
   * buf-reader: peek, read-byte, read-bytes, read-line, empty line, no trailing newline
   * ------------------------------------------------------------------------------------ */

  int32_t RA = drg_fn_br_x002dnew(srcS, (int32_t)sizeof(SRC_S));
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 21);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RA), 104);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 21);
  DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RA), 104);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 20);
  DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RA), 101);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 19);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RA), 108);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 19);

  int32_t D6 = bufio_test_make_dst(8);
  bufio_test_fill(D6, 8, 170);
  DRG_CHECK(drg_fn_br_x002dread_x002dbytes(RA, D6, 2), 2);
  DRG_CHECK_BYTES(D6, EXP_LL);
  DRG_CHECK(bufio_test_mem_get(D6 + 2), 170);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 17);
  DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RA), 111);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 16);

  int32_t L1 = bufio_test_make_dst(16);
  bufio_test_fill(L1, 16, 170);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RA, L1, 16), 0);
  DRG_CHECK(bufio_test_mem_get(L1), 170);
  DRG_CHECK(bufio_test_mem_get(L1 + 15), 170);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 15);

  int32_t L2 = bufio_test_make_dst(16);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RA, L2, 16), 5);
  DRG_CHECK_BYTES(L2, EXP_WORLD);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 9);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RA), 10);

  int32_t L3 = bufio_test_make_dst(16);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RA, L3, 16), 0);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 8);

  int32_t L4 = bufio_test_make_dst(16);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RA, L4, 16), 8);
  DRG_CHECK_BYTES(L4, EXP_LASTLINE);
  DRG_CHECK(drg_fn_br_x002dremaining(RA), 0);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RA), -1);
  DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RA), -1);
  DRG_CHECK(drg_fn_br_x002dread_x002dbytes(RA, D6, 4), 0);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RA, L4, 16), -1);

  /* read-bytes respects dst-cap smaller than the remaining source. */
  int32_t RB = drg_fn_br_x002dnew(srcS, (int32_t)sizeof(SRC_S));
  DRG_CHECK(drg_fn_br_x002dremaining(RB), 21);
  int32_t D7 = bufio_test_make_dst(8);
  DRG_CHECK(drg_fn_br_x002dread_x002dbytes(RB, D7, 0), 0);
  DRG_CHECK(drg_fn_br_x002dremaining(RB), 21);
  DRG_CHECK(drg_fn_br_x002dread_x002dbytes(RB, D7, 4), 4);
  DRG_CHECK_BYTES(D7, EXP_HELL);
  DRG_CHECK(drg_fn_br_x002dremaining(RB), 17);
  DRG_CHECK(drg_fn_br_x002dread_x002dbytes(RB, D7, 2), 2);
  DRG_CHECK_BYTES(D7, EXP_O_NL);
  DRG_CHECK(drg_fn_br_x002dremaining(RB), 15);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RB), 119);

  /* read-line stops at dst-cap without consuming the newline, and resumes cleanly. */
  int32_t RC = drg_fn_br_x002dnew(srcT, (int32_t)sizeof(SRC_T));
  DRG_CHECK(drg_fn_br_x002dremaining(RC), 11);
  int32_t L5 = bufio_test_make_dst(12);
  bufio_test_fill(L5, 12, 170);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RC, L5, 3), 3);
  DRG_CHECK_BYTES(L5, EXP_ABC);
  DRG_CHECK(drg_fn_br_x002dremaining(RC), 8);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RC), 100);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RC, L5, 10), 3);
  DRG_CHECK_BYTES(L5, EXP_DEF);
  DRG_CHECK(drg_fn_br_x002dremaining(RC), 4);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RC, L5, 0), 0);
  DRG_CHECK(drg_fn_br_x002dremaining(RC), 4);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RC), 103);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RC, L5, 10), 3);
  DRG_CHECK_BYTES(L5, EXP_GHI);
  DRG_CHECK(drg_fn_br_x002dremaining(RC), 0);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RC, L5, 10), -1);

  /* A source that is exactly one newline yields one empty line and then EOF. */
  int32_t RE = drg_fn_br_x002dnew(srcEL, 1);
  DRG_CHECK(drg_fn_br_x002dremaining(RE), 1);
  int32_t LE = bufio_test_make_dst(4);
  bufio_test_fill(LE, 4, 170);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RE, LE, 4), 0);
  DRG_CHECK(bufio_test_mem_get(LE), 170);
  DRG_CHECK(drg_fn_br_x002dremaining(RE), 0);
  DRG_CHECK(drg_fn_br_x002dread_x002dline(RE, LE, 4), -1);

  /* Unsigned bytes 0..255 survive read-byte and peek-byte without sign extension. */
  int32_t RU = drg_fn_br_x002dnew(srcU, 6);
  DRG_CHECK(drg_fn_br_x002dremaining(RU), 6);
  for (int i = 0; i < 6; i += 1) {
    int32_t expected = (int32_t)SRC_U[i];
    DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RU), expected);
    DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RU), expected);
  }
  DRG_CHECK(drg_fn_br_x002dremaining(RU), 0);
  DRG_CHECK(drg_fn_br_x002dpeek_x002dbyte(RU), -1);
  DRG_CHECK(drg_fn_br_x002dread_x002dbyte(RU), -1);

  /* Trap paths reach drg_trap and abort the process in this backend; they are pinned as
   * WebAssembly.RuntimeError traps in the Wasm harness. */

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib bufio exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib bufio exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
