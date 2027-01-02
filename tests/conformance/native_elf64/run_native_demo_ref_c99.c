/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* C99 reference driver for tests/conformance/native_elf64/native_demo.drg. */

#include "drogen_rt.h"
#include DRG_UNIT
#include <stdio.h>

int main(void) {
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
