/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Differential conformance harness, C99 side, for the stage-1 self-hosted reader and
 * printer (issue #108, docs/SELF_HOSTING.md milestone M1).
 *
 * Build with the quoted paths of the two emitted units:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_READER_UNIT='"/tmp/reader.c"' -DDRG_PRINTER_UNIT='"/tmp/printer.c"' \
 *     tests/conformance/run_selfhost_reader_printer_c99.c -o /tmp/run_selfhost_reader_printer_c99
 *
 * Run it with the repository root and the relative paths of the repository inputs, which
 * is exactly how tests/conformance/run_selfhost_reader_printer.mjs invokes it:
 *
 *   /tmp/run_selfhost_reader_printer_c99 <repo-root> tests/conformance/fixtures/pos-add.drg ...
 *
 * The harness processes the repository inputs in argument order and then the token parity
 * vectors SH_CASES and SH_BYTE_CASES, which are the same vectors in the same order as the
 * CASES and BYTE_CASES tables of tests/conformance/run_selfhost_reader_printer.mjs. The
 * JavaScript harness compares the stage-0 bootstrap with its own Wasm lines and then
 * compares those lines with the lines this binary prints, so the two backends and the
 * host reader are pinned to one behaviour.
 *
 * Each emitted unit declares its functions static, so this harness includes both units
 * directly instead of linking them and calls the generated functions by their emitted
 * drg_fn_ names with the hyphens escaped to _x002d (sh-read-init becomes
 * drg_fn_sh_x002dread_x002dinit). Both units share the one 64 KiB page drg_mem of
 * include/drogen_rt.h, so the node table the reader builds is directly readable by the
 * printer: no page copy is needed here, and the Wasm harness performs the equivalent copy
 * across its two module instances with sh-peek and sh-print-poke.
 *
 * Memory map, identical to the Wasm harness:
 *
 *   0x0000 - 0x9FFF   arena (node tables and decoded payloads)
 *   0xA000 - 0xBFFF   input buffer of the first read (8192 bytes)
 *   0xC000 - 0xDFFF   input buffer of the round-trip read (8192 bytes)
 *   0xE000 - 0xF7FF   output buffer of the printer (6144 bytes)
 *   0xFE00 - 0xFE0F   printer binding cells (selfhost/printer.drg)
 *   0xFF00 - 0xFF6B   reader context block (selfhost/reader.drg)
 *
 * One result line is printed per input, in the format of the Wasm harness:
 *
 *   <name>|ok|nodes=<n>|roots=<r>|rt=<0|1>|idem=<0|1>|<hex of the printed bytes>
 *   <name>|err|code=<c>|line=<l>|col=<k>|byte=<b>
 *
 * The round trip re-reads the printed bytes at 0xC000 with the same reader instance and no
 * sh-read-init, so the first node table survives next to the second one, compares the two
 * trees node by node (kind, payload bytes, first-child, next-sibling, root head, root
 * count), and re-prints the second tree to require identical output bytes. A failed
 * internal check writes a message on standard error and exits with status 1.
 */

/* The C runtime of MSVC deprecates fopen on Windows; the guard keeps the strict
 * -Wall -Wextra -Werror command of the header comment clean on every host. */
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS 1
#endif

#include "drogen_rt.h"

#ifndef DRG_READER_UNIT
#error "compile with -DDRG_READER_UNIT='\"path/to/reader.c\"'"
#endif

#ifndef DRG_PRINTER_UNIT
#error "compile with -DDRG_PRINTER_UNIT='\"path/to/printer.c\"'"
#endif

#include DRG_READER_UNIT
#include DRG_PRINTER_UNIT

#include <stdio.h>
#include <string.h>

/* Emitted identifiers of selfhost/reader.drg and selfhost/printer.drg. */
#define sh_read_init drg_fn_sh_x002dread_x002dinit
#define sh_read_source drg_fn_sh_x002dread_x002dsource
#define sh_node_count drg_fn_sh_x002dnode_x002dcount
#define sh_node_table drg_fn_sh_x002dnode_x002dtable
#define sh_root_head drg_fn_sh_x002droot_x002dhead
#define sh_root_count drg_fn_sh_x002droot_x002dcount
#define sh_diag_code drg_fn_sh_x002ddiag_x002dcode
#define sh_diag_line drg_fn_sh_x002ddiag_x002dline
#define sh_diag_col drg_fn_sh_x002ddiag_x002dcol
#define sh_diag_byte drg_fn_sh_x002ddiag_x002dbyte
#define sh_print_bind drg_fn_sh_x002dprint_x002dbind
#define sh_print_program drg_fn_sh_x002dprint_x002dprogram

#define SH_IN 40960
#define SH_IN2 49152
#define SH_OUT 57344
#define SH_CAP 6144
#define SH_MAX_SOURCE 8192

#define SH_NODE_SIZE 40
#define SH_OFF_KIND 0
#define SH_OFF_PAYLOAD_PTR 20
#define SH_OFF_PAYLOAD_LEN 24
#define SH_OFF_FIRST_CHILD 28
#define SH_OFF_NEXT_SIBLING 32

static int drg_test_assertions = 0;
static unsigned char drg_first[SH_CAP];
static unsigned char drg_file_buffer[SH_MAX_SOURCE];

static void fail(const char *label, long actual, long expected) {
  fprintf(stderr, "FAIL: %s: expected %ld, got %ld\n", label, expected, actual);
  exit(1);
}

static void check(const char *label, long actual, long expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fail(label, actual, expected);
  }
}

static int32_t node_field(int32_t table, int32_t idx, int32_t off) {
  return drg_mem_load_i32(table + idx * SH_NODE_SIZE + off);
}

/* The two trees share one kind, one payload, and one sibling layout; compare every node
 * record field that is part of the tree, leaving out the source spans and line numbers
 * that the canonically spaced printed text necessarily moves. */
static int trees_equal(int32_t table1, int32_t head1, int32_t roots1, int32_t count1,
                       int32_t table2, int32_t head2, int32_t roots2, int32_t count2) {
  int32_t i;
  if (head1 != head2 || roots1 != roots2 || count1 != count2) {
    return 0;
  }
  for (i = 0; i < count1; i += 1) {
    int32_t len1 = node_field(table1, i, SH_OFF_PAYLOAD_LEN);
    int32_t len2 = node_field(table2, i, SH_OFF_PAYLOAD_LEN);
    int32_t ptr1 = node_field(table1, i, SH_OFF_PAYLOAD_PTR);
    int32_t ptr2 = node_field(table2, i, SH_OFF_PAYLOAD_PTR);
    if (node_field(table1, i, SH_OFF_KIND) != node_field(table2, i, SH_OFF_KIND)) {
      return 0;
    }
    if (node_field(table1, i, SH_OFF_FIRST_CHILD) !=
        node_field(table2, i, SH_OFF_FIRST_CHILD)) {
      return 0;
    }
    if (node_field(table1, i, SH_OFF_NEXT_SIBLING) !=
        node_field(table2, i, SH_OFF_NEXT_SIBLING)) {
      return 0;
    }
    if (len1 != len2) {
      return 0;
    }
    if (len1 > 0 && memcmp(&drg_mem[ptr1], &drg_mem[ptr2], (size_t)len1) != 0) {
      return 0;
    }
  }
  return 1;
}

static void print_hex(const unsigned char *bytes, size_t length) {
  size_t i;
  for (i = 0; i < length; i += 1) {
    printf("%02x", (unsigned)bytes[i]);
  }
}

/* One token parity vector: the name printed in the result line and the exact source bytes.
 * SH_CASE takes a string literal, so sizeof gives the byte count without a strlen call. */
typedef struct sh_case {
  const char *name;
  const unsigned char *bytes;
  size_t length;
} sh_case;

#define SH_CASE(token, text) { "case/" token, (const unsigned char *)(text), sizeof(text) - 1u }

static const unsigned char sh_invalid_utf8[] = {0x28u, 0x22u, 0x61u, 0xffu, 0x62u, 0x22u, 0x29u};
static const unsigned char sh_invalid_utf8_truncated[] = {0x28u, 0x22u, 0xe2u, 0x82u, 0x22u,
                                                          0x29u};

static const sh_case sh_cases[] = {
  SH_CASE("empty", ""),
  SH_CASE("atom", "foo"),
  SH_CASE("dotted", "(i32.add x 1i32)"),
  SH_CASE("qualified", "(mod/fn a)"),
  SH_CASE("qualified-three", "(a/b/c a)"),
  SH_CASE("punct", "(-> !)"),
  SH_CASE("keyword", "(:a :b-c)"),
  SH_CASE("bool-unit", "(#t #f #unit)"),
  SH_CASE("bytes", "(#b[0 1 255] #b[])"),
  SH_CASE("bytes-leading-zero", "#b[007 0]"),
  SH_CASE("ints", "(0i32 -0i32 -2147483648i32 2147483647i32 -9223372036854775808i64"
                  " 9223372036854775807i64 4294967295u32 18446744073709551615u64)"),
  SH_CASE("floats", "(1.5f64 2.0f32 -3.0e-2f64 1.0E+10f32 0.0f64 -0.0f64)"),
  SH_CASE("strings", "(\"a b\" \"q\\\"b\\\\c\" \"t\\tn\\nr\\r\" \"\" \"\\u{41}\" \"\\u{1f600}\")"),
  SH_CASE("brackets", "([a] [[b []]] (c [d]))"),
  SH_CASE("comments", ";; lead\n(a ;; tail\n b)\n;; end"),
  SH_CASE("deep", "((((((((((((x))))))))))))"),
  SH_CASE("whitespace", "(\r\n\ta  \f b)"),
  SH_CASE("underscore", "(_ _a a_b-c.d)"),
  SH_CASE("unicode-string", "(x \"caf\xc3\xa9\")"),
  SH_CASE("err-unmatched-open", "(a b"),
  SH_CASE("err-unmatched-bracket", "[a b"),
  SH_CASE("err-unmatched-close", "a)"),
  SH_CASE("err-unmatched-bracket-close", "a]"),
  SH_CASE("err-mismatch", "(a]"),
  SH_CASE("err-mismatch-reverse", "[a)"),
  SH_CASE("err-unterminated-string", "(a \"bc"),
  SH_CASE("err-unterminated-escape", "\"abc\\"),
  SH_CASE("err-bad-escape", "\"a\\qb\""),
  SH_CASE("err-unicode-no-brace", "\"\\u0041\""),
  SH_CASE("err-unicode-empty", "\"\\u{}\""),
  SH_CASE("err-unicode-long", "\"\\u{1234567}\""),
  SH_CASE("err-unicode-range", "\"\\u{110000}\""),
  SH_CASE("err-unicode-surrogate", "\"\\u{D800}\""),
  SH_CASE("err-unicode-unterminated", "\"\\u{41"),
  SH_CASE("err-bare-int", "(return 42)"),
  SH_CASE("err-leading-zero", "007i32"),
  SH_CASE("err-int-range", "2147483648i32"),
  SH_CASE("err-int-range-neg", "-2147483649i32"),
  SH_CASE("err-unsigned-negative", "-1u32"),
  SH_CASE("err-u64-overflow", "18446744073709551616u64"),
  SH_CASE("err-float-no-tail", "1.f64"),
  SH_CASE("err-float-no-expo", "1.0ef64"),
  SH_CASE("err-float-no-dot", "5f32"),
  SH_CASE("err-single-semicolon", "(a ; b\n)"),
  SH_CASE("err-quote", "'(a b)"),
  SH_CASE("err-comma", "(a ,b)"),
  SH_CASE("err-hash-unknown", "#(1 2)"),
  SH_CASE("err-hash-b-no-bracket", "#b 1"),
  SH_CASE("err-hash-eof", "#"),
  SH_CASE("err-byte-value", "#b[256]"),
  SH_CASE("err-byte-token", "#b[abc]"),
  SH_CASE("err-byte-unterminated", "#b[1 2"),
  SH_CASE("err-keyword-missing", ":"),
  SH_CASE("err-keyword-bad", ":Foo"),
  SH_CASE("err-symbol-uppercase", "(Foo)"),
  SH_CASE("err-symbol-trailing-dash", "(foo-)"),
  SH_CASE("err-symbol-trailing-dot", "(foo.)"),
  SH_CASE("err-symbol-double-dash", "(a--b)"),
  SH_CASE("err-symbol-double-dot", "(a..b)"),
  SH_CASE("err-symbol-three-slashes", "(a/b/c/d)"),
  SH_CASE("err-symbol-empty-segment", "(a//b)"),
  SH_CASE("err-symbol-no-prefix", "(/b)"),
  SH_CASE("err-symbol-leading-dot", "(.a)"),
  {"case/err-invalid-utf8", sh_invalid_utf8, sizeof sh_invalid_utf8},
  {"case/err-invalid-utf8-truncated", sh_invalid_utf8_truncated,
   sizeof sh_invalid_utf8_truncated},
};

/* Read one source, lay it at 0xA000, and print its result line. */
static void run_case(const char *name, const unsigned char *data, size_t length) {
  int32_t status;
  int32_t table1;
  int32_t head1;
  int32_t roots1;
  int32_t count1;
  int32_t written;
  int32_t status2;
  int32_t table2;
  int32_t head2;
  int32_t roots2;
  int32_t count2;
  int32_t written2;
  int rt;
  int idem;

  if (length > SH_MAX_SOURCE) {
    fprintf(stderr, "FAIL: %s: source is larger than the input buffer\n", name);
    exit(1);
  }
  memcpy(&drg_mem[SH_IN], data, length);

  sh_read_init();
  status = sh_read_source(SH_IN, (int32_t)length);
  if (status != 0) {
    printf("%s|err|code=%d|line=%d|col=%d|byte=%d\n", name, (int)sh_diag_code(),
           (int)sh_diag_line(), (int)sh_diag_col(), (int)sh_diag_byte());
    return;
  }
  check("sh-diag-code on a clean read", (long)sh_diag_code(), 0);

  table1 = sh_node_table();
  head1 = sh_root_head();
  roots1 = sh_root_count();
  count1 = sh_node_count();

  sh_print_bind(table1, head1, SH_IN);
  written = sh_print_program(SH_OUT, SH_CAP);
  if (written < 0) {
    fail("sh-print-program returned a negative length", (long)written, 0);
  }
  memcpy(drg_first, &drg_mem[SH_OUT], (size_t)written);

  /* Round trip: read the printed bytes again in the same instance without sh_read_init,
   * so the first node table survives next to the second one. */
  memcpy(&drg_mem[SH_IN2], drg_first, (size_t)written);
  status2 = sh_read_source(SH_IN2, written);
  check("round-trip read status", (long)status2, 0);
  table2 = sh_node_table();
  head2 = sh_root_head();
  roots2 = sh_root_count();
  count2 = sh_node_count();
  rt = trees_equal(table1, head1, roots1, count1, table2, head2, roots2, count2);
  check("round-trip tree equality", (long)rt, 1);
  check("round-trip node count", (long)count2, (long)count1);

  sh_print_bind(table2, head2, SH_IN2);
  written2 = sh_print_program(SH_OUT, SH_CAP);
  if (written2 < 0) {
    fail("sh-print-program on the re-read tree returned a negative length", (long)written2, 0);
  }
  idem = written2 == written && memcmp(&drg_mem[SH_OUT], drg_first, (size_t)written) == 0;
  check("printed idempotence", (long)idem, 1);

  printf("%s|ok|nodes=%d|roots=%d|rt=%d|idem=%d|", name, (int)count1, (int)roots1, rt, idem);
  print_hex(drg_first, (size_t)written);
  printf("\n");
}

int main(int argc, char **argv) {
  const char *root;
  int arg;
  size_t index;
  if (argc < 2) {
    fprintf(stderr, "usage: %s <repo-root> [<relative-input>...]\n", argv[0]);
    return 2;
  }
  root = argv[1];
  for (arg = 2; arg < argc; arg += 1) {
    char full[1024];
    FILE *file;
    size_t length;
    if (snprintf(full, sizeof full, "%s/%s", root, argv[arg]) >= (int)sizeof full) {
      fprintf(stderr, "FAIL: path too long: %s/%s\n", root, argv[arg]);
      return 1;
    }
    file = fopen(full, "rb");
    if (file == NULL) {
      fprintf(stderr, "FAIL: cannot open %s\n", full);
      return 1;
    }
    length = fread(drg_file_buffer, 1u, SH_MAX_SOURCE, file);
    if (ferror(file)) {
      fclose(file);
      fprintf(stderr, "FAIL: cannot read %s\n", full);
      return 1;
    }
    fclose(file);
    if (length == 0u || length >= SH_MAX_SOURCE) {
      fprintf(stderr, "FAIL: input %s is empty or larger than the input buffer\n", argv[arg]);
      return 1;
    }
    run_case(argv[arg], drg_file_buffer, length);
  }
  for (index = 0; index < sizeof sh_cases / sizeof sh_cases[0]; index += 1) {
    run_case(sh_cases[index].name, sh_cases[index].bytes, sh_cases[index].length);
  }
  fprintf(stderr, "C99 selfhost reader/printer harness: %d assertions, %lu inputs\n",
          drg_test_assertions,
          (unsigned long)((size_t)(argc - 2) + sizeof sh_cases / sizeof sh_cases[0]));
  return 0;
}
