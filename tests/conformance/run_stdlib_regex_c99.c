/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of stdlib/regex.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted regex.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names. Hyphens are escaped by
 * c99-safe-name, so regex-compile becomes drg_fn_regex_x002dcompile and regex-find-start
 * becomes drg_fn_regex_x002dfind_x002dstart.
 *
 * The same inputs and expected values for every non-trapping operation are asserted in
 * tests/conformance/run_stdlib_regex_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for the linear-time Thompson NFA matcher of issue #194: literals, the
 * any-byte dot, the three quantifiers, alternation, grouping, backslash escapes, the start
 * and end anchors, the invalid patterns that compile to the zero handle, and the byte
 * offset regex-find-start reports.
 *
 * The linear-time promise is pinned here too: the classic catastrophic pattern (a+)+b
 * against thirty a bytes must answer instead of blowing up.
 *
 * Every documented trap of the module (a negative pattern length in regex-compile, the
 * zero handle or a negative text length in regex-match and regex-find-start) reaches
 * drg_trap in this backend and aborts the process, so those paths are pinned as
 * WebAssembly.RuntimeError traps in the Wasm harness and documented here instead of being
 * executed.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>
#include <string.h>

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

/* ----------------------------------------------------------------------------------------
 * harness buffers
 * -------------------------------------------------------------------------------------- */

static int32_t regex_test_put(int32_t addr, const char *text) {
  size_t i;
  size_t len = strlen(text);
  for (i = 0; i < len; i += 1) {
    drg_mem_store_u8(addr + (int32_t)i, (uint32_t)(unsigned char)text[i]);
  }
  return (int32_t)len;
}

static int32_t regex_test_compile(const char *pattern) {
  int32_t at = drg_fn_regex_x002dalloc((int32_t)128);
  int32_t len = regex_test_put(at, pattern);
  return drg_fn_regex_x002dcompile(at, len);
}

static int32_t regex_test_find(const char *pattern, const char *text) {
  int32_t rx = regex_test_compile(pattern);
  int32_t at = drg_fn_regex_x002dalloc((int32_t)128);
  int32_t len = regex_test_put(at, text);
  if (rx == 0) {
    return -2;
  }
  return drg_fn_regex_x002dfind_x002dstart(rx, at, len);
}

static int32_t regex_test_match(const char *pattern, const char *text) {
  int32_t rx = regex_test_compile(pattern);
  int32_t at = drg_fn_regex_x002dalloc((int32_t)128);
  int32_t len = regex_test_put(at, text);
  if (rx == 0) {
    return -1;
  }
  return (int32_t)drg_fn_regex_x002dmatch(rx, at, len);
}

/* ----------------------------------------------------------------------------------------
 * shared scenarios
 * -------------------------------------------------------------------------------------- */

typedef struct {
  const char *pattern;
  const char *text;
  int32_t expected;
} regex_case;

static const regex_case SHARED_CASES[] = {
  /* literals */
  {"abc", "abc", 0},
  {"abc", "xxabcyy", 2},
  {"abc", "ab", -1},
  {"b", "aab", 2},
  {"zz", "aaaaaaaa", -1},
  /* the dot matches any byte except newline */
  {"a.c", "abc", 0},
  {"a.c", "a\nc", -1},
  {".", "\n", -1},
  {".", "q", 0},
  /* star */
  {"ab*c", "ac", 0},
  {"ab*c", "abbbc", 0},
  {"b*", "", 0},
  {"a*", "bbb", 0},
  /* plus */
  {"ab+c", "ac", -1},
  {"ab+c", "abc", 0},
  {"ab+c", "abbbc", 0},
  /* question mark */
  {"ab?c", "ac", 0},
  {"ab?c", "abc", 0},
  {"ab?c", "abbc", -1},
  /* alternation, grouping, and the leftmost rule */
  {"a|b", "b", 0},
  {"cat|dog", "hotdog", 3},
  {"a|ab", "xab", 1},
  {"(ab)+", "ababab", 0},
  {"(ab)+", "aba", 0},
  {"(ab)+", "zzabab", 2},
  {"((a|b)c)*", "acbcac", 0},
  {"(ab|cd)+e?", "xxabcde", 2},
  /* escapes match the escaped byte literally */
  {"a\\.c", "a.c", 0},
  {"a\\.c", "abc", -1},
  {"\\*", "a*b", 1},
  {"\\\\", "\\", 0},
  {"\\(", "x((", 1},
  /* anchors */
  {"^abc", "abc", 0},
  {"^abc", "xabc", -1},
  {"abc$", "abc", 0},
  {"abc$", "abcd", -1},
  {"^$", "", 0},
  {"^$", "a", -1},
  {"^a$", "a", 0},
  {"^a$", "aa", -1},
  {"^a|b$", "xb", 1},
  /* brackets carry no special meaning and match themselves */
  {"[a]", "x[a]y", 1}
};

static const char *const BAD_PATTERNS[] = {
  "", "(", ")", "()", "(a", "a**", "a|", "\\"
};

int main(void) {
  /* --------------------------------------------------------------------------------------
   * harness buffers round-trip their bytes
   * ------------------------------------------------------------------------------------ */

  int32_t scratch = drg_fn_regex_x002dalloc(8);
  DRG_CHECK(regex_test_put(scratch, "abc"), 3);
  DRG_CHECK((int32_t)drg_fn_regex_x002dbyte_x002dread(scratch), 97);
  DRG_CHECK((int32_t)drg_fn_regex_x002dbyte_x002dread(scratch + 2), 99);
  drg_fn_regex_x002dbyte_x002dwrite(scratch, (uint32_t)200);
  DRG_CHECK((int32_t)drg_fn_regex_x002dbyte_x002dread(scratch), 200);
  drg_fn_regex_x002dbyte_x002dwrite(scratch, (uint32_t)97);
  DRG_CHECK((int32_t)drg_fn_regex_x002dbyte_x002dread(scratch), 97);

  /* --------------------------------------------------------------------------------------
   * the shared scenario table
   * ------------------------------------------------------------------------------------ */

  size_t i;
  for (i = 0; i < sizeof(SHARED_CASES) / sizeof(SHARED_CASES[0]); i += 1) {
    const regex_case *c = &SHARED_CASES[i];
    int32_t found = regex_test_find(c->pattern, c->text);
    int32_t matched = regex_test_match(c->pattern, c->text);
    drg_check(__LINE__, c->pattern, found, c->expected);
    drg_check(__LINE__, c->pattern, matched, c->expected >= 0 ? 1 : 0);
  }

  /* --------------------------------------------------------------------------------------
   * handles
   * ------------------------------------------------------------------------------------ */

  int32_t okRx = regex_test_compile("a");
  DRG_CHECK(okRx != 0, 1);
  DRG_CHECK((int32_t)drg_fn_regex_x002dis_x002dvalid(okRx), 1);
  DRG_CHECK((int32_t)drg_fn_regex_x002dis_x002dvalid(0), 0);

  for (i = 0; i < sizeof(BAD_PATTERNS) / sizeof(BAD_PATTERNS[0]); i += 1) {
    drg_check(__LINE__, BAD_PATTERNS[i], regex_test_compile(BAD_PATTERNS[i]), 0);
  }

  /* A pattern past the 65535 byte ceiling is rejected without reading its bytes. */
  int32_t huge = drg_fn_regex_x002dalloc((int32_t)65536);
  DRG_CHECK(drg_fn_regex_x002dcompile(huge, 65536), 0);
  DRG_CHECK(drg_fn_regex_x002dcompile(huge, 70000), 0);

  /* --------------------------------------------------------------------------------------
   * linear time on the classic catastrophic pattern
   * ------------------------------------------------------------------------------------ */

  char thirty[32];
  char thirtyB[40];
  size_t k;
  for (k = 0; k < 30; k += 1) {
    thirty[k] = 'a';
  }
  thirty[30] = '\0';
  for (k = 0; k < 30; k += 1) {
    thirtyB[k] = 'a';
  }
  thirtyB[30] = 'b';
  thirtyB[31] = '\0';

  DRG_CHECK(regex_test_find("(a+)+b", thirty), -1);
  DRG_CHECK(regex_test_find("(a+)+b", thirtyB), 0);
  DRG_CHECK(regex_test_find("(a|aa)+$", thirty), 0);

  /* A valid handle survives every call above. */
  DRG_CHECK(regex_test_find("a", "a"), 0);

  /* Trap paths reach drg_trap and abort the process in this backend; they are pinned as
   * WebAssembly.RuntimeError traps in the Wasm harness. */

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 stdlib regex exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 stdlib regex exec tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
