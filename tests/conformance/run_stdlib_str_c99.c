/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/str.drg end-to-end.
 *
 * Build with the quoted path of the emitted unit:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_STR_UNIT='"/tmp/str.c"' \
 *     tests/conformance/run_stdlib_str_c99.c -o /tmp/run_stdlib_str_c99
 *
 * The emitted unit declares its functions static, so the harness includes the unit
 * directly instead of linking it, and calls the generated functions by their emitted
 * drg_fn_ names. Hyphens are escaped by c99-safe-name, so str-eq becomes
 * drg_fn_str_x002deq and utf8-validate becomes drg_fn_utf8_x002dvalidate. The harness
 * writes its inputs straight into the page of drogen_rt.h at A_BASE and B_BASE and reads
 * its outputs from OUT_BASE, which sit far above the arena region the module would bump
 * allocate from: the heap pointer starts at DRG_HEAP_BASE 8 and no helper of this module
 * allocates at all, so the three buffers never overlap it.
 *
 * The same inputs, expected values, and final results line appear in
 * tests/conformance/run_stdlib_str_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for every string helper, UTF-8 check, decimal formatter, and decimal
 * parser of issue #91.
 */

#include "drogen_rt.h"

#include DRG_STR_UNIT

#include <stdio.h>
#include <string.h>

#define A_BASE 8192
#define B_BASE 10240
#define OUT_BASE 16384

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

static char drg_results[65536];
static size_t drg_results_len = 0u;
static int drg_result_count = 0;

static void drg_push(const char *text) {
  size_t room = sizeof drg_results - drg_results_len;
  if (room > 1u) {
    int written = snprintf(drg_results + drg_results_len, room, "%s%s",
                           drg_result_count == 0 ? "" : " ", text);
    if (written > 0) {
      size_t add = (size_t)written;
      if (add >= room) {
        add = room - 1u;
      }
      drg_results_len += add;
    }
  }
  drg_result_count += 1;
}

static void drg_push_i32(int32_t value) {
  char buf[32];
  snprintf(buf, sizeof buf, "%d", (int)value);
  drg_push(buf);
}

static void drg_check_i32(int line, const char *label, int32_t actual, int32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n", line, label, (int)expected,
            (int)actual);
    drg_test_failures += 1;
  }
}

static void drg_check_str(int line, const char *label, const char *actual,
                          const char *expected) {
  drg_test_assertions += 1;
  if (strcmp(actual, expected) != 0) {
    fprintf(stderr, "FAIL: line %d: %s: expected %s, got %s\n", line, label, expected,
            actual);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK_I32(actual, expected) \
  drg_check_i32(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#define DRG_CHECK_STR(actual, expected) \
  drg_check_str(__LINE__, #actual, (actual), (expected))

/* Lay n bytes into linear memory at base. */
static int32_t drg_put(int32_t base, const char *text, int32_t n) {
  int32_t i;
  for (i = 0; i < n; i += 1) {
    drg_mem[base + i] = (uint8_t)text[i];
  }
  return n;
}

static int32_t drg_put_str(int32_t base, const char *text) {
  return drg_put(base, text, (int32_t)strlen(text));
}

static void drg_read_text(int32_t base, int32_t count, char *out) {
  int32_t i;
  for (i = 0; i < count; i += 1) {
    out[i] = (char)drg_mem[base + i];
  }
  out[count] = '\0';
}

static void drg_read_hex(int32_t base, int32_t count, char *out) {
  static const char *digits = "0123456789abcdef";
  int32_t i;
  for (i = 0; i < count; i += 1) {
    uint8_t byte = drg_mem[base + i];
    out[i * 2] = digits[byte >> 4];
    out[i * 2 + 1] = digits[byte & 15u];
  }
  out[count * 2] = '\0';
}

static int32_t drg_read_i32(int32_t addr) {
  uint32_t b0 = drg_mem[addr];
  uint32_t b1 = drg_mem[addr + 1];
  uint32_t b2 = drg_mem[addr + 2];
  uint32_t b3 = drg_mem[addr + 3];
  uint32_t word = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
  return (int32_t)word;
}

static void drg_clear_out(void) {
  int32_t i;
  for (i = 0; i < 16; i += 1) {
    drg_mem[OUT_BASE + i] = 0u;
  }
}

int main(void) {
  char text_buf[64];
  char hex_buf[128];
  int i;

  /* --- str-eq ---------------------------------------------------------------------- */

  {
    static const char *left[] = {"abc", "abc", "abc", "", "\x63\x61\x66\xc3\xa9",
                                 "\x63\x61\x66\xc3\xa9", "abcdef", NULL};
    static const char *right[] = {"abc", "abd", "ab", "", "\x63\x61\x66\xc3\xa9",
                                  "\x63\x61\x66\xc3\xa8", "abcdeg", NULL};
    static const int expected[] = {1, 0, 0, 1, 1, 0, 0};
    int n = 0;
    while (left[n] != NULL) {
      int32_t l1 = drg_put_str(A_BASE, left[n]);
      int32_t l2 = drg_put_str(B_BASE, right[n]);
      int32_t got = drg_fn_str_x002deq(A_BASE, l1, B_BASE, l2);
      drg_read_hex(A_BASE, l1, hex_buf);
      DRG_CHECK_I32(got, expected[n]);
      drg_push_i32(got);
      n += 1;
    }
    /* A negative length is refused even when both lengths match. */
    DRG_CHECK_I32(drg_fn_str_x002deq(A_BASE, -1, A_BASE, -1), 0);
    drg_push_i32(drg_fn_str_x002deq(A_BASE, -1, A_BASE, -1));
  }

  /* --- str-starts-with ------------------------------------------------------------- */

  {
    static const char *text[] = {"hello", "hello", "hello", "hello", "hello", "", "", "hello",
                                 NULL};
    static const char *prefix[] = {"he", "hello", "helloo", "x", "", "a", "", "ello", NULL};
    static const int expected[] = {1, 1, 0, 0, 1, 0, 1, 0};
    int n = 0;
    while (text[n] != NULL) {
      int32_t l = drg_put_str(A_BASE, text[n]);
      int32_t p = drg_put_str(B_BASE, prefix[n]);
      int32_t got = drg_fn_str_x002dstarts_x002dwith(A_BASE, l, B_BASE, p);
      DRG_CHECK_I32(got, expected[n]);
      drg_push_i32(got);
      n += 1;
    }
    DRG_CHECK_I32(drg_fn_str_x002dstarts_x002dwith(A_BASE, 5, B_BASE, -1), 0);
    drg_push_i32(drg_fn_str_x002dstarts_x002dwith(A_BASE, 5, B_BASE, -1));
  }

  /* --- str-ends-with --------------------------------------------------------------- */

  {
    static const char *text[] = {"hello", "hello", "hello", "hello", "hello", "hello", "",
                                 "", "hello", NULL};
    static const char *suffix[] = {"lo", "hello", "helloo", "o", "h", "", "", "a", "llo",
                                   NULL};
    static const int expected[] = {1, 1, 0, 1, 0, 1, 1, 0, 1};
    int n = 0;
    while (text[n] != NULL) {
      int32_t l = drg_put_str(A_BASE, text[n]);
      int32_t s = drg_put_str(B_BASE, suffix[n]);
      int32_t got = drg_fn_str_x002dends_x002dwith(A_BASE, l, B_BASE, s);
      DRG_CHECK_I32(got, expected[n]);
      drg_push_i32(got);
      n += 1;
    }
    DRG_CHECK_I32(drg_fn_str_x002dends_x002dwith(A_BASE, -2, B_BASE, 0), 0);
    drg_push_i32(drg_fn_str_x002dends_x002dwith(A_BASE, -2, B_BASE, 0));
  }

  /* --- str-slice-copy -------------------------------------------------------------- */

  {
    static const char *slice_text = "hello world";
    static const int start[] = {0, 0, 6, 2, 11, 4, 0, 3, 0, -1};
    static const int end[] = {5, 2, 11, 2, 11, 5, 5, 2, 12, 2};
    static const int cap[] = {8, 8, 8, 8, 8, 1, 4, 8, 16, 8};
    static const int expected[] = {5, 2, 5, 0, 0, 1, -1, -1, -1, -1};
    static const char *hex[] = {"68656c6c6f", "6865", "776f726c64", "", "", "6f", "", "", "",
                                ""};
    int n = 0;
    for (n = 0; n < 10; n += 1) {
      int32_t l = drg_put_str(A_BASE, slice_text);
      int32_t got;
      drg_clear_out();
      got = drg_fn_str_x002dslice_x002dcopy(A_BASE, l, start[n], end[n], OUT_BASE, cap[n]);
      DRG_CHECK_I32(got, expected[n]);
      if (expected[n] > 0) {
        drg_read_hex(OUT_BASE, expected[n], hex_buf);
        DRG_CHECK_STR(hex_buf, hex[n]);
      } else {
        drg_read_hex(OUT_BASE, 5, hex_buf);
        DRG_CHECK_STR(hex_buf, "0000000000");
      }
      drg_push_i32(got);
    }
    {
      int32_t l = drg_put_str(A_BASE, "hello");
      int32_t got;
      drg_clear_out();
      got = drg_fn_str_x002dslice_x002dcopy(A_BASE, l, 0, 5, OUT_BASE, 5);
      DRG_CHECK_I32(got, 5);
      drg_read_text(OUT_BASE, 5, text_buf);
      DRG_CHECK_STR(text_buf, "hello");
      drg_push_i32(got);
    }
  }

  /* --- str-concat ------------------------------------------------------------------ */

  {
    static const char *left[] = {"abc", "", "", "abc", "abc", "abc",
                                 "\x63\x61\x66\xc3\xa9", NULL};
    static const char *right[] = {"de", "", "de", "", "de", "de", "\xe2\x82\xac", NULL};
    static const int cap[] = {8, 4, 4, 4, 4, 5, 16};
    static const int expected[] = {5, 0, 2, 3, -1, 5, 8};
    static const char *hex[] = {"6162636465", "", "6465", "616263", "", "6162636465",
                                "636166c3a9e282ac"};
    int n = 0;
    while (left[n] != NULL) {
      int32_t l1 = drg_put_str(A_BASE, left[n]);
      int32_t l2 = drg_put_str(B_BASE, right[n]);
      int32_t got;
      drg_clear_out();
      got = drg_fn_str_x002dconcat(A_BASE, l1, B_BASE, l2, OUT_BASE, cap[n]);
      DRG_CHECK_I32(got, expected[n]);
      if (expected[n] > 0) {
        drg_read_hex(OUT_BASE, expected[n], hex_buf);
        DRG_CHECK_STR(hex_buf, hex[n]);
      } else {
        drg_read_hex(OUT_BASE, 5, hex_buf);
        DRG_CHECK_STR(hex_buf, "0000000000");
      }
      drg_push_i32(got);
      n += 1;
    }
    drg_clear_out();
    DRG_CHECK_I32(drg_fn_str_x002dconcat(A_BASE, -1, B_BASE, 2, OUT_BASE, 16), -1);
    drg_push_i32(drg_fn_str_x002dconcat(A_BASE, -1, B_BASE, 2, OUT_BASE, 16));
  }

  /* --- utf8-validate and utf8-count ------------------------------------------------ */

  {
    static const char *seq[] = {
      "", "hello", "\x01\x02\x7f", "\x63\x61\x66\xc3\xa9", "\xc2\x80", "\xdf\xbf",
      "\xe2\x82\xac", "\xe0\xa0\x80", "\xef\xbf\xbf", "\xed\x9f\xbf", "\xf0\x90\x80\x80",
      "\xf0\x9f\x98\x80", "\xf4\x8f\xbf\xbf",
      "\x61\xe2\x82\xac\xf0\x9f\x98\x80\xc3\xa9",
      "\xc0\xaf", "\xc1\xbf", "\xe0\x80\xaf", "\xf0\x80\x80\xaf", "\xed\xa0\x80",
      "\xed\xbf\xbf", "\xf4\x90\x80\x80", "\xf8\x88\x80\x80\x80", "\xc3", "\xe2\x82",
      "\xf0\x9f\x98", "\x80", "\xc3\xa9\x80", "\xff", "\xfe", "\x61\x62\xe2\x82", NULL
    };
    static const int valid[] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0,
                                0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
    static const int count[] = {0, 5, 3, 4, 1, 1, 1, 1, 1, 1, 1, 1, 1, 4, -1, -1, -1, -1,
                                -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1};
    int n = 0;
    while (seq[n] != NULL) {
      int32_t l = drg_put_str(A_BASE, seq[n]);
      int32_t got_valid = drg_fn_utf8_x002dvalidate(A_BASE, l);
      int32_t got_count = drg_fn_utf8_x002dcount(A_BASE, l);
      DRG_CHECK_I32(got_valid, valid[n]);
      DRG_CHECK_I32(got_count, count[n]);
      drg_push_i32(got_valid);
      drg_push_i32(got_count);
      n += 1;
    }
    DRG_CHECK_I32(drg_fn_utf8_x002dvalidate(A_BASE, -1), 0);
    DRG_CHECK_I32(drg_fn_utf8_x002dcount(A_BASE, -3), -1);
    drg_push_i32(drg_fn_utf8_x002dvalidate(A_BASE, -1));
    drg_push_i32(drg_fn_utf8_x002dcount(A_BASE, -3));
  }

  /* --- format-i32 ------------------------------------------------------------------ */

  {
    static const int32_t values[] = {0, 1, -1, 9, 10, 123, -123, 2147483647, -2147483648,
                                     1000000000};
    int n = 0;
    for (n = 0; n < 10; n += 1) {
      char expected[32];
      int32_t written;
      snprintf(expected, sizeof expected, "%d", (int)values[n]);
      drg_clear_out();
      written = drg_fn_format_x002di32(values[n], OUT_BASE, 24);
      DRG_CHECK_I32(written, (int32_t)strlen(expected));
      drg_read_text(OUT_BASE, written, text_buf);
      DRG_CHECK_STR(text_buf, expected);
      drg_push(text_buf);
    }
    DRG_CHECK_I32(drg_fn_format_x002di32(12345, OUT_BASE, 3), -1);
    DRG_CHECK_I32(drg_fn_format_x002di32(-2147483647 - 1, OUT_BASE, 10), -1);
    DRG_CHECK_I32(drg_fn_format_x002di32(-2147483647 - 1, OUT_BASE, 11), 11);
    DRG_CHECK_I32(drg_fn_format_x002di32(0, OUT_BASE, 0), -1);
    drg_push_i32(drg_fn_format_x002di32(12345, OUT_BASE, 3));
    drg_push_i32(drg_fn_format_x002di32(-2147483647 - 1, OUT_BASE, 10));
    drg_push_i32(drg_fn_format_x002di32(-2147483647 - 1, OUT_BASE, 11));
    drg_push_i32(drg_fn_format_x002di32(0, OUT_BASE, 0));
  }

  /* --- format-i64 ------------------------------------------------------------------ */

  {
    static const int64_t values[] = {0, 1, -1, 9, 10, 123, -123, 9223372036854775807LL,
                                     (-9223372036854775807LL - 1),
                                     1000000000000000000LL, -1234567890123LL};
    int n = 0;
    for (n = 0; n < 11; n += 1) {
      char expected[32];
      int32_t written;
      snprintf(expected, sizeof expected, "%lld", (long long)values[n]);
      drg_clear_out();
      written = drg_fn_format_x002di64(values[n], OUT_BASE, 32);
      DRG_CHECK_I32(written, (int32_t)strlen(expected));
      drg_read_text(OUT_BASE, written, text_buf);
      DRG_CHECK_STR(text_buf, expected);
      drg_push(text_buf);
    }
    DRG_CHECK_I32(drg_fn_format_x002di64((-9223372036854775807LL - 1), OUT_BASE, 19), -1);
    DRG_CHECK_I32(drg_fn_format_x002di64(9223372036854775807LL, OUT_BASE, 18), -1);
    DRG_CHECK_I32(drg_fn_format_x002di64((-9223372036854775807LL - 1), OUT_BASE, 20), 20);
    drg_push_i32(drg_fn_format_x002di64((-9223372036854775807LL - 1), OUT_BASE, 19));
    drg_push_i32(drg_fn_format_x002di64(9223372036854775807LL, OUT_BASE, 18));
    drg_push_i32(drg_fn_format_x002di64((-9223372036854775807LL - 1), OUT_BASE, 20));
  }

  /* --- parse-i32 ------------------------------------------------------------------- */

  {
    static const char *text[] = {"0", "1", "-1", "123", "-123", "2147483647", "-2147483648",
                                 "+42", "-0", "+0", "1000000000", NULL};
    static const int32_t value[] = {0, 1, -1, 123, -123, 2147483647, -2147483648, 42, 0, 0,
                                    1000000000};
    int n = 0;
    while (text[n] != NULL) {
      int32_t l = drg_put_str(A_BASE, text[n]);
      int32_t code;
      drg_clear_out();
      code = drg_fn_parse_x002di32(A_BASE, l, OUT_BASE);
      DRG_CHECK_I32(code, 0);
      DRG_CHECK_I32(drg_read_i32(OUT_BASE), value[n]);
      drg_push_i32(code);
      drg_push_i32(drg_read_i32(OUT_BASE));
      n += 1;
    }
    {
      static const char *bad[] = {"", "-", "+", "01", "-01", "+01", " 1", "1 ", "12a",
                                  "abc", "1.5", "1e3", "0x10", "--1", "+-1", "++1",
                                  "2147483648", "-2147483649", "21474836470",
                                  "99999999999999999999", "-99999999999999999999", NULL};
      static const int status[] = {1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2,
                                   2, 2};
      n = 0;
      while (bad[n] != NULL) {
        int32_t l = drg_put_str(A_BASE, bad[n]);
        int32_t before;
        int32_t code;
        drg_mem[OUT_BASE] = 0x39u;
        drg_mem[OUT_BASE + 1] = 0x30u;
        drg_mem[OUT_BASE + 2] = 0u;
        drg_mem[OUT_BASE + 3] = 0u;
        before = drg_read_i32(OUT_BASE);
        code = drg_fn_parse_x002di32(A_BASE, l, OUT_BASE);
        DRG_CHECK_I32(code, status[n]);
        DRG_CHECK_I32(drg_read_i32(OUT_BASE), before);
        drg_push_i32(code);
        n += 1;
      }
    }
    DRG_CHECK_I32(drg_fn_parse_x002di32(A_BASE, -1, OUT_BASE), 1);
    drg_push_i32(drg_fn_parse_x002di32(A_BASE, -1, OUT_BASE));
  }

  (void)i;

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib str exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib str exec tests passed: %d assertions\n", drg_test_assertions);
  printf("results: %s\n", drg_results);
  return 0;
}
