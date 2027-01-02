/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Link directly against the ELF64 .o produced by `drogen build --target native`
 * for tests/conformance/native_elf64/native_demo.drg and print canonical outputs
 * for 3-way parity comparison against Wasm and C99. */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern uint8_t *drg_mem_base;
extern uint64_t drg_mem_size;
static uint8_t drg_mem_buf[65536];

extern int32_t drg_fn_add2(int32_t a, int32_t b);
extern int32_t drg_fn_safe_x002ddiv(int32_t a, int32_t b);
extern int32_t drg_fn_safe_x002drem(int32_t a, int32_t b);
extern int32_t drg_fn_shift_x002dmix(int32_t x, int32_t n);
extern int32_t drg_fn_sum_x002dto(int32_t n);
extern int32_t drg_fn_mem_x002droundtrip(int32_t addr, int32_t val);
extern uint32_t drg_fn_mem_x002dbyte(int32_t addr, uint32_t val);
extern int32_t drg_fn_point_x002ddot(int32_t p, int32_t x, int32_t y);
extern int32_t drg_fn_bump(int32_t delta);
extern int32_t drg_fn_via_x002dindirect(int32_t x);

void drg_native_trap(const char *msg) {
  fprintf(stderr, "drogen trap: %s\n", msg ? msg : "trap");
  exit(1);
}

int main(void) {
  drg_mem_base = drg_mem_buf;
  drg_mem_size = sizeof(drg_mem_buf);

  printf("%d\n", drg_fn_add2(17, 25));
  printf("%d\n", drg_fn_safe_x002ddiv(-43, 5));
  printf("%d\n", drg_fn_safe_x002drem(-2147483647 - 1, -1));
  printf("%d\n", drg_fn_shift_x002dmix(-16, 34));
  printf("%d\n", drg_fn_sum_x002dto(10));
  printf("%d\n", drg_fn_mem_x002droundtrip(64, -123456));
  printf("%u\n", drg_fn_mem_x002dbyte(80, 0x1ABu));
  printf("%d\n", drg_fn_point_x002ddot(128, 3, 4));
  printf("%d\n", drg_fn_bump(5));
  printf("%d\n", drg_fn_bump(7));
  printf("%d\n", drg_fn_via_x002dindirect(21));
  return 0;
}
