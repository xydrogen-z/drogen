/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/net_io/net_io_demo.drg end-to-end
 * under strict -std=c99 -Wall -Wextra -Werror (issue #185, docs/NET_IO.md).
 *
 * Gate ON (loopback TCP/UDP/poll):
 *   gcc -std=c99 -Wall -Wextra -Werror -DDRG_ENABLE_NET -Iinclude \
 *     -DDRG_UNIT='"/tmp/net_io_demo.c"' \
 *     tests/conformance/net_io/run_net_io_c99.c -o /tmp/run_net_io_on
 *
 * Gate OFF (all 10 stubs return DRG_NET_NOT_SUPPORTED with zero socket headers):
 *   gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_UNIT='"/tmp/net_io_demo.c"' \
 *     tests/conformance/net_io/run_net_io_c99.c -o /tmp/run_net_io_off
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

static void drg_put_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_fn_mem_x002dput_x002dbyte(ptr + 0, u & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 1, (u >> 8) & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 2, (u >> 16) & 0xFFu);
  drg_fn_mem_x002dput_x002dbyte(ptr + 3, (u >> 24) & 0xFFu);
}

#if defined(DRG_ENABLE_NET)
static int32_t drg_get_i32_le(int32_t ptr) {
  return drg_fn_mem_x002dget_x002di32(ptr);
}
#endif

static void drg_put_ipv4(int32_t ptr, uint8_t a, uint8_t b, uint8_t c, uint8_t d, int32_t port) {
  int32_t i;
  for (i = 0; i < DRG_NET_ADDR_BYTES; i += 1) {
    drg_fn_mem_x002dput_x002dbyte(ptr + i, 0u);
  }
  drg_put_i32_le(ptr, DRG_NET_AF_INET);
  drg_put_i32_le(ptr + 4, port);
  drg_fn_mem_x002dput_x002dbyte(ptr + 8, a);
  drg_fn_mem_x002dput_x002dbyte(ptr + 9, b);
  drg_fn_mem_x002dput_x002dbyte(ptr + 10, c);
  drg_fn_mem_x002dput_x002dbyte(ptr + 11, d);
}

#if defined(DRG_ENABLE_NET)
static void drg_put_bytes(int32_t ptr, const char *s, int32_t len) {
  int32_t i;
  for (i = 0; i < len; i += 1) {
    drg_fn_mem_x002dput_x002dbyte(ptr + i, (uint32_t)(uint8_t)s[i]);
  }
}

static int drg_bytes_eq(int32_t ptr, const char *s, int32_t len) {
  int32_t i;
  for (i = 0; i < len; i += 1) {
    if ((uint8_t)drg_fn_mem_x002dget_x002dbyte(ptr + i) != (uint8_t)s[i]) {
      return 0;
    }
  }
  return 1;
}

static int32_t drg_wait_poll_one(int32_t sock, int32_t interest, int32_t timeout_ms,
                                 int32_t entries, int32_t results, int32_t count_ptr,
                                 int32_t *out_ready, int32_t *out_code) {
  int32_t rc;
  drg_put_i32_le(entries, sock);
  drg_put_i32_le(entries + 4, interest);
  rc = drg_fn_op_x002dpoll(entries, 1, timeout_ms, results, count_ptr);
  if (rc == DRG_NET_OK && drg_get_i32_le(count_ptr) == 1) {
    *out_ready = drg_get_i32_le(results + 4);
    *out_code = drg_get_i32_le(results + 8);
  } else {
    *out_ready = 0;
    *out_code = rc;
  }
  return rc;
}
#endif

int main(void) {
  int32_t addr = drg_fn_mem_x002dalloc(DRG_NET_ADDR_BYTES);
#if defined(DRG_ENABLE_NET)
  int32_t addr2 = drg_fn_mem_x002dalloc(DRG_NET_ADDR_BYTES);
#endif
  int32_t res = drg_fn_mem_x002dalloc(8);
  int32_t buf = drg_fn_mem_x002dalloc(128);
  int32_t out = drg_fn_mem_x002dalloc(128);
  int32_t entries = drg_fn_mem_x002dalloc(DRG_NET_POLL_ENTRY_BYTES * 8);
  int32_t results = drg_fn_mem_x002dalloc(DRG_NET_POLL_RESULT_BYTES * 8);
  int32_t cnt = drg_fn_mem_x002dalloc(4);

#if !defined(DRG_ENABLE_NET)
  drg_put_ipv4(addr, 127, 0, 0, 1, 0);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002dlisten(addr, 16, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002daccept(1, res, addr), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002dconnect(addr, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(1, out, 16, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dwrite(1, buf, 16, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dbind(addr, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dsend(1, addr, buf, 4, res), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002drecv(1, out, 16, res, addr), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(1), DRG_NET_NOT_SUPPORTED);
  DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 1, 0, results, cnt), DRG_NET_NOT_SUPPORTED);
  if (drg_test_failures != 0) {
    fprintf(stderr, "net_io C99 (gate OFF): %d/%d assertions failed\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("net_io C99 (gate OFF) passed: %d assertions\n", drg_test_assertions);
  return 0;
#else
  int32_t rc;
  int32_t listener;
  int32_t port;
  int32_t client;
  int32_t server;
  int32_t u1;
  int32_t u2;
  int32_t uport;
  int32_t ready;
  int32_t code;
  int32_t i;
  int32_t tries;
  int32_t handles[DRG_NET_MAX_HANDLES];
  const char *msg = "hello-net";
  int32_t msg_len = 9;
  const char *umsg = "udp-ping";
  int32_t umsg_len = 8;

  /* NET-1: TCP loopback echo, short/empty rules, EOF 0, double close, ADDR_IN_USE. */
  drg_put_ipv4(addr, 127, 0, 0, 1, 0);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002dlisten(addr, 16, res), DRG_NET_OK);
  listener = drg_get_i32_le(res);
  DRG_CHECK_I32(listener >= 1, 1);
  port = drg_get_i32_le(addr + 4);
  DRG_CHECK_I32(port > 0 && port <= 65535, 1);

  /* Binding same port again must fail with DRG_NET_ADDR_IN_USE. */
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002dlisten(addr, 4, res), DRG_NET_ADDR_IN_USE);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);

  /* Connect to listener. */
  rc = drg_fn_op_x002dtcp_x002dconnect(addr, res);
  DRG_CHECK_I32(rc == DRG_NET_OK || rc == DRG_NET_WOULD_BLOCK, 1);
  client = drg_get_i32_le(res);
  DRG_CHECK_I32(client >= 1, 1);

  /* Wait for client connect completion via poll. */
  rc = drg_wait_poll_one(client, DRG_NET_INTEREST_WRITE, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32((ready & DRG_NET_READY_WRITE) != 0, 1);
  DRG_CHECK_I32(code, DRG_NET_OK);

  /* Zero-byte write probe confirms connected state. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dwrite(client, buf, 0, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);

  /* Accept connection (bounded retry for loopback scheduling). */
  server = 0;
  for (tries = 0; tries < 50; tries += 1) {
    rc = drg_fn_op_x002dtcp_x002daccept(listener, res, addr2);
    if (rc == DRG_NET_OK) {
      server = drg_get_i32_le(res);
      break;
    }
    DRG_CHECK_I32(rc, DRG_NET_WOULD_BLOCK);
    /* Wait briefly using poll timeout on client read (idle). */
    drg_wait_poll_one(client, DRG_NET_INTEREST_READ, 10, entries, results, cnt, &ready, &code);
  }
  DRG_CHECK_I32(server >= 1, 1);
  DRG_CHECK_I32(drg_get_i32_le(addr2), DRG_NET_AF_INET);

  /* Write payload from client, poll server for read, read back, echo to client. */
  drg_put_bytes(buf, msg, msg_len);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dwrite(client, buf, msg_len, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), msg_len);

  rc = drg_wait_poll_one(server, DRG_NET_INTEREST_READ, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32((ready & DRG_NET_READY_READ) != 0, 1);
  DRG_CHECK_I32(code, DRG_NET_OK);

  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(server, out, 64, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), msg_len);
  DRG_CHECK_I32(drg_bytes_eq(out, msg, msg_len), 1);

  /* Echo back to client. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dwrite(server, out, msg_len, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), msg_len);

  rc = drg_wait_poll_one(client, DRG_NET_INTEREST_READ, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32((ready & DRG_NET_READY_READ) != 0, 1);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(client, out, 64, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), msg_len);
  DRG_CHECK_I32(drg_bytes_eq(out, msg, msg_len), 1);

  /* sock-read with cap=0 is DRG_NET_INVALID_ARG. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(client, out, 0, res), DRG_NET_INVALID_ARG);

  /* NET-3: poll timeout on idle socket, ascending-index order + duplicate snapshot + closed + listener. */
  rc = drg_wait_poll_one(client, DRG_NET_INTEREST_READ, 5, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_TIMED_OUT);
  DRG_CHECK_I32(drg_get_i32_le(cnt), 0);

  /* Close client, verify orderly EOF 0 on server, verify double close returns BAD_HANDLE. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(client), DRG_NET_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(client), DRG_NET_BAD_HANDLE);

  rc = drg_wait_poll_one(server, DRG_NET_INTEREST_READ, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(server, out, 64, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);

  /* Ascending-index poll: [closed, listener, server(WRITE), server(READ|WRITE)]. */
  drg_put_i32_le(entries + 0, client);
  drg_put_i32_le(entries + 4, DRG_NET_INTEREST_READ);
  drg_put_i32_le(entries + 8, listener);
  drg_put_i32_le(entries + 12, DRG_NET_INTEREST_READ);
  drg_put_i32_le(entries + 16, server);
  drg_put_i32_le(entries + 20, DRG_NET_INTEREST_WRITE);
  drg_put_i32_le(entries + 24, server);
  drg_put_i32_le(entries + 28, DRG_NET_INTEREST_READ | DRG_NET_INTEREST_WRITE);
  DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 4, DRG_NET_POLL_NOW, results, cnt), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(cnt), 4);
  DRG_CHECK_I32(drg_get_i32_le(results + 0), client);
  DRG_CHECK_I32(drg_get_i32_le(results + 4), DRG_NET_READY_FAILED);
  DRG_CHECK_I32(drg_get_i32_le(results + 8), DRG_NET_BAD_HANDLE);
  DRG_CHECK_I32(drg_get_i32_le(results + 12), listener);
  DRG_CHECK_I32(drg_get_i32_le(results + 16), DRG_NET_READY_FAILED);
  DRG_CHECK_I32(drg_get_i32_le(results + 20), DRG_NET_INVALID_ARG);
  DRG_CHECK_I32(drg_get_i32_le(results + 24), server);
  DRG_CHECK_I32(drg_get_i32_le(results + 36), server);
  /* Duplicate handle reports identical snapshot bits and code. */
  DRG_CHECK_I32(drg_get_i32_le(results + 28), drg_get_i32_le(results + 40));
  DRG_CHECK_I32(drg_get_i32_le(results + 32), drg_get_i32_le(results + 44));

  /* Second identical poll answers identically. */
  {
    int32_t r2_bits = drg_get_i32_le(results + 28);
    int32_t r2_code = drg_get_i32_le(results + 32);
    DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 4, DRG_NET_POLL_NOW, results, cnt), DRG_NET_OK);
    DRG_CHECK_I32(drg_get_i32_le(cnt), 4);
    DRG_CHECK_I32(drg_get_i32_le(results + 28), r2_bits);
    DRG_CHECK_I32(drg_get_i32_le(results + 32), r2_code);
  }

  /* Wrong handle kinds. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(listener, out, 16, res), DRG_NET_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002daccept(server, res, 0), DRG_NET_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(0, out, 16, res), DRG_NET_BAD_HANDLE);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(-5, out, 16, res), DRG_NET_BAD_HANDLE);

  /* Invalid address trailing bytes rejected. */
  drg_put_ipv4(addr2, 127, 0, 0, 1, 0);
  drg_fn_mem_x002dput_x002dbyte(addr2 + 12, 1u);
  DRG_CHECK_I32(drg_fn_op_x002dtcp_x002dlisten(addr2, 4, res), DRG_NET_INVALID_ADDR);

  /* Close server and listener. */
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(server), DRG_NET_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(listener), DRG_NET_OK);

  /* NET-2: UDP loopback round trip + oversized datagram discarded once. */
  drg_put_ipv4(addr, 127, 0, 0, 1, 0);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dbind(addr, res), DRG_NET_OK);
  u1 = drg_get_i32_le(res);
  uport = drg_get_i32_le(addr + 4);
  DRG_CHECK_I32(uport > 0, 1);

  drg_put_ipv4(addr2, 127, 0, 0, 1, 0);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dbind(addr2, res), DRG_NET_OK);
  u2 = drg_get_i32_le(res);

  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dread(u1, out, 16, res), DRG_NET_BAD_HANDLE);

  drg_put_bytes(buf, umsg, umsg_len);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dsend(u2, addr, buf, umsg_len, res), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), umsg_len);

  rc = drg_wait_poll_one(u1, DRG_NET_INTEREST_READ, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32((ready & DRG_NET_READY_READ) != 0, 1);

  DRG_CHECK_I32(drg_fn_op_x002dudp_x002drecv(u1, out, 64, res, addr2), DRG_NET_OK);
  DRG_CHECK_I32(drg_get_i32_le(res), umsg_len);
  DRG_CHECK_I32(drg_bytes_eq(out, umsg, umsg_len), 1);
  DRG_CHECK_I32(drg_get_i32_le(addr2), DRG_NET_AF_INET);

  /* Oversized datagram returns DRG_NET_MSG_SIZE with count 0 and is consumed once. */
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dsend(u2, addr, buf, umsg_len, res), DRG_NET_OK);
  rc = drg_wait_poll_one(u1, DRG_NET_INTEREST_READ, 1000, entries, results, cnt, &ready, &code);
  DRG_CHECK_I32(rc, DRG_NET_OK);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002drecv(u1, out, 4, res, 0), DRG_NET_MSG_SIZE);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002drecv(u1, out, 64, res, 0), DRG_NET_WOULD_BLOCK);

  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(u1), DRG_NET_OK);
  DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(u2), DRG_NET_OK);

  /* NET-7: DRG_NET_TOOMANY past DRG_NET_MAX_HANDLES (32). */
  for (i = 0; i < (int32_t)DRG_NET_MAX_HANDLES; i += 1) {
    drg_put_ipv4(addr, 127, 0, 0, 1, 0);
    DRG_CHECK_I32(drg_fn_op_x002dudp_x002dbind(addr, res), DRG_NET_OK);
    handles[i] = drg_get_i32_le(res);
  }
  drg_put_ipv4(addr, 127, 0, 0, 1, 0);
  DRG_CHECK_I32(drg_fn_op_x002dudp_x002dbind(addr, res), DRG_NET_TOOMANY);
  DRG_CHECK_I32(drg_get_i32_le(res), 0);
  for (i = 0; i < (int32_t)DRG_NET_MAX_HANDLES; i += 1) {
    DRG_CHECK_I32(drg_fn_op_x002dsock_x002dclose(handles[i]), DRG_NET_OK);
  }

  /* Invalid poll arguments. */
  DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 0, 0, results, cnt), DRG_NET_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 1, -2, results, cnt), DRG_NET_INVALID_ARG);
  DRG_CHECK_I32(drg_fn_op_x002dpoll(entries, 1, DRG_NET_POLL_MAX_MS + 1, results, cnt), DRG_NET_INVALID_ARG);

  if (drg_test_failures != 0) {
    fprintf(stderr, "net_io C99 (gate ON): %d/%d assertions failed\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("net_io C99 (gate ON) passed: %d assertions\n", drg_test_assertions);
  return 0;
#endif
}
