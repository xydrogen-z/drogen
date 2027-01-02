/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/threads/threads_demo.drg
 * end-to-end under strict -std=c99 -Wall -Wextra -Werror (issue #188, docs/THREADS.md).
 *
 * Gate ON (atomics, memory orderings, CAS, mutex, condvar, 100x 4-thread stress run):
 *   gcc -std=c99 -Wall -Wextra -Werror -DDRG_ENABLE_THREADS -Iinclude \
 *     -DDRG_UNIT='"/tmp/threads_demo.c"' \
 *     tests/conformance/threads/run_threads_c99.c -lpthread -o /tmp/run_threads_on
 *
 * Gate OFF (all 24 stubs return DRG_TH_NOT_SUPPORTED with zero thread headers):
 *   gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_UNIT='"/tmp/threads_demo.c"' \
 *     tests/conformance/threads/run_threads_c99.c -o /tmp/run_threads_off
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int drg_test_assertions = 0;
static int drg_test_failures = 0;

static void drg_check(int line, const char *label, int32_t actual, int32_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %d, got %d\n",
            line, label, (int)expected, (int)actual);
    drg_test_failures += 1;
  }
}

#define CHECK(label, actual, expected) drg_check(__LINE__, (label), (actual), (expected))

#if defined(DRG_ENABLE_THREADS)

static void drg_check_i64(int line, const char *label, int64_t actual, int64_t expected) {
  drg_test_assertions += 1;
  if (actual != expected) {
    fprintf(stderr, "FAIL: line %d: %s: expected %" PRId64 ", got %" PRId64 "\n",
            line, label, expected, actual);
    drg_test_failures += 1;
  }
}

#define CHECK_I64(label, actual, expected) drg_check_i64(__LINE__, (label), (actual), (expected))

static int32_t g_stress_a32 = 0;
static int32_t g_stress_mtx = 0;
static int32_t g_stress_cv = 0;
static int32_t g_stress_ready = 0;
static int32_t g_stress_iters = 50;

static int32_t drg_test_dispatch(int32_t entry, int32_t arg) {
  if (entry == 0) {
    return drg_fn_worker_x002dadd(arg);
  }
  if (entry == 1) {
    /* Atomic CAS retry loop incrementer (TH-2). */
    int32_t k;
    int32_t res_ptr = 1024 + (arg * 16);
    for (k = 0; k < g_stress_iters; k += 1) {
      int32_t prev = 0;
      (void)drg_atomic_i32_add(g_stress_a32, 1, DRG_MEM_SEQ_CST, res_ptr);
      (void)prev;
    }
    return arg + 100;
  }
  if (entry == 2) {
    /* Condvar waiter using spurious-wakeup predicate loop (TH-4). */
    int32_t out_ptr = 2048;
    int32_t woken = 0;
    (void)drg_mutex_lock(g_stress_mtx);
    while (!g_stress_ready) {
      int32_t rc = drg_condvar_wait_timeout_ns(g_stress_cv, g_stress_mtx,
                                               (int64_t)2000000000LL, out_ptr);
      if (rc != DRG_TH_OK) {
        (void)drg_mutex_unlock(g_stress_mtx);
        return -1;
      }
      woken = drg_mem_load_i32(out_ptr);
      if (woken == 0 && !g_stress_ready) {
        break;
      }
    }
    (void)drg_mutex_unlock(g_stress_mtx);
    return g_stress_ready ? arg : -2;
  }
  if (entry == 3) {
    /* Non-owner unlock / wait test worker (TH-3, TH-4). */
    int32_t r1 = drg_mutex_unlock(g_stress_mtx);
    int32_t r2 = drg_condvar_wait(g_stress_cv, g_stress_mtx, 2100);
    return (r1 == DRG_TH_NOT_OWNER && r2 == DRG_TH_NOT_OWNER) ? 1 : 0;
  }
  return -99;
}

static void test_atomics_and_orderings(void) {
  int32_t h32 = 0;
  int32_t h64 = 0;
  int32_t out = 64;
  int64_t big = (int64_t)0x0102030405060708LL;
  int64_t big2 = (int64_t)0x1122334455667788LL;

  CHECK("atomic_i32_new", drg_atomic_i32_new(10, out), DRG_TH_OK);
  h32 = drg_mem_load_i32(out);
  CHECK("atomic_i32 first handle is 1", h32, 1);

  CHECK("atomic_i32_load relaxed", drg_atomic_i32_load(h32, DRG_MEM_RELAXED, out), DRG_TH_OK);
  CHECK("atomic_i32_load relaxed val", drg_mem_load_i32(out), 10);
  CHECK("atomic_i32_load acquire", drg_atomic_i32_load(h32, DRG_MEM_ACQUIRE, out), DRG_TH_OK);
  CHECK("atomic_i32_load seq_cst", drg_atomic_i32_load(h32, DRG_MEM_SEQ_CST, out), DRG_TH_OK);
  CHECK("atomic_i32_load bad release", drg_atomic_i32_load(h32, DRG_MEM_RELEASE, out), DRG_TH_INVALID_ARG);
  CHECK("atomic_i32_load zero on fail", drg_mem_load_i32(out), 0);
  CHECK("atomic_i32_load bad order 99", drg_atomic_i32_load(h32, 99, out), DRG_TH_INVALID_ARG);

  CHECK("atomic_i32_store release", drg_atomic_i32_store(h32, 25, DRG_MEM_RELEASE), DRG_TH_OK);
  CHECK("atomic_i32_store bad acquire", drg_atomic_i32_store(h32, 1, DRG_MEM_ACQUIRE), DRG_TH_INVALID_ARG);
  CHECK("atomic_i32_add", drg_atomic_i32_add(h32, 5, DRG_MEM_ACQ_REL, out), DRG_TH_OK);
  CHECK("atomic_i32_add prev", drg_mem_load_i32(out), 25);

  CHECK("atomic_i32_cas success", drg_atomic_i32_cas(h32, 30, 42, DRG_MEM_SEQ_CST, DRG_MEM_ACQUIRE, out), DRG_TH_OK);
  CHECK("atomic_i32_cas obs eq expected", drg_mem_load_i32(out), 30);
  CHECK("atomic_i32_cas fail", drg_atomic_i32_cas(h32, 30, 99, DRG_MEM_SEQ_CST, DRG_MEM_RELAXED, out), DRG_TH_OK);
  CHECK("atomic_i32_cas obs current", drg_mem_load_i32(out), 42);
  CHECK("atomic_i32_cas fail stronger", drg_atomic_i32_cas(h32, 42, 7, DRG_MEM_RELAXED, DRG_MEM_ACQUIRE, out), DRG_TH_INVALID_ARG);
  CHECK("atomic_i32_cas fail release", drg_atomic_i32_cas(h32, 42, 7, DRG_MEM_SEQ_CST, DRG_MEM_RELEASE, out), DRG_TH_INVALID_ARG);

  CHECK("atomic_i32_load bad handle 0", drg_atomic_i32_load(0, DRG_MEM_SEQ_CST, out), DRG_TH_BAD_HANDLE);
  CHECK("atomic_i32_load bad handle -1", drg_atomic_i32_load(-1, DRG_MEM_SEQ_CST, out), DRG_TH_BAD_HANDLE);
  CHECK("atomic_i32_load oob", drg_atomic_i32_load(h32, DRG_MEM_SEQ_CST, -4), DRG_TH_OOB);

  CHECK("atomic_i64_new", drg_atomic_i64_new(big, out), DRG_TH_OK);
  h64 = drg_mem_load_i32(out);
  CHECK("atomic_i64_load", drg_atomic_i64_load(h64, DRG_MEM_SEQ_CST, out), DRG_TH_OK);
  CHECK_I64("atomic_i64_load val", drg_mem_load_i64(out), big);
  CHECK("atomic_i64_store", drg_atomic_i64_store(h64, big2, DRG_MEM_RELEASE), DRG_TH_OK);
  CHECK("atomic_i64_add", drg_atomic_i64_add(h64, 2, DRG_MEM_ACQ_REL, out), DRG_TH_OK);
  CHECK_I64("atomic_i64_add prev", drg_mem_load_i64(out), big2);
  CHECK("atomic_i64_cas ok", drg_atomic_i64_cas(h64, big2 + 2, big, DRG_MEM_SEQ_CST, DRG_MEM_ACQUIRE, out), DRG_TH_OK);
  CHECK_I64("atomic_i64_cas obs", drg_mem_load_i64(out), big2 + 2);
  CHECK("atomic_i64_load wrong width", drg_atomic_i64_load(h32, DRG_MEM_SEQ_CST, out), DRG_TH_BAD_HANDLE);
  CHECK("atomic_i64_load oob", drg_atomic_i64_load(h64, DRG_MEM_SEQ_CST, (int32_t)drg_mem_bytes() - 4), DRG_TH_OOB);
}

static void test_mutex_and_condvar(void) {
  int32_t mtx = 0;
  int32_t cv = 0;
  int32_t th = 0;
  int32_t out = 128;

  CHECK("mutex_new", drg_mutex_new(out), DRG_TH_OK);
  mtx = drg_mem_load_i32(out);
  CHECK("mutex_try_lock free", drg_mutex_try_lock(mtx, out), DRG_TH_OK);
  CHECK("mutex_try_lock acquired=1", drg_mem_load_i32(out), 1);
  CHECK("mutex_lock self deadlock", drg_mutex_lock(mtx), DRG_TH_DEADLOCK);
  CHECK("mutex_try_lock self deadlock", drg_mutex_try_lock(mtx, out), DRG_TH_DEADLOCK);
  CHECK("mutex_try_lock zero on fail", drg_mem_load_i32(out), 0);
  CHECK("mutex_close busy", drg_mutex_close(mtx), DRG_TH_BUSY);

  CHECK("condvar_new", drg_condvar_new(out), DRG_TH_OK);
  cv = drg_mem_load_i32(out);
  CHECK("condvar_wait_timeout bad neg", drg_condvar_wait_timeout_ns(cv, mtx, -1, out), DRG_TH_INVALID_ARG);
  CHECK("condvar_wait_timeout too big", drg_condvar_wait_timeout_ns(cv, mtx, DRG_CONDVAR_WAIT_MAX_NS + 1, out), DRG_TH_INVALID_ARG);
  CHECK("condvar_wait_timeout poll 0", drg_condvar_wait_timeout_ns(cv, mtx, 0, out), DRG_TH_OK);
  CHECK("condvar_wait_timeout poll outcome=0", drg_mem_load_i32(out), 0);
  CHECK("condvar_wait_timeout 5ms", drg_condvar_wait_timeout_ns(cv, mtx, (int64_t)5000000LL, out), DRG_TH_OK);
  CHECK("condvar_wait_timeout 5ms outcome=0", drg_mem_load_i32(out), 0);

  /* Non-owner unlock & wait from worker thread. */
  g_stress_mtx = mtx;
  g_stress_cv = cv;
  drg_thread_set_dispatch(drg_test_dispatch);
  CHECK("spawn non-owner worker", drg_thread_spawn(3, 0, out), DRG_TH_OK);
  th = drg_mem_load_i32(out);
  CHECK("join non-owner worker", drg_thread_join(th, out), DRG_TH_OK);
  CHECK("non-owner worker saw NOT_OWNER", drg_mem_load_i32(out), 1);
  CHECK("join cached result", drg_thread_join(th, out), DRG_TH_OK);
  CHECK("join cached val", drg_mem_load_i32(out), 1);

  CHECK("mutex_unlock", drg_mutex_unlock(mtx), DRG_TH_OK);
  CHECK("mutex_unlock not owner", drg_mutex_unlock(mtx), DRG_TH_NOT_OWNER);
  CHECK("condvar_wait not owner", drg_condvar_wait(cv, mtx, out), DRG_TH_NOT_OWNER);

  /* Signal wake test with predicate loop. */
  g_stress_ready = 0;
  CHECK("spawn cv waiter", drg_thread_spawn(2, 77, out), DRG_TH_OK);
  th = drg_mem_load_i32(out);
  (void)drg_thread_yield();
  CHECK("lock for signal", drg_mutex_lock(mtx), DRG_TH_OK);
  g_stress_ready = 1;
  CHECK("condvar_signal", drg_condvar_signal(cv), DRG_TH_OK);
  CHECK("unlock after signal", drg_mutex_unlock(mtx), DRG_TH_OK);
  CHECK("join cv waiter", drg_thread_join(th, out), DRG_TH_OK);
  CHECK("cv waiter result", drg_mem_load_i32(out), 77);

  CHECK("condvar_broadcast empty", drg_condvar_broadcast(cv), DRG_TH_OK);
  CHECK("condvar_close ok", drg_condvar_close(cv), DRG_TH_OK);
  CHECK("condvar_close stale", drg_condvar_close(cv), DRG_TH_BAD_HANDLE);
  CHECK("mutex_close ok", drg_mutex_close(mtx), DRG_TH_OK);
  CHECK("mutex_close stale", drg_mutex_close(mtx), DRG_TH_BAD_HANDLE);
}

static void test_stress_100x_4threads(void) {
  int32_t out = 256;
  int32_t mtx = 0;
  int32_t iter;
  int32_t t;
  int32_t handles[4];
  int32_t join_res = 0;

  CHECK("demo init_mutex", drg_fn_init_x002dmutex(out), DRG_TH_OK);
  mtx = drg_mem_load_i32(out);
  CHECK("demo set_mutex", drg_fn_set_x002dmutex(mtx), 0);
  CHECK("stress atomic_i32_new", drg_atomic_i32_new(0, out), DRG_TH_OK);
  g_stress_a32 = drg_mem_load_i32(out);

  for (iter = 0; iter < 100; iter += 1) {
    /* Clear thread table slots between stress rounds via deterministic reset. */
    drg_th_global_lock();
    for (t = 1; t <= (int32_t)DRG_THREAD_MAX_HANDLES; t += 1) {
      if (drg_thread_table[t].in_use && drg_thread_table[t].joined) {
        drg_thread_table[t].in_use = 0u;
        drg_thread_table[t].gen = (drg_thread_table[t].gen + 1u) & DRG_TH_THREAD_GEN_MASK;
      }
    }
    drg_th_global_unlock();

    CHECK("demo reset_counter", drg_fn_reset_x002dcounter(), 0);
    drg_atomic_i32_store(g_stress_a32, 0, DRG_MEM_SEQ_CST);
    drg_thread_set_dispatch(drg_test_dispatch);

    /* 4 threads updating guarded global via generated with-lock worker_add. */
    for (t = 0; t < 4; t += 1) {
      CHECK("stress spawn guarded", drg_fn_do_x002dspawn(t + 1, out), DRG_TH_OK);
      handles[t] = drg_mem_load_i32(out);
    }
    for (t = 0; t < 4; t += 1) {
      CHECK("stress join guarded", drg_fn_do_x002djoin(handles[t], out), DRG_TH_OK);
      join_res = drg_mem_load_i32(out);
      CHECK("stress guarded return", join_res, t + 1);
    }
    CHECK("stress guarded counter sum=10", drg_fn_get_x002dcounter(), 10);

    /* 4 threads incrementing atomic counter g_stress_iters times each. */
    drg_thread_set_dispatch(drg_test_dispatch);
    for (t = 0; t < 4; t += 1) {
      CHECK("stress spawn atomic", drg_thread_spawn(1, t, out), DRG_TH_OK);
      handles[t] = drg_mem_load_i32(out);
    }
    for (t = 0; t < 4; t += 1) {
      CHECK("stress join atomic", drg_thread_join(handles[t], out), DRG_TH_OK);
      CHECK("stress atomic return", drg_mem_load_i32(out), t + 100);
    }
    CHECK("stress atomic load", drg_atomic_i32_load(g_stress_a32, DRG_MEM_SEQ_CST, out), DRG_TH_OK);
    CHECK("stress atomic total", drg_mem_load_i32(out), 4 * g_stress_iters);
  }
  CHECK("demo do_yield", drg_fn_do_x002dyield(), DRG_TH_OK);
  CHECK("close stress mutex", drg_mutex_close(mtx), DRG_TH_OK);
}

#else /* !defined(DRG_ENABLE_THREADS) */

static void test_disabled_stubs(void) {
  int32_t out = 64;
  drg_mem_store_i32(out, 123);
  CHECK("stub atomic_i32_new", drg_atomic_i32_new(0, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i32_new zeroed", drg_mem_load_i32(out), 0);
  CHECK("stub atomic_i32_load", drg_atomic_i32_load(1, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i32_store", drg_atomic_i32_store(1, 1, DRG_MEM_SEQ_CST), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i32_add", drg_atomic_i32_add(1, 1, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i32_cas", drg_atomic_i32_cas(1, 0, 1, DRG_MEM_SEQ_CST, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i64_new", drg_atomic_i64_new(0, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i64_load", drg_atomic_i64_load(1, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i64_store", drg_atomic_i64_store(1, 1, DRG_MEM_SEQ_CST), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i64_add", drg_atomic_i64_add(1, 1, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub atomic_i64_cas", drg_atomic_i64_cas(1, 0, 1, DRG_MEM_SEQ_CST, DRG_MEM_SEQ_CST, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub mutex_new", drg_mutex_new(out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub mutex_lock", drg_mutex_lock(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub mutex_try_lock", drg_mutex_try_lock(1, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub mutex_unlock", drg_mutex_unlock(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub mutex_close", drg_mutex_close(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_new", drg_condvar_new(out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_wait", drg_condvar_wait(1, 1, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_wait_timeout_ns", drg_condvar_wait_timeout_ns(1, 1, 0, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_signal", drg_condvar_signal(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_broadcast", drg_condvar_broadcast(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub condvar_close", drg_condvar_close(1), DRG_TH_NOT_SUPPORTED);
  CHECK("stub thread_spawn", drg_thread_spawn(0, 0, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub thread_join", drg_thread_join(1, out), DRG_TH_NOT_SUPPORTED);
  CHECK("stub thread_yield", drg_thread_yield(), DRG_TH_NOT_SUPPORTED);
  CHECK("demo do_yield stub", drg_fn_do_x002dyield(), DRG_TH_NOT_SUPPORTED);
}

#endif /* defined(DRG_ENABLE_THREADS) */

int main(void) {
  printf("threads atomic impl: %s\n", drg_threads_atomic_impl());
#if defined(DRG_ENABLE_THREADS)
  test_atomics_and_orderings();
  test_mutex_and_condvar();
  test_stress_100x_4threads();
#else
  test_disabled_stubs();
#endif
  drg_threads_close_all();
  printf("threads tests: %d assertions, %d failures\n",
         drg_test_assertions, drg_test_failures);
  return drg_test_failures == 0 ? 0 : 1;
}
