/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 builds of examples/crc32.drg and examples/mini_vm.drg
 * end-to-end.
 *
 * Build with the quoted paths of both emitted units:
 *
 *   clang -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_CRC32_UNIT='"/tmp/crc32.c"' -DDRG_VM_UNIT='"/tmp/mini_vm.c"' \
 *     tests/conformance/run_benchmarks_c99.c -o /tmp/run_benchmarks_c99
 *
 * Each emitted unit declares its functions static, so the harness includes the units
 * directly instead of linking them, and calls the generated functions by their emitted
 * drg_fn_ names. Hyphens are escaped by c99-safe-name, so crc32-range becomes
 * drg_fn_crc32_x002drange and vm-run becomes drg_fn_vm_x002drun.
 *
 * The same inputs and expected results are asserted in
 * tests/conformance/run_benchmarks_wasm.mjs, so the Wasm and C99 backends are pinned to
 * one behaviour for both benchmark programs of issue #83:
 *
 *   - crc32-range over the nine ASCII bytes "123456789" is the standard IEEE 802.3 test
 *     vector 0xCBF43926, and an empty range of length 0 is 0x00000000;
 *   - vm-run over the program for (2 + 3) * (10 - 4) is 30, and over the program for
 *     (7 * 6) + 0 is 42.
 *
 * The last line of stdout lists the results in order, and the Wasm harness prints the
 * same line, so the two backends can be diffed directly.
 */

#include "drogen_rt.h"

#include DRG_CRC32_UNIT
#include DRG_VM_UNIT

#include <stdio.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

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

#define DRG_CHECK_I32(actual, expected) \
  drg_check_i32(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#define DRG_CHECK_U32(actual, expected) \
  drg_check_u32(__LINE__, #actual, (uint32_t)(actual), (uint32_t)(expected))

/* The bytecode of (2 + 3) * (10 - 4): PUSH 2, PUSH 3, ADD, PUSH 10, PUSH 4, SUB, MUL, HALT. */
static const int32_t drg_vm_product_code[] = {1, 2, 1, 3, 2, 1, 10, 1, 4, 3, 4, 0};

/* The bytecode of (7 * 6) + 0: PUSH 7, PUSH 6, MUL, PUSH 0, ADD, HALT. */
static const int32_t drg_vm_sum_code[] = {1, 7, 1, 6, 4, 1, 0, 2, 0};

static void drg_vm_load(const int32_t *code, int cells, int32_t code_base) {
  int i;
  for (i = 0; i < cells; i += 1) {
    drg_fn_vm_x002dpoke(code_base + i * 4, code[i]);
  }
}

int main(void) {
  const char *message = "123456789";
  int i;
  uint32_t message_crc;
  uint32_t empty_crc;
  uint32_t one_step;
  int32_t product;
  int32_t sum;

  /* --- crc32.drg ------------------------------------------------------------------- */

  /* Lay the standard check message into linear memory one byte at a time. */
  for (i = 0; message[i] != '\0'; i += 1) {
    drg_fn_write_x002dbyte(i, (uint32_t)(unsigned char)message[i]);
  }

  /* The standard IEEE 802.3 test vector of the nine ASCII digits. */
  message_crc = drg_fn_crc32_x002drange(0, i);
  DRG_CHECK_U32(message_crc, 3421780262u);
  DRG_CHECK_U32(message_crc, 0xCBF43926u);

  /* An empty range never folds a byte, so the two 0xFFFFFFFF xors cancel out. */
  empty_crc = drg_fn_crc32_x002drange(0, 0);
  DRG_CHECK_U32(empty_crc, 0u);

  /* Folding the first byte of the message, 0x31, into the initial running value
   * 0xFFFFFFFF gives 0x7C231048. */
  one_step = drg_fn_crc32_x002dstep(4294967295u, 49u);
  DRG_CHECK_U32(one_step, 0x7C231048u);

  /* --- mini_vm.drg ----------------------------------------------------------------- */

  /* The stack of every program lives above the bytecode, at the offset the caller
   * chooses. */
  drg_vm_load(drg_vm_product_code,
              (int)(sizeof(drg_vm_product_code) / sizeof(drg_vm_product_code[0])), 0);
  product = drg_fn_vm_x002drun(0, 256);
  DRG_CHECK_I32(product, 30);

  drg_vm_load(drg_vm_sum_code,
              (int)(sizeof(drg_vm_sum_code) / sizeof(drg_vm_sum_code[0])), 0);
  sum = drg_fn_vm_x002drun(0, 256);
  DRG_CHECK_I32(sum, 42);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 benchmark exec tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 benchmark exec tests passed: %d assertions\n", drg_test_assertions);
  printf("results: %u %u %u %d %d\n", (unsigned)message_crc, (unsigned)empty_crc,
         (unsigned)one_step, (int)product, (int)sum);
  return 0;
}
