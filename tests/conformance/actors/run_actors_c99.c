/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Conformance and Wasm-parity harness for isolated-arena actors (#187).
 * Compiles strictly with -std=c99 -Wall -Wextra -Werror and zero OS/thread headers. */

#include <stdio.h>
#include <stdlib.h>

#ifndef DRG_UNIT
#error "DRG_UNIT must point at the emitted actors_demo.c unit"
#endif

#include DRG_UNIT

int main(void) {
  int32_t r;

  /* 1. Bounded channel FIFO + backpressure */
  drg_actor_reset(65536, 1024, 0, 1);
  r = drg_fn_demo_x002dchannel();
  printf("channel=%d\n", (int)r);
  printf("TRACE channel\n");
  drg_actor_trace_write(stdout);

  /* 2. Spawn, join (cached), stop terminal */
  drg_actor_reset(65536, 1024, 0, 1);
  r = drg_fn_demo_x002dspawn_x002djoin();
  printf("spawn_join=%d\n", (int)r);
  printf("TRACE spawn_join\n");
  drg_actor_trace_write(stdout);

  /* 3. Multi-actor yield + disjoint arenas (seed 0) */
  drg_actor_reset(65536, 1024, 0, 1);
  r = drg_fn_demo_x002dmulti_x002dyield();
  printf("multi_yield_s0=%d\n", (int)r);
  printf("TRACE multi_yield_s0\n");
  drg_actor_trace_write(stdout);

  /* 4. Multi-actor yield + seed rotation (seed 2) */
  drg_actor_reset(65536, 1024, 2, 1);
  r = drg_fn_demo_x002dmulti_x002dyield();
  printf("multi_yield_s2=%d\n", (int)r);
  printf("TRACE multi_yield_s2\n");
  drg_actor_trace_write(stdout);

  /* 5. Deterministic deadlock detection */
  drg_actor_reset(65536, 1024, 0, 1);
  r = drg_fn_demo_x002ddeadlock();
  printf("deadlock=%d\n", (int)r);
  printf("TRACE deadlock\n");
  drg_actor_trace_write(stdout);

  /* 6. Deterministic fuel exhaustion */
  drg_actor_reset(2, 1024, 0, 1);
  (void)drg_fn_demo_x002dmulti_x002dyield();
  printf("fuel_exhausted_last_err=%d\n", (int)drg_actor_state_g.last_err);

  /* 7. Resource limit (DRG_ACTOR_MAX_HANDLES = 16) */
  drg_actor_reset(65536, 1024, 0, 0);
  r = drg_fn_demo_x002dlimit();
  printf("limit=%d\n", (int)r);

  return 0;
}
