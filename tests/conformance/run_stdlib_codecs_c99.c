/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 builds of stdlib/hash.drg, stdlib/json.drg, and
 * stdlib/sexp.drg end-to-end.
 *
 * Build with the quoted paths of all three emitted units:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_HASH_UNIT='"/tmp/hash.c"' -DDRG_JSON_UNIT='"/tmp/json.c"' \
 *     -DDRG_SEXP_UNIT='"/tmp/sexp.c"' \
 *     tests/conformance/run_stdlib_codecs_c99.c -o /tmp/run_stdlib_codecs_c99
 *
 * Each emitted unit declares its functions static, so the harness includes the units
 * directly instead of linking them, and calls the generated functions by their emitted
 * drg_fn_ names. Hyphens are escaped by c99-safe-name, so fnv1a-32 becomes
 * drg_fn_fnv1a_x002d32 and json-validate becomes drg_fn_json_x002dvalidate. The three
 * modules keep distinct byte helper names (byte-write, json-byte-write, sexp-byte-write),
 * so one harness can include all three units without a static name collision. This harness
 * writes its inputs straight into the 64 KiB page of drogen_rt.h at CODE_IN and reads its
 * outputs from CODE_OUT, which is far above the arena region the modules bump allocate
 * from: the heap pointer starts at DRG_HEAP_BASE 8 and no codec allocates more than 64
 * bytes, so the two buffers never overlap it.
 *
 * The same inputs, expected values, and final results line appear in
 * tests/conformance/run_stdlib_codecs_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for every codec of issue #93.
 */

#include "drogen_rt.h"

#include DRG_HASH_UNIT
#include DRG_JSON_UNIT
#include DRG_SEXP_UNIT

#include <stdio.h>
#include <string.h>

#define CODE_IN 8192
#define CODE_OUT 16384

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

static void drg_push_u32(uint32_t value) {
  char buf[32];
  snprintf(buf, sizeof buf, "%u", (unsigned)value);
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

static void drg_check_u32(int line, const char *label, uint32_t actual, uint32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %u, got %u\n", line, label,
            (unsigned)expected, (unsigned)actual);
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

#define DRG_CHECK_U32(actual, expected) \
  drg_check_u32(__LINE__, #actual, (uint32_t)(actual), (uint32_t)(expected))

#define DRG_CHECK_STR(actual, expected) \
  drg_check_str(__LINE__, #actual, (actual), (expected))

/* Lay n bytes of text into linear memory at CODE_IN. */
static int32_t drg_code_in_len(const char *text, int32_t n) {
  int32_t i;
  for (i = 0; i < n; i += 1) {
    drg_mem[CODE_IN + i] = (uint8_t)text[i];
  }
  return n;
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

static char drg_repeat_buf[512];

static const char *drg_repeat(char c, int n) {
  int i;
  for (i = 0; i < n; i += 1) {
    drg_repeat_buf[i] = c;
  }
  drg_repeat_buf[n] = '\0';
  return drg_repeat_buf;
}

/* --- stdlib/hash.drg ---------------------------------------------------------------- */

static uint32_t drg_fnv_case(int line, const char *text, int32_t length,
                             uint32_t expected) {
  uint32_t digest;
  drg_code_in_len(text, length);
  digest = drg_fn_fnv1a_x002d32(CODE_IN, length);
  drg_check_u32(line, "fnv1a-32", digest, expected);
  drg_push_u32(digest);
  return digest;
}

static void drg_sha_case(int line, const char *text, int32_t length, const char *expected) {
  char hex[80];
  int32_t written;
  drg_code_in_len(text, length);
  written = drg_fn_sha256_x002dhash(CODE_IN, length, CODE_OUT);
  drg_check_i32(line, "sha256-hash returns 32", written, 32);
  drg_read_hex(CODE_OUT, 32, hex);
  drg_check_str(line, "sha256-hash", hex, expected);
  drg_push(hex);
}

/* --- stdlib/json.drg ---------------------------------------------------------------- */

static void drg_json_case(int line, const char *text, int32_t length, int32_t expected) {
  int32_t code;
  drg_code_in_len(text, length);
  code = drg_fn_json_x002dvalidate(CODE_IN, length);
  drg_check_i32(line, "json-validate", code, expected);
  drg_push_i32(code);
}

static void drg_write_case(int line, int32_t value) {
  char expect[32];
  char text[32];
  int32_t written;
  snprintf(expect, sizeof expect, "%d", (int)value);
  written = drg_fn_json_x002dwrite_x002di32(value, CODE_OUT, 24);
  drg_check_i32(line, "json-write-i32 length", written, (int32_t)strlen(expect));
  drg_read_text(CODE_OUT, written, text);
  drg_check_str(line, "json-write-i32 text", text, expect);
  drg_push(text);
}

static void drg_parse_case(int line, const char *text) {
  int32_t length = (int32_t)strlen(text);
  int32_t value;
  int32_t code;
  char buffer[32];
  drg_code_in_len(text, length);
  code = drg_fn_json_x002dparse_x002di32(CODE_IN, length, CODE_OUT);
  value = drg_read_i32(CODE_OUT);
  drg_check_i32(line, "json-parse-i32 code", code, 0);
  snprintf(buffer, sizeof buffer, "%d", (int)value);
  drg_check_str(line, "json-parse-i32 value", buffer, text);
  drg_push_i32(code);
  drg_push_i32(value);
}

static void drg_parse_reject_case(int line, const char *text, int32_t length) {
  int32_t code;
  drg_code_in_len(text, length);
  code = drg_fn_json_x002dparse_x002di32(CODE_IN, length, CODE_OUT);
  drg_check_i32(line, "json-parse-i32 rejects invalid input", code, 1);
  drg_push_i32(code);
}

/* --- stdlib/sexp.drg ---------------------------------------------------------------- */

static void drg_sexp_case(int line, const char *text, int32_t length, int32_t expected) {
  int32_t code;
  drg_code_in_len(text, length);
  code = drg_fn_sexp_x002dvalidate(CODE_IN, length);
  drg_check_i32(line, "sexp-validate", code, expected);
  drg_push_i32(code);
}

static void drg_count_case(int line, const char *text, int32_t expected) {
  int32_t length = (int32_t)strlen(text);
  int32_t count;
  drg_code_in_len(text, length);
  count = drg_fn_sexp_x002dcount_x002dforms(CODE_IN, length);
  drg_check_i32(line, "sexp-count-forms", count, expected);
  drg_push_i32(count);
}

static void drg_depth_case(int line, const char *text, int32_t expected) {
  int32_t length = (int32_t)strlen(text);
  int32_t depth;
  drg_code_in_len(text, length);
  depth = drg_fn_sexp_x002ddepth(CODE_IN, length);
  drg_check_i32(line, "sexp-depth", depth, expected);
  drg_push_i32(depth);
}

int main(void) {
  /* --- stdlib/hash.drg -------------------------------------------------------------- */

  DRG_CHECK_U32(drg_fnv_case(__LINE__, "", 0, 2166136261u), 2166136261u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, "a", 1, 3826002220u), 3826002220u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, "abc", 3, 440920331u), 440920331u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, "drogen", 6, 1699692542u), 1699692542u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, "foobar", 6, 3214735720u), 3214735720u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, "The quick brown fox jumps over the lazy dog", 43,
                             76545936u), 76545936u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, drg_repeat('a', 55), 55, 690607918u), 690607918u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, drg_repeat('b', 56), 56, 1285480133u), 1285480133u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, drg_repeat('c', 64), 64, 972334981u), 972334981u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, drg_repeat('d', 119), 119, 3430935139u),
                3430935139u);
  DRG_CHECK_U32(drg_fnv_case(__LINE__, drg_repeat('e', 120), 120, 3616086301u),
                3616086301u);

  drg_sha_case(__LINE__, "", 0,
               "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  drg_sha_case(__LINE__, "abc", 3,
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  drg_sha_case(__LINE__, "drogen", 6,
               "d59fe26d1975cf5e9ac341bc95113a3c13dd1481acccab507d2e160a247cb404");
  drg_sha_case(__LINE__, "foobar", 6,
               "c3ab8ff13720e8ad9047dd39466b3c8974e592c2fa383d4a3960714caef0c4f2");
  drg_sha_case(__LINE__, "The quick brown fox jumps over the lazy dog", 43,
               "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592");
  drg_sha_case(__LINE__, drg_repeat('a', 55), 55,
               "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318");
  drg_sha_case(__LINE__, drg_repeat('b', 56), 56,
               "a5fc6e203a4c2b657d0d153885932414b2ffc6a93f0f8bf8b3183315e5a7212c");
  drg_sha_case(__LINE__, drg_repeat('c', 64), 64,
               "52b6419d27bd7f547cee3b92f8c17a908b8a49601ecbec161e5030de1dfe9e0a");
  drg_sha_case(__LINE__, drg_repeat('d', 119), 119,
               "d75b7766811333963504f1e81158db3d0b5070c7c0a8948bd566ed622ea67f0e");
  drg_sha_case(__LINE__, drg_repeat('e', 120), 120,
               "6e18f27b6e91c5b16cdc9da280d12cf60edc4d9b30136c6a935727cfed616b52");

  /* --- stdlib/json.drg -------------------------------------------------------------- */

  drg_json_case(__LINE__, "{}", 2, 0);
  drg_json_case(__LINE__, "[]", 2, 0);
  drg_json_case(__LINE__, "[1,2,3]", 7, 0);
  drg_json_case(__LINE__, "null", 4, 0);
  drg_json_case(__LINE__, "true", 4, 0);
  drg_json_case(__LINE__, "false", 5, 0);
  drg_json_case(__LINE__, "0", 1, 0);
  drg_json_case(__LINE__, "-0", 2, 0);
  drg_json_case(__LINE__, "-12.5e-3", 8, 0);
  drg_json_case(__LINE__, "\"abc\"", 5, 0);
  drg_json_case(__LINE__, "\"a\\\"b\"", 6, 0);
  drg_json_case(__LINE__, "\"a\\\\b\"", 6, 0);
  drg_json_case(__LINE__, "\"a\\nb\\tc\"", 9, 0);
  drg_json_case(__LINE__, " { \"a\" : [ true , { \"b\" : null } ] } ", 37, 0);
  drg_json_case(__LINE__, "", 0, 1);
  drg_json_case(__LINE__, "tru", 3, 1);
  drg_json_case(__LINE__, "+1", 2, 1);
  drg_json_case(__LINE__, ".5", 2, 1);
  drg_json_case(__LINE__, "1.", 2, 1);
  drg_json_case(__LINE__, "1e", 2, 1);
  drg_json_case(__LINE__, "{\"a\":1,}", 8, 1);
  drg_json_case(__LINE__, "[1,]", 4, 1);
  drg_json_case(__LINE__, "{\"a\" 1}", 7, 1);
  drg_json_case(__LINE__, "{a:1}", 5, 1);
  drg_json_case(__LINE__, "\"abc", 4, 2);
  drg_json_case(__LINE__, "\"a\\qb\"", 6, 2);
  {
    static const char control_string[] = {'"', 'a', '\001', 'b', '"'};
    drg_json_case(__LINE__, control_string, 5, 2);
  }
  drg_json_case(__LINE__, "1 2", 3, 3);
  drg_json_case(__LINE__, "{} {}", 5, 3);
  drg_json_case(__LINE__, "[1,2", 4, 1);
  drg_json_case(__LINE__, "(", 1, 1);

  {
    /* Deep nesting: 32 containers are accepted, 33 report the depth code 4. */
    char deep[80];
    int i;
    int32_t code32;
    int32_t code33;
    for (i = 0; i < 32; i += 1) {
      deep[i] = '[';
      deep[32 + i] = ']';
    }
    drg_code_in_len(deep, 64);
    code32 = drg_fn_json_x002dvalidate(CODE_IN, 64);
    drg_check_i32(__LINE__, "json-validate depth 32", code32, 0);
    deep[0] = '[';
    for (i = 0; i < 32; i += 1) {
      deep[1 + i] = '[';
      deep[33 + i] = ']';
    }
    deep[65] = ']';
    drg_code_in_len(deep, 66);
    code33 = drg_fn_json_x002dvalidate(CODE_IN, 66);
    drg_check_i32(__LINE__, "json-validate depth 33", code33, 4);
    drg_push_i32(code32);
    drg_push_i32(code33);
  }

  drg_write_case(__LINE__, 0);
  drg_write_case(__LINE__, 1);
  drg_write_case(__LINE__, -1);
  drg_write_case(__LINE__, 9);
  drg_write_case(__LINE__, 10);
  drg_write_case(__LINE__, 123);
  drg_write_case(__LINE__, -123);
  drg_write_case(__LINE__, 2147483647);
  drg_write_case(__LINE__, -2147483648);
  drg_write_case(__LINE__, 1000000000);

  {
    int32_t short_buffer = drg_fn_json_x002dwrite_x002di32(12345, CODE_OUT, 3);
    int32_t one_byte_short = drg_fn_json_x002dwrite_x002di32(-2147483648, CODE_OUT, 10);
    int32_t exact_buffer = drg_fn_json_x002dwrite_x002di32(-2147483648, CODE_OUT, 11);
    DRG_CHECK_I32(short_buffer, -1);
    DRG_CHECK_I32(one_byte_short, -1);
    DRG_CHECK_I32(exact_buffer, 11);
    drg_push_i32(short_buffer);
    drg_push_i32(one_byte_short);
    drg_push_i32(exact_buffer);
  }

  {
    char text[16];
    int32_t true_length = drg_fn_json_x002dwrite_x002dbool(1, CODE_OUT, 8);
    drg_read_text(CODE_OUT, 4, text);
    DRG_CHECK_I32(true_length, 4);
    DRG_CHECK_STR(text, "true");
    drg_push(text);
  }

  {
    char text[16];
    int32_t false_length = drg_fn_json_x002dwrite_x002dbool(0, CODE_OUT, 8);
    drg_read_text(CODE_OUT, 5, text);
    DRG_CHECK_I32(false_length, 5);
    DRG_CHECK_STR(text, "false");
    drg_push(text);
  }

  {
    int32_t short_bool = drg_fn_json_x002dwrite_x002dbool(0, CODE_OUT, 4);
    DRG_CHECK_I32(short_bool, -1);
    drg_push_i32(short_bool);
  }

  drg_parse_case(__LINE__, "0");
  drg_parse_case(__LINE__, "1");
  drg_parse_case(__LINE__, "-1");
  drg_parse_case(__LINE__, "123");
  drg_parse_case(__LINE__, "-2147483648");
  drg_parse_case(__LINE__, "2147483647");

  drg_parse_reject_case(__LINE__, "", 0);
  drg_parse_reject_case(__LINE__, "-", 1);
  drg_parse_reject_case(__LINE__, "01", 2);
  drg_parse_reject_case(__LINE__, "1.5", 3);
  drg_parse_reject_case(__LINE__, "1e3", 3);
  drg_parse_reject_case(__LINE__, "12a", 3);
  drg_parse_reject_case(__LINE__, "abc", 3);
  drg_parse_reject_case(__LINE__, "2147483648", 10);
  drg_parse_reject_case(__LINE__, "-2147483649", 11);

  /* --- stdlib/sexp.drg -------------------------------------------------------------- */

  drg_sexp_case(__LINE__, "", 0, 0);
  drg_sexp_case(__LINE__, "abc", 3, 0);
  drg_sexp_case(__LINE__, "(a b c)", 7, 0);
  drg_sexp_case(__LINE__, "(a (b (c)))", 11, 0);
  drg_sexp_case(__LINE__, "[a [b [c]]]", 11, 0);
  drg_sexp_case(__LINE__, "; comment\n(a b)", 15, 0);
  drg_sexp_case(__LINE__, "(a \"b c\")", 9, 0);
  drg_sexp_case(__LINE__, "(a \"b\\\"c\")", 10, 0);
  drg_sexp_case(__LINE__, "(a b", 4, 4);
  drg_sexp_case(__LINE__, "a)", 2, 1);
  drg_sexp_case(__LINE__, "(a]", 3, 1);
  drg_sexp_case(__LINE__, "(a \"bc", 6, 2);
  drg_sexp_case(__LINE__, "(a \"b\\qc\")", 10, 2);
  drg_sexp_case(__LINE__, "(", 1, 4);

  {
    char nested[160];
    int i;
    int32_t code64;
    int32_t code65;
    for (i = 0; i < 64; i += 1) {
      nested[i] = '(';
      nested[64 + i] = ')';
    }
    drg_code_in_len(nested, 128);
    code64 = drg_fn_sexp_x002dvalidate(CODE_IN, 128);
    drg_check_i32(__LINE__, "sexp-validate depth 64", code64, 0);
    nested[0] = '(';
    for (i = 0; i < 64; i += 1) {
      nested[1 + i] = '(';
      nested[65 + i] = ')';
    }
    nested[129] = ')';
    drg_code_in_len(nested, 130);
    code65 = drg_fn_sexp_x002dvalidate(CODE_IN, 130);
    drg_check_i32(__LINE__, "sexp-validate depth 65", code65, 3);
    drg_push_i32(code64);
    drg_push_i32(code65);
  }

  drg_count_case(__LINE__, "", 0);
  drg_count_case(__LINE__, "(a b)", 1);
  drg_count_case(__LINE__, "(a b) (c) d", 3);
  drg_count_case(__LINE__, "a b c", 3);
  drg_count_case(__LINE__, "(a \"b c\") (d)", 2);
  drg_count_case(__LINE__, "; nothing here", 0);
  drg_count_case(__LINE__, "(a", -1);

  drg_depth_case(__LINE__, "abc", 0);
  drg_depth_case(__LINE__, "(a b)", 1);
  drg_depth_case(__LINE__, "(a (b (c)))", 3);
  drg_depth_case(__LINE__, "[a [b]]", 2);
  drg_depth_case(__LINE__, "(a", -1);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib codecs exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib codecs exec tests passed: %d assertions\n", drg_test_assertions);
  printf("results: %s\n", drg_results);
  return 0;
}
