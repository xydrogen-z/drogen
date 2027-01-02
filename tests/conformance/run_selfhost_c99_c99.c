/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Conformance harness, C99 side, for the stage-1 self-hosted strict C99 emitter
 * (issue #193, docs/SELFHOST_COVERAGE.md). It drives the four stage-1 units over the
 * shared Core IR fixtures and asserts that the strict C99 emitter agrees with the
 * WebAssembly emitter of selfhost/wasm.drg on every input:
 *
 *   1. the reader and the checker decide the input once, so both emitters see one node
 *      table;
 *   2. selfhost/wasm.drg and selfhost/c99.drg accept and reject the very same modules;
 *   3. selfhost/c99.drg emits byte identical text across two independent runs;
 *   4. every emitted translation unit is written to the output directory, where the CI
 *      step compiles it with -std=c99 -Wall -Wextra -Werror, so a unit that is not
 *      strict C99 fails the gate.
 *
 * Build with the quoted paths of the four emitted units:
 *
 *   gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_READER_UNIT='"/tmp/reader.c"' \
 *     -DDRG_CHECKER_UNIT='"/tmp/checker.c"' \
 *     -DDRG_WASM_UNIT='"/tmp/wasm.c"' \
 *     -DDRG_C99_UNIT='"/tmp/selfhost-c99.c"' \
 *     tests/conformance/run_selfhost_c99_c99.c -o /tmp/run_selfhost_c99_c99
 *
 * Run it with the repository root, an output directory, and the shared fixtures:
 *
 *   /tmp/run_selfhost_c99_c99 <repo-root> <out-dir> \
 *     tests/conformance/fixtures/pos-add.drg \
 *     tests/conformance/fixtures/pos-branch.drg \
 *     tests/conformance/fixtures/pos-call.drg
 *
 * The four units share the one linear memory page of include/drogen_rt.h, and a module
 * that carries string or bytes literals places a static data blob at byte offset 8 and
 * raises the bump heap base above it in its own init helper. selfhost/c99.drg is the one
 * unit of the four with such a blob, so the harness binds it first: the blob and the heap
 * base are then settled before the reader allocates the node table of the first input.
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

#ifndef DRG_C99_UNIT
#error "compile with -DDRG_C99_UNIT='\"path/to/selfhost-c99.c\"'"
#endif

#include DRG_READER_UNIT
#include DRG_CHECKER_UNIT
#include DRG_WASM_UNIT
#include DRG_C99_UNIT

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
#define sh_c99_bind drg_fn_sh_x002dc99_x002dbind
#define sh_c99_emit drg_fn_sh_x002dc99_x002demit

/* Linear memory layout of this harness. The reader arena grows upward from the bump
 * heap base, so the source buffer of the largest fixture sits far above it, and the two
 * output buffers stop below the function table of selfhost/c99.drg at 0xC000. */

#define SH_IN 32768
#define SH_WOUT 40960
#define SH_CAP 4096
#define SH_COUT 45056
#define SH_MAX_SOURCE 8192

static int drg_test_assertions = 0;
static unsigned char drg_file_buffer[SH_MAX_SOURCE];
static unsigned char sh_saved_unit[SH_CAP];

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

static void check_true(const char *label, int condition) {
  drg_test_assertions += 1;
  if (!condition) {
    fprintf(stderr, "FAIL: %s\n", label);
    exit(1);
  }
}

/* The inline cases mirror the SH_CASES table of tests/conformance/run_selfhost_stage2_c99.c,
 * so the strict C99 emitter is exercised on the same sources the WebAssembly emitter is. */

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
};

/* The file name of one emitted unit: the input name with every character that is not a
 * letter or a digit replaced by a dash, plus the .c extension. */
static void sh_unit_file(char *out, size_t cap, const char *name) {
  size_t i;
  size_t k = 0;
  for (i = 0; name[i] != '\0' && k + 3u < cap; i += 1) {
    unsigned char c = (unsigned char)name[i];
    int keep = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    out[k++] = keep ? (char)c : '-';
  }
  out[k] = '\0';
  strncat(out, ".c", cap - strlen(out) - 1u);
}

static void sh_write_unit(const char *dir, const char *name, const unsigned char *bytes,
                          size_t length) {
  char stem[256];
  char path[1024];
  FILE *file;
  sh_unit_file(stem, sizeof stem, name);
  if (snprintf(path, sizeof path, "%s/%s", dir, stem) >= (int)sizeof path) {
    fprintf(stderr, "FAIL: output path too long for %s\n", name);
    exit(1);
  }
  file = fopen(path, "wb");
  if (file == NULL) {
    fprintf(stderr, "FAIL: cannot write %s\n", path);
    exit(1);
  }
  if (length > 0u && fwrite(bytes, 1u, length, file) != length) {
    fclose(file);
    fprintf(stderr, "FAIL: cannot write %s\n", path);
    exit(1);
  }
  fclose(file);
}

static void run_case(const char *outdir, const char *name, const unsigned char *data,
                     size_t length) {
  int32_t read_status;
  int32_t check_status;
  int32_t wasm_length;
  int32_t c99_length;
  int32_t c99_again;

  if (length > SH_MAX_SOURCE) {
    fprintf(stderr, "FAIL: %s: source is larger than the input buffer\n", name);
    exit(1);
  }
  memcpy(&drg_mem[SH_IN], data, length);

  sh_read_init();
  read_status = sh_read_source(SH_IN, (int32_t)length);
  if (read_status != 0) {
    printf("%s|err|reader=%d|code=0\n", name, (int)read_status);
    check("reader status", (long)read_status, 0);
    return;
  }
  check("reader status", (long)read_status, 0);

  sh_check_bind(sh_node_table(), sh_root_head(), SH_IN);
  check_status = sh_check_module();
  if (check_status != 0) {
    printf("%s|reject|reader=0|code=%d|line=%d|col=%d\n", name, (int)check_status,
           (int)sh_check_diag_line(), (int)sh_check_diag_col());
    return;
  }

  sh_wasm_bind(sh_node_table(), sh_root_head(), SH_IN);
  wasm_length = sh_wasm_emit(SH_WOUT, SH_CAP);

  sh_c99_bind(sh_node_table(), sh_root_head(), SH_IN);
  c99_length = sh_c99_emit(SH_COUT, SH_CAP);
  if (c99_length > 0) {
    memcpy(sh_saved_unit, &drg_mem[SH_COUT], (size_t)c99_length);
  }
  c99_again = sh_c99_emit(SH_COUT, SH_CAP);

  /* Both emitters of the shared subset must make the same decision about every input. */
  check("the C99 emitter agrees with the WebAssembly emitter", wasm_length < 0 ? 1 : 0,
        c99_length < 0 ? 1 : 0);
  check("the strict C99 emitter is deterministic", (long)c99_again, (long)c99_length);
  if (c99_length > 0) {
    check_true("the strict C99 emitter is byte identical across two runs",
               memcmp(sh_saved_unit, &drg_mem[SH_COUT], (size_t)c99_length) == 0);
    sh_write_unit(outdir, name, &drg_mem[SH_COUT], (size_t)c99_length);
    printf("%s|accept|wasm=%d|c99=%d\n", name, (int)wasm_length, (int)c99_length);
  } else {
    printf("%s|unsupported|wasm=%d|c99=%d\n", name, (int)wasm_length, (int)c99_length);
  }
}

int main(int argc, char **argv) {
  const char *root;
  const char *outdir;
  int arg;
  size_t index;
  size_t count = 0u;
  if (argc < 3) {
    fprintf(stderr, "usage: %s <repo-root> <out-dir> [<relative-input>...]\n", argv[0]);
    return 2;
  }
  root = argv[1];
  outdir = argv[2];

  /* Settle the static data region and the bump heap base of selfhost/c99.drg before the
   * reader allocates its node table in the same linear memory. */
  check("unbound emit is refused", (long)sh_c99_emit(0, 0), -2);
  sh_c99_bind(0, 0, 0);

  for (arg = 3; arg < argc; arg += 1) {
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
      fprintf(stderr, "FAIL: input %s is empty or larger than the input buffer\n",
              argv[arg]);
      return 1;
    }
    run_case(outdir, argv[arg], drg_file_buffer, length);
    count += 1u;
  }
  for (index = 0; index < sizeof sh_cases / sizeof sh_cases[0]; index += 1) {
    run_case(outdir, sh_cases[index].name, (const unsigned char *)sh_cases[index].bytes,
             sh_cases[index].length);
    count += 1u;
  }
  fprintf(stderr, "C99 selfhost c99 harness: %d assertions, %lu inputs\n",
          drg_test_assertions, (unsigned long)count);
  return 0;
}
