/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/os_runtime/os_runtime_demo.drg
 * end-to-end under strict -std=c99 -Wall -Wextra -Werror (issue #186, docs/OS_RUNTIME.md).
 *
 * Gate ON (clocks, sleep, spawn, wait, kill, close, streams, signals, error mapping):
 *   gcc -std=c99 -Wall -Wextra -Werror -DDRG_ENABLE_OS -Iinclude \
 *     -DDRG_UNIT='"/tmp/os_runtime_demo.c"' \
 *     tests/conformance/os_runtime/run_os_runtime_c99.c -o /tmp/run_os_runtime_on
 *
 * Gate OFF (all 13 stubs return DRG_OS_NOT_SUPPORTED with zero OS headers):
 *   gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_UNIT='"/tmp/os_runtime_demo.c"' \
 *     tests/conformance/os_runtime/run_os_runtime_c99.c -o /tmp/run_os_runtime_off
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

#define DRG_CHECK_I32(actual, expected) \
  drg_check(__LINE__, #actual, (int32_t)(actual), (int32_t)(expected))

#if defined(DRG_ENABLE_OS)
static void drg_check_true(int line, const char *label, int cond) {
  drg_test_assertions += 1;
  if (!cond) {
    fprintf(stderr, "FAIL: line %d: %s: condition was false\n", line, label);
    drg_test_failures += 1;
  }
}

#define DRG_CHECK_TRUE(cond) \
  drg_check_true(__LINE__, #cond, (cond) ? 1 : 0)

static void drg_put_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_fn_mem_x002dput_x002dbyte(ptr + 0, u & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 1, (u >> 8) & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 2, (u >> 16) & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 3, (u >> 24) & 0xFFu);
}

static int32_t drg_get_i32_le(int32_t ptr) {
  return drg_fn_mem_x002dget_x002di32(ptr);
}

static uint64_t drg_get_u64_le(int32_t ptr) {
  uint32_t lo = (uint32_t)drg_get_i32_le(ptr);
  uint32_t hi = (uint32_t)drg_get_i32_le(ptr + 4);
  return ((uint64_t)hi << 32) | (uint64_t)lo;
}

static void drg_put_bytes(int32_t ptr, const char *s, int32_t len) {
  int32_t i;
  for (i = 0; i < len; i += 1) {
    drg_fn_mem_x002dput_x002dbyte(ptr + i, (uint32_t)(unsigned char)s[i]);
  }
}

static void drg_put_entry(int32_t arr_ptr, int32_t idx, int32_t ptr, int32_t len) {
  drg_put_i32_le(arr_ptr + idx * 8, ptr);
  drg_put_i32_le(arr_ptr + idx * 8 + 4, len);
}

static void test_gate_on(void) {
  int32_t res = drg_fn_mem_x002dalloc(32);
  int32_t buf = drg_fn_mem_x002dalloc(256);
  int32_t cnt = drg_fn_mem_x002dalloc(8);
  int32_t pbuf = drg_fn_mem_x002dalloc(64);
  int32_t argv_arr = drg_fn_mem_x002dalloc(64);
  int32_t env_arr = drg_fn_mem_x002dalloc(64);
  uint64_t t0;
  uint64_t t1;
  int64_t w0_sec;
  int64_t w1_sec;
  uint32_t w0_nsec;
  int32_t oob_ptr = (int32_t)drg_mem_bytes() + 16;

  /* OS-1: monotonic clock and sleep bounds */
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dmonotonic_x002dns(res), DRG_OS_OK);
  t0 = drg_get_u64_le(res);
  DRG_CHECK_I32(drg_fn_op_x002dsleep_x002dns(0), DRG_OS_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsleep_x002dns(-1), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsleep_x002dns(DRG_SLEEP_MAX_NS + 1), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsleep_x002dns(2000000LL), DRG_OS_OK);
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dmonotonic_x002dns(res), DRG_OS_OK);
  t1 = drg_get_u64_le(res);
  DRG_CHECK_TRUE(t1 >= t0);
  DRG_CHECK_TRUE((t1 - t0) >= 1000000ULL);
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dmonotonic_x002dns(oob_ptr), DRG_OS_OOB);

  /* OS-2: wall clock record shape */
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dwall_x002dutc(res), DRG_OS_OK);
  w0_sec = (int64_t)drg_get_u64_le(res);
  w0_nsec = (uint32_t)drg_get_i32_le(res + 8);
  DRG_CHECK_TRUE(w0_nsec <= 999999999u);
  DRG_CHECK_I32(drg_get_i32_le(res + 12), 0);
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dwall_x002dutc(res), DRG_OS_OK);
  w1_sec = (int64_t)drg_get_u64_le(res);
  DRG_CHECK_TRUE(w1_sec >= w0_sec);
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dwall_x002dutc(oob_ptr), DRG_OS_OOB);

  /* OS-6: signal subscription and poll validation */
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_KILL), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_NONE), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dunwatch(DRG_SIG_USR1), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 0, cnt), DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 100000, cnt), DRG_OS_OOB);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 4, oob_ptr), DRG_OS_OOB);

#if !defined(_WIN32)
  /* POSIX signal watch -> raise -> poll once -> poll empty -> unwatch */
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_USR1), DRG_OS_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_USR1), DRG_OS_OK);
  DRG_CHECK_I32(raise(SIGUSR1), 0);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 4, cnt), DRG_OS_OK);
  DRG_CHECK_I32(drg_get_i32_le(cnt), 1);
  DRG_CHECK_I32(drg_get_i32_le(buf), DRG_SIG_USR1);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 4, cnt), DRG_OS_OK);
  DRG_CHECK_I32(drg_get_i32_le(cnt), 0);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dunwatch(DRG_SIG_USR1), DRG_OS_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dunwatch(DRG_SIG_USR1), DRG_OS_INVALID_ARG);
#else
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_PIPE), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_USR1), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_USR2), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_INT), DRG_OS_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dunwatch(DRG_SIG_INT), DRG_OS_OK);
#endif

  /* OS-7: bad handles and spawn argument validation */
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(0), DRG_OS_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(-1), DRG_OS_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dkill(0, DRG_SIG_NONE), DRG_OS_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(0, 0, res), DRG_OS_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, 0, argv_arr, 8, env_arr, 0, 0, res),
                DRG_OS_INVALID_ARG);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);
  {
    const char *missing = "/drg/no/such/program";
    int32_t mlen = (int32_t)strlen(missing);
    drg_put_bytes(pbuf, missing, mlen);
    drg_put_entry(argv_arr, 0, pbuf, mlen);
    /* Reserved stream disposition bit (3) and high reserved bit */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 8, env_arr, 0, 3, res),
                  DRG_OS_INVALID_ARG);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 8, env_arr, 0, 0x40, res),
                  DRG_OS_INVALID_ARG);
    /* Empty argv / odd argv length / OOB path */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 0, env_arr, 0, 0, res),
                  DRG_OS_INVALID_ARG);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 5, env_arr, 0, 0, res),
                  DRG_OS_INVALID_ARG);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(oob_ptr, 4, argv_arr, 8, env_arr, 0, 0, res),
                  DRG_OS_OOB);
    /* Embedded NUL in path */
    drg_fn_mem_x002dput_x002dbyte(pbuf + 2, 0u);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 8, env_arr, 0, 0, res),
                  DRG_OS_INVALID_ARG);
    drg_put_bytes(pbuf, missing, mlen);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, mlen, argv_arr, 8, env_arr, 0, 0, res),
                  DRG_OS_NOT_FOUND);
    DRG_CHECK_I32(drg_get_i32_le(res), 0);
  }

#if !defined(_WIN32)
  /* OS-3: spawn child, capture stdout via fs-read, verify exit code and close */
  {
    int32_t abuf = drg_fn_mem_x002dalloc(128);
    const char *sh = "/bin/sh";
    const char *flag_c = "-c";
    const char *cmd = "printf 'hello-186'; exit 42";
    int32_t sh_len = (int32_t)strlen(sh);
    int32_t fc_len = (int32_t)strlen(flag_c);
    int32_t cmd_len = (int32_t)strlen(cmd);
    int32_t flags = (DRG_STREAM_PIPE << DRG_STDOUT_SHIFT);
    int32_t h;
    int32_t out_fd;
    int32_t out_fd2;
    int32_t got = 0;
    int32_t total = 0;
    char captured[64];

    drg_put_bytes(pbuf, sh, sh_len);
    drg_put_bytes(abuf, flag_c, fc_len);
    drg_put_bytes(abuf + 16, cmd, cmd_len);
    drg_put_entry(argv_arr, 0, pbuf, sh_len);
    drg_put_entry(argv_arr, 1, abuf, fc_len);
    drg_put_entry(argv_arr, 2, abuf + 16, cmd_len);

    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, sh_len, argv_arr, 24, env_arr, 0, flags, res),
                  DRG_OS_OK);
    h = drg_get_i32_le(res);
    DRG_CHECK_TRUE(h > 0);
    /* Non-pipe stream returns DRG_OS_INVALID_ARG while running */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdin(h, res), DRG_OS_INVALID_ARG);
    /* Pipe stream returns same descriptor word on repeated calls */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdout(h, res), DRG_OS_OK);
    out_fd = drg_get_i32_le(res);
    DRG_CHECK_TRUE(out_fd > 0);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdout(h, res), DRG_OS_OK);
    out_fd2 = drg_get_i32_le(res);
    DRG_CHECK_I32(out_fd2, out_fd);

    memset(captured, 0, sizeof(captured));
    while (total < (int32_t)sizeof(captured) - 1) {
      int32_t rrc = drg_fn_op_x002dfs_x002dread(out_fd, buf, 64, res);
      DRG_CHECK_I32(rrc, 0);
      got = drg_get_i32_le(res);
      if (got <= 0) {
        break;
      }
      {
        int32_t k;
        for (k = 0; k < got && total < (int32_t)sizeof(captured) - 1; k += 1) {
          captured[total] = (char)drg_fn_mem_x002dget_x002dbyte(buf + k);
          total += 1;
        }
      }
    }
    DRG_CHECK_TRUE(total == 9 && memcmp(captured, "hello-186", 9) == 0);
    DRG_CHECK_I32(drg_fn_op_x002dfs_x002dclose(out_fd), 0);

    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 5000000000LL, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_get_i32_le(res), DRG_EXIT_EXITED);
    DRG_CHECK_I32(drg_get_i32_le(res + 4), 42);
    DRG_CHECK_I32(drg_get_i32_le(res + 8), 0);
    /* Cached exit record repeats on second wait */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 0, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_get_i32_le(res), DRG_EXIT_EXITED);
    DRG_CHECK_I32(drg_get_i32_le(res + 4), 42);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dkill(h, DRG_SIG_KILL), DRG_OS_BAD_HANDLE);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(h), DRG_OS_OK);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(h), DRG_OS_BAD_HANDLE);
  }

  /* OS-4: explicit environment (empty vs set) */
  {
    int32_t abuf = drg_fn_mem_x002dalloc(128);
    int32_t ebuf = drg_fn_mem_x002dalloc(128);
    const char *sh = "/bin/sh";
    const char *flag_c = "-c";
    const char *cmd = "printf '%s' \"${DRG_TEST_VAR:-}\"";
    const char *ev = "DRG_TEST_VAR=ok186";
    int32_t sh_len = (int32_t)strlen(sh);
    int32_t fc_len = (int32_t)strlen(flag_c);
    int32_t cmd_len = (int32_t)strlen(cmd);
    int32_t ev_len = (int32_t)strlen(ev);
    int32_t flags = (DRG_STREAM_PIPE << DRG_STDOUT_SHIFT);
    int32_t h;
    int32_t out_fd;
    int32_t total;
    char captured[64];

    drg_put_bytes(pbuf, sh, sh_len);
    drg_put_bytes(abuf, flag_c, fc_len);
    drg_put_bytes(abuf + 16, cmd, cmd_len);
    drg_put_bytes(ebuf, ev, ev_len);
    drg_put_entry(argv_arr, 0, pbuf, sh_len);
    drg_put_entry(argv_arr, 1, abuf, fc_len);
    drg_put_entry(argv_arr, 2, abuf + 16, cmd_len);
    drg_put_entry(env_arr, 0, ebuf, ev_len);

    /* Empty env */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, sh_len, argv_arr, 24, env_arr, 0, flags, res),
                  DRG_OS_OK);
    h = drg_get_i32_le(res);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdout(h, res), DRG_OS_OK);
    out_fd = drg_get_i32_le(res);
    DRG_CHECK_I32(drg_fn_op_x002dfs_x002dread(out_fd, buf, 64, res), 0);
    DRG_CHECK_I32(drg_get_i32_le(res), 0);
    DRG_CHECK_I32(drg_fn_op_x002dfs_x002dclose(out_fd), 0);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 5000000000LL, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(h), DRG_OS_OK);

    /* Set env */
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, sh_len, argv_arr, 24, env_arr, 8, flags, res),
                  DRG_OS_OK);
    h = drg_get_i32_le(res);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdout(h, res), DRG_OS_OK);
    out_fd = drg_get_i32_le(res);
    total = 0;
    memset(captured, 0, sizeof(captured));
    while (total < (int32_t)sizeof(captured) - 1) {
      int32_t got;
      DRG_CHECK_I32(drg_fn_op_x002dfs_x002dread(out_fd, buf, 64, res), 0);
      got = drg_get_i32_le(res);
      if (got <= 0) {
        break;
      }
      {
        int32_t k;
        for (k = 0; k < got && total < (int32_t)sizeof(captured) - 1; k += 1) {
          captured[total] = (char)drg_fn_mem_x002dget_x002dbyte(buf + k);
          total += 1;
        }
      }
    }
    DRG_CHECK_TRUE(total == 5 && memcmp(captured, "ok186", 5) == 0);
    DRG_CHECK_I32(drg_fn_op_x002dfs_x002dclose(out_fd), 0);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 5000000000LL, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(h), DRG_OS_OK);
  }

  /* OS-5: timeout poll, positive deadline timeout, and kill */
  {
    int32_t abuf = drg_fn_mem_x002dalloc(128);
    const char *sh = "/bin/sh";
    const char *flag_c = "-c";
    const char *cmd = "cat";
    int32_t sh_len = (int32_t)strlen(sh);
    int32_t fc_len = (int32_t)strlen(flag_c);
    int32_t cmd_len = (int32_t)strlen(cmd);
    int32_t flags = (DRG_STREAM_PIPE << DRG_STDIN_SHIFT);
    int32_t h;
    int32_t in_fd;

    drg_put_bytes(pbuf, sh, sh_len);
    drg_put_bytes(abuf, flag_c, fc_len);
    drg_put_bytes(abuf + 16, cmd, cmd_len);
    drg_put_entry(argv_arr, 0, pbuf, sh_len);
    drg_put_entry(argv_arr, 1, abuf, fc_len);
    drg_put_entry(argv_arr, 2, abuf + 16, cmd_len);

    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(pbuf, sh_len, argv_arr, 24, env_arr, 0, flags, res),
                  DRG_OS_OK);
    h = drg_get_i32_le(res);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdin(h, res), DRG_OS_OK);
    in_fd = drg_get_i32_le(res);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 0, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_get_i32_le(res), DRG_EXIT_TIMED_OUT);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 20000000LL, res), DRG_OS_OK);
    DRG_CHECK_I32(drg_get_i32_le(res), DRG_EXIT_TIMED_OUT);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dkill(h, DRG_SIG_KILL), DRG_OS_OK);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 5000000000LL, res), DRG_OS_OK);
    {
      int32_t tag = drg_get_i32_le(res);
      int32_t val = drg_get_i32_le(res + 4);
      DRG_CHECK_TRUE(tag == DRG_EXIT_SIGNALED || tag == DRG_EXIT_EXITED);
      DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(h, 0, res), DRG_OS_OK);
      DRG_CHECK_I32(drg_get_i32_le(res), tag);
      DRG_CHECK_I32(drg_get_i32_le(res + 4), val);
    }
    DRG_CHECK_I32(drg_fn_op_x002dfs_x002dclose(in_fd), 0);
    DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(h), DRG_OS_OK);
  }
#endif
}
#else
static void test_gate_off(void) {
  int32_t res = drg_fn_mem_x002dalloc(32);
  int32_t buf = drg_fn_mem_x002dalloc(32);
  int32_t cnt = drg_fn_mem_x002dalloc(8);

  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dmonotonic_x002dns(res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dclock_x002dwall_x002dutc(res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsleep_x002dns(0), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dspawn(buf, 4, buf, 8, buf, 0, 0, res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dwait(1, 0, res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dkill(1, DRG_SIG_KILL), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dclose(1), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdin(1, res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstdout(1, res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dproc_x002dstderr(1, res), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dwatch(DRG_SIG_INT), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dpoll(buf, 4, cnt), DRG_OS_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsignal_x002dunwatch(DRG_SIG_INT), DRG_OS_NOT_SUPPORTED);
}
#endif

int main(void) {
#if defined(DRG_ENABLE_OS)
  test_gate_on();
#else
  test_gate_off();
#endif
  if (drg_test_failures != 0) {
    fprintf(stderr, "os_runtime C99 test failed: %d/%d assertions failed\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("os_runtime C99 test passed (%s): %d assertions\n",
#if defined(DRG_ENABLE_OS)
         "DRG_ENABLE_OS=ON",
#else
         "DRG_ENABLE_OS=OFF",
#endif
         drg_test_assertions);
  return 0;
}
