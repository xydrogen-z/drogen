/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Differential conformance harness, C99 side, for the stage-1 self-hosted Core IR
 * checker and WebAssembly emitter (issue #109, docs/SELF_HOSTING.md milestones M2/M3).
 *
 * Build with the quoted paths of the three emitted units:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_READER_UNIT='"/tmp/reader.c"' \
 *     -DDRG_CHECKER_UNIT='"/tmp/checker.c"' \
 *     -DDRG_WASM_UNIT='"/tmp/wasm.c"' \
 *     tests/conformance/run_selfhost_stage2_c99.c -o /tmp/run_selfhost_stage2_c99
 *
 * Run it with the repository root and the relative fixture paths, exactly as
 * tests/conformance/run_selfhost_stage2.mjs invokes it:
 *
 *   /tmp/run_selfhost_stage2_c99 <repo-root> tests/conformance/fixtures/pos-add.drg ...
 *
 * The harness processes the repository inputs in argument order and then the inline cases
 * SH_CASES, which match the INLINE_CASES table of run_selfhost_stage2.mjs in the same
 * order and with the same source bytes. One result line is printed per input:
 *
 *   <name>|ok|reader=0|code=0|line=0|col=0|wasm=<hex>
 *   <name>|err|reader=0|code=<c>|line=<l>|col=<k>
 *
 * The JavaScript harness compares those lines with the ones its own WebAssembly pipeline
 * computes, so the Wasm and C99 paths are pinned to byte-identical emitted .wasm binaries.
 */

#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS 1
#endif

#include "drogen_rt.h"

#ifndef DRG_READER_UNIT
#error "compile with -DDRG_READER_UNIT='\"path/to/reader.c\"'"
#endif

#ifndef DRG_CHECKER_UNIT
#error "compile with -DDRG_CHECKER_UNIT='\"path/to/checker.c\"'"
#endif

#ifndef DRG_WASM_UNIT
#error "compile with -DDRG_WASM_UNIT='\"path/to/wasm.c\"'"
#endif

#include DRG_READER_UNIT
#include DRG_CHECKER_UNIT
#include DRG_WASM_UNIT

#include <stdio.h>
#include <string.h>

#define sh_read_init drg_fn_sh_x002dread_x002dinit
#define sh_read_source drg_fn_sh_x002dread_x002dsource
#define sh_node_table drg_fn_sh_x002dnode_x002dtable
#define sh_root_head drg_fn_sh_x002droot_x002dhead
#define sh_diag_line drg_fn_sh_x002ddiag_x002dline
#define sh_diag_col drg_fn_sh_x002ddiag_x002dcol
#define sh_check_bind drg_fn_sh_x002dcheck_x002dbind
#define sh_check_module drg_fn_sh_x002dcheck_x002dmodule
#define sh_check_diag_line drg_fn_sh_x002dcheck_x002ddiag_x002dline
#define sh_check_diag_col drg_fn_sh_x002dcheck_x002ddiag_x002dcol
#define sh_wasm_bind drg_fn_sh_x002dwasm_x002dbind
#define sh_wasm_emit drg_fn_sh_x002dwasm_x002demit

#define SH_IN 32768
#define SH_OUT 40960
#define SH_CAP 16384
#define SH_MAX_SOURCE 8192

static int drg_test_assertions = 0;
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

static void print_hex(const unsigned char *bytes, size_t length) {
  size_t i;
  for (i = 0; i < length; i += 1) {
    printf("%02x", (unsigned)bytes[i]);
  }
}

static const char sh_case_letadd[] =
  "(ir-module example/letadd\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn calc\n"
  "      (params (a i32) (b i32))\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals (t i32))\n"
  "      (body\n"
  "        (let t i32 (i32.add a b))\n"
  "        (return t))))\n"
  "  (exports (calc)))\n";

static const char sh_case_lt[] =
  "(ir-module example/lt\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn min\n"
  "      (params (a i32) (b i32))\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals (c bool))\n"
  "      (body\n"
  "        (let c bool (i32.lt-s a b))\n"
  "        (if c\n"
  "          (then\n"
  "            (return a))\n"
  "          (else\n"
  "            (return b))))))\n"
  "  (exports (min)))\n";

static const char sh_case_i64[] =
  "(ir-module example/i64\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn inc\n"
  "      (params (x i64))\n"
  "      (ret i64)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (return (i64.add x 1i64)))))\n"
  "  (exports (inc)))\n";

static const char sh_case_io[] =
  "(ir-module example/io\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn shout\n"
  "      (params (n i32))\n"
  "      (ret unit)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (print-i32 n)\n"
  "        (return #unit))))\n"
  "  (exports))\n";

static const char sh_case_panic[] =
  "(ir-module example/panic\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn divide\n"
  "      (params (a i32) (b i32))\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (return (i32.div-s a b)))))\n"
  "  (exports))\n";

static const char sh_case_alloc[] =
  "(ir-module example/alloc\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn fetch\n"
  "      (params (addr i32))\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (return (mem-load-i32 addr)))))\n"
  "  (exports))\n";

static const char sh_case_arity[] =
  "(ir-module example/arity\n"
  "  (version \"0.1\")\n"
  "  (imports)\n"
  "  (globals)\n"
  "  (types)\n"
  "  (fns\n"
  "    (ir-fn helper\n"
  "      (params (x i32))\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (return x)))\n"
  "    (ir-fn main\n"
  "      (params)\n"
  "      (ret i32)\n"
  "      (effects pure)\n"
  "      (locals)\n"
  "      (body\n"
  "        (return (call helper 1i32 2i32)))))\n"
  "  (exports))\n";

typedef struct sh_case {
  const char *name;
  const char *bytes;
  size_t length;
} sh_case;

#define SH_CASE(name, text) { name, (text), sizeof(text) - 1u }

static const sh_case sh_cases[] = {
  SH_CASE("case/letadd", sh_case_letadd),
  SH_CASE("case/lt", sh_case_lt),
  SH_CASE("case/i64", sh_case_i64),
  SH_CASE("case/io", sh_case_io),
  SH_CASE("case/panic", sh_case_panic),
  SH_CASE("case/alloc", sh_case_alloc),
  SH_CASE("case/arity", sh_case_arity),
};

static void run_case(const char *name, const unsigned char *data, size_t length) {
  int32_t read_status;
  int32_t check_status;
  int32_t written;

  if (length > SH_MAX_SOURCE) {
    fprintf(stderr, "FAIL: %s: source is larger than the input buffer\n", name);
    exit(1);
  }
  memcpy(&drg_mem[SH_IN], data, length);

  sh_read_init();
  read_status = sh_read_source(SH_IN, (int32_t)length);
  if (read_status != 0) {
    check("reader status", (long)read_status, 0);
    printf("%s|err|reader=%d|code=0|line=%d|col=%d\n", name, (int)read_status,
           (int)sh_diag_line(), (int)sh_diag_col());
    return;
  }
  check("reader status", (long)read_status, 0);

  sh_check_bind(sh_node_table(), sh_root_head(), SH_IN);
  check_status = sh_check_module();
  if (check_status != 0) {
    printf("%s|err|reader=0|code=%d|line=%d|col=%d\n", name, (int)check_status,
           (int)sh_check_diag_line(), (int)sh_check_diag_col());
    return;
  }

  sh_wasm_bind(sh_node_table(), sh_root_head(), SH_IN);
  written = sh_wasm_emit(SH_OUT, SH_CAP);
  if (written < 0) {
    fail("selfhost emitter returned a negative length", (long)written, 0);
  }
  check("emitted length positive", written > 0, 1);
  printf("%s|ok|reader=0|code=0|line=0|col=0|wasm=", name);
  print_hex(&drg_mem[SH_OUT], (size_t)written);
  printf("\n");
}

int main(int argc, char **argv) {
  const char *root;
  int arg;
  size_t index;
  size_t count = 0u;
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
    count += 1u;
  }
  for (index = 0; index < sizeof sh_cases / sizeof sh_cases[0]; index += 1) {
    run_case(sh_cases[index].name, (const unsigned char *)sh_cases[index].bytes,
             sh_cases[index].length);
    count += 1u;
  }
  fprintf(stderr, "C99 selfhost stage2 harness: %d assertions, %lu inputs\n",
          drg_test_assertions, (unsigned long)count);
  return 0;
}
