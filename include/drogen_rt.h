/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Drogen C99 native backend runtime header (v0.1 MVP).
 *
 * Cleanroom original work. No third-party source, tables, or runtime code.
 *
 * The emitted translation unit of the C99 backend includes this header for two things:
 *
 *   1. Wrapping two's complement integer helpers, so that signed overflow never happens in
 *      the generated code and the emitter never relies on host undefined behaviour.
 *   2. The drg_trap helper, the single point where generated code reports a trap.
 *
 * Every helper is `static inline`, so a project that compiles several generated units in
 * one link step has no duplicate symbols. Every helper also carries DRG_MAYBE_UNUSED, so
 * compiling with -Wall -Wextra -Werror never fails on an unused helper.
 */

#ifndef DROGEN_RT_H
#define DROGEN_RT_H

/* The fs and env shims of issue #75 reach the host through fopen and getenv, which the
 * Microsoft CRT marks deprecated in favour of its own non portable *_s variants. Defining
 * this macro before the first system header keeps the portable spelling clean there, while
 * a strict ISO C99 compiler elsewhere needs nothing at all. */
#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

/* Expose POSIX.1-2008 declarations (open, read, write, lseek, fsync, close, stat,
 * opendir, readdir, closedir, mkdir, rename, unlink, rmdir) under strict
 * -std=c99 compilation on POSIX hosts. Must appear before the first system header. */
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include <stdint.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

#if defined(_WIN32)
#if defined(DRG_ENABLE_OS)
#if !defined(_WIN32_WINNT) || (_WIN32_WINNT < 0x0602)
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0602
#endif
#elif defined(DRG_ENABLE_NET) || defined(DRG_ENABLE_THREADS)
#if !defined(_WIN32_WINNT) || (_WIN32_WINNT < 0x0600)
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#endif
#if defined(DRG_ENABLE_NET)
#include <winsock2.h>
#include <ws2tcpip.h>
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <wchar.h>
#if defined(DRG_ENABLE_OS)
#include <process.h>
#endif
#else
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <dirent.h>
#if defined(DRG_ENABLE_NET)
#include <sys/socket.h>
#include <netinet/in.h>
#include <poll.h>
#endif
#if defined(DRG_ENABLE_NET) || defined(DRG_ENABLE_OS) || defined(DRG_ENABLE_THREADS)
#include <time.h>
#endif
#if defined(DRG_ENABLE_OS)
#include <signal.h>
#include <sys/wait.h>
#include <spawn.h>
#endif
#if defined(DRG_ENABLE_THREADS)
#include <pthread.h>
#include <sched.h>
#endif
#endif

#if defined(__GNUC__) || defined(__clang__)
#define DRG_MAYBE_UNUSED __attribute__((unused))
#else
#define DRG_MAYBE_UNUSED
#endif

/* ---------------------------------------------------------------------------------------
 * Trap
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline void drg_trap(const char *msg) {
  fprintf(stderr, "drogen trap: %s\n", msg == NULL ? "trap" : msg);
  abort();
}

/* ---------------------------------------------------------------------------------------
 * Growable linear memory (issue #107)
 *
 * A generated unit reaches linear memory only through the drg_mem_store_* and
 * drg_mem_load_* helpers, so a unit that never uses the memory primitives of Core IR never
 * touches the buffer. Linear memory is a sequence of 64 KiB pages, exactly like the
 * WebAssembly linear memory the Wasm backend emits, and it starts at one page:
 *
 *   drg_mem_size_pages()  the page count the memory currently holds
 *   drg_mem_grow(delta)   the previous page count, or -1 when the request would pass the
 *                         configured ceiling drg_mem_max_pages or the host cannot get the
 *                         memory. A request that succeeds exposes new pages that are
 *                         zero filled, and a request that fails changes nothing.
 *
 * Every access is bounds checked against the current page count and traps through
 * drg_trap when the bytes it needs are not inside it, so an out of bounds access is
 * always a deterministic trap and never undefined behaviour. The transfer itself goes
 * through memcpy in both directions, so the emitter never performs an unaligned access
 * and never violates strict aliasing.
 *
 * The first page lives in a file scope buffer and drg_mem starts out pointing at it, so
 * drg_mem is a valid pointer from the very first statement of the program: a generated
 * unit, or a harness that indexes drg_mem directly, never sees a null pointer and never
 * needs a start-up hook. The first successful growth copies that page into a heap buffer
 * that later growth resizes with realloc.
 * ------------------------------------------------------------------------------------- */

#define DRG_PAGE_SIZE 65536u

/* The size of one page keeps its original name, so every unit and every harness that was
 * written against the single 64 KiB page of issue #54 keeps compiling. */
#define DRG_MEM_SIZE DRG_PAGE_SIZE

/* The default page ceiling is 16 pages, one MiB, which is the same ceiling the WebAssembly
 * emitter declares as the maximum of its Memory section. A unit may raise or lower it by
 * defining DRG_MEM_MAX_PAGES before it includes this header. */
#ifndef DRG_MEM_MAX_PAGES
#define DRG_MEM_MAX_PAGES 16u
#endif

/* The largest linear memory this configuration can address. */
#define DRG_MEM_BYTES ((size_t)DRG_PAGE_SIZE * (size_t)DRG_MEM_MAX_PAGES)

DRG_MAYBE_UNUSED static uint8_t drg_mem_page0[DRG_PAGE_SIZE];
DRG_MAYBE_UNUSED static uint8_t *drg_mem = drg_mem_page0;
DRG_MAYBE_UNUSED static uint32_t drg_mem_pages = 1u;
DRG_MAYBE_UNUSED static uint32_t drg_mem_max_pages = DRG_MEM_MAX_PAGES;

/* The byte size of the pages the memory currently holds. */
DRG_MAYBE_UNUSED static inline size_t drg_mem_bytes(void) {
  return (size_t)drg_mem_pages * (size_t)DRG_PAGE_SIZE;
}

/* The mem-pages primitive of issue #107: the current page count. */
DRG_MAYBE_UNUSED static inline int32_t drg_mem_size_pages(void) {
  return (int32_t)drg_mem_pages;
}

/* The mem-grow primitive of issue #107: grow the memory by delta_pages pages and return
 * the previous page count, or -1 when the request is negative, when it would pass the
 * configured ceiling, or when the host cannot allocate the pages. */
DRG_MAYBE_UNUSED static inline int32_t drg_mem_grow(int32_t delta_pages) {
  uint32_t prev = drg_mem_pages;
  uint32_t want;
  uint8_t *grown;
  if (delta_pages < 0) {
    return -1;
  }
  if (drg_mem_pages > drg_mem_max_pages) {
    return -1;
  }
  if ((uint32_t)delta_pages > drg_mem_max_pages - drg_mem_pages) {
    return -1;
  }
  want = prev + (uint32_t)delta_pages;
  if (want == prev) {
    return (int32_t)prev;
  }
  if (drg_mem == drg_mem_page0) {
    grown = (uint8_t *)calloc((size_t)want * (size_t)DRG_PAGE_SIZE, 1u);
    if (grown == NULL) {
      return -1;
    }
    memcpy(grown, drg_mem_page0, (size_t)DRG_PAGE_SIZE);
  } else {
    grown = (uint8_t *)realloc(drg_mem, (size_t)want * (size_t)DRG_PAGE_SIZE);
    if (grown == NULL) {
      return -1;
    }
    /* The pages this growth adds start out zero filled, the rule the WebAssembly memory.grow
     * instruction follows. */
    memset(grown + (size_t)prev * (size_t)DRG_PAGE_SIZE, 0,
           (size_t)(want - prev) * (size_t)DRG_PAGE_SIZE);
  }
  drg_mem = grown;
  drg_mem_pages = want;
  return (int32_t)prev;
}

/* The bump pointer of the deterministic arena of issue #66. Addresses 0..7 are the null
 * sentinel of docs/ABI.md, so the heap pointer starts at 8 and every allocation is eight
 * byte aligned inside the linear memory the memory primitives address. */

#define DRG_HEAP_BASE 8u

DRG_MAYBE_UNUSED static uint32_t drg_heap_ptr = DRG_HEAP_BASE;

/* The base of the allocatable region. It is DRG_HEAP_BASE for a module without static
 * data, and a module with literals raises it above the static data region at start-up
 * through its own module local init helper, so an arena allocation can never overwrite a
 * string or bytes literal. */

DRG_MAYBE_UNUSED static uint32_t drg_heap_base = DRG_HEAP_BASE;

DRG_MAYBE_UNUSED static inline void drg_mem_store_i32(int32_t addr, int32_t val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-i32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline int32_t drg_mem_load_i32(int32_t addr) {
  int32_t val = 0;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-i32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

/* The remaining widths of issue #65 follow the same shape as the i32 pair above: one
 * bounds check against the 64 KiB page, one memcpy in each direction, and the raw bit
 * pattern preserved for the float widths. The single byte pair carries a uint32_t value
 * at the Core IR surface, so the store writes the low eight bits and the load zero
 * extends the byte it reads into the range 0..255. */

DRG_MAYBE_UNUSED static inline void drg_mem_store_u32(int32_t addr, uint32_t val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-u32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u32(int32_t addr) {
  uint32_t val = 0u;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-u32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_i64(int32_t addr, int64_t val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-i64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline int64_t drg_mem_load_i64(int32_t addr) {
  int64_t val = 0;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-i64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u64(int32_t addr, uint64_t val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-u64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline uint64_t drg_mem_load_u64(int32_t addr) {
  uint64_t val = 0u;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-u64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f32(int32_t addr, float val) {
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-store-f32 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline float drg_mem_load_f32(int32_t addr) {
  float val = 0.0f;
  if (addr < 0 || (size_t)addr + 4u > drg_mem_bytes()) {
    drg_trap("mem-load-f32 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_f64(int32_t addr, double val) {
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-store-f64 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &val, 8u);
}

DRG_MAYBE_UNUSED static inline double drg_mem_load_f64(int32_t addr) {
  double val = 0.0;
  if (addr < 0 || (size_t)addr + 8u > drg_mem_bytes()) {
    drg_trap("mem-load-f64 OOB");
  }
  memcpy(&val, &drg_mem[(size_t)addr], 8u);
  return val;
}

DRG_MAYBE_UNUSED static inline void drg_mem_store_u8(int32_t addr, uint32_t val) {
  uint8_t byte = (uint8_t)(val & 0xFFu);
  if (addr < 0 || (size_t)addr + 1u > drg_mem_bytes()) {
    drg_trap("mem-store-u8 OOB");
  }
  memcpy(&drg_mem[(size_t)addr], &byte, 1u);
}

DRG_MAYBE_UNUSED static inline uint32_t drg_mem_load_u8(int32_t addr) {
  if (addr < 0 || (size_t)addr + 1u > drg_mem_bytes()) {
    drg_trap("mem-load-u8 OOB");
  }
  return (uint32_t)drg_mem[(size_t)addr];
}

/* ---------------------------------------------------------------------------------------
 * Capability gated io hooks (issue #74)
 *
 * The emitted translation unit reaches these five hooks only when the module declares the
 * io effect and carries the io capability token, so the set of hooks a unit touches can be
 * enumerated by scanning the generated text. Every hook writes one line to stdout and
 * returns, except drg_proc_exit, which terminates the host process with the exact code it
 * was handed:
 *
 *   drg_io_print_i32(v)   printf("%d\n") of the i32 value          (print-i32)
 *   drg_print_str(p, l)   the l bytes at offset p, then a newline  (print-str)
 *   drg_print_i64(v)      printf("%" PRId64 "\n") of the value     (print-i64)
 *   drg_print_f64(v)      printf("%.6f\n") of the value            (print-f64)
 *   drg_proc_exit(code)   exit((int)code)                          (proc-exit)
 *
 * drg_print_f64 always writes exactly six digits after the decimal point, which is the
 * same deterministic rendering the WebAssembly harness produces with toFixed(6).
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline void drg_io_print_i32(int32_t v) {
  printf("%d\n", (int)v);
}

DRG_MAYBE_UNUSED static inline void drg_print_str(int32_t ptr, int32_t len) {
  int32_t i;
  if (ptr < 0 || len < 0 || (size_t)ptr + (size_t)len > drg_mem_bytes()) {
    drg_trap("print-str OOB");
  }
  for (i = 0; i < len; i += 1) {
    fputc((int)drg_mem[(size_t)(ptr + i)], stdout);
  }
  fputc('\n', stdout);
}

DRG_MAYBE_UNUSED static inline void drg_print_i64(int64_t v) {
  printf("%" PRId64 "\n", v);
}

DRG_MAYBE_UNUSED static inline void drg_print_f64(double v) {
  printf("%.6f\n", v);
}

DRG_MAYBE_UNUSED static inline void drg_threads_close_all(void);
DRG_MAYBE_UNUSED static inline void drg_os_close_all(void);
DRG_MAYBE_UNUSED static inline void drg_fs_close_all(void);
DRG_MAYBE_UNUSED static inline void drg_net_close_all(void);

DRG_MAYBE_UNUSED static inline void drg_proc_exit(int32_t code) {
  drg_threads_close_all();
  drg_os_close_all();
  drg_fs_close_all();
  drg_net_close_all();
  exit((int)code);
}

/* ---------------------------------------------------------------------------------------
 * Capability gated fs and env host shims (issue #75)
 *
 * The five shims of docs/CAPABILITIES.md are the C99 side of the host boundary of issue
 * #75. Every shim returns the number of bytes it transferred, or -1 when the operation
 * failed or the resource does not exist, so a caller can react instead of trapping. A
 * buffer argument of the generated unit is one (offset, length) pair of word offsets into
 * the linear memory of the module, and every shim bounds checks its range against
 * drg_mem_bytes() before it reads or writes a single byte: an out of range pair is -1 and
 * never a trap, because the shim is the boundary where the host has to stay defensive.
 *
 *   drg_fs_read_file(p, l, out, cap)   the file at the l bytes at p, at most cap bytes
 *   drg_fs_write_file(p, l, d, n)      the n bytes at d, written to the file at p
 *   drg_env_argc()                     the number of host arguments
 *   drg_env_get_arg(i, out, cap)       the i-th host argument, at most cap bytes
 *   drg_env_get_var(p, l, out, cap)    the value of the variable named at p, at most cap
 *
 * The host argument vector is empty until the embedding program hands one over with
 * drg_set_argv(argc, argv), so a unit that is never given arguments reports argc 0 and
 * every env-get-arg of it returns -1. The path and variable name of a shim are copied
 * into a fixed host buffer of DRG_HOST_PATH_MAX bytes, so a name is never read past the
 * end of the linear memory it lives in.
 * ------------------------------------------------------------------------------------- */

#define DRG_HOST_PATH_MAX 4096

DRG_MAYBE_UNUSED static int drg_host_argc = 0;
DRG_MAYBE_UNUSED static char **drg_host_argv = NULL;

DRG_MAYBE_UNUSED static inline void drg_set_argv(int argc, char **argv) {
  drg_host_argc = argc;
  drg_host_argv = argv;
}

/* Copy the len bytes of linear memory at ptr into the host buffer out as a NUL terminated
 * string. Returns 1 on success and 0 when the range leaves the memory or does not fit. */
DRG_MAYBE_UNUSED static inline int drg_host_path_buffer(int32_t ptr, int32_t len, char *out,
                                                       size_t cap) {
  if (ptr < 0 || len < 0) {
    return 0;
  }
  if ((size_t)len + 1u > cap) {
    return 0;
  }
  if ((size_t)ptr + (size_t)len > drg_mem_bytes()) {
    return 0;
  }
  if (len > 0) {
    memcpy(out, &drg_mem[(size_t)ptr], (size_t)len);
  }
  out[(size_t)len] = '\0';
  return 1;
}

/* True when the out_ptr and out_cap pair names a byte range inside the linear memory. */
DRG_MAYBE_UNUSED static inline int drg_host_out_buffer(int32_t ptr, int32_t cap) {
  return !(ptr < 0 || cap < 0 || (size_t)ptr + (size_t)cap > drg_mem_bytes());
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_read_file(int32_t path_ptr, int32_t path_len,
                                                        int32_t out_ptr, int32_t out_cap) {
  char path[DRG_HOST_PATH_MAX];
  FILE *handle;
  size_t got;
  if (!drg_host_path_buffer(path_ptr, path_len, path, sizeof path)) {
    return -1;
  }
  if (!drg_host_out_buffer(out_ptr, out_cap)) {
    return -1;
  }
  handle = fopen(path, "rb");
  if (handle == NULL) {
    return -1;
  }
  got = fread(&drg_mem[(size_t)out_ptr], 1u, (size_t)out_cap, handle);
  fclose(handle);
  return (int32_t)got;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_write_file(int32_t path_ptr, int32_t path_len,
                                                         int32_t data_ptr, int32_t data_len) {
  char path[DRG_HOST_PATH_MAX];
  FILE *handle;
  size_t put;
  if (!drg_host_path_buffer(path_ptr, path_len, path, sizeof path)) {
    return -1;
  }
  if (data_ptr < 0 || data_len < 0 ||
      (size_t)data_ptr + (size_t)data_len > drg_mem_bytes()) {
    return -1;
  }
  handle = fopen(path, "wb");
  if (handle == NULL) {
    return -1;
  }
  put = 0u;
  if (data_len > 0) {
    put = fwrite(&drg_mem[(size_t)data_ptr], 1u, (size_t)data_len, handle);
  }
  if (fclose(handle) != 0) {
    return -1;
  }
  return (int32_t)put;
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_argc(void) {
  return (int32_t)drg_host_argc;
}

/* Copy min(strlen(value), cap) bytes of one host string into the linear memory at out_ptr.
 * Returns the number of bytes copied, or -1 when the range is outside the memory. */
DRG_MAYBE_UNUSED static inline int32_t drg_host_store_string(const char *value, int32_t out_ptr,
                                                            int32_t out_cap) {
  size_t len;
  size_t n;
  if (value == NULL || !drg_host_out_buffer(out_ptr, out_cap)) {
    return -1;
  }
  len = strlen(value);
  n = len < (size_t)out_cap ? len : (size_t)out_cap;
  if (n > 0u) {
    memcpy(&drg_mem[(size_t)out_ptr], value, n);
  }
  return (int32_t)n;
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_get_arg(int32_t index, int32_t out_ptr,
                                                       int32_t out_cap) {
  if (index < 0 || index >= drg_host_argc || drg_host_argv == NULL) {
    return -1;
  }
  return drg_host_store_string(drg_host_argv[index], out_ptr, out_cap);
}

DRG_MAYBE_UNUSED static inline int32_t drg_env_get_var(int32_t name_ptr, int32_t name_len,
                                                        int32_t out_ptr, int32_t out_cap) {
  char name[DRG_HOST_PATH_MAX];
  if (!drg_host_path_buffer(name_ptr, name_len, name, sizeof name)) {
    return -1;
  }
  return drg_host_store_string(getenv(name), out_ptr, out_cap);
}

/* ---------------------------------------------------------------------------------------
 * Capability gated POSIX and Win32 file descriptor and directory I/O (issue #184)
 *
 * Implements the streaming descriptor, directory, stat, rename, remove, and standard
 * stream surface specified in docs/FS_IO.md. Every helper returns a portable io-error
 * code (DRG_IO_*), validates linear memory ranges before any host call (returning
 * DRG_IO_OOB rather than trapping), and writes 0 into the caller's result cell on failure
 * whenever the result cell itself is in bounds.
 *
 * Handle words are non-negative i32 values encoding (gen << 6) | slot with DRG_FS_MAX_HANDLES
 * = 64. Slots 0..3 are reserved (0 invalid, 1 stdin, 2 stdout, 3 stderr); fs-open hands out
 * slots 4..63 so the first allocated handle word is 4.
 * ------------------------------------------------------------------------------------- */

#define DRG_FS_MAX_HANDLES   64u
#define DRG_FS_FIRST_HANDLE  4u
#define DRG_FS_SLOT_MASK     0x3Fu
#define DRG_FS_GEN_SHIFT     6u
#define DRG_FS_GEN_MASK      0x01FFFFFFu

#define DRG_FS_STDIN         1
#define DRG_FS_STDOUT        2
#define DRG_FS_STDERR        3

#define DRG_FS_O_READ        1
#define DRG_FS_O_WRITE       2
#define DRG_FS_O_APPEND      4
#define DRG_FS_O_CREATE      8
#define DRG_FS_O_TRUNCATE    16
#define DRG_FS_O_EXCLUSIVE   32
#define DRG_FS_O_DIRECTORY   64
#define DRG_FS_O_MASK        127

#define DRG_FS_SEEK_SET      0
#define DRG_FS_SEEK_CUR      1
#define DRG_FS_SEEK_END      2

#define DRG_FS_RM_FILE       0
#define DRG_FS_RM_RECURSIVE  1

#define DRG_FS_KIND_FILE     0
#define DRG_FS_KIND_DIR      1
#define DRG_FS_KIND_OTHER    2

#define DRG_FS_MODE_READ     1
#define DRG_FS_MODE_WRITE    2
#define DRG_FS_MODE_EXEC     4

#define DRG_IO_OK            0
#define DRG_IO_NOTFOUND      1
#define DRG_IO_EXISTS        2
#define DRG_IO_DENIED        3
#define DRG_IO_AGAIN         4
#define DRG_IO_BADF          5
#define DRG_IO_INVAL         6
#define DRG_IO_NOSPC         7
#define DRG_IO_RANGE         8
#define DRG_IO_NOTDIR        9
#define DRG_IO_ISDIR         10
#define DRG_IO_NOTEMPTY      11
#define DRG_IO_NAMETOOLONG   12
#define DRG_IO_TOOMANY       13
#define DRG_IO_IO            14
#define DRG_IO_UNSUPPORTED   15
#define DRG_IO_BUSY          16
#define DRG_IO_XDEV          17
#define DRG_IO_OOB           18
#define DRG_IO_UTF8          19

typedef struct drg_fs_slot {
  uint32_t gen;
  uint8_t in_use;
  uint8_t is_dir;
  int32_t flags;
#if defined(_WIN32)
  HANDLE handle;
  int win_first_pending;
  WIN32_FIND_DATAW win_find_data;
#else
  int fd;
  DIR *dir;
#endif
  char pending_name[DRG_HOST_PATH_MAX + 1];
  int32_t pending_len;
} drg_fs_slot;

DRG_MAYBE_UNUSED static drg_fs_slot drg_fs_table[DRG_FS_MAX_HANDLES];

DRG_MAYBE_UNUSED static inline void drg_fs_write_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_mem[(size_t)ptr + 0u] = (uint8_t)(u & 0xFFu);
  drg_mem[(size_t)ptr + 1u] = (uint8_t)((u >> 8) & 0xFFu);
  drg_mem[(size_t)ptr + 2u] = (uint8_t)((u >> 16) & 0xFFu);
  drg_mem[(size_t)ptr + 3u] = (uint8_t)((u >> 24) & 0xFFu);
}

DRG_MAYBE_UNUSED static inline void drg_fs_zero_res(int32_t res_ptr, int32_t width) {
  if (width > 0 && drg_host_out_buffer(res_ptr, width)) {
    memset(&drg_mem[(size_t)res_ptr], 0, (size_t)width);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_make_handle(uint32_t slot, uint32_t gen) {
  return (int32_t)(((gen & DRG_FS_GEN_MASK) << DRG_FS_GEN_SHIFT) | (slot & DRG_FS_SLOT_MASK));
}

DRG_MAYBE_UNUSED static inline int drg_fs_is_std(int32_t word) {
  return word == DRG_FS_STDIN || word == DRG_FS_STDOUT || word == DRG_FS_STDERR;
}

DRG_MAYBE_UNUSED static inline drg_fs_slot *drg_fs_lookup_slot(int32_t word) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_FS_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_FS_GEN_SHIFT) & DRG_FS_GEN_MASK;
  if (slot < DRG_FS_FIRST_HANDLE || slot >= DRG_FS_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_fs_table[slot].in_use || drg_fs_table[slot].gen != gen) {
    return NULL;
  }
  return &drg_fs_table[slot];
}

DRG_MAYBE_UNUSED static inline int drg_fs_alloc_slot(uint32_t *out_slot) {
  uint32_t i;
  for (i = DRG_FS_FIRST_HANDLE; i < DRG_FS_MAX_HANDLES; i += 1u) {
    if (!drg_fs_table[i].in_use) {
      *out_slot = i;
      return 1;
    }
  }
  return 0;
}

/* Validate and copy a path slice whose memory range the caller already bounds checked.
 * Rejects empty paths and embedded NUL bytes with DRG_IO_INVAL, and paths longer than
 * DRG_HOST_PATH_MAX with DRG_IO_NAMETOOLONG. */
DRG_MAYBE_UNUSED static inline int32_t drg_fs_copy_path(int32_t ptr, int32_t len,
                                                        char *out) {
  int32_t i;
  if (len == 0) {
    return DRG_IO_INVAL;
  }
  if (len > DRG_HOST_PATH_MAX) {
    return DRG_IO_NAMETOOLONG;
  }
  for (i = 0; i < len; i += 1) {
    uint8_t b = drg_mem[(size_t)ptr + (size_t)i];
    if (b == 0u) {
      return DRG_IO_INVAL;
    }
    out[(size_t)i] = (char)b;
  }
  out[(size_t)len] = '\0';
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_validate_open_flags(int32_t flags) {
  if ((flags & ~DRG_FS_O_MASK) != 0) {
    return DRG_IO_INVAL;
  }
  if ((flags & (DRG_FS_O_READ | DRG_FS_O_WRITE)) == 0) {
    return DRG_IO_INVAL;
  }
  if ((flags & DRG_FS_O_TRUNCATE) != 0 && (flags & DRG_FS_O_WRITE) == 0) {
    return DRG_IO_INVAL;
  }
  if ((flags & DRG_FS_O_EXCLUSIVE) != 0 && (flags & DRG_FS_O_CREATE) == 0) {
    return DRG_IO_INVAL;
  }
  if ((flags & DRG_FS_O_DIRECTORY) != 0 &&
      (flags & (DRG_FS_O_WRITE | DRG_FS_O_APPEND | DRG_FS_O_CREATE |
                DRG_FS_O_TRUNCATE | DRG_FS_O_EXCLUSIVE)) != 0) {
    return DRG_IO_INVAL;
  }
  return DRG_IO_OK;
}

#if !defined(_WIN32)

DRG_MAYBE_UNUSED static inline int32_t drg_fs_map_errno(int err) {
  if (err == ENOENT || err == ENXIO) {
    return DRG_IO_NOTFOUND;
  }
  if (err == EEXIST) {
    return DRG_IO_EXISTS;
  }
  if (err == EACCES || err == EPERM) {
    return DRG_IO_DENIED;
  }
  if (err == EAGAIN || err == EWOULDBLOCK) {
    return DRG_IO_AGAIN;
  }
  if (err == EBADF) {
    return DRG_IO_BADF;
  }
  if (err == EINVAL) {
    return DRG_IO_INVAL;
  }
#ifdef EISNAM
  if (err == EISNAM) {
    return DRG_IO_INVAL;
  }
#endif
  if (err == ENOSPC) {
    return DRG_IO_NOSPC;
  }
#ifdef EDQUOT
  if (err == EDQUOT) {
    return DRG_IO_NOSPC;
  }
#endif
  if (err == EOVERFLOW || err == ESPIPE) {
    return DRG_IO_RANGE;
  }
  if (err == ENOTDIR) {
    return DRG_IO_NOTDIR;
  }
  if (err == EISDIR) {
    return DRG_IO_ISDIR;
  }
  if (err == ENOTEMPTY) {
    return DRG_IO_NOTEMPTY;
  }
  if (err == ENAMETOOLONG) {
    return DRG_IO_NAMETOOLONG;
  }
  if (err == EMFILE || err == ENFILE) {
    return DRG_IO_TOOMANY;
  }
  if (err == ENOSYS || err == ENOTSUP || err == EOPNOTSUPP) {
    return DRG_IO_UNSUPPORTED;
  }
  if (err == EBUSY || err == ETXTBSY) {
    return DRG_IO_BUSY;
  }
  if (err == EXDEV) {
    return DRG_IO_XDEV;
  }
  return DRG_IO_IO;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_remove_recursive_posix(const char *path,
                                                                     int depth) {
  struct stat st;
  DIR *dir;
  struct dirent *ent;
  char child[DRG_HOST_PATH_MAX + 1];
  size_t plen;
  size_t nlen;
  int32_t rc;
  if (depth > 128) {
    return DRG_IO_NAMETOOLONG;
  }
  errno = 0;
  if (stat(path, &st) != 0) {
    return drg_fs_map_errno(errno);
  }
  if (!S_ISDIR(st.st_mode)) {
    errno = 0;
    if (unlink(path) != 0) {
      return drg_fs_map_errno(errno);
    }
    return DRG_IO_OK;
  }
  errno = 0;
  dir = opendir(path);
  if (dir == NULL) {
    return drg_fs_map_errno(errno);
  }
  plen = strlen(path);
  while (1) {
    errno = 0;
    ent = readdir(dir);
    if (ent == NULL) {
      if (errno != 0) {
        rc = drg_fs_map_errno(errno);
        closedir(dir);
        return rc;
      }
      break;
    }
    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
      continue;
    }
    nlen = strlen(ent->d_name);
    if (plen + 1u + nlen > (size_t)DRG_HOST_PATH_MAX) {
      closedir(dir);
      return DRG_IO_NAMETOOLONG;
    }
    memcpy(child, path, plen);
    if (plen > 0u && path[plen - 1u] != '/') {
      child[plen] = '/';
      memcpy(child + plen + 1u, ent->d_name, nlen);
      child[plen + 1u + nlen] = '\0';
    } else {
      memcpy(child + plen, ent->d_name, nlen);
      child[plen + nlen] = '\0';
    }
    rc = drg_fs_remove_recursive_posix(child, depth + 1);
    if (rc != DRG_IO_OK) {
      closedir(dir);
      return rc;
    }
  }
  closedir(dir);
  errno = 0;
  if (rmdir(path) != 0) {
    return drg_fs_map_errno(errno);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_open(int32_t path_ptr, int32_t path_len,
                                                   int32_t flags, int32_t res_ptr) {
  char path[DRG_HOST_PATH_MAX + 1];
  int32_t err;
  uint32_t slot_idx = 0u;
  drg_fs_slot *slot;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 4);
    return err;
  }
  err = drg_fs_validate_open_flags(flags);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 4);
    return err;
  }
  if (!drg_fs_alloc_slot(&slot_idx)) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_TOOMANY;
  }
  slot = &drg_fs_table[slot_idx];
  if ((flags & DRG_FS_O_DIRECTORY) != 0) {
    DIR *d;
    errno = 0;
    d = opendir(path);
    if (d == NULL) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_errno(errno);
    }
    slot->in_use = 1u;
    slot->is_dir = 1u;
    slot->flags = flags;
    slot->fd = -1;
    slot->dir = d;
    slot->pending_len = 0;
    drg_fs_write_i32_le(res_ptr, drg_fs_make_handle(slot_idx, slot->gen));
    return DRG_IO_OK;
  }
  {
    int oflags = 0;
    int fd;
    if ((flags & DRG_FS_O_READ) != 0 && (flags & DRG_FS_O_WRITE) != 0) {
      oflags |= O_RDWR;
    } else if ((flags & DRG_FS_O_WRITE) != 0) {
      oflags |= O_WRONLY;
    } else {
      oflags |= O_RDONLY;
    }
    if ((flags & DRG_FS_O_APPEND) != 0) {
      oflags |= O_APPEND;
    }
    if ((flags & DRG_FS_O_CREATE) != 0) {
      oflags |= O_CREAT;
    }
    if ((flags & DRG_FS_O_TRUNCATE) != 0) {
      oflags |= O_TRUNC;
    }
    if ((flags & DRG_FS_O_EXCLUSIVE) != 0) {
      oflags |= O_EXCL;
    }
    errno = 0;
    fd = open(path, oflags, (mode_t)(S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH));
    if (fd < 0) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_errno(errno);
    }
    slot->in_use = 1u;
    slot->is_dir = 0u;
    slot->flags = flags;
    slot->fd = fd;
    slot->dir = NULL;
    slot->pending_len = 0;
    drg_fs_write_i32_le(res_ptr, drg_fs_make_handle(slot_idx, slot->gen));
    return DRG_IO_OK;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_read(int32_t handle, int32_t out_ptr,
                                                   int32_t out_cap, int32_t res_ptr) {
  int fd;
  ssize_t got;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(out_ptr, out_cap)) {
    return DRG_IO_OOB;
  }
  if (handle == DRG_FS_STDIN) {
    fd = STDIN_FILENO;
  } else if (handle == DRG_FS_STDOUT || handle == DRG_FS_STDERR) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  } else {
    drg_fs_slot *slot = drg_fs_lookup_slot(handle);
    if (slot == NULL || slot->is_dir || (slot->flags & DRG_FS_O_READ) == 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
    fd = slot->fd;
  }
  if (out_cap == 0) {
    drg_fs_write_i32_le(res_ptr, 0);
    return DRG_IO_OK;
  }
  do {
    errno = 0;
    got = read(fd, &drg_mem[(size_t)out_ptr], (size_t)out_cap);
  } while (got < 0 && errno == EINTR);
  if (got < 0) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_errno(errno);
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)got);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_write(int32_t handle, int32_t data_ptr,
                                                    int32_t data_len, int32_t res_ptr) {
  int fd;
  ssize_t put;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(data_ptr, data_len)) {
    return DRG_IO_OOB;
  }
  if (handle == DRG_FS_STDOUT || handle == DRG_FS_STDERR) {
    FILE *stream = (handle == DRG_FS_STDOUT) ? stdout : stderr;
    fflush(stream);
    fd = (handle == DRG_FS_STDOUT) ? STDOUT_FILENO : STDERR_FILENO;
  } else if (handle == DRG_FS_STDIN) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  } else {
    drg_fs_slot *slot = drg_fs_lookup_slot(handle);
    if (slot == NULL || slot->is_dir || (slot->flags & DRG_FS_O_WRITE) == 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
    fd = slot->fd;
  }
  if (data_len == 0) {
    drg_fs_write_i32_le(res_ptr, 0);
    return DRG_IO_OK;
  }
  do {
    errno = 0;
    put = write(fd, &drg_mem[(size_t)data_ptr], (size_t)data_len);
  } while (put < 0 && errno == EINTR);
  if (put < 0) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_errno(errno);
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)put);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_seek(int32_t handle, int32_t offset,
                                                   int32_t whence, int32_t res_ptr) {
  int sys_whence;
  drg_fs_slot *slot;
  off_t cur;
  off_t base;
  off_t target;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_IO_OOB;
  }
  if (drg_fs_is_std(handle)) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_RANGE;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL || slot->is_dir) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  }
  if (whence == DRG_FS_SEEK_SET) {
    sys_whence = SEEK_SET;
    base = 0;
  } else if (whence == DRG_FS_SEEK_CUR) {
    sys_whence = SEEK_CUR;
    errno = 0;
    base = lseek(slot->fd, 0, SEEK_CUR);
    if (base == (off_t)-1) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_errno(errno);
    }
  } else if (whence == DRG_FS_SEEK_END) {
    sys_whence = SEEK_END;
    errno = 0;
    base = lseek(slot->fd, 0, SEEK_END);
    if (base == (off_t)-1) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_errno(errno);
    }
  } else {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_INVAL;
  }
  /* Compute the destination in int64_t first so a negative seek never moves the cursor. */
  if ((int64_t)base + (int64_t)offset < 0 ||
      (int64_t)base + (int64_t)offset > (int64_t)INT32_MAX) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_RANGE;
  }
  target = (off_t)((int64_t)base + (int64_t)offset);
  (void)sys_whence;
  errno = 0;
  cur = lseek(slot->fd, target, SEEK_SET);
  if (cur == (off_t)-1) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_errno(errno);
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)cur);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_flush(int32_t handle) {
  drg_fs_slot *slot;
  if (handle == DRG_FS_STDIN) {
    return DRG_IO_OK;
  }
  if (handle == DRG_FS_STDOUT) {
    fflush(stdout);
    return DRG_IO_OK;
  }
  if (handle == DRG_FS_STDERR) {
    fflush(stderr);
    return DRG_IO_OK;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL || slot->is_dir) {
    return DRG_IO_BADF;
  }
  if ((slot->flags & DRG_FS_O_WRITE) == 0) {
    return DRG_IO_OK;
  }
  errno = 0;
  if (fsync(slot->fd) != 0) {
    return drg_fs_map_errno(errno);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_close(int32_t handle) {
  drg_fs_slot *slot;
  int rc = 0;
  int err = 0;
  if (drg_fs_is_std(handle)) {
    return DRG_IO_BADF;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL) {
    return DRG_IO_BADF;
  }
  errno = 0;
  if (slot->is_dir) {
    if (slot->dir != NULL) {
      rc = closedir(slot->dir);
      err = errno;
    }
    slot->dir = NULL;
  } else {
    rc = close(slot->fd);
    err = errno;
    slot->fd = -1;
  }
  slot->in_use = 0u;
  slot->is_dir = 0u;
  slot->flags = 0;
  slot->pending_len = 0;
  slot->gen = (slot->gen + 1u) & DRG_FS_GEN_MASK;
  if (rc != 0) {
    return drg_fs_map_errno(err);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_stat(int32_t path_ptr, int32_t path_len,
                                                   int32_t res_ptr) {
  char path[DRG_HOST_PATH_MAX + 1];
  struct stat st;
  int32_t err;
  int32_t kind;
  uint64_t size;
  int32_t mode = 0;
  uint64_t mtime;
  if (!drg_host_out_buffer(res_ptr, 24) || !drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 24);
    return err;
  }
  errno = 0;
  if (stat(path, &st) != 0) {
    drg_fs_zero_res(res_ptr, 24);
    return drg_fs_map_errno(errno);
  }
  if (S_ISREG(st.st_mode)) {
    kind = DRG_FS_KIND_FILE;
  } else if (S_ISDIR(st.st_mode)) {
    kind = DRG_FS_KIND_DIR;
  } else {
    kind = DRG_FS_KIND_OTHER;
  }
  size = (st.st_size > 0) ? (uint64_t)st.st_size : UINT64_C(0);
  if ((st.st_mode & S_IRUSR) != 0) {
    mode |= DRG_FS_MODE_READ;
  }
  if ((st.st_mode & S_IWUSR) != 0) {
    mode |= DRG_FS_MODE_WRITE;
  }
  if ((st.st_mode & S_IXUSR) != 0) {
    mode |= DRG_FS_MODE_EXEC;
  }
  mtime = (uint64_t)((int64_t)st.st_mtime);
  drg_fs_write_i32_le(res_ptr + 0, kind);
  drg_fs_write_i32_le(res_ptr + 4, (int32_t)(uint32_t)(size & UINT64_C(0xFFFFFFFF)));
  drg_fs_write_i32_le(res_ptr + 8, (int32_t)(uint32_t)(size >> 32));
  drg_fs_write_i32_le(res_ptr + 12, mode);
  drg_fs_write_i32_le(res_ptr + 16, (int32_t)(uint32_t)(mtime & UINT64_C(0xFFFFFFFF)));
  drg_fs_write_i32_le(res_ptr + 20, (int32_t)(uint32_t)(mtime >> 32));
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_mkdir(int32_t path_ptr, int32_t path_len,
                                                    int32_t mode) {
  char path[DRG_HOST_PATH_MAX + 1];
  mode_t pm = 0;
  int32_t err;
  if (!drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    return err;
  }
  if ((mode & 7) == 0) {
    pm = (mode_t)(S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH);
  } else {
    if ((mode & DRG_FS_MODE_READ) != 0) {
      pm |= (mode_t)(S_IRUSR | S_IRGRP | S_IROTH);
    }
    if ((mode & DRG_FS_MODE_WRITE) != 0) {
      pm |= (mode_t)S_IWUSR;
    }
    if ((mode & DRG_FS_MODE_EXEC) != 0) {
      pm |= (mode_t)(S_IXUSR | S_IXGRP | S_IXOTH);
    }
  }
  errno = 0;
  if (mkdir(path, pm) != 0) {
    return drg_fs_map_errno(errno);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_readdir(int32_t dir_handle, int32_t out_ptr,
                                                      int32_t out_cap, int32_t res_ptr) {
  drg_fs_slot *slot;
  const char *name;
  size_t nlen;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(out_ptr, out_cap)) {
    return DRG_IO_OOB;
  }
  slot = drg_fs_lookup_slot(dir_handle);
  if (slot == NULL || !slot->is_dir || slot->dir == NULL) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  }
  if (slot->pending_len > 0) {
    if (slot->pending_len > out_cap) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_RANGE;
    }
    memcpy(&drg_mem[(size_t)out_ptr], slot->pending_name, (size_t)slot->pending_len);
    drg_fs_write_i32_le(res_ptr, slot->pending_len);
    slot->pending_len = 0;
    return DRG_IO_OK;
  }
  while (1) {
    struct dirent *ent;
    errno = 0;
    ent = readdir(slot->dir);
    if (ent == NULL) {
      if (errno != 0) {
        drg_fs_zero_res(res_ptr, 4);
        return drg_fs_map_errno(errno);
      }
      drg_fs_write_i32_le(res_ptr, 0);
      return DRG_IO_OK;
    }
    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
      continue;
    }
    name = ent->d_name;
    nlen = strlen(name);
    if (nlen > (size_t)DRG_HOST_PATH_MAX) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_NAMETOOLONG;
    }
    if (nlen > (size_t)out_cap) {
      memcpy(slot->pending_name, name, nlen);
      slot->pending_name[nlen] = '\0';
      slot->pending_len = (int32_t)nlen;
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_RANGE;
    }
    if (nlen > 0u) {
      memcpy(&drg_mem[(size_t)out_ptr], name, nlen);
    }
    drg_fs_write_i32_le(res_ptr, (int32_t)nlen);
    return DRG_IO_OK;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_rename(int32_t old_ptr, int32_t old_len,
                                                     int32_t new_ptr, int32_t new_len) {
  char old_path[DRG_HOST_PATH_MAX + 1];
  char new_path[DRG_HOST_PATH_MAX + 1];
  struct stat old_st;
  struct stat new_st;
  int32_t err;
  if (!drg_host_out_buffer(old_ptr, old_len) || !drg_host_out_buffer(new_ptr, new_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(old_ptr, old_len, old_path);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_copy_path(new_ptr, new_len, new_path);
  if (err != DRG_IO_OK) {
    return err;
  }
  errno = 0;
  if (stat(old_path, &old_st) != 0) {
    return drg_fs_map_errno(errno);
  }
  errno = 0;
  if (stat(new_path, &new_st) == 0 && S_ISDIR(new_st.st_mode)) {
    return DRG_IO_EXISTS;
  }
  errno = 0;
  if (rename(old_path, new_path) != 0) {
    return drg_fs_map_errno(errno);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_remove(int32_t path_ptr, int32_t path_len,
                                                     int32_t flags) {
  char path[DRG_HOST_PATH_MAX + 1];
  struct stat st;
  int32_t err;
  if (!drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    return err;
  }
  if (flags == DRG_FS_RM_RECURSIVE) {
    return drg_fs_remove_recursive_posix(path, 0);
  }
  if (flags != DRG_FS_RM_FILE) {
    return DRG_IO_INVAL;
  }
  errno = 0;
  if (stat(path, &st) != 0) {
    return drg_fs_map_errno(errno);
  }
  errno = 0;
  if (S_ISDIR(st.st_mode)) {
    if (rmdir(path) != 0) {
      return drg_fs_map_errno(errno);
    }
    return DRG_IO_OK;
  }
  if (unlink(path) != 0) {
    return drg_fs_map_errno(errno);
  }
  return DRG_IO_OK;
}

#else /* _WIN32 */

DRG_MAYBE_UNUSED static inline int32_t drg_fs_map_win32_error(DWORD err) {
  if (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) {
    return DRG_IO_NOTFOUND;
  }
  if (err == ERROR_FILE_EXISTS || err == ERROR_ALREADY_EXISTS) {
    return DRG_IO_EXISTS;
  }
  if (err == ERROR_ACCESS_DENIED || err == ERROR_SHARING_VIOLATION ||
      err == ERROR_PRIVILEGE_NOT_HELD) {
    return DRG_IO_DENIED;
  }
  if (err == ERROR_INVALID_HANDLE) {
    return DRG_IO_BADF;
  }
  if (err == ERROR_INVALID_PARAMETER || err == ERROR_INVALID_NAME) {
    return DRG_IO_INVAL;
  }
  if (err == ERROR_DISK_FULL || err == ERROR_HANDLE_DISK_FULL) {
    return DRG_IO_NOSPC;
  }
  if (err == ERROR_SEEK || err == ERROR_NEGATIVE_SEEK) {
    return DRG_IO_RANGE;
  }
  if (err == ERROR_DIRECTORY) {
    return DRG_IO_NOTDIR;
  }
  if (err == ERROR_DIR_NOT_EMPTY) {
    return DRG_IO_NOTEMPTY;
  }
  if (err == ERROR_FILENAME_EXCED_RANGE) {
    return DRG_IO_NAMETOOLONG;
  }
  if (err == ERROR_TOO_MANY_OPEN_FILES) {
    return DRG_IO_TOOMANY;
  }
  if (err == ERROR_NOT_SUPPORTED || err == ERROR_INVALID_FUNCTION ||
      err == ERROR_CALL_NOT_IMPLEMENTED) {
    return DRG_IO_UNSUPPORTED;
  }
  if (err == ERROR_BUSY || err == ERROR_LOCK_VIOLATION) {
    return DRG_IO_BUSY;
  }
  if (err == ERROR_NOT_SAME_DEVICE) {
    return DRG_IO_XDEV;
  }
  if (err == ERROR_NO_UNICODE_TRANSLATION) {
    return DRG_IO_UTF8;
  }
  return DRG_IO_IO;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_utf8_to_wide(const char *src, int32_t len,
                                                           wchar_t *dst, int dst_cap) {
  int n;
  n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, src, (int)len, dst, dst_cap - 1);
  if (n <= 0) {
    DWORD err = GetLastError();
    if (err == ERROR_INSUFFICIENT_BUFFER) {
      return DRG_IO_NAMETOOLONG;
    }
    return DRG_IO_UTF8;
  }
  dst[n] = L'\0';
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_remove_recursive_win32(const wchar_t *wpath,
                                                                     int depth) {
  DWORD attrs;
  wchar_t pattern[DRG_HOST_PATH_MAX + 4];
  wchar_t child[DRG_HOST_PATH_MAX + 1];
  size_t plen;
  WIN32_FIND_DATAW fdata;
  HANDLE hfind;
  int32_t rc;
  if (depth > 128) {
    return DRG_IO_NAMETOOLONG;
  }
  attrs = GetFileAttributesW(wpath);
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    return drg_fs_map_win32_error(GetLastError());
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    if (!DeleteFileW(wpath)) {
      return drg_fs_map_win32_error(GetLastError());
    }
    return DRG_IO_OK;
  }
  plen = wcslen(wpath);
  if (plen + 2u > (size_t)DRG_HOST_PATH_MAX) {
    return DRG_IO_NAMETOOLONG;
  }
  memcpy(pattern, wpath, plen * sizeof(wchar_t));
  if (plen > 0u && wpath[plen - 1u] != L'\\' && wpath[plen - 1u] != L'/') {
    pattern[plen] = L'\\';
    pattern[plen + 1u] = L'*';
    pattern[plen + 2u] = L'\0';
  } else {
    pattern[plen] = L'*';
    pattern[plen + 1u] = L'\0';
  }
  hfind = FindFirstFileW(pattern, &fdata);
  if (hfind == INVALID_HANDLE_VALUE) {
    DWORD err = GetLastError();
    if (err != ERROR_FILE_NOT_FOUND) {
      return drg_fs_map_win32_error(err);
    }
  } else {
    do {
      size_t nlen;
      if (wcscmp(fdata.cFileName, L".") == 0 || wcscmp(fdata.cFileName, L"..") == 0) {
        continue;
      }
      nlen = wcslen(fdata.cFileName);
      if (plen + 1u + nlen > (size_t)DRG_HOST_PATH_MAX) {
        FindClose(hfind);
        return DRG_IO_NAMETOOLONG;
      }
      memcpy(child, wpath, plen * sizeof(wchar_t));
      if (plen > 0u && wpath[plen - 1u] != L'\\' && wpath[plen - 1u] != L'/') {
        child[plen] = L'\\';
        memcpy(child + plen + 1u, fdata.cFileName, nlen * sizeof(wchar_t));
        child[plen + 1u + nlen] = L'\0';
      } else {
        memcpy(child + plen, fdata.cFileName, nlen * sizeof(wchar_t));
        child[plen + nlen] = L'\0';
      }
      rc = drg_fs_remove_recursive_win32(child, depth + 1);
      if (rc != DRG_IO_OK) {
        FindClose(hfind);
        return rc;
      }
    } while (FindNextFileW(hfind, &fdata));
    FindClose(hfind);
  }
  if (!RemoveDirectoryW(wpath)) {
    return drg_fs_map_win32_error(GetLastError());
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_open(int32_t path_ptr, int32_t path_len,
                                                   int32_t flags, int32_t res_ptr) {
  char path[DRG_HOST_PATH_MAX + 1];
  wchar_t wpath[DRG_HOST_PATH_MAX + 1];
  int32_t err;
  uint32_t slot_idx = 0u;
  drg_fs_slot *slot;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 4);
    return err;
  }
  err = drg_fs_validate_open_flags(flags);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 4);
    return err;
  }
  err = drg_fs_utf8_to_wide(path, path_len, wpath, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 4);
    return err;
  }
  if (!drg_fs_alloc_slot(&slot_idx)) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_TOOMANY;
  }
  slot = &drg_fs_table[slot_idx];
  if ((flags & DRG_FS_O_DIRECTORY) != 0) {
    DWORD attrs = GetFileAttributesW(wpath);
    wchar_t pattern[DRG_HOST_PATH_MAX + 4];
    size_t plen = wcslen(wpath);
    HANDLE hfind;
    if (attrs == INVALID_FILE_ATTRIBUTES) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_win32_error(GetLastError());
    }
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_NOTDIR;
    }
    if (plen + 2u > (size_t)DRG_HOST_PATH_MAX) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_NAMETOOLONG;
    }
    memcpy(pattern, wpath, plen * sizeof(wchar_t));
    if (plen > 0u && wpath[plen - 1u] != L'\\' && wpath[plen - 1u] != L'/') {
      pattern[plen] = L'\\';
      pattern[plen + 1u] = L'*';
      pattern[plen + 2u] = L'\0';
    } else {
      pattern[plen] = L'*';
      pattern[plen + 1u] = L'\0';
    }
    hfind = FindFirstFileW(pattern, &slot->win_find_data);
    if (hfind == INVALID_HANDLE_VALUE) {
      DWORD werr = GetLastError();
      if (werr != ERROR_FILE_NOT_FOUND) {
        drg_fs_zero_res(res_ptr, 4);
        return drg_fs_map_win32_error(werr);
      }
      slot->win_first_pending = 0;
    } else {
      slot->win_first_pending = 1;
    }
    slot->in_use = 1u;
    slot->is_dir = 1u;
    slot->flags = flags;
    slot->handle = hfind;
    slot->pending_len = 0;
    drg_fs_write_i32_le(res_ptr, drg_fs_make_handle(slot_idx, slot->gen));
    return DRG_IO_OK;
  }
  {
    DWORD access = 0;
    DWORD creation = OPEN_EXISTING;
    HANDLE h;
    if ((flags & DRG_FS_O_READ) != 0) {
      access |= GENERIC_READ;
    }
    if ((flags & DRG_FS_O_WRITE) != 0) {
      if ((flags & DRG_FS_O_APPEND) != 0 && (flags & DRG_FS_O_READ) == 0) {
        access |= FILE_APPEND_DATA;
      } else {
        access |= GENERIC_WRITE;
      }
    }
    if ((flags & DRG_FS_O_CREATE) != 0 && (flags & DRG_FS_O_EXCLUSIVE) != 0) {
      creation = CREATE_NEW;
    } else if ((flags & DRG_FS_O_CREATE) != 0 && (flags & DRG_FS_O_TRUNCATE) != 0) {
      creation = CREATE_ALWAYS;
    } else if ((flags & DRG_FS_O_CREATE) != 0) {
      creation = OPEN_ALWAYS;
    } else if ((flags & DRG_FS_O_TRUNCATE) != 0) {
      creation = TRUNCATE_EXISTING;
    }
    h = CreateFileW(wpath, access, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, creation,
                    FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_win32_error(GetLastError());
    }
    slot->in_use = 1u;
    slot->is_dir = 0u;
    slot->flags = flags;
    slot->handle = h;
    slot->win_first_pending = 0;
    slot->pending_len = 0;
    drg_fs_write_i32_le(res_ptr, drg_fs_make_handle(slot_idx, slot->gen));
    return DRG_IO_OK;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_read(int32_t handle, int32_t out_ptr,
                                                   int32_t out_cap, int32_t res_ptr) {
  HANDLE h;
  DWORD got = 0;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(out_ptr, out_cap)) {
    return DRG_IO_OOB;
  }
  if (handle == DRG_FS_STDIN) {
    h = GetStdHandle(STD_INPUT_HANDLE);
    if (h == INVALID_HANDLE_VALUE || h == NULL) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
  } else if (handle == DRG_FS_STDOUT || handle == DRG_FS_STDERR) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  } else {
    drg_fs_slot *slot = drg_fs_lookup_slot(handle);
    if (slot == NULL || slot->is_dir || (slot->flags & DRG_FS_O_READ) == 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
    h = slot->handle;
  }
  if (out_cap == 0) {
    drg_fs_write_i32_le(res_ptr, 0);
    return DRG_IO_OK;
  }
  if (!ReadFile(h, &drg_mem[(size_t)out_ptr], (DWORD)out_cap, &got, NULL)) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_win32_error(GetLastError());
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)got);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_write(int32_t handle, int32_t data_ptr,
                                                    int32_t data_len, int32_t res_ptr) {
  HANDLE h;
  DWORD put = 0;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(data_ptr, data_len)) {
    return DRG_IO_OOB;
  }
  if (handle == DRG_FS_STDOUT || handle == DRG_FS_STDERR) {
    FILE *stream = (handle == DRG_FS_STDOUT) ? stdout : stderr;
    fflush(stream);
    h = GetStdHandle(handle == DRG_FS_STDOUT ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE);
    if (h == INVALID_HANDLE_VALUE || h == NULL) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
  } else if (handle == DRG_FS_STDIN) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  } else {
    drg_fs_slot *slot = drg_fs_lookup_slot(handle);
    if (slot == NULL || slot->is_dir || (slot->flags & DRG_FS_O_WRITE) == 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_BADF;
    }
    h = slot->handle;
    if ((slot->flags & DRG_FS_O_APPEND) != 0 && (slot->flags & DRG_FS_O_READ) != 0) {
      LARGE_INTEGER zero;
      zero.QuadPart = 0;
      if (!SetFilePointerEx(h, zero, NULL, FILE_END)) {
        drg_fs_zero_res(res_ptr, 4);
        return drg_fs_map_win32_error(GetLastError());
      }
    }
  }
  if (data_len == 0) {
    drg_fs_write_i32_le(res_ptr, 0);
    return DRG_IO_OK;
  }
  if (!WriteFile(h, &drg_mem[(size_t)data_ptr], (DWORD)data_len, &put, NULL)) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_win32_error(GetLastError());
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)put);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_seek(int32_t handle, int32_t offset,
                                                   int32_t whence, int32_t res_ptr) {
  drg_fs_slot *slot;
  LARGE_INTEGER zero;
  LARGE_INTEGER base;
  LARGE_INTEGER target;
  LARGE_INTEGER cur;
  zero.QuadPart = 0;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_IO_OOB;
  }
  if (drg_fs_is_std(handle)) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_RANGE;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL || slot->is_dir) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  }
  if (whence == DRG_FS_SEEK_SET) {
    base.QuadPart = 0;
  } else if (whence == DRG_FS_SEEK_CUR) {
    if (!SetFilePointerEx(slot->handle, zero, &base, FILE_CURRENT)) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_win32_error(GetLastError());
    }
  } else if (whence == DRG_FS_SEEK_END) {
    if (!SetFilePointerEx(slot->handle, zero, &base, FILE_END)) {
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_win32_error(GetLastError());
    }
  } else {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_INVAL;
  }
  if ((int64_t)base.QuadPart + (int64_t)offset < 0 ||
      (int64_t)base.QuadPart + (int64_t)offset > (int64_t)INT32_MAX) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_RANGE;
  }
  target.QuadPart = (LONGLONG)((int64_t)base.QuadPart + (int64_t)offset);
  if (!SetFilePointerEx(slot->handle, target, &cur, FILE_BEGIN)) {
    drg_fs_zero_res(res_ptr, 4);
    return drg_fs_map_win32_error(GetLastError());
  }
  drg_fs_write_i32_le(res_ptr, (int32_t)cur.QuadPart);
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_flush(int32_t handle) {
  drg_fs_slot *slot;
  if (handle == DRG_FS_STDIN) {
    return DRG_IO_OK;
  }
  if (handle == DRG_FS_STDOUT) {
    fflush(stdout);
    return DRG_IO_OK;
  }
  if (handle == DRG_FS_STDERR) {
    fflush(stderr);
    return DRG_IO_OK;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL || slot->is_dir) {
    return DRG_IO_BADF;
  }
  if ((slot->flags & DRG_FS_O_WRITE) == 0) {
    return DRG_IO_OK;
  }
  if (!FlushFileBuffers(slot->handle)) {
    return drg_fs_map_win32_error(GetLastError());
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_close(int32_t handle) {
  drg_fs_slot *slot;
  int ok = 1;
  DWORD err = 0;
  if (drg_fs_is_std(handle)) {
    return DRG_IO_BADF;
  }
  slot = drg_fs_lookup_slot(handle);
  if (slot == NULL) {
    return DRG_IO_BADF;
  }
  if (slot->is_dir) {
    if (slot->handle != INVALID_HANDLE_VALUE) {
      if (!FindClose(slot->handle)) {
        ok = 0;
        err = GetLastError();
      }
    }
    slot->handle = INVALID_HANDLE_VALUE;
    slot->win_first_pending = 0;
  } else {
    if (!CloseHandle(slot->handle)) {
      ok = 0;
      err = GetLastError();
    }
    slot->handle = INVALID_HANDLE_VALUE;
  }
  slot->in_use = 0u;
  slot->is_dir = 0u;
  slot->flags = 0;
  slot->pending_len = 0;
  slot->gen = (slot->gen + 1u) & DRG_FS_GEN_MASK;
  if (!ok) {
    return drg_fs_map_win32_error(err);
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_stat(int32_t path_ptr, int32_t path_len,
                                                   int32_t res_ptr) {
  char path[DRG_HOST_PATH_MAX + 1];
  wchar_t wpath[DRG_HOST_PATH_MAX + 1];
  WIN32_FILE_ATTRIBUTE_DATA info;
  int32_t err;
  int32_t kind;
  uint64_t size;
  int32_t mode;
  uint64_t ticks;
  uint64_t mtime;
  if (!drg_host_out_buffer(res_ptr, 24) || !drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 24);
    return err;
  }
  err = drg_fs_utf8_to_wide(path, path_len, wpath, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    drg_fs_zero_res(res_ptr, 24);
    return err;
  }
  if (!GetFileAttributesExW(wpath, GetFileExInfoStandard, &info)) {
    drg_fs_zero_res(res_ptr, 24);
    return drg_fs_map_win32_error(GetLastError());
  }
  kind = (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0
             ? DRG_FS_KIND_DIR
             : DRG_FS_KIND_FILE;
  size = ((uint64_t)info.nFileSizeHigh << 32) | (uint64_t)info.nFileSizeLow;
  mode = DRG_FS_MODE_READ;
  if ((info.dwFileAttributes & FILE_ATTRIBUTE_READONLY) == 0) {
    mode |= DRG_FS_MODE_WRITE;
  }
  ticks = ((uint64_t)info.ftLastWriteTime.dwHighDateTime << 32) |
          (uint64_t)info.ftLastWriteTime.dwLowDateTime;
  if (ticks >= UINT64_C(116444736000000000)) {
    mtime = (ticks - UINT64_C(116444736000000000)) / UINT64_C(10000000);
  } else {
    mtime = UINT64_C(0);
  }
  drg_fs_write_i32_le(res_ptr + 0, kind);
  drg_fs_write_i32_le(res_ptr + 4, (int32_t)(uint32_t)(size & UINT64_C(0xFFFFFFFF)));
  drg_fs_write_i32_le(res_ptr + 8, (int32_t)(uint32_t)(size >> 32));
  drg_fs_write_i32_le(res_ptr + 12, mode);
  drg_fs_write_i32_le(res_ptr + 16, (int32_t)(uint32_t)(mtime & UINT64_C(0xFFFFFFFF)));
  drg_fs_write_i32_le(res_ptr + 20, (int32_t)(uint32_t)(mtime >> 32));
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_mkdir(int32_t path_ptr, int32_t path_len,
                                                    int32_t mode) {
  char path[DRG_HOST_PATH_MAX + 1];
  wchar_t wpath[DRG_HOST_PATH_MAX + 1];
  int32_t err;
  (void)mode;
  if (!drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_utf8_to_wide(path, path_len, wpath, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    return err;
  }
  if (!CreateDirectoryW(wpath, NULL)) {
    return drg_fs_map_win32_error(GetLastError());
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_readdir(int32_t dir_handle, int32_t out_ptr,
                                                      int32_t out_cap, int32_t res_ptr) {
  drg_fs_slot *slot;
  char name_buf[DRG_HOST_PATH_MAX + 1];
  int nlen;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(out_ptr, out_cap)) {
    return DRG_IO_OOB;
  }
  slot = drg_fs_lookup_slot(dir_handle);
  if (slot == NULL || !slot->is_dir) {
    drg_fs_zero_res(res_ptr, 4);
    return DRG_IO_BADF;
  }
  if (slot->pending_len > 0) {
    if (slot->pending_len > out_cap) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_RANGE;
    }
    memcpy(&drg_mem[(size_t)out_ptr], slot->pending_name, (size_t)slot->pending_len);
    drg_fs_write_i32_le(res_ptr, slot->pending_len);
    slot->pending_len = 0;
    return DRG_IO_OK;
  }
  if (slot->handle == INVALID_HANDLE_VALUE) {
    drg_fs_write_i32_le(res_ptr, 0);
    return DRG_IO_OK;
  }
  while (1) {
    if (slot->win_first_pending) {
      slot->win_first_pending = 0;
    } else if (!FindNextFileW(slot->handle, &slot->win_find_data)) {
      DWORD werr = GetLastError();
      if (werr == ERROR_NO_MORE_FILES) {
        drg_fs_write_i32_le(res_ptr, 0);
        return DRG_IO_OK;
      }
      drg_fs_zero_res(res_ptr, 4);
      return drg_fs_map_win32_error(werr);
    }
    if (wcscmp(slot->win_find_data.cFileName, L".") == 0 ||
        wcscmp(slot->win_find_data.cFileName, L"..") == 0) {
      continue;
    }
    nlen = WideCharToMultiByte(CP_UTF8, 0, slot->win_find_data.cFileName, -1,
                               name_buf, DRG_HOST_PATH_MAX + 1, NULL, NULL);
    if (nlen <= 0) {
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_UTF8;
    }
    nlen -= 1;
    if (nlen > out_cap) {
      memcpy(slot->pending_name, name_buf, (size_t)nlen);
      slot->pending_name[nlen] = '\0';
      slot->pending_len = (int32_t)nlen;
      drg_fs_zero_res(res_ptr, 4);
      return DRG_IO_RANGE;
    }
    if (nlen > 0) {
      memcpy(&drg_mem[(size_t)out_ptr], name_buf, (size_t)nlen);
    }
    drg_fs_write_i32_le(res_ptr, (int32_t)nlen);
    return DRG_IO_OK;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_rename(int32_t old_ptr, int32_t old_len,
                                                     int32_t new_ptr, int32_t new_len) {
  char old_path[DRG_HOST_PATH_MAX + 1];
  char new_path[DRG_HOST_PATH_MAX + 1];
  wchar_t wold[DRG_HOST_PATH_MAX + 1];
  wchar_t wnew[DRG_HOST_PATH_MAX + 1];
  DWORD old_attrs;
  DWORD new_attrs;
  int32_t err;
  if (!drg_host_out_buffer(old_ptr, old_len) || !drg_host_out_buffer(new_ptr, new_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(old_ptr, old_len, old_path);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_copy_path(new_ptr, new_len, new_path);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_utf8_to_wide(old_path, old_len, wold, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_utf8_to_wide(new_path, new_len, wnew, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    return err;
  }
  old_attrs = GetFileAttributesW(wold);
  if (old_attrs == INVALID_FILE_ATTRIBUTES) {
    return drg_fs_map_win32_error(GetLastError());
  }
  new_attrs = GetFileAttributesW(wnew);
  if (new_attrs != INVALID_FILE_ATTRIBUTES &&
      (new_attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    return DRG_IO_EXISTS;
  }
  if (!MoveFileExW(wold, wnew, MOVEFILE_REPLACE_EXISTING)) {
    return drg_fs_map_win32_error(GetLastError());
  }
  return DRG_IO_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_fs_remove(int32_t path_ptr, int32_t path_len,
                                                     int32_t flags) {
  char path[DRG_HOST_PATH_MAX + 1];
  wchar_t wpath[DRG_HOST_PATH_MAX + 1];
  DWORD attrs;
  int32_t err;
  if (!drg_host_out_buffer(path_ptr, path_len)) {
    return DRG_IO_OOB;
  }
  err = drg_fs_copy_path(path_ptr, path_len, path);
  if (err != DRG_IO_OK) {
    return err;
  }
  err = drg_fs_utf8_to_wide(path, path_len, wpath, DRG_HOST_PATH_MAX + 1);
  if (err != DRG_IO_OK) {
    return err;
  }
  if (flags == DRG_FS_RM_RECURSIVE) {
    return drg_fs_remove_recursive_win32(wpath, 0);
  }
  if (flags != DRG_FS_RM_FILE) {
    return DRG_IO_INVAL;
  }
  attrs = GetFileAttributesW(wpath);
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    return drg_fs_map_win32_error(GetLastError());
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    if (!RemoveDirectoryW(wpath)) {
      return drg_fs_map_win32_error(GetLastError());
    }
    return DRG_IO_OK;
  }
  if (!DeleteFileW(wpath)) {
    return drg_fs_map_win32_error(GetLastError());
  }
  return DRG_IO_OK;
}

#endif /* _WIN32 */

/* Close every live handle in ascending slot order after flushing writable handles.
 * Invoked by drg_proc_exit per docs/FS_IO.md section 3.4. */
DRG_MAYBE_UNUSED static inline void drg_fs_close_all(void) {
  uint32_t i;
  for (i = DRG_FS_FIRST_HANDLE; i < DRG_FS_MAX_HANDLES; i += 1u) {
    if (drg_fs_table[i].in_use && !drg_fs_table[i].is_dir &&
        (drg_fs_table[i].flags & DRG_FS_O_WRITE) != 0) {
      drg_fs_flush(drg_fs_make_handle(i, drg_fs_table[i].gen));
    }
  }
  for (i = DRG_FS_FIRST_HANDLE; i < DRG_FS_MAX_HANDLES; i += 1u) {
    if (drg_fs_table[i].in_use) {
      drg_fs_close(drg_fs_make_handle(i, drg_fs_table[i].gen));
    }
  }
}

/* ---------------------------------------------------------------------------------------
 * Capability gated TCP/UDP sockets and deterministic polling (issue #185, docs/NET_IO.md)
 *
 * When DRG_ENABLE_NET is not defined, no socket header is included and every helper
 * compiles to a one-line stub returning DRG_NET_NOT_SUPPORTED. When DRG_ENABLE_NET is
 * defined, POSIX sockets/poll(2) or Win32 Winsock2/WSAPoll are used behind a fixed
 * 32-slot generational handle table with 24-byte IPv4/IPv6 address records (no DNS).
 * ------------------------------------------------------------------------------------- */

#define DRG_NET_MAX_HANDLES        32u
#define DRG_NET_FIRST_HANDLE       1u
#define DRG_NET_BACKLOG_MAX        128
#define DRG_NET_ADDR_BYTES         24
#define DRG_NET_POLL_ENTRY_BYTES   8
#define DRG_NET_POLL_RESULT_BYTES  12
#define DRG_NET_POLL_MAX_MS        2147483

#define DRG_NET_AF_INET            4
#define DRG_NET_AF_INET6           6

#define DRG_NET_INTEREST_READ      1
#define DRG_NET_INTEREST_WRITE     2
#define DRG_NET_INTEREST_MASK      3

#define DRG_NET_READY_READ         1
#define DRG_NET_READY_WRITE        2
#define DRG_NET_READY_FAILED       4

#define DRG_NET_POLL_NOW           0
#define DRG_NET_POLL_FOREVER       (-1)

#define DRG_NET_OK                 0
#define DRG_NET_WOULD_BLOCK        1
#define DRG_NET_CONN_REFUSED       2
#define DRG_NET_CONN_RESET         3
#define DRG_NET_TIMED_OUT          4
#define DRG_NET_ADDR_IN_USE        5
#define DRG_NET_INVALID_ADDR       6
#define DRG_NET_BROKEN_PIPE        7
#define DRG_NET_INTERRUPTED        8
#define DRG_NET_PERMISSION_DENIED  9
#define DRG_NET_NOT_SUPPORTED      10
#define DRG_NET_IN_PROGRESS        11
#define DRG_NET_INVALID_ARG        12
#define DRG_NET_BAD_HANDLE         13
#define DRG_NET_TOOMANY            14
#define DRG_NET_OOB                15
#define DRG_NET_UNREACHABLE        16
#define DRG_NET_MSG_SIZE           17
#define DRG_NET_IO                 18

#if !defined(DRG_ENABLE_NET)

DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_listen(int32_t addr_ptr, int32_t backlog, int32_t res_ptr) {
  (void)addr_ptr; (void)backlog; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_accept(int32_t listener, int32_t res_ptr, int32_t addr_ptr) {
  (void)listener; (void)res_ptr; (void)addr_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_connect(int32_t addr_ptr, int32_t res_ptr) {
  (void)addr_ptr; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_read(int32_t sock, int32_t out_ptr, int32_t out_cap, int32_t res_ptr) {
  (void)sock; (void)out_ptr; (void)out_cap; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_write(int32_t sock, int32_t data_ptr, int32_t data_len, int32_t res_ptr) {
  (void)sock; (void)data_ptr; (void)data_len; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_bind(int32_t addr_ptr, int32_t res_ptr) {
  (void)addr_ptr; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_send(int32_t sock, int32_t addr_ptr, int32_t data_ptr, int32_t data_len, int32_t res_ptr) {
  (void)sock; (void)addr_ptr; (void)data_ptr; (void)data_len; (void)res_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_recv(int32_t sock, int32_t out_ptr, int32_t out_cap, int32_t res_ptr, int32_t addr_ptr) {
  (void)sock; (void)out_ptr; (void)out_cap; (void)res_ptr; (void)addr_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_close(int32_t sock) {
  (void)sock; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_net_poll(int32_t entries_ptr, int32_t entry_count, int32_t timeout_ms, int32_t results_ptr, int32_t count_ptr) {
  (void)entries_ptr; (void)entry_count; (void)timeout_ms; (void)results_ptr; (void)count_ptr; return DRG_NET_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline void drg_net_close_all(void) {}

#else /* defined(DRG_ENABLE_NET) */

#define DRG_NET_SLOT_MASK     0x3Fu
#define DRG_NET_GEN_SHIFT     6u
#define DRG_NET_GEN_MASK      0x00FFFFFFu

#define DRG_NET_KIND_NONE     0
#define DRG_NET_KIND_LISTENER 1
#define DRG_NET_KIND_TCP      2
#define DRG_NET_KIND_UDP      3

#if defined(_WIN32)
typedef SOCKET drg_net_fd_t;
#define DRG_NET_INVALID_FD INVALID_SOCKET
#define DRG_NET_BAD_FD(f) ((f) == INVALID_SOCKET)
typedef WSAPOLLFD drg_net_pollfd_t;
typedef int drg_net_socklen_t;
#else
typedef int drg_net_fd_t;
#define DRG_NET_INVALID_FD (-1)
#define DRG_NET_BAD_FD(f) ((f) < 0)
typedef struct pollfd drg_net_pollfd_t;
typedef socklen_t drg_net_socklen_t;
#endif

typedef struct drg_net_slot {
  drg_net_fd_t fd;
  int in_use;
  int kind;
  int family;
  int connecting;
  int has_err;
  int32_t stored_err;
  uint32_t gen;
} drg_net_slot;

/* Slot 0 is unused so issued handles start at 1 and 0 is always invalid. */
DRG_MAYBE_UNUSED static drg_net_slot drg_net_table[DRG_NET_MAX_HANDLES + 1u];

DRG_MAYBE_UNUSED static inline void drg_net_write_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_mem[(size_t)ptr + 0u] = (uint8_t)(u & 0xFFu);
  drg_mem[(size_t)ptr + 1u] = (uint8_t)((u >> 8) & 0xFFu);
  drg_mem[(size_t)ptr + 2u] = (uint8_t)((u >> 16) & 0xFFu);
  drg_mem[(size_t)ptr + 3u] = (uint8_t)((u >> 24) & 0xFFu);
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_read_i32_le(int32_t ptr) {
  uint32_t u = ((uint32_t)drg_mem[(size_t)ptr + 0u]) |
               ((uint32_t)drg_mem[(size_t)ptr + 1u] << 8) |
               ((uint32_t)drg_mem[(size_t)ptr + 2u] << 16) |
               ((uint32_t)drg_mem[(size_t)ptr + 3u] << 24);
  return (int32_t)u;
}

DRG_MAYBE_UNUSED static inline void drg_net_zero_res(int32_t res_ptr) {
  if (drg_host_out_buffer(res_ptr, 4)) {
    drg_net_write_i32_le(res_ptr, 0);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_make_handle(uint32_t slot, uint32_t gen) {
  return (int32_t)(((gen & DRG_NET_GEN_MASK) << DRG_NET_GEN_SHIFT) | (slot & DRG_NET_SLOT_MASK));
}

DRG_MAYBE_UNUSED static inline drg_net_slot *drg_net_lookup_slot(int32_t word, uint32_t *out_idx) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_NET_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_NET_GEN_SHIFT) & DRG_NET_GEN_MASK;
  if (slot < DRG_NET_FIRST_HANDLE || slot > DRG_NET_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_net_table[slot].in_use || drg_net_table[slot].gen != gen) {
    return NULL;
  }
  if (out_idx != NULL) {
    *out_idx = slot;
  }
  return &drg_net_table[slot];
}

DRG_MAYBE_UNUSED static inline int drg_net_alloc_slot(uint32_t *out_slot) {
  uint32_t i;
  for (i = DRG_NET_FIRST_HANDLE; i <= DRG_NET_MAX_HANDLES; i += 1u) {
    if (!drg_net_table[i].in_use) {
      *out_slot = i;
      return 1;
    }
  }
  return 0;
}

DRG_MAYBE_UNUSED static inline int drg_net_init_platform(void) {
#if defined(_WIN32)
  static int initialized = 0;
  static int ok = 0;
  if (!initialized) {
    WSADATA wsa;
    initialized = 1;
    ok = (WSAStartup(MAKEWORD(2, 2), &wsa) == 0);
  }
  return ok;
#else
  return 1;
#endif
}

DRG_MAYBE_UNUSED static inline void drg_net_close_fd(drg_net_fd_t fd) {
#if defined(_WIN32)
  closesocket(fd);
#else
  close(fd);
#endif
}

DRG_MAYBE_UNUSED static inline int drg_net_last_err(void) {
#if defined(_WIN32)
  return WSAGetLastError();
#else
  return errno;
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_map_err(int err, int is_addr_op, int is_write) {
#if defined(_WIN32)
  (void)is_addr_op;
  switch (err) {
    case WSAEWOULDBLOCK:
      return DRG_NET_WOULD_BLOCK;
    case WSAECONNREFUSED:
      return DRG_NET_CONN_REFUSED;
    case WSAECONNRESET:
    case WSAECONNABORTED:
    case WSAENOTCONN:
      return DRG_NET_CONN_RESET;
    case WSAESHUTDOWN:
      return is_write ? DRG_NET_BROKEN_PIPE : DRG_NET_CONN_RESET;
    case WSAETIMEDOUT:
      return DRG_NET_TIMED_OUT;
    case WSAEADDRINUSE:
      return DRG_NET_ADDR_IN_USE;
    case WSAEADDRNOTAVAIL:
    case WSAEAFNOSUPPORT:
    case WSAEPROTONOSUPPORT:
    case WSAESOCKTNOSUPPORT:
      return DRG_NET_INVALID_ADDR;
    case WSAEINTR:
      return DRG_NET_INTERRUPTED;
    case WSAEACCES:
      return DRG_NET_PERMISSION_DENIED;
    case WSAEOPNOTSUPP:
    case WSASYSCALLFAILURE:
      return DRG_NET_NOT_SUPPORTED;
    case WSAEINPROGRESS:
    case WSAEALREADY:
      return DRG_NET_IN_PROGRESS;
    case WSAEINVAL:
      return DRG_NET_INVALID_ARG;
    case WSAENOTSOCK:
    case WSAEBADF:
      return DRG_NET_BAD_HANDLE;
    case WSAEMFILE:
      return DRG_NET_TOOMANY;
    case WSAENETUNREACH:
    case WSAEHOSTUNREACH:
    case WSAENETDOWN:
    case WSAEHOSTDOWN:
      return DRG_NET_UNREACHABLE;
    case WSAEMSGSIZE:
      return DRG_NET_MSG_SIZE;
    default:
      return DRG_NET_IO;
  }
#else
  (void)is_write;
  if (err == EAGAIN || err == EWOULDBLOCK || err == EINPROGRESS) {
    return DRG_NET_WOULD_BLOCK;
  }
  if (err == ECONNREFUSED) {
    return DRG_NET_CONN_REFUSED;
  }
  if (err == ECONNRESET || err == ECONNABORTED || err == ENOTCONN
#ifdef ESHUTDOWN
      || err == ESHUTDOWN
#endif
  ) {
    return DRG_NET_CONN_RESET;
  }
  if (err == ETIMEDOUT) {
    return DRG_NET_TIMED_OUT;
  }
  if (err == EADDRINUSE) {
    return DRG_NET_ADDR_IN_USE;
  }
  if (err == EADDRNOTAVAIL || err == EAFNOSUPPORT || err == EPROTONOSUPPORT
#ifdef ESOCKTNOSUPPORT
      || err == ESOCKTNOSUPPORT
#endif
  ) {
    return DRG_NET_INVALID_ADDR;
  }
  if (err == EPIPE) {
    return DRG_NET_BROKEN_PIPE;
  }
  if (err == EINTR) {
    return DRG_NET_INTERRUPTED;
  }
  if (err == EACCES || err == EPERM) {
    return DRG_NET_PERMISSION_DENIED;
  }
  if (err == ENOSYS || err == EOPNOTSUPP
#ifdef EPFNOSUPPORT
      || err == EPFNOSUPPORT
#endif
  ) {
    return DRG_NET_NOT_SUPPORTED;
  }
  if (err == EALREADY) {
    return DRG_NET_IN_PROGRESS;
  }
  if (err == EINVAL) {
    return is_addr_op ? DRG_NET_INVALID_ADDR : DRG_NET_INVALID_ARG;
  }
  if (err == EBADF || err == ENOTSOCK) {
    return DRG_NET_BAD_HANDLE;
  }
  if (err == EMFILE || err == ENFILE) {
    return DRG_NET_TOOMANY;
  }
  if (err == ENETUNREACH || err == EHOSTUNREACH
#ifdef ENETDOWN
      || err == ENETDOWN
#endif
#ifdef EHOSTDOWN
      || err == EHOSTDOWN
#endif
  ) {
    return DRG_NET_UNREACHABLE;
  }
  if (err == EMSGSIZE) {
    return DRG_NET_MSG_SIZE;
  }
  return DRG_NET_IO;
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_configure_socket(drg_net_fd_t fd, int family) {
#if defined(_WIN32)
  u_long one = 1u;
  if (ioctlsocket(fd, FIONBIO, &one) != 0) {
    return drg_net_map_err(drg_net_last_err(), 0, 0);
  }
  if (family == DRG_NET_AF_INET6) {
    int v6only = 1;
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, (const char *)&v6only, (int)sizeof(v6only)) != 0) {
      return drg_net_map_err(drg_net_last_err(), 0, 0);
    }
  }
  return DRG_NET_OK;
#else
  int flags;
  errno = 0;
  flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0) {
    return drg_net_map_err(errno, 0, 0);
  }
  errno = 0;
  if (fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
    return drg_net_map_err(errno, 0, 0);
  }
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
  {
    int nosig = 1;
    errno = 0;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, (socklen_t)sizeof(nosig)) != 0) {
      return drg_net_map_err(errno, 0, 0);
    }
  }
#endif
  if (family == DRG_NET_AF_INET6) {
    int v6only = 1;
    errno = 0;
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, (socklen_t)sizeof(v6only)) != 0) {
      return drg_net_map_err(errno, 0, 0);
    }
  }
  return DRG_NET_OK;
#endif
}

DRG_MAYBE_UNUSED static inline int64_t drg_net_now_ms(void) {
#if defined(_WIN32)
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    return 0;
  }
  return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000L);
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_decode_addr(int32_t ptr,
                                                           struct sockaddr_storage *ss,
                                                           drg_net_socklen_t *out_len,
                                                           int *out_family,
                                                           int require_nonzero_port) {
  int32_t family = drg_net_read_i32_le(ptr);
  int32_t port = drg_net_read_i32_le(ptr + 4);
  if (port < 0 || port > 65535) {
    return DRG_NET_INVALID_ADDR;
  }
  if (require_nonzero_port && port == 0) {
    return DRG_NET_INVALID_ADDR;
  }
  memset(ss, 0, sizeof(*ss));
  if (family == DRG_NET_AF_INET) {
    struct sockaddr_in sin;
    size_t i;
    for (i = 12u; i < (size_t)DRG_NET_ADDR_BYTES; i += 1u) {
      if (drg_mem[(size_t)ptr + i] != 0u) {
        return DRG_NET_INVALID_ADDR;
      }
    }
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons((uint16_t)port);
    memcpy(&sin.sin_addr, &drg_mem[(size_t)ptr + 8u], 4u);
    memcpy(ss, &sin, sizeof(sin));
    *out_len = (drg_net_socklen_t)sizeof(sin);
    if (out_family != NULL) {
      *out_family = DRG_NET_AF_INET;
    }
    return DRG_NET_OK;
  }
  if (family == DRG_NET_AF_INET6) {
    struct sockaddr_in6 sin6;
    memset(&sin6, 0, sizeof(sin6));
    sin6.sin6_family = AF_INET6;
    sin6.sin6_port = htons((uint16_t)port);
    memcpy(&sin6.sin6_addr, &drg_mem[(size_t)ptr + 8u], 16u);
    memcpy(ss, &sin6, sizeof(sin6));
    *out_len = (drg_net_socklen_t)sizeof(sin6);
    if (out_family != NULL) {
      *out_family = DRG_NET_AF_INET6;
    }
    return DRG_NET_OK;
  }
  return DRG_NET_INVALID_ADDR;
}

DRG_MAYBE_UNUSED static inline void drg_net_encode_addr(int32_t ptr,
                                                        const struct sockaddr_storage *ss) {
  memset(&drg_mem[(size_t)ptr], 0, (size_t)DRG_NET_ADDR_BYTES);
  if (ss->ss_family == AF_INET) {
    struct sockaddr_in sin;
    memcpy(&sin, ss, sizeof(sin));
    drg_net_write_i32_le(ptr, DRG_NET_AF_INET);
    drg_net_write_i32_le(ptr + 4, (int32_t)ntohs(sin.sin_port));
    memcpy(&drg_mem[(size_t)ptr + 8u], &sin.sin_addr, 4u);
  } else if (ss->ss_family == AF_INET6) {
    struct sockaddr_in6 sin6;
    memcpy(&sin6, ss, sizeof(sin6));
    drg_net_write_i32_le(ptr, DRG_NET_AF_INET6);
    drg_net_write_i32_le(ptr + 4, (int32_t)ntohs(sin6.sin6_port));
    memcpy(&drg_mem[(size_t)ptr + 8u], &sin6.sin6_addr, 16u);
  }
}

DRG_MAYBE_UNUSED static inline int drg_net_read_so_error(drg_net_fd_t fd, int *out_err) {
  int so_err = 0;
  drg_net_socklen_t so_len = (drg_net_socklen_t)sizeof(so_err);
#if defined(_WIN32)
  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, (char *)&so_err, &so_len) != 0) {
    return drg_net_last_err();
  }
#else
  errno = 0;
  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0) {
    return errno;
  }
#endif
  *out_err = so_err;
  return 0;
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_listen(int32_t addr_ptr, int32_t backlog,
                                                          int32_t res_ptr) {
  struct sockaddr_storage ss;
  drg_net_socklen_t alen = 0;
  int family = 0;
  uint32_t slot_idx = 0u;
  drg_net_fd_t fd;
  int32_t rc;
  struct sockaddr_storage bound;
  drg_net_socklen_t blen = (drg_net_socklen_t)sizeof(bound);
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  if (backlog < 1) {
    return DRG_NET_INVALID_ARG;
  }
  if (backlog > DRG_NET_BACKLOG_MAX) {
    backlog = DRG_NET_BACKLOG_MAX;
  }
  rc = drg_net_decode_addr(addr_ptr, &ss, &alen, &family, 0);
  if (rc != DRG_NET_OK) {
    return rc;
  }
  if (!drg_net_alloc_slot(&slot_idx)) {
    return DRG_NET_TOOMANY;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  fd = socket(family == DRG_NET_AF_INET6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
  if (DRG_NET_BAD_FD(fd)) {
    return drg_net_map_err(drg_net_last_err(), 1, 0);
  }
  rc = drg_net_configure_socket(fd, family);
  if (rc != DRG_NET_OK) {
    drg_net_close_fd(fd);
    return rc;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  if (bind(fd, (const struct sockaddr *)&ss, alen) != 0) {
    rc = drg_net_map_err(drg_net_last_err(), 1, 0);
    drg_net_close_fd(fd);
    return rc;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  if (listen(fd, backlog) != 0) {
    rc = drg_net_map_err(drg_net_last_err(), 0, 0);
    drg_net_close_fd(fd);
    return rc;
  }
  memset(&bound, 0, sizeof(bound));
#if !defined(_WIN32)
  errno = 0;
#endif
  if (getsockname(fd, (struct sockaddr *)&bound, &blen) != 0) {
    rc = drg_net_map_err(drg_net_last_err(), 0, 0);
    drg_net_close_fd(fd);
    return rc;
  }
  drg_net_encode_addr(addr_ptr, &bound);
  drg_net_table[slot_idx].fd = fd;
  drg_net_table[slot_idx].in_use = 1;
  drg_net_table[slot_idx].kind = DRG_NET_KIND_LISTENER;
  drg_net_table[slot_idx].family = family;
  drg_net_table[slot_idx].connecting = 0;
  drg_net_table[slot_idx].has_err = 0;
  drg_net_table[slot_idx].stored_err = DRG_NET_OK;
  drg_net_write_i32_le(res_ptr, drg_net_make_handle(slot_idx, drg_net_table[slot_idx].gen));
  return DRG_NET_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_accept(int32_t listener, int32_t res_ptr,
                                                          int32_t addr_ptr) {
  drg_net_slot *slot;
  uint32_t new_idx = 0u;
  struct sockaddr_storage peer;
  drg_net_socklen_t plen;
  drg_net_fd_t cfd;
  int32_t rc;
  if (!drg_host_out_buffer(res_ptr, 4) ||
      (addr_ptr != 0 && !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES))) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(listener, NULL);
  if (slot == NULL || slot->kind != DRG_NET_KIND_LISTENER) {
    return DRG_NET_BAD_HANDLE;
  }
  if (!drg_net_alloc_slot(&new_idx)) {
    return DRG_NET_TOOMANY;
  }
  for (;;) {
    memset(&peer, 0, sizeof(peer));
    plen = (drg_net_socklen_t)sizeof(peer);
#if !defined(_WIN32)
    errno = 0;
#endif
    cfd = accept(slot->fd, (struct sockaddr *)&peer, &plen);
    if (!DRG_NET_BAD_FD(cfd)) {
      break;
    }
    {
      int err = drg_net_last_err();
#if defined(_WIN32)
      if (err == WSAEINTR) {
        continue;
      }
#else
      if (err == EINTR) {
        continue;
      }
#endif
      return drg_net_map_err(err, 0, 0);
    }
  }
  rc = drg_net_configure_socket(cfd, slot->family);
  if (rc != DRG_NET_OK) {
    drg_net_close_fd(cfd);
    return rc;
  }
  if (addr_ptr != 0) {
    drg_net_encode_addr(addr_ptr, &peer);
  }
  drg_net_table[new_idx].fd = cfd;
  drg_net_table[new_idx].in_use = 1;
  drg_net_table[new_idx].kind = DRG_NET_KIND_TCP;
  drg_net_table[new_idx].family = slot->family;
  drg_net_table[new_idx].connecting = 0;
  drg_net_table[new_idx].has_err = 0;
  drg_net_table[new_idx].stored_err = DRG_NET_OK;
  drg_net_write_i32_le(res_ptr, drg_net_make_handle(new_idx, drg_net_table[new_idx].gen));
  return DRG_NET_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_tcp_connect(int32_t addr_ptr, int32_t res_ptr) {
  struct sockaddr_storage ss;
  drg_net_socklen_t alen = 0;
  int family = 0;
  uint32_t slot_idx = 0u;
  drg_net_fd_t fd;
  int32_t rc;
  int cret;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  rc = drg_net_decode_addr(addr_ptr, &ss, &alen, &family, 1);
  if (rc != DRG_NET_OK) {
    return rc;
  }
  if (!drg_net_alloc_slot(&slot_idx)) {
    return DRG_NET_TOOMANY;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  fd = socket(family == DRG_NET_AF_INET6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
  if (DRG_NET_BAD_FD(fd)) {
    return drg_net_map_err(drg_net_last_err(), 1, 0);
  }
  rc = drg_net_configure_socket(fd, family);
  if (rc != DRG_NET_OK) {
    drg_net_close_fd(fd);
    return rc;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  cret = connect(fd, (const struct sockaddr *)&ss, alen);
  if (cret == 0) {
    drg_net_table[slot_idx].fd = fd;
    drg_net_table[slot_idx].in_use = 1;
    drg_net_table[slot_idx].kind = DRG_NET_KIND_TCP;
    drg_net_table[slot_idx].family = family;
    drg_net_table[slot_idx].connecting = 0;
    drg_net_table[slot_idx].has_err = 0;
    drg_net_table[slot_idx].stored_err = DRG_NET_OK;
    drg_net_write_i32_le(res_ptr, drg_net_make_handle(slot_idx, drg_net_table[slot_idx].gen));
    return DRG_NET_OK;
  }
  {
    int err = drg_net_last_err();
#if defined(_WIN32)
    if (err == WSAEWOULDBLOCK || err == WSAEINPROGRESS || err == WSAEINTR) {
#else
    if (err == EINPROGRESS || err == EAGAIN || err == EWOULDBLOCK || err == EINTR) {
#endif
      drg_net_table[slot_idx].fd = fd;
      drg_net_table[slot_idx].in_use = 1;
      drg_net_table[slot_idx].kind = DRG_NET_KIND_TCP;
      drg_net_table[slot_idx].family = family;
      drg_net_table[slot_idx].connecting = 1;
      drg_net_table[slot_idx].has_err = 0;
      drg_net_table[slot_idx].stored_err = DRG_NET_OK;
      drg_net_write_i32_le(res_ptr, drg_net_make_handle(slot_idx, drg_net_table[slot_idx].gen));
      return DRG_NET_WOULD_BLOCK;
    }
    drg_net_close_fd(fd);
    return drg_net_map_err(err, 1, 0);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_read(int32_t sock, int32_t out_ptr,
                                                         int32_t out_cap, int32_t res_ptr) {
  drg_net_slot *slot;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(out_ptr, out_cap)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(sock, NULL);
  if (slot == NULL || slot->kind != DRG_NET_KIND_TCP) {
    return DRG_NET_BAD_HANDLE;
  }
  if (out_cap == 0) {
    return DRG_NET_INVALID_ARG;
  }
  for (;;) {
#if defined(_WIN32)
    int n = recv(slot->fd, (char *)&drg_mem[(size_t)out_ptr], (int)out_cap, 0);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    {
      int err = drg_net_last_err();
      if (err == WSAEINTR) {
        continue;
      }
      return drg_net_map_err(err, 0, 0);
    }
#else
    ssize_t n;
    errno = 0;
    n = recv(slot->fd, &drg_mem[(size_t)out_ptr], (size_t)out_cap, 0);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    if (errno == EINTR) {
      continue;
    }
    return drg_net_map_err(errno, 0, 0);
#endif
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_write(int32_t sock, int32_t data_ptr,
                                                          int32_t data_len, int32_t res_ptr) {
  drg_net_slot *slot;
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(data_ptr, data_len)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(sock, NULL);
  if (slot == NULL || slot->kind != DRG_NET_KIND_TCP) {
    return DRG_NET_BAD_HANDLE;
  }
  if (data_len == 0) {
    if (slot->has_err && slot->stored_err != DRG_NET_OK) {
      return slot->stored_err;
    }
    return DRG_NET_OK;
  }
  for (;;) {
#if defined(_WIN32)
    int n = send(slot->fd, (const char *)&drg_mem[(size_t)data_ptr], (int)data_len, 0);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    {
      int err = drg_net_last_err();
      if (err == WSAEINTR) {
        continue;
      }
      return drg_net_map_err(err, 0, 1);
    }
#else
    int sflags = 0;
    ssize_t n;
#ifdef MSG_NOSIGNAL
    sflags = MSG_NOSIGNAL;
#endif
    errno = 0;
    n = send(slot->fd, &drg_mem[(size_t)data_ptr], (size_t)data_len, sflags);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    if (errno == EINTR) {
      continue;
    }
    return drg_net_map_err(errno, 0, 1);
#endif
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_bind(int32_t addr_ptr, int32_t res_ptr) {
  struct sockaddr_storage ss;
  drg_net_socklen_t alen = 0;
  int family = 0;
  uint32_t slot_idx = 0u;
  drg_net_fd_t fd;
  int32_t rc;
  struct sockaddr_storage bound;
  drg_net_socklen_t blen = (drg_net_socklen_t)sizeof(bound);
  if (!drg_host_out_buffer(res_ptr, 4) || !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  rc = drg_net_decode_addr(addr_ptr, &ss, &alen, &family, 0);
  if (rc != DRG_NET_OK) {
    return rc;
  }
  if (!drg_net_alloc_slot(&slot_idx)) {
    return DRG_NET_TOOMANY;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  fd = socket(family == DRG_NET_AF_INET6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0);
  if (DRG_NET_BAD_FD(fd)) {
    return drg_net_map_err(drg_net_last_err(), 1, 0);
  }
  rc = drg_net_configure_socket(fd, family);
  if (rc != DRG_NET_OK) {
    drg_net_close_fd(fd);
    return rc;
  }
#if !defined(_WIN32)
  errno = 0;
#endif
  if (bind(fd, (const struct sockaddr *)&ss, alen) != 0) {
    rc = drg_net_map_err(drg_net_last_err(), 1, 0);
    drg_net_close_fd(fd);
    return rc;
  }
  memset(&bound, 0, sizeof(bound));
#if !defined(_WIN32)
  errno = 0;
#endif
  if (getsockname(fd, (struct sockaddr *)&bound, &blen) != 0) {
    rc = drg_net_map_err(drg_net_last_err(), 0, 0);
    drg_net_close_fd(fd);
    return rc;
  }
  drg_net_encode_addr(addr_ptr, &bound);
  drg_net_table[slot_idx].fd = fd;
  drg_net_table[slot_idx].in_use = 1;
  drg_net_table[slot_idx].kind = DRG_NET_KIND_UDP;
  drg_net_table[slot_idx].family = family;
  drg_net_table[slot_idx].connecting = 0;
  drg_net_table[slot_idx].has_err = 0;
  drg_net_table[slot_idx].stored_err = DRG_NET_OK;
  drg_net_write_i32_le(res_ptr, drg_net_make_handle(slot_idx, drg_net_table[slot_idx].gen));
  return DRG_NET_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_send(int32_t sock, int32_t addr_ptr,
                                                        int32_t data_ptr, int32_t data_len,
                                                        int32_t res_ptr) {
  drg_net_slot *slot;
  struct sockaddr_storage ss;
  drg_net_socklen_t alen = 0;
  int32_t rc;
  uint8_t dummy = 0u;
  if (!drg_host_out_buffer(res_ptr, 4) ||
      !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES) ||
      !drg_host_out_buffer(data_ptr, data_len)) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(sock, NULL);
  if (slot == NULL || slot->kind != DRG_NET_KIND_UDP) {
    return DRG_NET_BAD_HANDLE;
  }
  rc = drg_net_decode_addr(addr_ptr, &ss, &alen, NULL, 1);
  if (rc != DRG_NET_OK) {
    return rc;
  }
  for (;;) {
    const void *buf = data_len > 0 ? (const void *)&drg_mem[(size_t)data_ptr] : (const void *)&dummy;
#if defined(_WIN32)
    int n = sendto(slot->fd, (const char *)buf, (int)data_len, 0,
                   (const struct sockaddr *)&ss, alen);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    {
      int err = drg_net_last_err();
      if (err == WSAEINTR) {
        continue;
      }
      return drg_net_map_err(err, 0, 1);
    }
#else
    int sflags = 0;
    ssize_t n;
#ifdef MSG_NOSIGNAL
    sflags = MSG_NOSIGNAL;
#endif
    errno = 0;
    n = sendto(slot->fd, buf, (size_t)data_len, sflags,
               (const struct sockaddr *)&ss, alen);
    if (n >= 0) {
      drg_net_write_i32_le(res_ptr, (int32_t)n);
      return DRG_NET_OK;
    }
    if (errno == EINTR) {
      continue;
    }
    return drg_net_map_err(errno, 0, 1);
#endif
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_udp_recv(int32_t sock, int32_t out_ptr,
                                                        int32_t out_cap, int32_t res_ptr,
                                                        int32_t addr_ptr) {
  drg_net_slot *slot;
  struct sockaddr_storage peer;
  drg_net_socklen_t plen;
  uint8_t dummy = 0u;
  if (!drg_host_out_buffer(res_ptr, 4) ||
      !drg_host_out_buffer(out_ptr, out_cap) ||
      (addr_ptr != 0 && !drg_host_out_buffer(addr_ptr, DRG_NET_ADDR_BYTES))) {
    drg_net_zero_res(res_ptr);
    return DRG_NET_OOB;
  }
  drg_net_zero_res(res_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(sock, NULL);
  if (slot == NULL || slot->kind != DRG_NET_KIND_UDP) {
    return DRG_NET_BAD_HANDLE;
  }
  for (;;) {
    void *buf = out_cap > 0 ? (void *)&drg_mem[(size_t)out_ptr] : (void *)&dummy;
    memset(&peer, 0, sizeof(peer));
    plen = (drg_net_socklen_t)sizeof(peer);
#if defined(_WIN32)
    {
      int n = recvfrom(slot->fd, (char *)buf, (int)out_cap, 0,
                       (struct sockaddr *)&peer, &plen);
      if (n >= 0) {
        if (addr_ptr != 0) {
          drg_net_encode_addr(addr_ptr, &peer);
        }
        drg_net_write_i32_le(res_ptr, (int32_t)n);
        return DRG_NET_OK;
      }
      {
        int err = drg_net_last_err();
        if (err == WSAEINTR) {
          continue;
        }
        return drg_net_map_err(err, 0, 0);
      }
    }
#else
    {
      int rflags = 0;
      ssize_t n;
#ifdef MSG_TRUNC
      rflags = MSG_TRUNC;
#endif
      errno = 0;
      n = recvfrom(slot->fd, buf, (size_t)out_cap, rflags,
                   (struct sockaddr *)&peer, &plen);
      if (n >= 0) {
        if (n > (ssize_t)out_cap) {
          return DRG_NET_MSG_SIZE;
        }
        if (addr_ptr != 0) {
          drg_net_encode_addr(addr_ptr, &peer);
        }
        drg_net_write_i32_le(res_ptr, (int32_t)n);
        return DRG_NET_OK;
      }
      if (errno == EINTR) {
        continue;
      }
      return drg_net_map_err(errno, 0, 0);
    }
#endif
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_sock_close(int32_t sock) {
  drg_net_slot *slot;
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  slot = drg_net_lookup_slot(sock, NULL);
  if (slot == NULL) {
    return DRG_NET_BAD_HANDLE;
  }
  drg_net_close_fd(slot->fd);
  slot->fd = DRG_NET_INVALID_FD;
  slot->in_use = 0;
  slot->kind = DRG_NET_KIND_NONE;
  slot->family = 0;
  slot->connecting = 0;
  slot->has_err = 0;
  slot->stored_err = DRG_NET_OK;
  slot->gen = (slot->gen + 1u) & DRG_NET_GEN_MASK;
  return DRG_NET_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_net_poll(int32_t entries_ptr, int32_t entry_count,
                                                    int32_t timeout_ms, int32_t results_ptr,
                                                    int32_t count_ptr) {
  uint64_t entries_bytes;
  uint64_t results_bytes;
  int32_t i;
  int32_t out_count = 0;
  int has_immediate = 0;
  int live_count = 0;
  drg_net_pollfd_t stack_pfds[DRG_NET_MAX_HANDLES];
  uint32_t stack_slots[DRG_NET_MAX_HANDLES];
  int32_t stack_ready[DRG_NET_MAX_HANDLES];
  int32_t stack_code[DRG_NET_MAX_HANDLES];
  int32_t stack_handles[DRG_NET_MAX_HANDLES];
  drg_net_pollfd_t *pfds = stack_pfds;
  uint32_t *entry_slots = stack_slots;
  int32_t *entry_ready = stack_ready;
  int32_t *entry_code = stack_code;
  int32_t *entry_handles = stack_handles;
  int heap_used = 0;
  /* Per-slot snapshot cache so duplicate entries for one handle match identically. */
  int slot_seen[DRG_NET_MAX_HANDLES + 1u];
  int slot_pfd[DRG_NET_MAX_HANDLES + 1u];
  int32_t slot_ready[DRG_NET_MAX_HANDLES + 1u];
  int32_t slot_code[DRG_NET_MAX_HANDLES + 1u];
  int slot_req_interest[DRG_NET_MAX_HANDLES + 1u];
  uint32_t s;
  if (!drg_host_out_buffer(count_ptr, 4)) {
    return DRG_NET_OOB;
  }
  drg_net_zero_res(count_ptr);
  if (!drg_net_init_platform()) {
    return DRG_NET_NOT_SUPPORTED;
  }
  if (entry_count < 1) {
    return DRG_NET_INVALID_ARG;
  }
  if (timeout_ms < DRG_NET_POLL_FOREVER || timeout_ms > DRG_NET_POLL_MAX_MS) {
    return DRG_NET_INVALID_ARG;
  }
  entries_bytes = (uint64_t)(uint32_t)entry_count * (uint64_t)DRG_NET_POLL_ENTRY_BYTES;
  results_bytes = (uint64_t)(uint32_t)entry_count * (uint64_t)DRG_NET_POLL_RESULT_BYTES;
  if (entries_ptr < 0 || results_ptr < 0 ||
      (uint64_t)(uint32_t)entries_ptr + entries_bytes > (uint64_t)drg_mem_bytes() ||
      (uint64_t)(uint32_t)results_ptr + results_bytes > (uint64_t)drg_mem_bytes()) {
    return DRG_NET_OOB;
  }
  /* Validate all interest words before touching any host state. */
  for (i = 0; i < entry_count; i += 1) {
    int32_t eptr = entries_ptr + i * DRG_NET_POLL_ENTRY_BYTES;
    int32_t interest = drg_net_read_i32_le(eptr + 4);
    if (interest == 0 || (interest & ~DRG_NET_INTEREST_MASK) != 0) {
      return DRG_NET_INVALID_ARG;
    }
  }
  if ((uint32_t)entry_count > DRG_NET_MAX_HANDLES) {
    pfds = (drg_net_pollfd_t *)calloc((size_t)entry_count, sizeof(*pfds));
    entry_slots = (uint32_t *)calloc((size_t)entry_count, sizeof(*entry_slots));
    entry_ready = (int32_t *)calloc((size_t)entry_count, sizeof(*entry_ready));
    entry_code = (int32_t *)calloc((size_t)entry_count, sizeof(*entry_code));
    entry_handles = (int32_t *)calloc((size_t)entry_count, sizeof(*entry_handles));
    heap_used = 1;
    if (pfds == NULL || entry_slots == NULL || entry_ready == NULL || entry_code == NULL ||
        entry_handles == NULL) {
      free(pfds);
      free(entry_slots);
      free(entry_ready);
      free(entry_code);
      free(entry_handles);
      return DRG_NET_IO;
    }
  }
  memset(slot_seen, 0, sizeof(slot_seen));
  memset(slot_pfd, 0, sizeof(slot_pfd));
  memset(slot_ready, 0, sizeof(slot_ready));
  memset(slot_code, 0, sizeof(slot_code));
  memset(slot_req_interest, 0, sizeof(slot_req_interest));
  for (i = 0; i < entry_count; i += 1) {
    int32_t eptr = entries_ptr + i * DRG_NET_POLL_ENTRY_BYTES;
    int32_t handle = drg_net_read_i32_le(eptr);
    int32_t interest = drg_net_read_i32_le(eptr + 4);
    uint32_t sidx = 0u;
    drg_net_slot *slot = drg_net_lookup_slot(handle, &sidx);
    entry_handles[i] = handle;
    entry_slots[i] = 0u;
    entry_ready[i] = 0;
    entry_code[i] = DRG_NET_OK;
    if (slot == NULL) {
      entry_ready[i] = DRG_NET_READY_FAILED;
      entry_code[i] = DRG_NET_BAD_HANDLE;
      has_immediate = 1;
    } else if (slot->kind == DRG_NET_KIND_LISTENER) {
      entry_ready[i] = DRG_NET_READY_FAILED;
      entry_code[i] = DRG_NET_INVALID_ARG;
      has_immediate = 1;
    } else if (slot->has_err && slot->stored_err != DRG_NET_OK) {
      entry_ready[i] = DRG_NET_READY_FAILED;
      entry_code[i] = slot->stored_err;
      has_immediate = 1;
    } else {
      entry_slots[i] = sidx;
      slot_req_interest[sidx] |= interest;
      if (!slot_seen[sidx]) {
        slot_seen[sidx] = 1;
        slot_pfd[sidx] = live_count;
        pfds[live_count].fd = slot->fd;
        pfds[live_count].events = 0;
        pfds[live_count].revents = 0;
        live_count += 1;
      }
    }
  }
  if (live_count > 0) {
    int wait_ms = has_immediate ? 0 : timeout_ms;
    int64_t deadline = (wait_ms > 0) ? (drg_net_now_ms() + (int64_t)wait_ms) : 0;
    int remaining = wait_ms;
    int prc;
    for (s = DRG_NET_FIRST_HANDLE; s <= DRG_NET_MAX_HANDLES; s += 1u) {
      if (slot_seen[s]) {
        int idx = slot_pfd[s];
        short ev = 0;
        if ((slot_req_interest[s] & DRG_NET_INTEREST_READ) != 0) {
          ev = (short)(ev | POLLIN);
        }
        if ((slot_req_interest[s] & DRG_NET_INTEREST_WRITE) != 0) {
          ev = (short)(ev | POLLOUT);
        }
        pfds[idx].events = ev;
      }
    }
    for (;;) {
#if defined(_WIN32)
      prc = WSAPoll(pfds, (ULONG)live_count, remaining);
      if (prc >= 0) {
        break;
      }
      if (drg_net_last_err() == WSAEINTR) {
        if (wait_ms > 0) {
          int64_t rem = deadline - drg_net_now_ms();
          remaining = (rem > 0) ? (int)rem : 0;
        }
        continue;
      }
      {
        int32_t mapped = drg_net_map_err(drg_net_last_err(), 0, 0);
        if (heap_used) {
          free(pfds); free(entry_slots); free(entry_ready); free(entry_code);
          free(entry_handles);
        }
        return mapped;
      }
#else
      errno = 0;
      prc = poll(pfds, (nfds_t)live_count, remaining);
      if (prc >= 0) {
        break;
      }
      if (errno == EINTR) {
        if (wait_ms > 0) {
          int64_t rem = deadline - drg_net_now_ms();
          remaining = (rem > 0) ? (int)rem : 0;
        }
        continue;
      }
      {
        int32_t mapped = drg_net_map_err(errno, 0, 0);
        if (heap_used) {
          free(pfds); free(entry_slots); free(entry_ready); free(entry_code);
          free(entry_handles);
        }
        return mapped;
      }
#endif
    }
    for (s = DRG_NET_FIRST_HANDLE; s <= DRG_NET_MAX_HANDLES; s += 1u) {
      if (slot_seen[s]) {
        int idx = slot_pfd[s];
        short rev = pfds[idx].revents;
        drg_net_slot *slot = &drg_net_table[s];
        int32_t rbits = 0;
        int32_t code = DRG_NET_OK;
        if (rev != 0) {
          if (slot->connecting && !slot->has_err) {
            int so_err = 0;
            int gerr = drg_net_read_so_error(slot->fd, &so_err);
            slot->connecting = 0;
            slot->has_err = 1;
            if (gerr != 0) {
              slot->stored_err = drg_net_map_err(gerr, 0, 0);
            } else if (so_err != 0) {
              slot->stored_err = drg_net_map_err(so_err, 0, 0);
            } else {
              slot->stored_err = DRG_NET_OK;
            }
          }
          if (slot->has_err && slot->stored_err != DRG_NET_OK) {
            rbits = DRG_NET_READY_FAILED;
            code = slot->stored_err;
          } else {
            if ((rev & POLLIN) != 0) {
              rbits |= DRG_NET_READY_READ;
            }
            if ((rev & POLLOUT) != 0) {
              rbits |= DRG_NET_READY_WRITE;
            }
            if ((rev & (POLLERR | POLLNVAL)) != 0) {
              int so_err = 0;
              int gerr = drg_net_read_so_error(slot->fd, &so_err);
              rbits = DRG_NET_READY_FAILED;
              if (gerr != 0) {
                code = drg_net_map_err(gerr, 0, 0);
              } else if (so_err != 0) {
                code = drg_net_map_err(so_err, 0, 0);
              } else {
                code = DRG_NET_IO;
              }
            } else if ((rev & POLLHUP) != 0) {
              if ((slot_req_interest[s] & DRG_NET_INTEREST_READ) != 0) {
                rbits |= DRG_NET_READY_READ;
                code = DRG_NET_OK;
              } else {
                rbits = DRG_NET_READY_FAILED;
                code = DRG_NET_CONN_RESET;
              }
            }
          }
        }
        slot_ready[s] = rbits;
        slot_code[s] = code;
      }
    }
  }
  /* Emit ready results strictly in ascending entry index order. */
  for (i = 0; i < entry_count; i += 1) {
    int32_t rbits = entry_ready[i];
    int32_t code = entry_code[i];
    if (entry_slots[i] != 0u) {
      rbits = slot_ready[entry_slots[i]];
      code = slot_code[entry_slots[i]];
    }
    if (rbits != 0) {
      int32_t rptr = results_ptr + out_count * DRG_NET_POLL_RESULT_BYTES;
      drg_net_write_i32_le(rptr, entry_handles[i]);
      drg_net_write_i32_le(rptr + 4, rbits);
      drg_net_write_i32_le(rptr + 8, code);
      out_count += 1;
    }
  }
  if (heap_used) {
    free(pfds); free(entry_slots); free(entry_ready); free(entry_code);
    free(entry_handles);
  }
  drg_net_write_i32_le(count_ptr, out_count);
  return (out_count > 0) ? DRG_NET_OK : DRG_NET_TIMED_OUT;
}

/* Close every live socket handle in ascending handle order on proc-exit. */
DRG_MAYBE_UNUSED static inline void drg_net_close_all(void) {
  uint32_t i;
  for (i = DRG_NET_FIRST_HANDLE; i <= DRG_NET_MAX_HANDLES; i += 1u) {
    if (drg_net_table[i].in_use) {
      drg_net_sock_close(drg_net_make_handle(i, drg_net_table[i].gen));
    }
  }
}

#endif /* defined(DRG_ENABLE_NET) */

/* ---------------------------------------------------------------------------------------
 * Capability gated clocks, timers, processes, and signals (issue #186, docs/OS_RUNTIME.md)
 *
 * When DRG_ENABLE_OS is not defined, no OS clock/process/signal header is included and
 * every helper compiles to a one-line stub returning DRG_OS_NOT_SUPPORTED. When
 * DRG_ENABLE_OS is defined, POSIX (clock_gettime, nanosleep, posix_spawn, waitpid, kill,
 * sigaction) or Win32 (QueryPerformanceCounter, GetSystemTimePreciseAsFileTime,
 * CreateProcessW, WaitForSingleObject, TerminateProcess, SetConsoleCtrlHandler) are used
 * behind a fixed 16-slot generational process handle table and an 8-entry signal flag
 * array. No shell, no fork, and no Drogen code runs inside any signal handler.
 * ------------------------------------------------------------------------------------- */

#define DRG_SLEEP_MAX_NS         ((int64_t)3600000000000LL)
#define DRG_WAIT_MAX_NS          ((int64_t)3600000000000LL)
#define DRG_PROC_MAX_HANDLES     16u
#define DRG_PROC_FIRST_HANDLE    1u
#define DRG_SIGNAL_MAX           8

#define DRG_STDIN_SHIFT          0u
#define DRG_STDOUT_SHIFT         2u
#define DRG_STDERR_SHIFT         4u
#define DRG_STREAM_MASK          3u
#define DRG_STREAM_NULL          0
#define DRG_STREAM_PIPE          1
#define DRG_STREAM_INHERIT       2
#define DRG_PROC_FLAGS_MASK      0x3Fu

/* exit-status enum (docs/OS_RUNTIME.md section 3.4) */
#define DRG_EXIT_EXITED          0
#define DRG_EXIT_SIGNALED        1
#define DRG_EXIT_TIMED_OUT       2
#define DRG_EXIT_UNKNOWN         3

/* os-err enum (docs/OS_RUNTIME.md section 3.5) */
#define DRG_OS_OK                0
#define DRG_OS_NOT_FOUND         1
#define DRG_OS_PERMISSION_DENIED 2
#define DRG_OS_INVALID_ARG       3
#define DRG_OS_INTERRUPTED       4
#define DRG_OS_TIMED_OUT         5
#define DRG_OS_WOULD_BLOCK       6
#define DRG_OS_BROKEN_PIPE       7
#define DRG_OS_CHILD_NOT_FOUND   8
#define DRG_OS_RESOURCE_LIMIT    9
#define DRG_OS_NOT_SUPPORTED     10
#define DRG_OS_IO_ERROR          11
#define DRG_OS_UNKNOWN           12
#define DRG_OS_BAD_HANDLE        13
#define DRG_OS_OOB               14

/* portable signal enum (docs/OS_RUNTIME.md section 3.6) */
#define DRG_SIG_NONE             0
#define DRG_SIG_INT              1
#define DRG_SIG_TERM             2
#define DRG_SIG_HUP              3
#define DRG_SIG_KILL             4
#define DRG_SIG_PIPE             5
#define DRG_SIG_USR1             6
#define DRG_SIG_USR2             7

#if !defined(DRG_ENABLE_OS)

DRG_MAYBE_UNUSED static inline int32_t drg_clock_monotonic_ns(int32_t res_ptr) {
  (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_clock_wall_utc(int32_t res_ptr) {
  (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_sleep_ns(int64_t duration) {
  (void)duration; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_spawn(int32_t path_ptr, int32_t path_len,
                                                      int32_t argv_ptr, int32_t argv_len,
                                                      int32_t env_ptr, int32_t env_len,
                                                      int32_t flags, int32_t res_ptr) {
  (void)path_ptr; (void)path_len; (void)argv_ptr; (void)argv_len;
  (void)env_ptr; (void)env_len; (void)flags; (void)res_ptr;
  return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_wait(int32_t handle, int64_t timeout_ns,
                                                     int32_t res_ptr) {
  (void)handle; (void)timeout_ns; (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_kill(int32_t handle, int32_t sig) {
  (void)handle; (void)sig; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_close(int32_t handle) {
  (void)handle; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_stdin(int32_t handle, int32_t res_ptr) {
  (void)handle; (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_stdout(int32_t handle, int32_t res_ptr) {
  (void)handle; (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_proc_stderr(int32_t handle, int32_t res_ptr) {
  (void)handle; (void)res_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_signal_watch(int32_t sig) {
  (void)sig; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_signal_poll(int32_t out_ptr, int32_t out_cap,
                                                       int32_t count_ptr) {
  (void)out_ptr; (void)out_cap; (void)count_ptr; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_signal_unwatch(int32_t sig) {
  (void)sig; return DRG_OS_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline void drg_os_close_all(void) {}

#else /* defined(DRG_ENABLE_OS) */

#define DRG_PROC_SLOT_MASK   0x1Fu
#define DRG_PROC_GEN_SHIFT   5u
#define DRG_PROC_GEN_MASK    0x03FFFFFFu

typedef struct drg_proc_slot {
  uint32_t gen;
  uint8_t in_use;
  uint8_t reaped;
  int32_t exit_tag;
  int32_t exit_value;
  uint8_t stream_mode[3];
  uint8_t pipe_wrapped[3];
  int32_t pipe_fs_handle[3];
#if defined(_WIN32)
  HANDLE proc_handle;
  DWORD pid;
  HANDLE pipe_handle[3];
#else
  pid_t pid;
  int pipe_fd[3];
#endif
} drg_proc_slot;

DRG_MAYBE_UNUSED static drg_proc_slot drg_proc_table[DRG_PROC_MAX_HANDLES + 1u];

DRG_MAYBE_UNUSED static inline int drg_os_check_range(int32_t ptr, int32_t len) {
  size_t mem = drg_mem_bytes();
  if (ptr < 0 || len < 0) {
    return 0;
  }
  if ((size_t)len > mem || (size_t)ptr > mem - (size_t)len) {
    return 0;
  }
  return 1;
}

DRG_MAYBE_UNUSED static inline void drg_os_write_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_mem[(size_t)ptr + 0u] = (uint8_t)(u & 0xFFu);
  drg_mem[(size_t)ptr + 1u] = (uint8_t)((u >> 8) & 0xFFu);
  drg_mem[(size_t)ptr + 2u] = (uint8_t)((u >> 16) & 0xFFu);
  drg_mem[(size_t)ptr + 3u] = (uint8_t)((u >> 24) & 0xFFu);
}

DRG_MAYBE_UNUSED static inline int32_t drg_os_read_i32_le(int32_t ptr) {
  uint32_t u = ((uint32_t)drg_mem[(size_t)ptr + 0u])
             | ((uint32_t)drg_mem[(size_t)ptr + 1u] << 8)
             | ((uint32_t)drg_mem[(size_t)ptr + 2u] << 16)
             | ((uint32_t)drg_mem[(size_t)ptr + 3u] << 24);
  return (int32_t)u;
}

DRG_MAYBE_UNUSED static inline void drg_os_write_u64_le(int32_t ptr, uint64_t val) {
  drg_os_write_i32_le(ptr, (int32_t)(val & 0xFFFFFFFFULL));
  drg_os_write_i32_le(ptr + 4, (int32_t)(val >> 32));
}

DRG_MAYBE_UNUSED static inline void drg_os_zero_res(int32_t res_ptr, int32_t width) {
  if (width > 0 && drg_os_check_range(res_ptr, width)) {
    memset(&drg_mem[(size_t)res_ptr], 0, (size_t)width);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_make_handle(uint32_t slot, uint32_t gen) {
  uint32_t g = (gen == 0u) ? 1u : (gen & DRG_PROC_GEN_MASK);
  return (int32_t)((g << DRG_PROC_GEN_SHIFT) | (slot & DRG_PROC_SLOT_MASK));
}

DRG_MAYBE_UNUSED static inline drg_proc_slot *drg_proc_lookup_slot(int32_t word) {
  uint32_t slot;
  uint32_t gen;
  uint32_t expected_gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_PROC_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_PROC_GEN_SHIFT) & DRG_PROC_GEN_MASK;
  if (slot < DRG_PROC_FIRST_HANDLE || slot > DRG_PROC_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_proc_table[slot].in_use) {
    return NULL;
  }
  expected_gen = (drg_proc_table[slot].gen == 0u) ? 1u
               : (drg_proc_table[slot].gen & DRG_PROC_GEN_MASK);
  if (expected_gen != gen) {
    return NULL;
  }
  return &drg_proc_table[slot];
}

DRG_MAYBE_UNUSED static inline int drg_proc_alloc_slot(uint32_t *out_slot) {
  uint32_t i;
  for (i = DRG_PROC_FIRST_HANDLE; i <= DRG_PROC_MAX_HANDLES; i += 1u) {
    if (!drg_proc_table[i].in_use) {
      if (drg_proc_table[i].gen == 0u) {
        drg_proc_table[i].gen = 1u;
      }
      *out_slot = i;
      return 1;
    }
  }
  return 0;
}

DRG_MAYBE_UNUSED static inline int drg_os_has_nul(const uint8_t *buf, int32_t len) {
  int32_t i;
  for (i = 0; i < len; i += 1) {
    if (buf[i] == 0u) {
      return 1;
    }
  }
  return 0;
}

DRG_MAYBE_UNUSED static inline int drg_os_valid_env_entry(const uint8_t *buf, int32_t len) {
  int32_t i;
  if (len <= 1) {
    return 0;
  }
  if (buf[0] == (uint8_t)'=') {
    return 0;
  }
  for (i = 0; i < len; i += 1) {
    if (buf[i] == 0u) {
      return 0;
    }
    if (buf[i] == (uint8_t)'=') {
      for (i = i + 1; i < len; i += 1) {
        if (buf[i] == 0u) {
          return 0;
        }
      }
      return 1;
    }
  }
  return 0;
}

DRG_MAYBE_UNUSED static inline int drg_os_validate_spawn_args(int32_t path_ptr, int32_t path_len,
                                                              int32_t argv_ptr, int32_t argv_len,
                                                              int32_t env_ptr, int32_t env_len,
                                                              int32_t flags, int32_t res_ptr) {
  int32_t i;
  int32_t argc;
  int32_t envc;
  if (!drg_os_check_range(res_ptr, 4)) {
    return DRG_OS_OOB;
  }
  if (!drg_os_check_range(path_ptr, path_len) ||
      !drg_os_check_range(argv_ptr, argv_len) ||
      !drg_os_check_range(env_ptr, env_len)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_OOB;
  }
  if ((flags & ~DRG_PROC_FLAGS_MASK) != 0) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  for (i = 0; i < 3; i += 1) {
    uint32_t mode = ((uint32_t)flags >> (uint32_t)(i * 2)) & DRG_STREAM_MASK;
    if (mode == 3u) {
      drg_os_zero_res(res_ptr, 4);
      return DRG_OS_INVALID_ARG;
    }
  }
  if (path_len <= 0 || drg_os_has_nul(&drg_mem[(size_t)path_ptr], path_len)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  if (argv_len <= 0 || (argv_len % 8) != 0) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  if (env_len < 0 || (env_len % 8) != 0) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  argc = argv_len / 8;
  for (i = 0; i < argc; i += 1) {
    int32_t ep = drg_os_read_i32_le(argv_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(argv_ptr + i * 8 + 4);
    if (!drg_os_check_range(ep, el)) {
      drg_os_zero_res(res_ptr, 4);
      return DRG_OS_OOB;
    }
    if (drg_os_has_nul(&drg_mem[(size_t)ep], el)) {
      drg_os_zero_res(res_ptr, 4);
      return DRG_OS_INVALID_ARG;
    }
  }
  envc = env_len / 8;
  for (i = 0; i < envc; i += 1) {
    int32_t ep = drg_os_read_i32_le(env_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(env_ptr + i * 8 + 4);
    if (!drg_os_check_range(ep, el)) {
      drg_os_zero_res(res_ptr, 4);
      return DRG_OS_OOB;
    }
    if (!drg_os_valid_env_entry(&drg_mem[(size_t)ep], el)) {
      drg_os_zero_res(res_ptr, 4);
      return DRG_OS_INVALID_ARG;
    }
  }
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline void drg_os_write_exit_record(int32_t res_ptr,
                                                             int32_t tag,
                                                             int32_t value) {
  drg_os_write_i32_le(res_ptr + 0, tag);
  drg_os_write_i32_le(res_ptr + 4, value);
  drg_os_write_i32_le(res_ptr + 8, 0);
}

#if defined(_WIN32)

DRG_MAYBE_UNUSED static volatile LONG drg_os_sig_flags[DRG_SIGNAL_MAX];
DRG_MAYBE_UNUSED static uint8_t drg_os_sig_watched[DRG_SIGNAL_MAX];
DRG_MAYBE_UNUSED static int drg_os_ctrl_installed = 0;

DRG_MAYBE_UNUSED static inline uint64_t drg_os_mul_div_u64(uint64_t v, uint64_t numer,
                                                           uint64_t denom) {
  uint64_t q = v / denom;
  uint64_t r = v % denom;
  uint64_t r_hi;
  uint64_t r_lo;
  uint64_t rem = 0u;
  uint64_t frac = 0u;
  int bit;
  if (r == 0u) {
    return q * numer;
  }
  {
    uint64_t a0 = r & 0xFFFFFFFFULL;
    uint64_t a1 = r >> 32;
    uint64_t b0 = numer & 0xFFFFFFFFULL;
    uint64_t b1 = numer >> 32;
    uint64_t p00 = a0 * b0;
    uint64_t p01 = a0 * b1;
    uint64_t p10 = a1 * b0;
    uint64_t p11 = a1 * b1;
    uint64_t mid = (p00 >> 32) + (p01 & 0xFFFFFFFFULL) + (p10 & 0xFFFFFFFFULL);
    r_lo = (p00 & 0xFFFFFFFFULL) | (mid << 32);
    r_hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
  }
  if (r_hi == 0u) {
    return q * numer + r_lo / denom;
  }
  for (bit = 127; bit >= 0; bit -= 1) {
    uint64_t next_bit = (bit >= 64) ? ((r_hi >> (bit - 64)) & 1ULL)
                                    : ((r_lo >> bit) & 1ULL);
    int carry = (rem >> 63) != 0u;
    rem = (rem << 1) | next_bit;
    if (carry || rem >= denom) {
      rem -= denom;
      if (bit < 64) {
        frac |= (1ULL << bit);
      }
    }
  }
  return q * numer + frac;
}

DRG_MAYBE_UNUSED static inline int32_t drg_os_map_win32_error(DWORD err, int is_wait_or_kill) {
  switch (err) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_MOD_NOT_FOUND:
      return DRG_OS_NOT_FOUND;
    case ERROR_ACCESS_DENIED:
    case ERROR_PRIVILEGE_NOT_HELD:
      return DRG_OS_PERMISSION_DENIED;
    case ERROR_INVALID_PARAMETER:
    case ERROR_INVALID_NAME:
    case ERROR_BAD_EXE_FORMAT:
    case ERROR_DIRECTORY:
      return DRG_OS_INVALID_ARG;
    case ERROR_TIMEOUT:
    case ERROR_SEM_TIMEOUT:
      return DRG_OS_TIMED_OUT;
    case ERROR_BROKEN_PIPE:
    case ERROR_NO_DATA:
      return DRG_OS_BROKEN_PIPE;
    case ERROR_NOT_FOUND:
      return DRG_OS_CHILD_NOT_FOUND;
    case ERROR_INVALID_HANDLE:
      return is_wait_or_kill ? DRG_OS_CHILD_NOT_FOUND : DRG_OS_IO_ERROR;
    case ERROR_NOT_ENOUGH_MEMORY:
    case ERROR_OUTOFMEMORY:
    case ERROR_TOO_MANY_OPEN_FILES:
    case ERROR_NOT_ENOUGH_QUOTA:
      return DRG_OS_RESOURCE_LIMIT;
    case ERROR_NOT_SUPPORTED:
    case ERROR_INVALID_FUNCTION:
    case ERROR_CALL_NOT_IMPLEMENTED:
      return DRG_OS_NOT_SUPPORTED;
    default:
      return DRG_OS_IO_ERROR;
  }
}

DRG_MAYBE_UNUSED static inline int drg_os_win32_mono_ns(uint64_t *out_ns) {
  LARGE_INTEGER freq;
  LARGE_INTEGER counter;
  if (!QueryPerformanceFrequency(&freq) || freq.QuadPart <= 0) {
    return 0;
  }
  if (!QueryPerformanceCounter(&counter) || counter.QuadPart < 0) {
    return 0;
  }
  *out_ns = drg_os_mul_div_u64((uint64_t)counter.QuadPart, 1000000000ULL, (uint64_t)freq.QuadPart);
  return 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_clock_monotonic_ns(int32_t res_ptr) {
  uint64_t ns = 0u;
  if (!drg_os_check_range(res_ptr, 8)) {
    return DRG_OS_OOB;
  }
  if (!drg_os_win32_mono_ns(&ns)) {
    drg_os_zero_res(res_ptr, 8);
    return DRG_OS_IO_ERROR;
  }
  drg_os_write_u64_le(res_ptr, ns);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_clock_wall_utc(int32_t res_ptr) {
  FILETIME ft;
  uint64_t ticks100ns;
  const uint64_t epoch_diff = 116444736000000000ULL;
  int64_t sec;
  uint32_t nsec;
  if (!drg_os_check_range(res_ptr, 16)) {
    return DRG_OS_OOB;
  }
  GetSystemTimePreciseAsFileTime(&ft);
  ticks100ns = ((uint64_t)ft.dwHighDateTime << 32) | (uint64_t)ft.dwLowDateTime;
  if (ticks100ns >= epoch_diff) {
    uint64_t unix100 = ticks100ns - epoch_diff;
    sec = (int64_t)(unix100 / 10000000ULL);
    nsec = (uint32_t)((unix100 % 10000000ULL) * 100ULL);
  } else {
    uint64_t before100 = epoch_diff - ticks100ns;
    uint64_t bsec = before100 / 10000000ULL;
    uint64_t brem = before100 % 10000000ULL;
    if (brem == 0ULL) {
      sec = -(int64_t)bsec;
      nsec = 0u;
    } else {
      sec = -(int64_t)(bsec + 1ULL);
      nsec = (uint32_t)((10000000ULL - brem) * 100ULL);
    }
  }
  if (nsec > 999999999u) {
    drg_os_zero_res(res_ptr, 16);
    return DRG_OS_IO_ERROR;
  }
  drg_os_write_u64_le(res_ptr, (uint64_t)sec);
  drg_os_write_i32_le(res_ptr + 8, (int32_t)nsec);
  drg_os_write_i32_le(res_ptr + 12, 0);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_sleep_ns(int64_t duration) {
  uint64_t start_ns = 0u;
  uint64_t target_ns;
  if (duration == 0) {
    return DRG_OS_OK;
  }
  if (duration < 0 || duration > DRG_SLEEP_MAX_NS) {
    return DRG_OS_INVALID_ARG;
  }
  if (!drg_os_win32_mono_ns(&start_ns)) {
    return DRG_OS_IO_ERROR;
  }
  target_ns = start_ns + (uint64_t)duration;
  for (;;) {
    uint64_t now_ns = 0u;
    uint64_t rem_ns;
    DWORD ms;
    if (!drg_os_win32_mono_ns(&now_ns)) {
      return DRG_OS_IO_ERROR;
    }
    if (now_ns >= target_ns) {
      return DRG_OS_OK;
    }
    rem_ns = target_ns - now_ns;
    ms = (DWORD)((rem_ns + 999999ULL) / 1000000ULL);
    if (ms == 0u) {
      ms = 1u;
    } else if (ms > 1000000u) {
      ms = 1000000u;
    }
    Sleep(ms);
  }
}

DRG_MAYBE_UNUSED static inline int drg_os_utf8_to_wide_alloc(const uint8_t *src, int32_t len,
                                                             WCHAR **out_w) {
  int wlen;
  WCHAR *buf;
  if (len == 0) {
    buf = (WCHAR *)calloc(1u, sizeof(WCHAR));
    if (buf == NULL) {
      return DRG_OS_RESOURCE_LIMIT;
    }
    *out_w = buf;
    return DRG_OS_OK;
  }
  wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)src, len, NULL, 0);
  if (wlen <= 0) {
    return DRG_OS_INVALID_ARG;
  }
  buf = (WCHAR *)malloc((size_t)(wlen + 1) * sizeof(WCHAR));
  if (buf == NULL) {
    return DRG_OS_RESOURCE_LIMIT;
  }
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)src, len, buf, wlen) <= 0) {
    free(buf);
    return DRG_OS_INVALID_ARG;
  }
  buf[wlen] = L'\0';
  *out_w = buf;
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int drg_os_wbuf_append(WCHAR **buf, size_t *len, size_t *cap,
                                                      WCHAR ch) {
  if (*len + 1u >= *cap) {
    size_t ncap = (*cap == 0u) ? 64u : (*cap * 2u);
    WCHAR *nbuf = (WCHAR *)realloc(*buf, ncap * sizeof(WCHAR));
    if (nbuf == NULL) {
      return 0;
    }
    *buf = nbuf;
    *cap = ncap;
  }
  (*buf)[*len] = ch;
  *len += 1u;
  (*buf)[*len] = L'\0';
  return 1;
}

DRG_MAYBE_UNUSED static inline int drg_os_append_quoted_arg(WCHAR **buf, size_t *len, size_t *cap,
                                                            const WCHAR *arg) {
  size_t i;
  int need_quote = (arg[0] == L'\0');
  for (i = 0u; arg[i] != L'\0'; i += 1u) {
    if (arg[i] == L' ' || arg[i] == L'\t' || arg[i] == L'\n' ||
        arg[i] == L'\v' || arg[i] == L'"') {
      need_quote = 1;
      break;
    }
  }
  if (!need_quote) {
    for (i = 0u; arg[i] != L'\0'; i += 1u) {
      if (!drg_os_wbuf_append(buf, len, cap, arg[i])) {
        return 0;
      }
    }
    return 1;
  }
  if (!drg_os_wbuf_append(buf, len, cap, L'"')) {
    return 0;
  }
  for (i = 0u; ; i += 1u) {
    size_t bs = 0u;
    size_t j;
    while (arg[i] == L'\\') {
      i += 1u;
      bs += 1u;
    }
    if (arg[i] == L'\0') {
      for (j = 0u; j < bs * 2u; j += 1u) {
        if (!drg_os_wbuf_append(buf, len, cap, L'\\')) {
          return 0;
        }
      }
      break;
    } else if (arg[i] == L'"') {
      for (j = 0u; j < bs * 2u + 1u; j += 1u) {
        if (!drg_os_wbuf_append(buf, len, cap, L'\\')) {
          return 0;
        }
      }
      if (!drg_os_wbuf_append(buf, len, cap, L'"')) {
        return 0;
      }
    } else {
      for (j = 0u; j < bs; j += 1u) {
        if (!drg_os_wbuf_append(buf, len, cap, L'\\')) {
          return 0;
        }
      }
      if (!drg_os_wbuf_append(buf, len, cap, arg[i])) {
        return 0;
      }
    }
  }
  return drg_os_wbuf_append(buf, len, cap, L'"');
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_spawn(int32_t path_ptr, int32_t path_len,
                                                      int32_t argv_ptr, int32_t argv_len,
                                                      int32_t env_ptr, int32_t env_len,
                                                      int32_t flags, int32_t res_ptr) {
  int32_t rc;
  uint32_t slot_idx = 0u;
  int32_t argc;
  int32_t envc;
  int32_t i;
  WCHAR *wpath = NULL;
  WCHAR *wcmd = NULL;
  size_t wcmd_len = 0u;
  size_t wcmd_cap = 0u;
  WCHAR *wenv = NULL;
  size_t wenv_len = 0u;
  size_t wenv_cap = 0u;
  HANDLE parent_pipes[3] = { INVALID_HANDLE_VALUE, INVALID_HANDLE_VALUE, INVALID_HANDLE_VALUE };
  HANDLE child_handles[3] = { INVALID_HANDLE_VALUE, INVALID_HANDLE_VALUE, INVALID_HANDLE_VALUE };
  int own_child[3] = { 0, 0, 0 };
  uint8_t mode[3];
  SECURITY_ATTRIBUTES sa;
  STARTUPINFOW si;
  PROCESS_INFORMATION pi;

  rc = drg_os_validate_spawn_args(path_ptr, path_len, argv_ptr, argv_len,
                                  env_ptr, env_len, flags, res_ptr);
  if (rc != DRG_OS_OK) {
    return rc;
  }
  if (!drg_proc_alloc_slot(&slot_idx)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_RESOURCE_LIMIT;
  }
  rc = drg_os_utf8_to_wide_alloc(&drg_mem[(size_t)path_ptr], path_len, &wpath);
  if (rc != DRG_OS_OK) {
    drg_os_zero_res(res_ptr, 4);
    return rc;
  }
  argc = argv_len / 8;
  for (i = 0; i < argc; i += 1) {
    int32_t ep = drg_os_read_i32_le(argv_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(argv_ptr + i * 8 + 4);
    WCHAR *warg = NULL;
    if (i > 0 && !drg_os_wbuf_append(&wcmd, &wcmd_len, &wcmd_cap, L' ')) {
      rc = DRG_OS_RESOURCE_LIMIT;
      goto cleanup_fail;
    }
    rc = drg_os_utf8_to_wide_alloc(&drg_mem[(size_t)ep], el, &warg);
    if (rc != DRG_OS_OK) {
      goto cleanup_fail;
    }
    if (!drg_os_append_quoted_arg(&wcmd, &wcmd_len, &wcmd_cap, warg)) {
      free(warg);
      rc = DRG_OS_RESOURCE_LIMIT;
      goto cleanup_fail;
    }
    free(warg);
  }
  envc = env_len / 8;
  for (i = 0; i < envc; i += 1) {
    int32_t ep = drg_os_read_i32_le(env_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(env_ptr + i * 8 + 4);
    WCHAR *we = NULL;
    size_t k;
    rc = drg_os_utf8_to_wide_alloc(&drg_mem[(size_t)ep], el, &we);
    if (rc != DRG_OS_OK) {
      goto cleanup_fail;
    }
    for (k = 0u; we[k] != L'\0'; k += 1u) {
      if (!drg_os_wbuf_append(&wenv, &wenv_len, &wenv_cap, we[k])) {
        free(we);
        rc = DRG_OS_RESOURCE_LIMIT;
        goto cleanup_fail;
      }
    }
    free(we);
    if (!drg_os_wbuf_append(&wenv, &wenv_len, &wenv_cap, L'\0')) {
      rc = DRG_OS_RESOURCE_LIMIT;
      goto cleanup_fail;
    }
  }
  if (!drg_os_wbuf_append(&wenv, &wenv_len, &wenv_cap, L'\0')) {
    rc = DRG_OS_RESOURCE_LIMIT;
    goto cleanup_fail;
  }
  if (envc == 0 && !drg_os_wbuf_append(&wenv, &wenv_len, &wenv_cap, L'\0')) {
    rc = DRG_OS_RESOURCE_LIMIT;
    goto cleanup_fail;
  }
  memset(&sa, 0, sizeof(sa));
  sa.nLength = sizeof(sa);
  sa.bInheritHandle = TRUE;
  for (i = 0; i < 3; i += 1) {
    mode[i] = (uint8_t)(((uint32_t)flags >> (uint32_t)(i * 2)) & DRG_STREAM_MASK);
    if (mode[i] == DRG_STREAM_PIPE) {
      HANDLE rd = INVALID_HANDLE_VALUE;
      HANDLE wr = INVALID_HANDLE_VALUE;
      if (!CreatePipe(&rd, &wr, &sa, 0)) {
        rc = drg_os_map_win32_error(GetLastError(), 0);
        goto cleanup_fail;
      }
      if (i == 0) {
        SetHandleInformation(wr, HANDLE_FLAG_INHERIT, 0);
        parent_pipes[i] = wr;
        child_handles[i] = rd;
      } else {
        SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0);
        parent_pipes[i] = rd;
        child_handles[i] = wr;
      }
      own_child[i] = 1;
    } else if (mode[i] == DRG_STREAM_NULL) {
      DWORD access = (i == 0) ? GENERIC_READ : GENERIC_WRITE;
      HANDLE nh = CreateFileW(L"NUL", access, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
      if (nh == INVALID_HANDLE_VALUE) {
        rc = drg_os_map_win32_error(GetLastError(), 0);
        goto cleanup_fail;
      }
      child_handles[i] = nh;
      own_child[i] = 1;
    } else {
      DWORD std_id = (i == 0) ? STD_INPUT_HANDLE
                   : (i == 1) ? STD_OUTPUT_HANDLE
                   : STD_ERROR_HANDLE;
      child_handles[i] = GetStdHandle(std_id);
      own_child[i] = 0;
    }
  }
  memset(&si, 0, sizeof(si));
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES;
  si.hStdInput = child_handles[0];
  si.hStdOutput = child_handles[1];
  si.hStdError = child_handles[2];
  memset(&pi, 0, sizeof(pi));
  if (!CreateProcessW(wpath, wcmd, NULL, NULL, TRUE,
                      CREATE_UNICODE_ENVIRONMENT | CREATE_NEW_PROCESS_GROUP,
                      wenv, NULL, &si, &pi)) {
    rc = drg_os_map_win32_error(GetLastError(), 0);
    goto cleanup_fail;
  }
  CloseHandle(pi.hThread);
  for (i = 0; i < 3; i += 1) {
    if (own_child[i] && child_handles[i] != INVALID_HANDLE_VALUE) {
      CloseHandle(child_handles[i]);
    }
  }
  free(wpath);
  free(wcmd);
  free(wenv);
  {
    drg_proc_slot *slot = &drg_proc_table[slot_idx];
    slot->in_use = 1u;
    slot->reaped = 0u;
    slot->exit_tag = 0;
    slot->exit_value = 0;
    slot->proc_handle = pi.hProcess;
    slot->pid = pi.dwProcessId;
    for (i = 0; i < 3; i += 1) {
      slot->stream_mode[i] = mode[i];
      slot->pipe_wrapped[i] = 0u;
      slot->pipe_fs_handle[i] = 0;
      slot->pipe_handle[i] = parent_pipes[i];
    }
    drg_os_write_i32_le(res_ptr, drg_proc_make_handle(slot_idx, slot->gen));
  }
  return DRG_OS_OK;

cleanup_fail:
  for (i = 0; i < 3; i += 1) {
    if (own_child[i] && child_handles[i] != INVALID_HANDLE_VALUE) {
      CloseHandle(child_handles[i]);
    }
    if (parent_pipes[i] != INVALID_HANDLE_VALUE) {
      CloseHandle(parent_pipes[i]);
    }
  }
  free(wpath);
  free(wcmd);
  free(wenv);
  drg_os_zero_res(res_ptr, 4);
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_wait(int32_t handle, int64_t timeout_ns,
                                                     int32_t res_ptr) {
  drg_proc_slot *slot;
  uint64_t start_ns = 0u;
  uint64_t deadline_ns = 0u;
  if (!drg_os_check_range(res_ptr, 12)) {
    return DRG_OS_OOB;
  }
  slot = drg_proc_lookup_slot(handle);
  if (slot == NULL) {
    drg_os_zero_res(res_ptr, 12);
    return DRG_OS_BAD_HANDLE;
  }
  if ((timeout_ns < 0 && timeout_ns != -1) || timeout_ns > DRG_WAIT_MAX_NS) {
    drg_os_zero_res(res_ptr, 12);
    return DRG_OS_INVALID_ARG;
  }
  if (slot->reaped) {
    drg_os_write_exit_record(res_ptr, slot->exit_tag, slot->exit_value);
    return DRG_OS_OK;
  }
  if (timeout_ns > 0) {
    if (!drg_os_win32_mono_ns(&start_ns)) {
      drg_os_zero_res(res_ptr, 12);
      return DRG_OS_IO_ERROR;
    }
    deadline_ns = start_ns + (uint64_t)timeout_ns;
  }
  for (;;) {
    DWORD wait_ms;
    DWORD wr;
    if (timeout_ns == 0) {
      wait_ms = 0u;
    } else if (timeout_ns < 0) {
      wait_ms = 1000u;
    } else {
      uint64_t now_ns = 0u;
      uint64_t rem_ns;
      if (!drg_os_win32_mono_ns(&now_ns)) {
        drg_os_zero_res(res_ptr, 12);
        return DRG_OS_IO_ERROR;
      }
      if (now_ns >= deadline_ns) {
        drg_os_write_exit_record(res_ptr, DRG_EXIT_TIMED_OUT, 0);
        return DRG_OS_OK;
      }
      rem_ns = deadline_ns - now_ns;
      wait_ms = (DWORD)((rem_ns + 999999ULL) / 1000000ULL);
      if (wait_ms == 0u) {
        wait_ms = 1u;
      } else if (wait_ms > 1000u) {
        wait_ms = 1000u;
      }
    }
    wr = WaitForSingleObject(slot->proc_handle, wait_ms);
    if (wr == WAIT_OBJECT_0) {
      DWORD ec = 0u;
      if (!GetExitCodeProcess(slot->proc_handle, &ec)) {
        drg_os_zero_res(res_ptr, 12);
        return drg_os_map_win32_error(GetLastError(), 1);
      }
      slot->reaped = 1u;
      slot->exit_tag = DRG_EXIT_EXITED;
      slot->exit_value = (int32_t)(ec & 0xFFu);
      drg_os_write_exit_record(res_ptr, slot->exit_tag, slot->exit_value);
      return DRG_OS_OK;
    }
    if (wr == WAIT_TIMEOUT) {
      if (timeout_ns == 0) {
        drg_os_write_exit_record(res_ptr, DRG_EXIT_TIMED_OUT, 0);
        return DRG_OS_OK;
      }
      if (timeout_ns > 0) {
        uint64_t now_ns = 0u;
        if (drg_os_win32_mono_ns(&now_ns) && now_ns >= deadline_ns) {
          drg_os_write_exit_record(res_ptr, DRG_EXIT_TIMED_OUT, 0);
          return DRG_OS_OK;
        }
      }
      continue;
    }
    drg_os_zero_res(res_ptr, 12);
    return drg_os_map_win32_error(GetLastError(), 1);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_kill(int32_t handle, int32_t sig) {
  drg_proc_slot *slot = drg_proc_lookup_slot(handle);
  if (slot == NULL || slot->reaped) {
    return DRG_OS_BAD_HANDLE;
  }
  if (sig < 0 || sig >= DRG_SIGNAL_MAX) {
    return DRG_OS_INVALID_ARG;
  }
  if (sig == DRG_SIG_NONE) {
    DWORD wr = WaitForSingleObject(slot->proc_handle, 0u);
    if (wr == WAIT_TIMEOUT) {
      return DRG_OS_OK;
    }
    if (wr == WAIT_OBJECT_0) {
      return DRG_OS_CHILD_NOT_FOUND;
    }
    return drg_os_map_win32_error(GetLastError(), 1);
  }
  if (sig == DRG_SIG_KILL) {
    if (!TerminateProcess(slot->proc_handle, 1u)) {
      return drg_os_map_win32_error(GetLastError(), 1);
    }
    return DRG_OS_OK;
  }
  if (sig == DRG_SIG_INT) {
    if (!GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, slot->pid)) {
      return drg_os_map_win32_error(GetLastError(), 1);
    }
    return DRG_OS_OK;
  }
  return DRG_OS_NOT_SUPPORTED;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_close(int32_t handle) {
  drg_proc_slot *slot = drg_proc_lookup_slot(handle);
  int i;
  if (slot == NULL) {
    return DRG_OS_BAD_HANDLE;
  }
  for (i = 0; i < 3; i += 1) {
    if (!slot->pipe_wrapped[i] && slot->pipe_handle[i] != INVALID_HANDLE_VALUE) {
      CloseHandle(slot->pipe_handle[i]);
    }
    slot->pipe_handle[i] = INVALID_HANDLE_VALUE;
    slot->pipe_wrapped[i] = 0u;
    slot->pipe_fs_handle[i] = 0;
    slot->stream_mode[i] = DRG_STREAM_NULL;
  }
  if (slot->proc_handle != NULL && slot->proc_handle != INVALID_HANDLE_VALUE) {
    CloseHandle(slot->proc_handle);
    slot->proc_handle = INVALID_HANDLE_VALUE;
  }
  slot->in_use = 0u;
  slot->reaped = 0u;
  slot->gen = (slot->gen >= DRG_PROC_GEN_MASK) ? 1u : (slot->gen + 1u);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_stream_handle(int32_t handle, int stream_idx,
                                                              int32_t res_ptr) {
  drg_proc_slot *slot;
  uint32_t fs_slot = 0u;
  if (!drg_os_check_range(res_ptr, 4)) {
    return DRG_OS_OOB;
  }
  slot = drg_proc_lookup_slot(handle);
  if (slot == NULL) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_BAD_HANDLE;
  }
  if (slot->stream_mode[stream_idx] != DRG_STREAM_PIPE) {
    drg_os_zero_res(res_ptr, 4);
    return slot->reaped ? DRG_OS_OK : DRG_OS_INVALID_ARG;
  }
  if (slot->pipe_wrapped[stream_idx]) {
    drg_os_write_i32_le(res_ptr, slot->pipe_fs_handle[stream_idx]);
    return DRG_OS_OK;
  }
  if (!drg_fs_alloc_slot(&fs_slot)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_RESOURCE_LIMIT;
  }
  drg_fs_table[fs_slot].in_use = 1u;
  drg_fs_table[fs_slot].is_dir = 0u;
  drg_fs_table[fs_slot].flags = (stream_idx == 0) ? DRG_FS_O_WRITE : DRG_FS_O_READ;
  drg_fs_table[fs_slot].handle = slot->pipe_handle[stream_idx];
  drg_fs_table[fs_slot].win_first_pending = 0;
  drg_fs_table[fs_slot].pending_len = 0;
  slot->pipe_handle[stream_idx] = INVALID_HANDLE_VALUE;
  slot->pipe_wrapped[stream_idx] = 1u;
  slot->pipe_fs_handle[stream_idx] = drg_fs_make_handle(fs_slot, drg_fs_table[fs_slot].gen);
  drg_os_write_i32_le(res_ptr, slot->pipe_fs_handle[stream_idx]);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static BOOL WINAPI drg_os_win32_ctrl_handler(DWORD ctrl_type) {
  int sig = DRG_SIG_NONE;
  if (ctrl_type == CTRL_C_EVENT || ctrl_type == CTRL_BREAK_EVENT) {
    sig = DRG_SIG_INT;
  } else if (ctrl_type == CTRL_LOGOFF_EVENT || ctrl_type == CTRL_SHUTDOWN_EVENT) {
    sig = DRG_SIG_TERM;
  } else if (ctrl_type == CTRL_CLOSE_EVENT) {
    sig = DRG_SIG_HUP;
  }
  if (sig != DRG_SIG_NONE && drg_os_sig_watched[sig]) {
    InterlockedExchange(&drg_os_sig_flags[sig], 1L);
    return TRUE;
  }
  return FALSE;
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_watch(int32_t sig) {
  if (sig <= 0 || sig >= DRG_SIGNAL_MAX || sig == DRG_SIG_KILL) {
    return DRG_OS_INVALID_ARG;
  }
  if (sig == DRG_SIG_PIPE || sig == DRG_SIG_USR1 || sig == DRG_SIG_USR2) {
    return DRG_OS_NOT_SUPPORTED;
  }
  if (!drg_os_ctrl_installed) {
    if (!SetConsoleCtrlHandler(drg_os_win32_ctrl_handler, TRUE)) {
      return drg_os_map_win32_error(GetLastError(), 0);
    }
    drg_os_ctrl_installed = 1;
  }
  drg_os_sig_watched[sig] = 1u;
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_poll(int32_t out_ptr, int32_t out_cap,
                                                       int32_t count_ptr) {
  int32_t written = 0;
  int32_t i;
  if (!drg_os_check_range(count_ptr, 4)) {
    return DRG_OS_OOB;
  }
  if (out_cap <= 0) {
    drg_os_zero_res(count_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  if ((size_t)out_cap > drg_mem_bytes() / 4u || !drg_os_check_range(out_ptr, out_cap * 4)) {
    drg_os_zero_res(count_ptr, 4);
    return DRG_OS_OOB;
  }
  for (i = 1; i < DRG_SIGNAL_MAX && written < out_cap; i += 1) {
    if (drg_os_sig_watched[i] && InterlockedExchange(&drg_os_sig_flags[i], 0L) != 0L) {
      drg_os_write_i32_le(out_ptr + written * 4, i);
      written += 1;
    }
  }
  drg_os_write_i32_le(count_ptr, written);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_unwatch(int32_t sig) {
  if (sig <= 0 || sig >= DRG_SIGNAL_MAX || !drg_os_sig_watched[sig]) {
    return DRG_OS_INVALID_ARG;
  }
  drg_os_sig_watched[sig] = 0u;
  InterlockedExchange(&drg_os_sig_flags[sig], 0L);
  return DRG_OS_OK;
}

#else /* POSIX */

DRG_MAYBE_UNUSED static volatile sig_atomic_t drg_os_sig_flags[DRG_SIGNAL_MAX];
DRG_MAYBE_UNUSED static uint8_t drg_os_sig_watched[DRG_SIGNAL_MAX];

DRG_MAYBE_UNUSED static inline int32_t drg_os_map_errno(int err, int is_wait_or_kill,
                                                        int is_spawn) {
  switch (err) {
    case ENOENT:
    case ENXIO:
      return DRG_OS_NOT_FOUND;
    case ESRCH:
      return is_wait_or_kill ? DRG_OS_CHILD_NOT_FOUND : DRG_OS_NOT_FOUND;
    case EACCES:
    case EPERM:
      return DRG_OS_PERMISSION_DENIED;
    case EINVAL:
    case EDOM:
    case ERANGE:
    case ENOEXEC:
    case EISDIR:
      return DRG_OS_INVALID_ARG;
    case EINTR:
      return DRG_OS_INTERRUPTED;
    case ETIMEDOUT:
      return DRG_OS_TIMED_OUT;
    case EAGAIN:
      return is_spawn ? DRG_OS_RESOURCE_LIMIT : DRG_OS_WOULD_BLOCK;
#if defined(EWOULDBLOCK) && (EWOULDBLOCK != EAGAIN)
    case EWOULDBLOCK:
      return DRG_OS_WOULD_BLOCK;
#endif
    case EPIPE:
      return DRG_OS_BROKEN_PIPE;
    case ECHILD:
      return DRG_OS_CHILD_NOT_FOUND;
    case EMFILE:
    case ENFILE:
    case ENOMEM:
    case E2BIG:
      return DRG_OS_RESOURCE_LIMIT;
    case ENOSYS:
    case ENOTSUP:
#if defined(EOPNOTSUPP) && (EOPNOTSUPP != ENOTSUP)
    case EOPNOTSUPP:
#endif
      return DRG_OS_NOT_SUPPORTED;
    default:
      return DRG_OS_IO_ERROR;
  }
}

DRG_MAYBE_UNUSED static inline int drg_os_sig_to_posix(int32_t sig) {
  switch (sig) {
    case DRG_SIG_INT:  return SIGINT;
    case DRG_SIG_TERM: return SIGTERM;
    case DRG_SIG_HUP:  return SIGHUP;
    case DRG_SIG_KILL: return SIGKILL;
    case DRG_SIG_PIPE: return SIGPIPE;
    case DRG_SIG_USR1: return SIGUSR1;
    case DRG_SIG_USR2: return SIGUSR2;
    default:           return 0;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_os_posix_to_sig(int signo) {
  if (signo == SIGINT)  return DRG_SIG_INT;
  if (signo == SIGTERM) return DRG_SIG_TERM;
  if (signo == SIGHUP)  return DRG_SIG_HUP;
  if (signo == SIGKILL) return DRG_SIG_KILL;
  if (signo == SIGPIPE) return DRG_SIG_PIPE;
  if (signo == SIGUSR1) return DRG_SIG_USR1;
  if (signo == SIGUSR2) return DRG_SIG_USR2;
  return DRG_SIG_NONE;
}

DRG_MAYBE_UNUSED static inline int drg_os_posix_mono_ns(uint64_t *out_ns) {
  struct timespec ts;
  errno = 0;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    return 0;
  }
  *out_ns = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
  return 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_clock_monotonic_ns(int32_t res_ptr) {
  struct timespec ts;
  uint64_t ns;
  if (!drg_os_check_range(res_ptr, 8)) {
    return DRG_OS_OOB;
  }
  errno = 0;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    int err = errno;
    errno = 0;
    drg_os_zero_res(res_ptr, 8);
    return drg_os_map_errno(err, 0, 0);
  }
  errno = 0;
  ns = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
  drg_os_write_u64_le(res_ptr, ns);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_clock_wall_utc(int32_t res_ptr) {
  struct timespec ts;
  if (!drg_os_check_range(res_ptr, 16)) {
    return DRG_OS_OOB;
  }
  errno = 0;
  if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
    int err = errno;
    errno = 0;
    drg_os_zero_res(res_ptr, 16);
    return drg_os_map_errno(err, 0, 0);
  }
  errno = 0;
  if (ts.tv_nsec < 0 || ts.tv_nsec > 999999999L) {
    drg_os_zero_res(res_ptr, 16);
    return DRG_OS_IO_ERROR;
  }
  drg_os_write_u64_le(res_ptr, (uint64_t)(int64_t)ts.tv_sec);
  drg_os_write_i32_le(res_ptr + 8, (int32_t)ts.tv_nsec);
  drg_os_write_i32_le(res_ptr + 12, 0);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_sleep_ns(int64_t duration) {
  struct timespec req;
  struct timespec rem;
  if (duration == 0) {
    return DRG_OS_OK;
  }
  if (duration < 0 || duration > DRG_SLEEP_MAX_NS) {
    return DRG_OS_INVALID_ARG;
  }
  req.tv_sec = (time_t)(duration / 1000000000LL);
  req.tv_nsec = (long)(duration % 1000000000LL);
  for (;;) {
    errno = 0;
    if (nanosleep(&req, &rem) == 0) {
      errno = 0;
      return DRG_OS_OK;
    }
    if (errno == EINTR) {
      req = rem;
      continue;
    }
    {
      int err = errno;
      errno = 0;
      return drg_os_map_errno(err, 0, 0);
    }
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_spawn(int32_t path_ptr, int32_t path_len,
                                                      int32_t argv_ptr, int32_t argv_len,
                                                      int32_t env_ptr, int32_t env_len,
                                                      int32_t flags, int32_t res_ptr) {
  int32_t rc;
  uint32_t slot_idx = 0u;
  int32_t argc;
  int32_t envc;
  int32_t i;
  char *path_buf = NULL;
  char **argv_vec = NULL;
  char **env_vec = NULL;
  int parent_fds[3] = { -1, -1, -1 };
  int child_fds[3] = { -1, -1, -1 };
  uint8_t mode[3];
  posix_spawn_file_actions_t actions;
  int actions_init = 0;
  pid_t pid = -1;
  int spawn_rc;

  rc = drg_os_validate_spawn_args(path_ptr, path_len, argv_ptr, argv_len,
                                  env_ptr, env_len, flags, res_ptr);
  if (rc != DRG_OS_OK) {
    return rc;
  }
  if (!drg_proc_alloc_slot(&slot_idx)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_RESOURCE_LIMIT;
  }
  path_buf = (char *)malloc((size_t)path_len + 1u);
  if (path_buf == NULL) {
    rc = DRG_OS_RESOURCE_LIMIT;
    goto cleanup_fail;
  }
  memcpy(path_buf, &drg_mem[(size_t)path_ptr], (size_t)path_len);
  path_buf[(size_t)path_len] = '\0';

  argc = argv_len / 8;
  argv_vec = (char **)calloc((size_t)argc + 1u, sizeof(char *));
  if (argv_vec == NULL) {
    rc = DRG_OS_RESOURCE_LIMIT;
    goto cleanup_fail;
  }
  for (i = 0; i < argc; i += 1) {
    int32_t ep = drg_os_read_i32_le(argv_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(argv_ptr + i * 8 + 4);
    argv_vec[i] = (char *)malloc((size_t)el + 1u);
    if (argv_vec[i] == NULL) {
      rc = DRG_OS_RESOURCE_LIMIT;
      goto cleanup_fail;
    }
    if (el > 0) {
      memcpy(argv_vec[i], &drg_mem[(size_t)ep], (size_t)el);
    }
    argv_vec[i][(size_t)el] = '\0';
  }

  envc = env_len / 8;
  env_vec = (char **)calloc((size_t)envc + 1u, sizeof(char *));
  if (env_vec == NULL) {
    rc = DRG_OS_RESOURCE_LIMIT;
    goto cleanup_fail;
  }
  for (i = 0; i < envc; i += 1) {
    int32_t ep = drg_os_read_i32_le(env_ptr + i * 8);
    int32_t el = drg_os_read_i32_le(env_ptr + i * 8 + 4);
    env_vec[i] = (char *)malloc((size_t)el + 1u);
    if (env_vec[i] == NULL) {
      rc = DRG_OS_RESOURCE_LIMIT;
      goto cleanup_fail;
    }
    memcpy(env_vec[i], &drg_mem[(size_t)ep], (size_t)el);
    env_vec[i][(size_t)el] = '\0';
  }

  spawn_rc = posix_spawn_file_actions_init(&actions);
  if (spawn_rc != 0) {
    rc = drg_os_map_errno(spawn_rc, 0, 1);
    goto cleanup_fail;
  }
  actions_init = 1;

  for (i = 0; i < 3; i += 1) {
    mode[i] = (uint8_t)(((uint32_t)flags >> (uint32_t)(i * 2)) & DRG_STREAM_MASK);
    if (mode[i] == DRG_STREAM_NULL) {
      int oflags = (i == 0) ? O_RDONLY : O_WRONLY;
      spawn_rc = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", oflags, 0);
      if (spawn_rc != 0) {
        rc = drg_os_map_errno(spawn_rc, 0, 1);
        goto cleanup_fail;
      }
    } else if (mode[i] == DRG_STREAM_PIPE) {
      int pfd[2] = { -1, -1 };
      errno = 0;
      if (pipe(pfd) != 0) {
        int err = errno;
        errno = 0;
        rc = drg_os_map_errno(err, 0, 1);
        goto cleanup_fail;
      }
      if (i == 0) {
        child_fds[i] = pfd[0];
        parent_fds[i] = pfd[1];
      } else {
        child_fds[i] = pfd[1];
        parent_fds[i] = pfd[0];
      }
      spawn_rc = posix_spawn_file_actions_addclose(&actions, parent_fds[i]);
      if (spawn_rc != 0) {
        rc = drg_os_map_errno(spawn_rc, 0, 1);
        goto cleanup_fail;
      }
      if (child_fds[i] != i) {
        spawn_rc = posix_spawn_file_actions_adddup2(&actions, child_fds[i], i);
        if (spawn_rc != 0) {
          rc = drg_os_map_errno(spawn_rc, 0, 1);
          goto cleanup_fail;
        }
        spawn_rc = posix_spawn_file_actions_addclose(&actions, child_fds[i]);
        if (spawn_rc != 0) {
          rc = drg_os_map_errno(spawn_rc, 0, 1);
          goto cleanup_fail;
        }
      }
    }
  }

  errno = 0;
  spawn_rc = posix_spawn(&pid, path_buf, &actions, NULL, argv_vec, env_vec);
  errno = 0;
  posix_spawn_file_actions_destroy(&actions);
  actions_init = 0;
  if (spawn_rc != 0) {
    rc = drg_os_map_errno(spawn_rc, 0, 1);
    goto cleanup_fail;
  }

  for (i = 0; i < 3; i += 1) {
    if (child_fds[i] >= 0) {
      close(child_fds[i]);
    }
  }
  free(path_buf);
  for (i = 0; i < argc; i += 1) {
    free(argv_vec[i]);
  }
  free(argv_vec);
  for (i = 0; i < envc; i += 1) {
    free(env_vec[i]);
  }
  free(env_vec);
  {
    drg_proc_slot *slot = &drg_proc_table[slot_idx];
    slot->in_use = 1u;
    slot->reaped = 0u;
    slot->exit_tag = 0;
    slot->exit_value = 0;
    slot->pid = pid;
    for (i = 0; i < 3; i += 1) {
      slot->stream_mode[i] = mode[i];
      slot->pipe_wrapped[i] = 0u;
      slot->pipe_fs_handle[i] = 0;
      slot->pipe_fd[i] = parent_fds[i];
    }
    drg_os_write_i32_le(res_ptr, drg_proc_make_handle(slot_idx, slot->gen));
  }
  return DRG_OS_OK;

cleanup_fail:
  if (actions_init) {
    posix_spawn_file_actions_destroy(&actions);
  }
  for (i = 0; i < 3; i += 1) {
    if (child_fds[i] >= 0) {
      close(child_fds[i]);
    }
    if (parent_fds[i] >= 0) {
      close(parent_fds[i]);
    }
  }
  free(path_buf);
  if (argv_vec != NULL) {
    for (i = 0; argv_vec[i] != NULL; i += 1) {
      free(argv_vec[i]);
    }
    free(argv_vec);
  }
  if (env_vec != NULL) {
    for (i = 0; env_vec[i] != NULL; i += 1) {
      free(env_vec[i]);
    }
    free(env_vec);
  }
  drg_os_zero_res(res_ptr, 4);
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_wait(int32_t handle, int64_t timeout_ns,
                                                     int32_t res_ptr) {
  drg_proc_slot *slot;
  uint64_t start_ns = 0u;
  uint64_t deadline_ns = 0u;
  if (!drg_os_check_range(res_ptr, 12)) {
    return DRG_OS_OOB;
  }
  slot = drg_proc_lookup_slot(handle);
  if (slot == NULL) {
    drg_os_zero_res(res_ptr, 12);
    return DRG_OS_BAD_HANDLE;
  }
  if ((timeout_ns < 0 && timeout_ns != -1) || timeout_ns > DRG_WAIT_MAX_NS) {
    drg_os_zero_res(res_ptr, 12);
    return DRG_OS_INVALID_ARG;
  }
  if (slot->reaped) {
    drg_os_write_exit_record(res_ptr, slot->exit_tag, slot->exit_value);
    return DRG_OS_OK;
  }
  if (timeout_ns > 0) {
    if (!drg_os_posix_mono_ns(&start_ns)) {
      drg_os_zero_res(res_ptr, 12);
      return DRG_OS_IO_ERROR;
    }
    deadline_ns = start_ns + (uint64_t)timeout_ns;
  }
  for (;;) {
    int status = 0;
    pid_t got;
    errno = 0;
    got = waitpid(slot->pid, &status, WNOHANG);
    if (got == slot->pid) {
      errno = 0;
      slot->reaped = 1u;
      if (WIFEXITED(status)) {
        slot->exit_tag = DRG_EXIT_EXITED;
        slot->exit_value = (int32_t)(WEXITSTATUS(status) & 0xFF);
      } else if (WIFSIGNALED(status)) {
        slot->exit_tag = DRG_EXIT_SIGNALED;
        slot->exit_value = drg_os_posix_to_sig(WTERMSIG(status));
      } else {
        slot->exit_tag = DRG_EXIT_UNKNOWN;
        slot->exit_value = 0;
      }
      drg_os_write_exit_record(res_ptr, slot->exit_tag, slot->exit_value);
      return DRG_OS_OK;
    }
    if (got < 0) {
      int err = errno;
      errno = 0;
      if (err == EINTR) {
        continue;
      }
      drg_os_zero_res(res_ptr, 12);
      return drg_os_map_errno(err, 1, 0);
    }
    errno = 0;
    if (timeout_ns == 0) {
      drg_os_write_exit_record(res_ptr, DRG_EXIT_TIMED_OUT, 0);
      return DRG_OS_OK;
    }
    {
      int64_t slice_ns = 1000000LL;
      if (timeout_ns > 0) {
        uint64_t now_ns = 0u;
        uint64_t rem_ns;
        if (!drg_os_posix_mono_ns(&now_ns)) {
          drg_os_zero_res(res_ptr, 12);
          return DRG_OS_IO_ERROR;
        }
        if (now_ns >= deadline_ns) {
          drg_os_write_exit_record(res_ptr, DRG_EXIT_TIMED_OUT, 0);
          return DRG_OS_OK;
        }
        rem_ns = deadline_ns - now_ns;
        if (rem_ns < (uint64_t)slice_ns) {
          slice_ns = (int64_t)rem_ns;
        }
      }
      (void)drg_sleep_ns(slice_ns);
    }
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_kill(int32_t handle, int32_t sig) {
  drg_proc_slot *slot = drg_proc_lookup_slot(handle);
  int host_sig;
  if (slot == NULL || slot->reaped) {
    return DRG_OS_BAD_HANDLE;
  }
  if (sig < 0 || sig >= DRG_SIGNAL_MAX) {
    return DRG_OS_INVALID_ARG;
  }
  host_sig = (sig == DRG_SIG_NONE) ? 0 : drg_os_sig_to_posix(sig);
  errno = 0;
  if (kill(slot->pid, host_sig) != 0) {
    int err = errno;
    errno = 0;
    return drg_os_map_errno(err, 1, 0);
  }
  errno = 0;
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_close(int32_t handle) {
  drg_proc_slot *slot = drg_proc_lookup_slot(handle);
  int i;
  if (slot == NULL) {
    return DRG_OS_BAD_HANDLE;
  }
  for (i = 0; i < 3; i += 1) {
    if (!slot->pipe_wrapped[i] && slot->pipe_fd[i] >= 0) {
      close(slot->pipe_fd[i]);
    }
    slot->pipe_fd[i] = -1;
    slot->pipe_wrapped[i] = 0u;
    slot->pipe_fs_handle[i] = 0;
    slot->stream_mode[i] = DRG_STREAM_NULL;
  }
  slot->pid = -1;
  slot->in_use = 0u;
  slot->reaped = 0u;
  slot->gen = (slot->gen >= DRG_PROC_GEN_MASK) ? 1u : (slot->gen + 1u);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_stream_handle(int32_t handle, int stream_idx,
                                                              int32_t res_ptr) {
  drg_proc_slot *slot;
  uint32_t fs_slot = 0u;
  if (!drg_os_check_range(res_ptr, 4)) {
    return DRG_OS_OOB;
  }
  slot = drg_proc_lookup_slot(handle);
  if (slot == NULL) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_BAD_HANDLE;
  }
  if (slot->stream_mode[stream_idx] != DRG_STREAM_PIPE) {
    drg_os_zero_res(res_ptr, 4);
    return slot->reaped ? DRG_OS_OK : DRG_OS_INVALID_ARG;
  }
  if (slot->pipe_wrapped[stream_idx]) {
    drg_os_write_i32_le(res_ptr, slot->pipe_fs_handle[stream_idx]);
    return DRG_OS_OK;
  }
  if (!drg_fs_alloc_slot(&fs_slot)) {
    drg_os_zero_res(res_ptr, 4);
    return DRG_OS_RESOURCE_LIMIT;
  }
  drg_fs_table[fs_slot].in_use = 1u;
  drg_fs_table[fs_slot].is_dir = 0u;
  drg_fs_table[fs_slot].flags = (stream_idx == 0) ? DRG_FS_O_WRITE : DRG_FS_O_READ;
  drg_fs_table[fs_slot].fd = slot->pipe_fd[stream_idx];
  drg_fs_table[fs_slot].dir = NULL;
  drg_fs_table[fs_slot].pending_len = 0;
  slot->pipe_fd[stream_idx] = -1;
  slot->pipe_wrapped[stream_idx] = 1u;
  slot->pipe_fs_handle[stream_idx] = drg_fs_make_handle(fs_slot, drg_fs_table[fs_slot].gen);
  drg_os_write_i32_le(res_ptr, slot->pipe_fs_handle[stream_idx]);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static void drg_os_posix_sig_handler(int signo) {
  int32_t sig = drg_os_posix_to_sig(signo);
  if (sig > 0 && sig < DRG_SIGNAL_MAX && drg_os_sig_watched[sig]) {
    drg_os_sig_flags[sig] = 1;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_watch(int32_t sig) {
  int host_sig;
  struct sigaction sa;
  if (sig <= 0 || sig >= DRG_SIGNAL_MAX || sig == DRG_SIG_KILL) {
    return DRG_OS_INVALID_ARG;
  }
  host_sig = drg_os_sig_to_posix(sig);
  if (host_sig == 0) {
    return DRG_OS_INVALID_ARG;
  }
  if (!drg_os_sig_watched[sig]) {
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = drg_os_posix_sig_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    errno = 0;
    if (sigaction(host_sig, &sa, NULL) != 0) {
      int err = errno;
      errno = 0;
      return drg_os_map_errno(err, 0, 0);
    }
    errno = 0;
    drg_os_sig_watched[sig] = 1u;
  }
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_poll(int32_t out_ptr, int32_t out_cap,
                                                       int32_t count_ptr) {
  int32_t written = 0;
  int32_t i;
  if (!drg_os_check_range(count_ptr, 4)) {
    return DRG_OS_OOB;
  }
  if (out_cap <= 0) {
    drg_os_zero_res(count_ptr, 4);
    return DRG_OS_INVALID_ARG;
  }
  if ((size_t)out_cap > drg_mem_bytes() / 4u || !drg_os_check_range(out_ptr, out_cap * 4)) {
    drg_os_zero_res(count_ptr, 4);
    return DRG_OS_OOB;
  }
  for (i = 1; i < DRG_SIGNAL_MAX && written < out_cap; i += 1) {
    if (drg_os_sig_watched[i] && drg_os_sig_flags[i] != 0) {
      drg_os_sig_flags[i] = 0;
      drg_os_write_i32_le(out_ptr + written * 4, i);
      written += 1;
    }
  }
  drg_os_write_i32_le(count_ptr, written);
  return DRG_OS_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_signal_unwatch(int32_t sig) {
  if (sig <= 0 || sig >= DRG_SIGNAL_MAX || !drg_os_sig_watched[sig]) {
    return DRG_OS_INVALID_ARG;
  }
  drg_os_sig_watched[sig] = 0u;
  drg_os_sig_flags[sig] = 0;
  return DRG_OS_OK;
}

#endif /* defined(_WIN32) */

DRG_MAYBE_UNUSED static inline int32_t drg_proc_stdin(int32_t handle, int32_t res_ptr) {
  return drg_proc_stream_handle(handle, 0, res_ptr);
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_stdout(int32_t handle, int32_t res_ptr) {
  return drg_proc_stream_handle(handle, 1, res_ptr);
}

DRG_MAYBE_UNUSED static inline int32_t drg_proc_stderr(int32_t handle, int32_t res_ptr) {
  return drg_proc_stream_handle(handle, 2, res_ptr);
}

/* Close every live process handle in ascending handle order on proc-exit. */
DRG_MAYBE_UNUSED static inline void drg_os_close_all(void) {
  uint32_t i;
  for (i = DRG_PROC_FIRST_HANDLE; i <= DRG_PROC_MAX_HANDLES; i += 1u) {
    if (drg_proc_table[i].in_use) {
      drg_proc_close(drg_proc_make_handle(i, drg_proc_table[i].gen));
    }
  }
}

#endif /* defined(DRG_ENABLE_OS) */

/* ---------------------------------------------------------------------------------------
 * Capability gated OS threads, atomics, mutexes, and condvars (issue #188, docs/THREADS.md)
 *
 * When DRG_ENABLE_THREADS is not defined, no thread header is included and every helper
 * compiles to a DRG_MAYBE_UNUSED static inline stub returning DRG_TH_NOT_SUPPORTED (and
 * zeroing any in-bounds result cell). When DRG_ENABLE_THREADS is defined, POSIX
 * (pthread.h, sched.h, time.h) or Win32 (CreateThread, SRWLOCK, CONDITION_VARIABLE,
 * GetCurrentThreadId) primitives back four fixed static tables: 64 atomic cells, 32
 * mutexes, 32 condition variables, and 16 threads.
 *
 * Atomic implementation selection order (docs/THREADS.md section 6.4):
 *   1. C11 <stdatomic.h> when __STDC_VERSION__ >= 201112L and !defined(__STDC_NO_ATOMICS__)
 *   2. Compiler __atomic_* builtins with explicit memory ordering (GCC / Clang under -std=c99)
 *   3. Per-cell host mutex-serialized sequentially consistent fallback (never plain load/store)
 * ------------------------------------------------------------------------------------- */

#define DRG_ATOMIC_MAX_CELLS     64u
#define DRG_MUTEX_MAX_HANDLES    32u
#define DRG_CONDVAR_MAX_HANDLES  32u
#define DRG_THREAD_MAX_HANDLES   16u

#define DRG_MEM_RELAXED          0
#define DRG_MEM_ACQUIRE          1
#define DRG_MEM_RELEASE          2
#define DRG_MEM_ACQ_REL          3
#define DRG_MEM_SEQ_CST          4

#define DRG_CONDVAR_WAIT_MAX_NS  ((int64_t)3600000000000LL)
#define DRG_THREAD_STACK_BYTES   262144u

/* thread-err enum (docs/THREADS.md section 3.5) */
#define DRG_TH_OK                0
#define DRG_TH_BAD_HANDLE        1
#define DRG_TH_INVALID_ARG       2
#define DRG_TH_OOB               3
#define DRG_TH_RESOURCE_LIMIT    4
#define DRG_TH_NOT_SUPPORTED     5
#define DRG_TH_PERMISSION_DENIED 6
#define DRG_TH_NOT_OWNER         7
#define DRG_TH_DEADLOCK          8
#define DRG_TH_BUSY              9
#define DRG_TH_INTERRUPTED       10
#define DRG_TH_WOULD_BLOCK       11
#define DRG_TH_IO_ERROR          12
#define DRG_TH_UNKNOWN           13

typedef int32_t (*drg_thread_dispatch_fn)(int32_t entry, int32_t arg);

DRG_MAYBE_UNUSED static inline void drg_th_write_i32_le(int32_t ptr, int32_t val) {
  uint32_t u = (uint32_t)val;
  drg_mem[(size_t)ptr + 0u] = (uint8_t)(u & 0xFFu);
  drg_mem[(size_t)ptr + 1u] = (uint8_t)((u >> 8) & 0xFFu);
  drg_mem[(size_t)ptr + 2u] = (uint8_t)((u >> 16) & 0xFFu);
  drg_mem[(size_t)ptr + 3u] = (uint8_t)((u >> 24) & 0xFFu);
}

DRG_MAYBE_UNUSED static inline void drg_th_write_i64_le(int32_t ptr, int64_t val) {
  uint64_t u = (uint64_t)val;
  drg_th_write_i32_le(ptr, (int32_t)(u & 0xFFFFFFFFu));
  drg_th_write_i32_le(ptr + 4, (int32_t)((u >> 32) & 0xFFFFFFFFu));
}

DRG_MAYBE_UNUSED static inline void drg_th_zero_res(int32_t res_ptr, int32_t width) {
  if (width > 0 && drg_host_out_buffer(res_ptr, width)) {
    memset(&drg_mem[(size_t)res_ptr], 0, (size_t)width);
  }
}

#if !defined(DRG_ENABLE_THREADS)

DRG_MAYBE_UNUSED static inline const char *drg_threads_atomic_impl(void) {
  return "disabled";
}
DRG_MAYBE_UNUSED static inline void drg_thread_set_dispatch(drg_thread_dispatch_fn fn) {
  (void)fn;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_new(int32_t init, int32_t res_ptr) {
  (void)init; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_load(int32_t cell, int32_t order,
                                                           int32_t res_ptr) {
  (void)cell; (void)order; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_store(int32_t cell, int32_t val,
                                                            int32_t order) {
  (void)cell; (void)val; (void)order; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_add(int32_t cell, int32_t delta,
                                                          int32_t order, int32_t res_ptr) {
  (void)cell; (void)delta; (void)order; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_cas(int32_t cell, int32_t expected,
                                                          int32_t desired, int32_t ok_order,
                                                          int32_t fail_order, int32_t res_ptr) {
  (void)cell; (void)expected; (void)desired; (void)ok_order; (void)fail_order;
  drg_th_zero_res(res_ptr, 4);
  return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_new(int64_t init, int32_t res_ptr) {
  (void)init; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_load(int32_t cell, int32_t order,
                                                           int32_t res_ptr) {
  (void)cell; (void)order; drg_th_zero_res(res_ptr, 8); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_store(int32_t cell, int64_t val,
                                                            int32_t order) {
  (void)cell; (void)val; (void)order; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_add(int32_t cell, int64_t delta,
                                                          int32_t order, int32_t res_ptr) {
  (void)cell; (void)delta; (void)order; drg_th_zero_res(res_ptr, 8); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_cas(int32_t cell, int64_t expected,
                                                          int64_t desired, int32_t ok_order,
                                                          int32_t fail_order, int32_t res_ptr) {
  (void)cell; (void)expected; (void)desired; (void)ok_order; (void)fail_order;
  drg_th_zero_res(res_ptr, 8);
  return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_mutex_new(int32_t res_ptr) {
  drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_mutex_lock(int32_t mutex) {
  (void)mutex; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_mutex_try_lock(int32_t mutex, int32_t res_ptr) {
  (void)mutex; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_mutex_unlock(int32_t mutex) {
  (void)mutex; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_mutex_close(int32_t mutex) {
  (void)mutex; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_new(int32_t res_ptr) {
  drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_wait(int32_t cv, int32_t mutex,
                                                        int32_t res_ptr) {
  (void)cv; (void)mutex; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_wait_timeout_ns(int32_t cv, int32_t mutex,
                                                                   int64_t timeout_ns,
                                                                   int32_t res_ptr) {
  (void)cv; (void)mutex; (void)timeout_ns; drg_th_zero_res(res_ptr, 4);
  return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_signal(int32_t cv) {
  (void)cv; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_broadcast(int32_t cv) {
  (void)cv; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_condvar_close(int32_t cv) {
  (void)cv; return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_thread_spawn(int32_t entry, int32_t arg,
                                                        int32_t res_ptr) {
  (void)entry; (void)arg; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_thread_join(int32_t thread, int32_t res_ptr) {
  (void)thread; drg_th_zero_res(res_ptr, 4); return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline int32_t drg_thread_yield(void) {
  return DRG_TH_NOT_SUPPORTED;
}
DRG_MAYBE_UNUSED static inline void drg_threads_close_all(void) {}

#else /* defined(DRG_ENABLE_THREADS) */

#if defined(__STDC_VERSION__) && (__STDC_VERSION__ >= 201112L) && !defined(__STDC_NO_ATOMICS__)
#include <stdatomic.h>
#define DRG_ATOMIC_IMPL_C11 1
#elif defined(__GNUC__) || defined(__clang__)
#define DRG_ATOMIC_IMPL_BUILTINS 1
#else
#define DRG_ATOMIC_IMPL_MUTEX 1
#endif

DRG_MAYBE_UNUSED static inline const char *drg_threads_atomic_impl(void) {
#if defined(DRG_ATOMIC_IMPL_C11)
  return "c11-stdatomic";
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  return "compiler-builtins";
#else
  return "mutex-fallback";
#endif
}

/* Handle encoding masks: slot 1..MAX, generation starts at 0 so first handle is 1. */
#define DRG_TH_ATOMIC_SLOT_MASK  0x7Fu
#define DRG_TH_ATOMIC_GEN_SHIFT  7u
#define DRG_TH_ATOMIC_GEN_MASK   0x00FFFFFFu

#define DRG_TH_MUTEX_SLOT_MASK   0x3Fu
#define DRG_TH_MUTEX_GEN_SHIFT   6u
#define DRG_TH_MUTEX_GEN_MASK    0x01FFFFFFu

#define DRG_TH_CV_SLOT_MASK      0x3Fu
#define DRG_TH_CV_GEN_SHIFT      6u
#define DRG_TH_CV_GEN_MASK       0x01FFFFFFu

#define DRG_TH_THREAD_SLOT_MASK  0x1Fu
#define DRG_TH_THREAD_GEN_SHIFT  5u
#define DRG_TH_THREAD_GEN_MASK   0x03FFFFFFu

#if !defined(_WIN32)
typedef pthread_t drg_th_id_t;
DRG_MAYBE_UNUSED static inline drg_th_id_t drg_th_self(void) { return pthread_self(); }
DRG_MAYBE_UNUSED static inline int drg_th_id_eq(drg_th_id_t a, drg_th_id_t b) {
  return pthread_equal(a, b);
}
DRG_MAYBE_UNUSED static pthread_mutex_t drg_th_table_lock = PTHREAD_MUTEX_INITIALIZER;
DRG_MAYBE_UNUSED static inline void drg_th_global_lock(void) {
  (void)pthread_mutex_lock(&drg_th_table_lock);
}
DRG_MAYBE_UNUSED static inline void drg_th_global_unlock(void) {
  (void)pthread_mutex_unlock(&drg_th_table_lock);
}
DRG_MAYBE_UNUSED static inline int32_t drg_th_map_posix_err(int err) {
  if (err == 0) {
    return DRG_TH_OK;
  }
  if (err == EINVAL) {
    return DRG_TH_INVALID_ARG;
  }
  if (err == EPERM || err == EACCES) {
    return DRG_TH_PERMISSION_DENIED;
  }
  if (err == EDEADLK) {
    return DRG_TH_DEADLOCK;
  }
  if (err == EBUSY) {
    return DRG_TH_BUSY;
  }
  if (err == EAGAIN || err == ENOMEM) {
    return DRG_TH_RESOURCE_LIMIT;
  }
  if (err == ESRCH) {
    return DRG_TH_BAD_HANDLE;
  }
  if (err == EINTR) {
    return DRG_TH_INTERRUPTED;
  }
  if (err == ETIMEDOUT) {
    return DRG_TH_WOULD_BLOCK;
  }
#if defined(EWOULDBLOCK) && (EWOULDBLOCK != EAGAIN)
  if (err == EWOULDBLOCK) {
    return DRG_TH_WOULD_BLOCK;
  }
#endif
  if (err == ENOSYS) {
    return DRG_TH_NOT_SUPPORTED;
  }
#if defined(ENOTSUP)
  if (err == ENOTSUP) {
    return DRG_TH_NOT_SUPPORTED;
  }
#endif
#if defined(EOPNOTSUPP) && (!defined(ENOTSUP) || (EOPNOTSUPP != ENOTSUP))
  if (err == EOPNOTSUPP) {
    return DRG_TH_NOT_SUPPORTED;
  }
#endif
  return DRG_TH_IO_ERROR;
}
#else /* defined(_WIN32) */
typedef DWORD drg_th_id_t;
DRG_MAYBE_UNUSED static inline drg_th_id_t drg_th_self(void) { return GetCurrentThreadId(); }
DRG_MAYBE_UNUSED static inline int drg_th_id_eq(drg_th_id_t a, drg_th_id_t b) {
  return a == b;
}
DRG_MAYBE_UNUSED static SRWLOCK drg_th_table_lock = SRWLOCK_INIT;
DRG_MAYBE_UNUSED static inline void drg_th_global_lock(void) {
  AcquireSRWLockExclusive(&drg_th_table_lock);
}
DRG_MAYBE_UNUSED static inline void drg_th_global_unlock(void) {
  ReleaseSRWLockExclusive(&drg_th_table_lock);
}
DRG_MAYBE_UNUSED static inline int32_t drg_th_map_win32_err(DWORD err) {
  if (err == ERROR_SUCCESS) {
    return DRG_TH_OK;
  }
  if (err == ERROR_INVALID_PARAMETER || err == ERROR_INVALID_NAME) {
    return DRG_TH_INVALID_ARG;
  }
  if (err == ERROR_ACCESS_DENIED || err == ERROR_PRIVILEGE_NOT_HELD) {
    return DRG_TH_PERMISSION_DENIED;
  }
  if (err == ERROR_NOT_ENOUGH_MEMORY || err == ERROR_OUTOFMEMORY ||
      err == ERROR_NOT_ENOUGH_QUOTA) {
    return DRG_TH_RESOURCE_LIMIT;
  }
  if (err == ERROR_BUSY || err == ERROR_SHARING_VIOLATION) {
    return DRG_TH_BUSY;
  }
  if (err == ERROR_INVALID_HANDLE) {
    return DRG_TH_BAD_HANDLE;
  }
  if (err == ERROR_TIMEOUT || err == ERROR_SEM_TIMEOUT) {
    return DRG_TH_WOULD_BLOCK;
  }
  if (err == ERROR_NOT_SUPPORTED || err == ERROR_CALL_NOT_IMPLEMENTED) {
    return DRG_TH_NOT_SUPPORTED;
  }
  if (err == ERROR_GEN_FAILURE) {
    return DRG_TH_IO_ERROR;
  }
  return DRG_TH_IO_ERROR;
}
#endif /* !defined(_WIN32) */

/* Memory ordering validation helpers (docs/THREADS.md section 3.2). */
DRG_MAYBE_UNUSED static inline int drg_th_valid_load_order(int32_t order) {
  return order == DRG_MEM_RELAXED || order == DRG_MEM_ACQUIRE || order == DRG_MEM_SEQ_CST;
}

DRG_MAYBE_UNUSED static inline int drg_th_valid_store_order(int32_t order) {
  return order == DRG_MEM_RELAXED || order == DRG_MEM_RELEASE || order == DRG_MEM_SEQ_CST;
}

DRG_MAYBE_UNUSED static inline int drg_th_valid_rmw_order(int32_t order) {
  return order >= DRG_MEM_RELAXED && order <= DRG_MEM_SEQ_CST;
}

DRG_MAYBE_UNUSED static inline int drg_th_order_rank(int32_t order) {
  if (order == DRG_MEM_RELAXED) { return 0; }
  if (order == DRG_MEM_ACQUIRE || order == DRG_MEM_RELEASE) { return 1; }
  if (order == DRG_MEM_ACQ_REL) { return 2; }
  return 3;
}

DRG_MAYBE_UNUSED static inline int drg_th_valid_cas_orders(int32_t ok_order, int32_t fail_order) {
  if (!drg_th_valid_rmw_order(ok_order)) { return 0; }
  if (!drg_th_valid_load_order(fail_order)) { return 0; }
  if (drg_th_order_rank(fail_order) > drg_th_order_rank(ok_order)) { return 0; }
  return 1;
}

#if defined(DRG_ATOMIC_IMPL_C11)
DRG_MAYBE_UNUSED static inline memory_order drg_th_c11_order(int32_t order) {
  if (order == DRG_MEM_RELAXED) { return memory_order_relaxed; }
  if (order == DRG_MEM_ACQUIRE) { return memory_order_acquire; }
  if (order == DRG_MEM_RELEASE) { return memory_order_release; }
  if (order == DRG_MEM_ACQ_REL) { return memory_order_acq_rel; }
  return memory_order_seq_cst;
}
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
DRG_MAYBE_UNUSED static inline int drg_th_builtin_order(int32_t order) {
  if (order == DRG_MEM_RELAXED) { return __ATOMIC_RELAXED; }
  if (order == DRG_MEM_ACQUIRE) { return __ATOMIC_ACQUIRE; }
  if (order == DRG_MEM_RELEASE) { return __ATOMIC_RELEASE; }
  if (order == DRG_MEM_ACQ_REL) { return __ATOMIC_ACQ_REL; }
  return __ATOMIC_SEQ_CST;
}
#endif

/* Atomic cell table (64 slots, 1..64, never closed while module lives). */
typedef struct drg_atomic_cell {
  uint32_t gen;
  uint8_t in_use;
  uint8_t is_i64;
#if defined(DRG_ATOMIC_IMPL_C11)
  atomic_int v32;
  atomic_llong v64;
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  int32_t v32;
  int64_t v64;
#else
#if !defined(_WIN32)
  pthread_mutex_t lock;
#else
  SRWLOCK lock;
#endif
  int32_t v32;
  int64_t v64;
#endif
} drg_atomic_cell;

DRG_MAYBE_UNUSED static drg_atomic_cell drg_atomic_table[DRG_ATOMIC_MAX_CELLS + 1u];

DRG_MAYBE_UNUSED static inline drg_atomic_cell *drg_th_lookup_atomic(int32_t word, uint8_t want_i64) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_TH_ATOMIC_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_TH_ATOMIC_GEN_SHIFT) & DRG_TH_ATOMIC_GEN_MASK;
  if (slot < 1u || slot > DRG_ATOMIC_MAX_CELLS) {
    return NULL;
  }
  if (!drg_atomic_table[slot].in_use || drg_atomic_table[slot].gen != gen ||
      drg_atomic_table[slot].is_i64 != want_i64) {
    return NULL;
  }
  return &drg_atomic_table[slot];
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_new(int32_t init, int32_t res_ptr) {
  uint32_t i;
  int32_t handle = 0;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  for (i = 1u; i <= DRG_ATOMIC_MAX_CELLS; i += 1u) {
    if (!drg_atomic_table[i].in_use) {
      drg_atomic_table[i].in_use = 1u;
      drg_atomic_table[i].is_i64 = 0u;
#if defined(DRG_ATOMIC_IMPL_C11)
      atomic_init(&drg_atomic_table[i].v32, (int)init);
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
      __atomic_store_n(&drg_atomic_table[i].v32, init, __ATOMIC_SEQ_CST);
#else
#if !defined(_WIN32)
      (void)pthread_mutex_init(&drg_atomic_table[i].lock, NULL);
#else
      InitializeSRWLock(&drg_atomic_table[i].lock);
#endif
      drg_atomic_table[i].v32 = init;
#endif
      handle = (int32_t)(((drg_atomic_table[i].gen & DRG_TH_ATOMIC_GEN_MASK) << DRG_TH_ATOMIC_GEN_SHIFT) | i);
      break;
    }
  }
  drg_th_global_unlock();
  if (handle == 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_RESOURCE_LIMIT;
  }
  drg_th_write_i32_le(res_ptr, handle);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_load(int32_t cell_word, int32_t order,
                                                           int32_t res_ptr) {
  drg_atomic_cell *cell;
  int32_t val;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_load_order(order)) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 0u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  val = (int32_t)atomic_load_explicit(&cell->v32, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  val = __atomic_load_n(&cell->v32, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  val = cell->v32;
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  val = cell->v32;
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i32_le(res_ptr, val);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_store(int32_t cell_word, int32_t val,
                                                            int32_t order) {
  drg_atomic_cell *cell;
  if (!drg_th_valid_store_order(order)) {
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 0u);
  drg_th_global_unlock();
  if (cell == NULL) {
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  atomic_store_explicit(&cell->v32, (int)val, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  __atomic_store_n(&cell->v32, val, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  cell->v32 = val;
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  cell->v32 = val;
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_add(int32_t cell_word, int32_t delta,
                                                          int32_t order, int32_t res_ptr) {
  drg_atomic_cell *cell;
  int32_t prev;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_rmw_order(order)) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 0u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  prev = (int32_t)atomic_fetch_add_explicit(&cell->v32, (int)delta, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  prev = __atomic_fetch_add(&cell->v32, delta, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  prev = cell->v32;
  cell->v32 = (int32_t)((uint32_t)prev + (uint32_t)delta);
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  prev = cell->v32;
  cell->v32 = (int32_t)((uint32_t)prev + (uint32_t)delta);
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i32_le(res_ptr, prev);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i32_cas(int32_t cell_word, int32_t expected,
                                                          int32_t desired, int32_t ok_order,
                                                          int32_t fail_order, int32_t res_ptr) {
  drg_atomic_cell *cell;
  int32_t obs = expected;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_cas_orders(ok_order, fail_order)) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 0u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
  /* Upgrade release+acquire to acq-rel so C11/builtin CAS stays strictly valid. */
  if (ok_order == DRG_MEM_RELEASE && fail_order == DRG_MEM_ACQUIRE) {
    ok_order = DRG_MEM_ACQ_REL;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  {
    int exp_c = (int)expected;
    (void)atomic_compare_exchange_strong_explicit(&cell->v32, &exp_c, (int)desired,
                                                  drg_th_c11_order(ok_order),
                                                  drg_th_c11_order(fail_order));
    obs = (int32_t)exp_c;
  }
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  (void)__atomic_compare_exchange_n(&cell->v32, &obs, desired, 0,
                                    drg_th_builtin_order(ok_order),
                                    drg_th_builtin_order(fail_order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  obs = cell->v32;
  if (obs == expected) {
    cell->v32 = desired;
  }
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  obs = cell->v32;
  if (obs == expected) {
    cell->v32 = desired;
  }
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i32_le(res_ptr, obs);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_new(int64_t init, int32_t res_ptr) {
  uint32_t i;
  int32_t handle = 0;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  for (i = 1u; i <= DRG_ATOMIC_MAX_CELLS; i += 1u) {
    if (!drg_atomic_table[i].in_use) {
      drg_atomic_table[i].in_use = 1u;
      drg_atomic_table[i].is_i64 = 1u;
#if defined(DRG_ATOMIC_IMPL_C11)
      atomic_init(&drg_atomic_table[i].v64, (long long)init);
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
      __atomic_store_n(&drg_atomic_table[i].v64, init, __ATOMIC_SEQ_CST);
#else
#if !defined(_WIN32)
      (void)pthread_mutex_init(&drg_atomic_table[i].lock, NULL);
#else
      InitializeSRWLock(&drg_atomic_table[i].lock);
#endif
      drg_atomic_table[i].v64 = init;
#endif
      handle = (int32_t)(((drg_atomic_table[i].gen & DRG_TH_ATOMIC_GEN_MASK) << DRG_TH_ATOMIC_GEN_SHIFT) | i);
      break;
    }
  }
  drg_th_global_unlock();
  if (handle == 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_RESOURCE_LIMIT;
  }
  drg_th_write_i32_le(res_ptr, handle);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_load(int32_t cell_word, int32_t order,
                                                           int32_t res_ptr) {
  drg_atomic_cell *cell;
  int64_t val;
  if (!drg_host_out_buffer(res_ptr, 8)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_load_order(order)) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 1u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  val = (int64_t)atomic_load_explicit(&cell->v64, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  val = __atomic_load_n(&cell->v64, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  val = cell->v64;
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  val = cell->v64;
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i64_le(res_ptr, val);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_store(int32_t cell_word, int64_t val,
                                                            int32_t order) {
  drg_atomic_cell *cell;
  if (!drg_th_valid_store_order(order)) {
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 1u);
  drg_th_global_unlock();
  if (cell == NULL) {
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  atomic_store_explicit(&cell->v64, (long long)val, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  __atomic_store_n(&cell->v64, val, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  cell->v64 = val;
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  cell->v64 = val;
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_add(int32_t cell_word, int64_t delta,
                                                          int32_t order, int32_t res_ptr) {
  drg_atomic_cell *cell;
  int64_t prev;
  if (!drg_host_out_buffer(res_ptr, 8)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_rmw_order(order)) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 1u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_BAD_HANDLE;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  prev = (int64_t)atomic_fetch_add_explicit(&cell->v64, (long long)delta, drg_th_c11_order(order));
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  prev = __atomic_fetch_add(&cell->v64, delta, drg_th_builtin_order(order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  prev = cell->v64;
  cell->v64 = (int64_t)((uint64_t)prev + (uint64_t)delta);
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  prev = cell->v64;
  cell->v64 = (int64_t)((uint64_t)prev + (uint64_t)delta);
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i64_le(res_ptr, prev);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_atomic_i64_cas(int32_t cell_word, int64_t expected,
                                                          int64_t desired, int32_t ok_order,
                                                          int32_t fail_order, int32_t res_ptr) {
  drg_atomic_cell *cell;
  int64_t obs = expected;
  if (!drg_host_out_buffer(res_ptr, 8)) {
    return DRG_TH_OOB;
  }
  if (!drg_th_valid_cas_orders(ok_order, fail_order)) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cell = drg_th_lookup_atomic(cell_word, 1u);
  drg_th_global_unlock();
  if (cell == NULL) {
    drg_th_zero_res(res_ptr, 8);
    return DRG_TH_BAD_HANDLE;
  }
  if (ok_order == DRG_MEM_RELEASE && fail_order == DRG_MEM_ACQUIRE) {
    ok_order = DRG_MEM_ACQ_REL;
  }
#if defined(DRG_ATOMIC_IMPL_C11)
  {
    long long exp_c = (long long)expected;
    (void)atomic_compare_exchange_strong_explicit(&cell->v64, &exp_c, (long long)desired,
                                                  drg_th_c11_order(ok_order),
                                                  drg_th_c11_order(fail_order));
    obs = (int64_t)exp_c;
  }
#elif defined(DRG_ATOMIC_IMPL_BUILTINS)
  (void)__atomic_compare_exchange_n(&cell->v64, &obs, desired, 0,
                                    drg_th_builtin_order(ok_order),
                                    drg_th_builtin_order(fail_order));
#else
#if !defined(_WIN32)
  (void)pthread_mutex_lock(&cell->lock);
  obs = cell->v64;
  if (obs == expected) {
    cell->v64 = desired;
  }
  (void)pthread_mutex_unlock(&cell->lock);
#else
  AcquireSRWLockExclusive(&cell->lock);
  obs = cell->v64;
  if (obs == expected) {
    cell->v64 = desired;
  }
  ReleaseSRWLockExclusive(&cell->lock);
#endif
#endif
  drg_th_write_i64_le(res_ptr, obs);
  return DRG_TH_OK;
}

/* Mutex handle table (32 slots, 1..32). */
typedef struct drg_mutex_slot {
  uint32_t gen;
  uint8_t in_use;
  uint8_t has_owner;
  uint32_t waiters;
  drg_th_id_t owner;
#if !defined(_WIN32)
  pthread_mutex_t lock;
#else
  SRWLOCK lock;
#endif
} drg_mutex_slot;

DRG_MAYBE_UNUSED static drg_mutex_slot drg_mutex_table[DRG_MUTEX_MAX_HANDLES + 1u];

DRG_MAYBE_UNUSED static inline drg_mutex_slot *drg_th_lookup_mutex(int32_t word) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_TH_MUTEX_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_TH_MUTEX_GEN_SHIFT) & DRG_TH_MUTEX_GEN_MASK;
  if (slot < 1u || slot > DRG_MUTEX_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_mutex_table[slot].in_use || drg_mutex_table[slot].gen != gen) {
    return NULL;
  }
  return &drg_mutex_table[slot];
}

DRG_MAYBE_UNUSED static inline int32_t drg_mutex_new(int32_t res_ptr) {
  uint32_t i;
  int32_t handle = 0;
  int32_t err = DRG_TH_OK;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  for (i = 1u; i <= DRG_MUTEX_MAX_HANDLES; i += 1u) {
    if (!drg_mutex_table[i].in_use) {
#if !defined(_WIN32)
      int rc = pthread_mutex_init(&drg_mutex_table[i].lock, NULL);
      if (rc != 0) {
        err = drg_th_map_posix_err(rc);
        break;
      }
#else
      InitializeSRWLock(&drg_mutex_table[i].lock);
#endif
      drg_mutex_table[i].in_use = 1u;
      drg_mutex_table[i].has_owner = 0u;
      drg_mutex_table[i].waiters = 0u;
      handle = (int32_t)(((drg_mutex_table[i].gen & DRG_TH_MUTEX_GEN_MASK) << DRG_TH_MUTEX_GEN_SHIFT) | i);
      break;
    }
  }
  drg_th_global_unlock();
  if (err != DRG_TH_OK) {
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  if (handle == 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_RESOURCE_LIMIT;
  }
  drg_th_write_i32_le(res_ptr, handle);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_mutex_lock(int32_t mutex) {
  drg_mutex_slot *slot;
  drg_th_id_t self = drg_th_self();
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  slot = drg_th_lookup_mutex(mutex);
  if (slot == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
  if (slot->has_owner && drg_th_id_eq(slot->owner, self)) {
    drg_th_global_unlock();
    return DRG_TH_DEADLOCK;
  }
  slot->waiters += 1u;
  drg_th_global_unlock();
#if !defined(_WIN32)
  do {
    rc = pthread_mutex_lock(&slot->lock);
  } while (rc == EINTR);
  drg_th_global_lock();
  slot->waiters -= 1u;
  if (rc != 0) {
    drg_th_global_unlock();
    return drg_th_map_posix_err(rc);
  }
#else
  AcquireSRWLockExclusive(&slot->lock);
  drg_th_global_lock();
  slot->waiters -= 1u;
#endif
  slot->has_owner = 1u;
  slot->owner = self;
  drg_th_global_unlock();
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_mutex_try_lock(int32_t mutex, int32_t res_ptr) {
  drg_mutex_slot *slot;
  drg_th_id_t self = drg_th_self();
  int acquired = 0;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  slot = drg_th_lookup_mutex(mutex);
  if (slot == NULL) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
  if (slot->has_owner && drg_th_id_eq(slot->owner, self)) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_DEADLOCK;
  }
#if !defined(_WIN32)
  {
    int rc = pthread_mutex_trylock(&slot->lock);
    if (rc == 0) {
      acquired = 1;
    } else if (rc != EBUSY) {
      drg_th_global_unlock();
      drg_th_zero_res(res_ptr, 4);
      return drg_th_map_posix_err(rc);
    }
  }
#else
  if (TryAcquireSRWLockExclusive(&slot->lock) != 0) {
    acquired = 1;
  }
#endif
  if (acquired) {
    slot->has_owner = 1u;
    slot->owner = self;
  }
  drg_th_global_unlock();
  drg_th_write_i32_le(res_ptr, acquired ? 1 : 0);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_mutex_unlock(int32_t mutex) {
  drg_mutex_slot *slot;
  drg_th_id_t self = drg_th_self();
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  slot = drg_th_lookup_mutex(mutex);
  if (slot == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
  if (!slot->has_owner || !drg_th_id_eq(slot->owner, self)) {
    drg_th_global_unlock();
    return DRG_TH_NOT_OWNER;
  }
  slot->has_owner = 0u;
#if !defined(_WIN32)
  rc = pthread_mutex_unlock(&slot->lock);
  drg_th_global_unlock();
  return drg_th_map_posix_err(rc);
#else
  ReleaseSRWLockExclusive(&slot->lock);
  drg_th_global_unlock();
  return DRG_TH_OK;
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_mutex_close(int32_t mutex) {
  drg_mutex_slot *slot;
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  slot = drg_th_lookup_mutex(mutex);
  if (slot == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
  if (slot->has_owner || slot->waiters > 0u) {
    drg_th_global_unlock();
    return DRG_TH_BUSY;
  }
#if !defined(_WIN32)
  rc = pthread_mutex_destroy(&slot->lock);
  if (rc != 0) {
    drg_th_global_unlock();
    return drg_th_map_posix_err(rc);
  }
#endif
  slot->in_use = 0u;
  slot->gen = (slot->gen + 1u) & DRG_TH_MUTEX_GEN_MASK;
  drg_th_global_unlock();
  return DRG_TH_OK;
}

/* Condition variable handle table (32 slots, 1..32). */
typedef struct drg_condvar_slot {
  uint32_t gen;
  uint8_t in_use;
  uint32_t waiters;
#if !defined(_WIN32)
  pthread_cond_t cond;
#else
  CONDITION_VARIABLE cond;
#endif
} drg_condvar_slot;

DRG_MAYBE_UNUSED static drg_condvar_slot drg_condvar_table[DRG_CONDVAR_MAX_HANDLES + 1u];

DRG_MAYBE_UNUSED static inline drg_condvar_slot *drg_th_lookup_cv(int32_t word) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_TH_CV_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_TH_CV_GEN_SHIFT) & DRG_TH_CV_GEN_MASK;
  if (slot < 1u || slot > DRG_CONDVAR_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_condvar_table[slot].in_use || drg_condvar_table[slot].gen != gen) {
    return NULL;
  }
  return &drg_condvar_table[slot];
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_new(int32_t res_ptr) {
  uint32_t i;
  int32_t handle = 0;
  int32_t err = DRG_TH_OK;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  for (i = 1u; i <= DRG_CONDVAR_MAX_HANDLES; i += 1u) {
    if (!drg_condvar_table[i].in_use) {
#if !defined(_WIN32)
      pthread_condattr_t attr;
      int rc = pthread_condattr_init(&attr);
      if (rc != 0) {
        err = drg_th_map_posix_err(rc);
        break;
      }
#if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
      (void)pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
#endif
      rc = pthread_cond_init(&drg_condvar_table[i].cond, &attr);
      (void)pthread_condattr_destroy(&attr);
      if (rc != 0) {
        err = drg_th_map_posix_err(rc);
        break;
      }
#else
      InitializeConditionVariable(&drg_condvar_table[i].cond);
#endif
      drg_condvar_table[i].in_use = 1u;
      drg_condvar_table[i].waiters = 0u;
      handle = (int32_t)(((drg_condvar_table[i].gen & DRG_TH_CV_GEN_MASK) << DRG_TH_CV_GEN_SHIFT) | i);
      break;
    }
  }
  drg_th_global_unlock();
  if (err != DRG_TH_OK) {
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  if (handle == 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_RESOURCE_LIMIT;
  }
  drg_th_write_i32_le(res_ptr, handle);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_wait(int32_t cv_word, int32_t mtx_word,
                                                        int32_t res_ptr) {
  drg_condvar_slot *cv;
  drg_mutex_slot *mtx;
  drg_th_id_t self = drg_th_self();
  int32_t err = DRG_TH_OK;
#if !defined(_WIN32)
  int rc;
#endif
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  cv = drg_th_lookup_cv(cv_word);
  mtx = drg_th_lookup_mutex(mtx_word);
  if (cv == NULL || mtx == NULL) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
  if (!mtx->has_owner || !drg_th_id_eq(mtx->owner, self)) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_NOT_OWNER;
  }
  cv->waiters += 1u;
  mtx->waiters += 1u;
  mtx->has_owner = 0u;
  drg_th_global_unlock();
#if !defined(_WIN32)
  do {
    rc = pthread_cond_wait(&cv->cond, &mtx->lock);
  } while (rc == EINTR);
  if (rc != 0) {
    err = drg_th_map_posix_err(rc);
  }
#else
  if (!SleepConditionVariableSRW(&cv->cond, &mtx->lock, INFINITE, 0)) {
    err = drg_th_map_win32_err(GetLastError());
  }
#endif
  drg_th_global_lock();
  cv->waiters -= 1u;
  mtx->waiters -= 1u;
  mtx->has_owner = 1u;
  mtx->owner = self;
  drg_th_global_unlock();
  if (err != DRG_TH_OK) {
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  drg_th_write_i32_le(res_ptr, 1);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_wait_timeout_ns(int32_t cv_word,
                                                                   int32_t mtx_word,
                                                                   int64_t timeout_ns,
                                                                   int32_t res_ptr) {
  drg_condvar_slot *cv;
  drg_mutex_slot *mtx;
  drg_th_id_t self = drg_th_self();
  int32_t err = DRG_TH_OK;
  int woken = 1;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  if (timeout_ns < 0 || timeout_ns > DRG_CONDVAR_WAIT_MAX_NS) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  cv = drg_th_lookup_cv(cv_word);
  mtx = drg_th_lookup_mutex(mtx_word);
  if (cv == NULL || mtx == NULL) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
  if (!mtx->has_owner || !drg_th_id_eq(mtx->owner, self)) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_NOT_OWNER;
  }
  cv->waiters += 1u;
  mtx->waiters += 1u;
  mtx->has_owner = 0u;
  drg_th_global_unlock();
#if !defined(_WIN32)
  {
    struct timespec deadline;
    int64_t add_sec;
    int64_t add_nsec;
    int64_t total_nsec;
    int rc;
#if defined(CLOCK_MONOTONIC) && !defined(__APPLE__)
    (void)clock_gettime(CLOCK_MONOTONIC, &deadline);
#else
    (void)clock_gettime(CLOCK_REALTIME, &deadline);
#endif
    add_sec = timeout_ns / 1000000000LL;
    add_nsec = timeout_ns % 1000000000LL;
    total_nsec = (int64_t)deadline.tv_nsec + add_nsec;
    deadline.tv_sec += (time_t)add_sec;
    if (total_nsec >= 1000000000LL) {
      deadline.tv_sec += (time_t)1;
      total_nsec -= 1000000000LL;
    }
    deadline.tv_nsec = (long)total_nsec;
    do {
      rc = pthread_cond_timedwait(&cv->cond, &mtx->lock, &deadline);
    } while (rc == EINTR);
    if (rc == ETIMEDOUT) {
      woken = 0;
    } else if (rc != 0) {
      err = drg_th_map_posix_err(rc);
    }
  }
#else
  {
    DWORD ms = (DWORD)((timeout_ns + 999999LL) / 1000000LL);
    if (!SleepConditionVariableSRW(&cv->cond, &mtx->lock, ms, 0)) {
      DWORD werr = GetLastError();
      if (werr == ERROR_TIMEOUT) {
        woken = 0;
      } else {
        err = drg_th_map_win32_err(werr);
      }
    }
  }
#endif
  drg_th_global_lock();
  cv->waiters -= 1u;
  mtx->waiters -= 1u;
  mtx->has_owner = 1u;
  mtx->owner = self;
  drg_th_global_unlock();
  if (err != DRG_TH_OK) {
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  drg_th_write_i32_le(res_ptr, woken ? 1 : 0);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_signal(int32_t cv_word) {
  drg_condvar_slot *cv;
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  cv = drg_th_lookup_cv(cv_word);
  if (cv == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
#if !defined(_WIN32)
  rc = pthread_cond_signal(&cv->cond);
  drg_th_global_unlock();
  return drg_th_map_posix_err(rc);
#else
  WakeConditionVariable(&cv->cond);
  drg_th_global_unlock();
  return DRG_TH_OK;
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_broadcast(int32_t cv_word) {
  drg_condvar_slot *cv;
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  cv = drg_th_lookup_cv(cv_word);
  if (cv == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
#if !defined(_WIN32)
  rc = pthread_cond_broadcast(&cv->cond);
  drg_th_global_unlock();
  return drg_th_map_posix_err(rc);
#else
  WakeAllConditionVariable(&cv->cond);
  drg_th_global_unlock();
  return DRG_TH_OK;
#endif
}

DRG_MAYBE_UNUSED static inline int32_t drg_condvar_close(int32_t cv_word) {
  drg_condvar_slot *cv;
#if !defined(_WIN32)
  int rc;
#endif
  drg_th_global_lock();
  cv = drg_th_lookup_cv(cv_word);
  if (cv == NULL) {
    drg_th_global_unlock();
    return DRG_TH_BAD_HANDLE;
  }
  if (cv->waiters > 0u) {
    drg_th_global_unlock();
    return DRG_TH_BUSY;
  }
#if !defined(_WIN32)
  rc = pthread_cond_destroy(&cv->cond);
  if (rc != 0) {
    drg_th_global_unlock();
    return drg_th_map_posix_err(rc);
  }
#endif
  cv->in_use = 0u;
  cv->gen = (cv->gen + 1u) & DRG_TH_CV_GEN_MASK;
  drg_th_global_unlock();
  return DRG_TH_OK;
}

/* Thread handle table (16 slots, 1..16). */
typedef struct drg_thread_slot {
  uint32_t gen;
  uint8_t in_use;
  uint8_t running;
  uint8_t joined;
  uint8_t joining;
  int32_t entry;
  int32_t arg;
  int32_t result;
  drg_thread_dispatch_fn dispatch;
#if !defined(_WIN32)
  pthread_t tid;
#else
  HANDLE handle;
  DWORD win_tid;
#endif
} drg_thread_slot;

DRG_MAYBE_UNUSED static drg_thread_slot drg_thread_table[DRG_THREAD_MAX_HANDLES + 1u];
DRG_MAYBE_UNUSED static drg_thread_dispatch_fn drg_th_dispatch_cb = NULL;

DRG_MAYBE_UNUSED static inline void drg_thread_set_dispatch(drg_thread_dispatch_fn fn) {
  drg_th_global_lock();
  drg_th_dispatch_cb = fn;
  drg_th_global_unlock();
}

DRG_MAYBE_UNUSED static inline drg_thread_slot *drg_th_lookup_thread(int32_t word) {
  uint32_t slot;
  uint32_t gen;
  if (word <= 0) {
    return NULL;
  }
  slot = (uint32_t)word & DRG_TH_THREAD_SLOT_MASK;
  gen = ((uint32_t)word >> DRG_TH_THREAD_GEN_SHIFT) & DRG_TH_THREAD_GEN_MASK;
  if (slot < 1u || slot > DRG_THREAD_MAX_HANDLES) {
    return NULL;
  }
  if (!drg_thread_table[slot].in_use || drg_thread_table[slot].gen != gen) {
    return NULL;
  }
  return &drg_thread_table[slot];
}

#if !defined(_WIN32)
DRG_MAYBE_UNUSED static void *drg_th_posix_entry(void *param) {
  drg_thread_slot *slot = (drg_thread_slot *)param;
  int32_t res = slot->dispatch(slot->entry, slot->arg);
  drg_th_global_lock();
  slot->result = res;
  drg_th_global_unlock();
  return NULL;
}
#else
DRG_MAYBE_UNUSED static DWORD WINAPI drg_th_win32_entry(LPVOID param) {
  drg_thread_slot *slot = (drg_thread_slot *)param;
  int32_t res = slot->dispatch(slot->entry, slot->arg);
  drg_th_global_lock();
  slot->result = res;
  drg_th_global_unlock();
  return 0u;
}
#endif

DRG_MAYBE_UNUSED static inline int32_t drg_thread_spawn(int32_t entry, int32_t arg,
                                                        int32_t res_ptr) {
  uint32_t i;
  int32_t handle = 0;
  int32_t err = DRG_TH_OK;
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  if (entry < 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  drg_th_global_lock();
  if (drg_th_dispatch_cb == NULL) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_INVALID_ARG;
  }
  for (i = 1u; i <= DRG_THREAD_MAX_HANDLES; i += 1u) {
    if (!drg_thread_table[i].in_use) {
      drg_thread_slot *slot = &drg_thread_table[i];
      slot->in_use = 1u;
      slot->running = 1u;
      slot->joined = 0u;
      slot->joining = 0u;
      slot->entry = entry;
      slot->arg = arg;
      slot->result = 0;
      slot->dispatch = drg_th_dispatch_cb;
#if !defined(_WIN32)
      {
        pthread_attr_t attr;
        int rc = pthread_attr_init(&attr);
        if (rc == 0) {
          (void)pthread_attr_setstacksize(&attr, (size_t)DRG_THREAD_STACK_BYTES);
          rc = pthread_create(&slot->tid, &attr, drg_th_posix_entry, (void *)slot);
          (void)pthread_attr_destroy(&attr);
        }
        if (rc != 0) {
          slot->in_use = 0u;
          slot->running = 0u;
          slot->gen = (slot->gen + 1u) & DRG_TH_THREAD_GEN_MASK;
          err = drg_th_map_posix_err(rc);
          break;
        }
      }
#else
      slot->handle = CreateThread(NULL, (SIZE_T)DRG_THREAD_STACK_BYTES,
                                  drg_th_win32_entry, (LPVOID)slot, 0u, &slot->win_tid);
      if (slot->handle == NULL) {
        DWORD werr = GetLastError();
        slot->in_use = 0u;
        slot->running = 0u;
        slot->gen = (slot->gen + 1u) & DRG_TH_THREAD_GEN_MASK;
        err = drg_th_map_win32_err(werr);
        break;
      }
#endif
      handle = (int32_t)(((slot->gen & DRG_TH_THREAD_GEN_MASK) << DRG_TH_THREAD_GEN_SHIFT) | i);
      break;
    }
  }
  drg_th_global_unlock();
  if (err != DRG_TH_OK) {
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  if (handle == 0) {
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_RESOURCE_LIMIT;
  }
  drg_th_write_i32_le(res_ptr, handle);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_thread_join(int32_t thread_word, int32_t res_ptr) {
  drg_thread_slot *slot;
  drg_th_id_t self = drg_th_self();
  int32_t res = 0;
  int32_t err = DRG_TH_OK;
#if !defined(_WIN32)
  pthread_t tid;
#else
  HANDLE h;
#endif
  if (!drg_host_out_buffer(res_ptr, 4)) {
    return DRG_TH_OOB;
  }
  drg_th_global_lock();
  slot = drg_th_lookup_thread(thread_word);
  if (slot == NULL) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BAD_HANDLE;
  }
  if (slot->joined) {
    res = slot->result;
    drg_th_global_unlock();
    drg_th_write_i32_le(res_ptr, res);
    return DRG_TH_OK;
  }
#if !defined(_WIN32)
  if (drg_th_id_eq(slot->tid, self)) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_DEADLOCK;
  }
#else
  if (drg_th_id_eq(slot->win_tid, self)) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_DEADLOCK;
  }
#endif
  if (slot->joining) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return DRG_TH_BUSY;
  }
  slot->joining = 1u;
#if !defined(_WIN32)
  tid = slot->tid;
#else
  h = slot->handle;
#endif
  drg_th_global_unlock();
#if !defined(_WIN32)
  {
    int rc = pthread_join(tid, NULL);
    if (rc != 0) {
      err = drg_th_map_posix_err(rc);
    }
  }
#else
  {
    DWORD wr = WaitForSingleObject(h, INFINITE);
    if (wr != WAIT_OBJECT_0) {
      err = drg_th_map_win32_err(GetLastError());
    } else {
      (void)CloseHandle(h);
    }
  }
#endif
  drg_th_global_lock();
  slot->joining = 0u;
  if (err != DRG_TH_OK) {
    drg_th_global_unlock();
    drg_th_zero_res(res_ptr, 4);
    return err;
  }
  slot->running = 0u;
  slot->joined = 1u;
  res = slot->result;
  drg_th_global_unlock();
  drg_th_write_i32_le(res_ptr, res);
  return DRG_TH_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_thread_yield(void) {
#if !defined(_WIN32)
  (void)sched_yield();
#else
  (void)SwitchToThread();
#endif
  return DRG_TH_OK;
}

/* Deterministic module-exit cleanup order (docs/THREADS.md section 3.9 point 3):
 * 1. Join unjoined threads in ascending handle order.
 * 2. Close live mutexes in ascending handle order.
 * 3. Close live condition variables in ascending handle order.
 * 4. Reset atomic cells in ascending slot order. */
DRG_MAYBE_UNUSED static inline void drg_threads_close_all(void) {
  uint32_t i;
  for (i = 1u; i <= DRG_THREAD_MAX_HANDLES; i += 1u) {
    int need_join = 0;
#if !defined(_WIN32)
    pthread_t tid;
    memset(&tid, 0, sizeof tid);
#else
    HANDLE h = NULL;
#endif
    drg_th_global_lock();
    if (drg_thread_table[i].in_use && !drg_thread_table[i].joined &&
        !drg_thread_table[i].joining) {
#if !defined(_WIN32)
      if (!drg_th_id_eq(drg_thread_table[i].tid, drg_th_self())) {
        tid = drg_thread_table[i].tid;
        drg_thread_table[i].joining = 1u;
        need_join = 1;
      }
#else
      if (!drg_th_id_eq(drg_thread_table[i].win_tid, drg_th_self())) {
        h = drg_thread_table[i].handle;
        drg_thread_table[i].joining = 1u;
        need_join = 1;
      }
#endif
    }
    drg_th_global_unlock();
    if (need_join) {
#if !defined(_WIN32)
      (void)pthread_join(tid, NULL);
#else
      if (WaitForSingleObject(h, INFINITE) == WAIT_OBJECT_0) {
        (void)CloseHandle(h);
      }
#endif
      drg_th_global_lock();
      drg_thread_table[i].joining = 0u;
      drg_thread_table[i].running = 0u;
      drg_thread_table[i].joined = 1u;
      drg_th_global_unlock();
    }
  }
  for (i = 1u; i <= DRG_MUTEX_MAX_HANDLES; i += 1u) {
    if (drg_mutex_table[i].in_use) {
      int32_t h = (int32_t)(((drg_mutex_table[i].gen & DRG_TH_MUTEX_GEN_MASK) << DRG_TH_MUTEX_GEN_SHIFT) | i);
      (void)drg_mutex_close(h);
    }
  }
  for (i = 1u; i <= DRG_CONDVAR_MAX_HANDLES; i += 1u) {
    if (drg_condvar_table[i].in_use) {
      int32_t h = (int32_t)(((drg_condvar_table[i].gen & DRG_TH_CV_GEN_MASK) << DRG_TH_CV_GEN_SHIFT) | i);
      (void)drg_condvar_close(h);
    }
  }
  drg_th_global_lock();
  for (i = 1u; i <= DRG_ATOMIC_MAX_CELLS; i += 1u) {
    if (drg_atomic_table[i].in_use) {
#if defined(DRG_ATOMIC_IMPL_MUTEX) && !defined(_WIN32)
      (void)pthread_mutex_destroy(&drg_atomic_table[i].lock);
#endif
      drg_atomic_table[i].in_use = 0u;
      drg_atomic_table[i].gen = (drg_atomic_table[i].gen + 1u) & DRG_TH_ATOMIC_GEN_MASK;
    }
  }
  drg_th_global_unlock();
}

#endif /* defined(DRG_ENABLE_THREADS) */

/* ---------------------------------------------------------------------------------------
 * Wrapping two's complement arithmetic
 *
 * Signed overflow is undefined behaviour in C99, so every arithmetic helper performs the
 * operation on the matching unsigned type and converts the bit pattern back. Division is
 * the only operation that can trap, and the division helpers check the two cases C leaves
 * undefined before the division runs.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_i32_add(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a + (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_sub(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a - (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_mul(int32_t a, int32_t b) {
  return (int32_t)((uint32_t)a * (uint32_t)b);
}

/* The element address of one fixed-size array of docs/ABI.md section 4.2. The bound check
 * 0 <= idx < len runs before any address arithmetic reaches memory, so an index of -1 or
 * of len traps deterministically through drg_trap instead of reading outside the array.
 * The element stride is the one the shared ir-array-layout helper of the checker fixes,
 * and the byte offset is computed on the unsigned carrier so it never depends on signed
 * overflow. The result is passed straight to the matching drg_mem_load_ or drg_mem_store_
 * helper, which keeps its own bounds check against the 64 KiB page. */

DRG_MAYBE_UNUSED static inline int32_t drg_array_addr(int32_t ptr, int32_t idx,
                                                      uint32_t len, uint32_t stride) {
  if (idx < 0 || (uint32_t)idx >= len) {
    drg_trap("array index out of bounds");
  }
  return drg_i32_add(ptr, (int32_t)((uint32_t)idx * stride));
}

/* ---------------------------------------------------------------------------------------
 * Fat pointer view helpers (issue #67)
 *
 * A str, bytes, or (slice T) value is the address of an eight byte fat pointer descriptor
 * in the static data region of docs/ABI.md section 5: the payload offset is a little
 * endian u32 at byte 0 and the length is a little endian u32 at byte 4. Every helper
 * bounds checks the descriptor itself through the memory primitives and traps on an
 * out of range index before any address arithmetic reaches memory.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline uint32_t drg_fat_len(int32_t fat) {
  return drg_mem_load_u32(drg_i32_add(fat, 4));
}

DRG_MAYBE_UNUSED static inline uint32_t drg_bytes_get(int32_t fat, int32_t idx) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  if (idx < 0 || (uint32_t)idx >= len) {
    drg_trap("bytes-get: index out of bounds");
  }
  return drg_mem_load_u8(drg_i32_add(ptr, idx));
}

DRG_MAYBE_UNUSED static inline int32_t drg_slice_addr(int32_t fat, int32_t idx,
                                                      uint32_t stride) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  return drg_array_addr(ptr, idx, len, stride);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_div_s(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.div: division by zero");
  }
  if (a == INT32_MIN && b == -1) {
    drg_trap("i32.div: signed division overflow");
  }
  return a / b;
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_div_u(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.div_u: division by zero");
  }
  return (int32_t)((uint32_t)a / (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_add(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a + (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_sub(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a - (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_mul(int64_t a, int64_t b) {
  return (int64_t)((uint64_t)a * (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_div_s(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.div: division by zero");
  }
  if (a == INT64_MIN && b == -1) {
    drg_trap("i64.div: signed division overflow");
  }
  return a / b;
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_div_u(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.div_u: division by zero");
  }
  return (int64_t)((uint64_t)a / (uint64_t)b);
}

/* ---------------------------------------------------------------------------------------
 * Remainder and portable shift helpers (issue #85)
 *
 * Remainder traps on a zero divisor. The signed remainder of the most negative value
 * divided by minus one is zero, which is the WebAssembly rule, so the helper never lets
 * C99 evaluate that undefined expression. Right shift of a negative value through the
 * `>>` operator is implementation defined in C99, so the signed right shift helpers build
 * the arithmetic bit pattern from an unsigned shift and an explicit sign fill.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_i32_rem_s(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.rem: division by zero");
  }
  if (a == INT32_MIN && b == -1) {
    return 0;
  }
  return a % b;
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_rem_u(int32_t a, int32_t b) {
  if (b == 0) {
    drg_trap("i32.rem_u: division by zero");
  }
  return (int32_t)((uint32_t)a % (uint32_t)b);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_rem_s(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.rem: division by zero");
  }
  if (a == INT64_MIN && b == -1) {
    return 0;
  }
  return a % b;
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_rem_u(int64_t a, int64_t b) {
  if (b == 0) {
    drg_trap("i64.rem_u: division by zero");
  }
  return (int64_t)((uint64_t)a % (uint64_t)b);
}

DRG_MAYBE_UNUSED static inline int32_t drg_i32_shr_s(int32_t a, int32_t b) {
  uint32_t u = (uint32_t)a;
  uint32_t s = (uint32_t)b & 31u;
  if (s == 0u) {
    return a;
  }
  if ((u & 0x80000000u) != 0u) {
    return (int32_t)((u >> s) | (~0u << (32u - s)));
  }
  return (int32_t)(u >> s);
}

DRG_MAYBE_UNUSED static inline int64_t drg_i64_shr_s(int64_t a, int64_t b) {
  uint64_t u = (uint64_t)a;
  uint64_t s = (uint64_t)b & UINT64_C(63);
  if (s == UINT64_C(0)) {
    return a;
  }
  if ((u & UINT64_C(0x8000000000000000)) != UINT64_C(0)) {
    return (int64_t)((u >> s) | (~UINT64_C(0) << (64u - s)));
  }
  return (int64_t)(u >> s);
}

/* ---------------------------------------------------------------------------------------
 * Explicit numeric conversions (issue #86)
 *
 * A widening or narrowing integer conversion and every integer to float conversion are
 * plain C casts in the emitted expression, so they need no helper here. The eight float
 * to integer truncations can trap, because the truncated value may not fit the result
 * type, so each one is a bounds checked helper that reports through drg_trap and then
 * truncates toward zero exactly once. isnan comes from math.h and is a compiler builtin
 * on every supported target, so no math library is needed at link time.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_f32_to_i32_trunc_s(float x) {
  if (isnan(x) || x < -2147483648.0f || x >= 2147483648.0f) {
    drg_trap("f32.to-i32-trunc-s: value out of range");
  }
  return (int32_t)x;
}

DRG_MAYBE_UNUSED static inline uint32_t drg_f32_to_u32_trunc_u(float x) {
  if (isnan(x) || x <= -1.0f || x >= 4294967296.0f) {
    drg_trap("f32.to-u32-trunc-u: value out of range");
  }
  return (uint32_t)x;
}

DRG_MAYBE_UNUSED static inline int64_t drg_f32_to_i64_trunc_s(float x) {
  if (isnan(x) || x < -9223372036854775808.0f || x >= 9223372036854775808.0f) {
    drg_trap("f32.to-i64-trunc-s: value out of range");
  }
  return (int64_t)x;
}

DRG_MAYBE_UNUSED static inline uint64_t drg_f32_to_u64_trunc_u(float x) {
  if (isnan(x) || x <= -1.0f || x >= 18446744073709551616.0f) {
    drg_trap("f32.to-u64-trunc-u: value out of range");
  }
  return (uint64_t)x;
}

DRG_MAYBE_UNUSED static inline int32_t drg_f64_to_i32_trunc_s(double x) {
  if (isnan(x) || x <= -2147483649.0 || x >= 2147483648.0) {
    drg_trap("f64.to-i32-trunc-s: value out of range");
  }
  return (int32_t)x;
}

DRG_MAYBE_UNUSED static inline uint32_t drg_f64_to_u32_trunc_u(double x) {
  if (isnan(x) || x <= -1.0 || x >= 4294967296.0) {
    drg_trap("f64.to-u32-trunc-u: value out of range");
  }
  return (uint32_t)x;
}

DRG_MAYBE_UNUSED static inline int64_t drg_f64_to_i64_trunc_s(double x) {
  if (isnan(x) || x < -9223372036854775808.0 || x >= 9223372036854775808.0) {
    drg_trap("f64.to-i64-trunc-s: value out of range");
  }
  return (int64_t)x;
}

DRG_MAYBE_UNUSED static inline uint64_t drg_f64_to_u64_trunc_u(double x) {
  if (isnan(x) || x <= -1.0 || x >= 18446744073709551616.0) {
    drg_trap("f64.to-u64-trunc-u: value out of range");
  }
  return (uint64_t)x;
}

/* ---------------------------------------------------------------------------------------
 * Bump pointer arena
 *
 * The arena is an explicit, caller owned buffer. Allocation never touches the host heap,
 * never depends on the host alignment rules, and reports exhaustion through drg_trap.
 * ------------------------------------------------------------------------------------- */

typedef struct drg_arena {
  uint8_t *buf;
  size_t cap;
  size_t off;
} drg_arena;

#define DRG_ARENA_ALIGNMENT 8u

/* ---------------------------------------------------------------------------------------
 * Deterministic arena bump allocator (issue #66 and issue #107)
 *
 * The three helpers below are the runtime half of the alloc-bytes, arena-mark, and
 * arena-reset primitives of Core IR. They bump one file scope pointer inside the same
 * linear memory the memory primitives address, they align every allocation up to eight
 * bytes, and they report a negative request through drg_trap, so an allocation failure is
 * always a deterministic trap. These three helpers bump one file scope pointer, so the
 * arena needs no caller owned descriptor: the caller owns only the returned offsets, and
 * arena-reset hands a whole suffix of the memory back to the next allocation.
 *
 * Issue #107 lifts the fixed 64 KiB limit: an allocation that does not fit the pages the
 * memory currently holds grows the memory through drg_mem_grow for exactly the pages it
 * needs, so the bump pointer walks across page boundaries without ever losing a byte, and
 * the allocation traps only when the growth would pass the configured ceiling.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_arena_alloc_bytes(int32_t size) {
  uint32_t aligned;
  uint32_t next;
  uint32_t need_pages;
  if (size < 0) {
    drg_trap("alloc-bytes: negative size");
  }
  aligned = (drg_heap_ptr + 7u) & ~(uint32_t)7u;
  next = aligned + (uint32_t)size;
  if (next < aligned) {
    drg_trap("alloc-bytes: out of memory");
  }
  /* The pages the whole allocation needs, rounded up. The sum is computed in uint64_t so a
   * request near the top of the address space cannot wrap the page count back down. */
  need_pages = (uint32_t)(((uint64_t)next + (uint64_t)(DRG_PAGE_SIZE - 1u)) /
                          (uint64_t)DRG_PAGE_SIZE);
  if (need_pages > drg_mem_pages) {
    if (drg_mem_grow((int32_t)(need_pages - drg_mem_pages)) < 0) {
      drg_trap("alloc-bytes: out of memory");
    }
  }
  drg_heap_ptr = next;
  return (int32_t)aligned;
}

DRG_MAYBE_UNUSED static inline int32_t drg_arena_mark(void) {
  return (int32_t)drg_heap_ptr;
}

DRG_MAYBE_UNUSED static inline void drg_arena_reset(int32_t mark) {
  if (mark < (int32_t)drg_heap_base || (uint32_t)mark > drg_heap_ptr) {
    drg_trap("arena-reset: mark out of range");
  }
  drg_heap_ptr = (uint32_t)mark;
}

/* -------------------------------------------------------------------------------------
 * Tagged union constructors (issue #64)
 *
 * An (opt T) value and a (res T E) value are the tagged unions of docs/ABI.md section 4.3:
 * an i32 discriminant at offset 0 and a payload at the deterministic payload offset. The
 * four constructors of issue #64 allocate one value from the same bump arena, write the
 * tag, write the payload when the variant carries one, and hand the address back. They are
 * pure memory writes with no hidden control flow, so a failing variant is propagated by an
 * ordinary early return that the emitted body states explicitly.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_unit(int32_t size, int32_t tag) {
  int32_t address = drg_arena_alloc_bytes(size);
  drg_mem_store_i32(drg_i32_add(address, 0), tag);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_i32(int32_t size, int32_t tag,
                                                           int32_t offset, int32_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_i32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_u32(int32_t size, int32_t tag,
                                                           int32_t offset, uint32_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_u32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_i64(int32_t size, int32_t tag,
                                                           int32_t offset, int64_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_i64(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_u64(int32_t size, int32_t tag,
                                                           int32_t offset, uint64_t value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_u64(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_f32(int32_t size, int32_t tag,
                                                           int32_t offset, float value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_f32(drg_i32_add(address, offset), value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_tagged_make_f64(int32_t size, int32_t tag,
                                                           int32_t offset, double value) {
  int32_t address = drg_tagged_make_unit(size, tag);
  drg_mem_store_f64(drg_i32_add(address, offset), value);
  return address;
}

/* -------------------------------------------------------------------------------------
 * Typed pointers (issue #169)
 *
 * A (ptr T) and a (mut-ptr T) value of docs/ABI.md section 5.1 is one int32_t byte offset
 * into linear memory. drg_ptr_addr enforces the alignment invariant of that section before
 * any byte of an access is transferred, and the drg_ptr_make_ helpers build the value that
 * addr-of produces: one eight byte aligned arena slot of the size of the pointee holding a
 * copy of the place, handed back as the int32_t address of that slot. The extent trap of a
 * read or a write is the one the matching drg_mem_load_ or drg_mem_store_ helper already
 * reports, so the C99 backend and the WebAssembly backend trap on the same address.
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_addr(int32_t addr, uint32_t align) {
  if (align > 1u && (((uint32_t)addr) & (align - 1u)) != 0u) {
    drg_trap("ptr: misaligned address");
  }
  return addr;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_i32(int32_t value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_i32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_u32(uint32_t value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_u32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_i64(int64_t value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_i64(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_u64(uint64_t value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_u64(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_f32(float value) {
  int32_t address = drg_arena_alloc_bytes(4);
  drg_mem_store_f32(address, value);
  return address;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_make_f64(double value) {
  int32_t address = drg_arena_alloc_bytes(8);
  drg_mem_store_f64(address, value);
  return address;
}

/* -------------------------------------------------------------------------------------
 * Pointer arithmetic and slice sub-ranging (issue #172)
 *
 * docs/POINTER_ARITH.md section 2 fixes the element stride step(T) = size-of(T) and
 * section 3.3 fixes the width of the address arithmetic: one offset is computed once in
 * 64 bit signed arithmetic and is only narrowed to the int32_t carrier after the range
 * check of section 2.3 has passed. The narrow step is the unsigned conversion to uint32_t
 * and back, so the emitted unit contains no signed overflow. Each helper below traps
 * before it produces a value and reports the message of section 3.2.
 * ------------------------------------------------------------------------------------- */

#define DRG_PTR_MEM_GUARD 0x0008

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_offset(int32_t addr, int32_t count,
                                                      uint32_t step) {
  int64_t computed = (int64_t)addr + (int64_t)count * (int64_t)step;
  if (computed < (int64_t)DRG_PTR_MEM_GUARD || computed > (int64_t)DRG_MEM_SIZE) {
    drg_trap("ptr-add: out of bounds");
  }
  return (int32_t)(uint32_t)computed;
}

DRG_MAYBE_UNUSED static inline int32_t drg_ptr_sub(int32_t addr, int32_t count,
                                                   uint32_t step) {
  int64_t computed = (int64_t)addr - (int64_t)count * (int64_t)step;
  if (computed < (int64_t)DRG_PTR_MEM_GUARD || computed > (int64_t)DRG_MEM_SIZE) {
    drg_trap("ptr-sub: out of bounds");
  }
  return (int32_t)(uint32_t)computed;
}

DRG_MAYBE_UNUSED static inline int64_t drg_ptr_diff(int32_t a, int32_t b, uint32_t step) {
  int64_t delta = (int64_t)a - (int64_t)b;
  if (step == 0u || (delta % (int64_t)step) != 0) {
    drg_trap("ptr-diff: not a whole number of elements");
  }
  return delta / (int64_t)step;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slice_sub(int32_t fat, int32_t start,
                                                     int32_t end, uint32_t step) {
  uint32_t len = drg_fat_len(fat);
  int32_t ptr = drg_mem_load_i32(fat);
  int64_t base;
  int32_t address;
  if (start < 0 || end < 0 || start > end || (uint32_t)end > len) {
    drg_trap("slice-sub: range out of bounds");
  }
  base = (int64_t)ptr + (int64_t)start * (int64_t)step;
  if (base < (int64_t)DRG_PTR_MEM_GUARD || base > (int64_t)DRG_MEM_SIZE) {
    drg_trap("slice-sub: range out of bounds");
  }
  address = drg_arena_alloc_bytes(8);
  drg_mem_store_i32(address, (int32_t)(uint32_t)base);
  drg_mem_store_u32(drg_i32_add(address, 4), (uint32_t)end - (uint32_t)start);
  return address;
}

DRG_MAYBE_UNUSED static inline void *drg_arena_alloc(drg_arena *arena, size_t size) {
  size_t mask = (size_t)(DRG_ARENA_ALIGNMENT - 1u);
  size_t aligned;
  if (arena == NULL) {
    drg_trap("arena: null arena");
  }
  if (size == 0u) {
    size = 1u;
  }
  aligned = (arena->off + mask) & ~mask;
  if (aligned < arena->off || aligned > arena->cap || size > arena->cap - aligned) {
    drg_trap("arena: out of memory");
  }
  arena->off = aligned + size;
  return (void *)(arena->buf + aligned);
}

/* ---------------------------------------------------------------------------------------
 * Shadow stack (issue #170)
 *
 * docs/ABI.md section 5.2 places a stack aggregate in the shadow stack frame of the
 * function that created it. The shadow stack is the top of the first 64 KiB page and it
 * grows down: drg_stack_pointer starts at DRG_STACK_TOP and the frame reservation of a
 * function prologue subtracts the frame size from it and rounds the result down to eight,
 * so every frame address is eight byte aligned and inside the page. The release of a
 * function exit adds the frame size back, which restores exactly the pointer the caller
 * left behind. A trap ends the whole computation, so it never has to release anything.
 *
 * The offets inside a frame are the deterministic ones of the emitted unit, so
 * drg_stack_addr is the one place the emitted code turns a frame offset into an address.
 * No heap byte and no arena byte is touched by any of these helpers.
 * ------------------------------------------------------------------------------------- */

#define DRG_STACK_TOP DRG_MEM_SIZE

DRG_MAYBE_UNUSED static int32_t drg_stack_pointer = (int32_t)DRG_STACK_TOP;

/* Reserve one frame of size bytes and return its base address. */
DRG_MAYBE_UNUSED static inline int32_t drg_stack_enter(uint32_t size) {
  uint32_t next = (uint32_t)drg_stack_pointer - size;
  next = next & (uint32_t)~(uint32_t)7u;
  drg_stack_pointer = (int32_t)next;
  return drg_stack_pointer;
}

/* Release one frame of size bytes, restoring the pointer of the caller. */
DRG_MAYBE_UNUSED static inline void drg_stack_leave(uint32_t size) {
  drg_stack_pointer = (int32_t)((uint32_t)drg_stack_pointer + size);
}

/* The address of the frame offset offset inside the current frame. */
DRG_MAYBE_UNUSED static inline int32_t drg_stack_addr(int32_t offset) {
  return (int32_t)((uint32_t)drg_stack_pointer + (uint32_t)offset);
}

/* ---------------------------------------------------------------------------------------
 * Allocator interface (issue #171, stage 1)
 *
 * docs/ALLOCATORS.md sections 2 and 3 specify one allocator descriptor of sixteen bytes
 * and four entry points, alloc, realloc, free, and alloc-usable, over three policies: a
 * fixed size pool, a slab allocator with size classes, and a segregated free list
 * general purpose allocator. The bump arena of issue #66 is reachable through the same
 * interface as strategy tag 0 and keeps every invariant it has today; nothing in this
 * section changes a byte of it.
 *
 * Every helper below reaches the linear memory through drg_mem_load_i32, drg_mem_store_i32,
 * drg_mem_load_u8, and drg_mem_store_u8 only, so an allocator keeps its whole state inside
 * the region it was constructed over, never calls the host heap, and never grows the
 * memory. Every failure is a deterministic drg_trap with one of the messages of
 * docs/ALLOCATORS.md section 5.1 and every check runs before any byte of the state is
 * written. The three constructors allocate only the sixteen byte descriptor itself from
 * the bump arena, which is what docs/ALLOCATORS.md section 2.7 allows.
 *
 * The layout this runtime fixes, shared byte for byte with stdlib/alloc.drg, is:
 *
 *   allocator descriptor, 16 bytes, four i32 words
 *     +0  strategy  0 arena, 1 pool, 2 slab, 3 general purpose
 *     +4  base      first byte the allocator may hand out, eight byte aligned
 *     +8  size      byte length of the region that starts at base
 *     +12 state     byte offset of the state record, or 0 when the strategy has none
 *
 *   arena (strategy 0), the file scope bump arena of issue #66
 *     no state record; alloc is drg_arena_alloc_bytes, and a free of a non zero block
 *     traps with arena: cannot free, because the bump arena releases whole suffixes only.
 *     alloc-usable of a live block reports the suffix that arena-reset would release.
 *
 *   pool (strategy 1), state record of 32 bytes at base, blocks from base + 32
 *     state  +0 block_size, +4 stride, +8 capacity, +12 free_head, +16 live,
 *            +20 region_end, +24 and +28 reserved and explicitly zero
 *     block  i at base + 32 + i * stride, +0 next, +4 live, payload at block + 8
 *     stride align-up(max(block_size, 8), 8), so a block is at least eight bytes
 *
 *   slab (strategy 2), state record of 96 bytes at base: 32 state words and a 64 byte
 *     class table, because each of the eight classes holds two words
 *     state  +0 region_base, +4 region_end, +8 carve, +12 slab_count, +16 general,
 *            +20 fallback_count, +24 and +28 reserved and zero
 *     table  +32 + 8 * class class_head, +36 + 8 * class class_free
 *     slab   header of 32 bytes at s: +0 class_index, +4 slab_size, +8 free_head,
 *            +12 live, +16 prev_slab, +20 next_slab, +24 object_count, +28 reserved
 *     object j of a slab lives at s + 32 + j * class_size with the same two word object
 *            header as a pool block, next at +0 and live at +4, payload at object + 8
 *     classes 16, 32, 64, 128, 256, 512, 1024, 2048, ceiling 2048, eight objects a slab
 *
 *   general purpose (strategy 3), state record of 64 bytes at base
 *     state  +0 region_base, +4 region_end, +8 cursor, +12 bin_count,
 *            +16 .. +48 the nine bin heads, +52 free_bytes, +56 and +60 reserved and zero
 *     block  +0 size word with the low bit set while live, +4 the first link word,
 *            payload at block + 8, footer at block + size - 4, so the usable size of a
 *            block is size - 12, the smallest block is 16 bytes, and a payload is always
 *            eight byte aligned, which satisfies every align of 1..8 at once
 *     bins   bin 0 up to 32 bytes, bin 1 up to 64, doubling to bin 7 up to 4096, and
 *            bin 8 for every larger block, each ordered by address and doubly linked
 *            through the two link words of a free block
 *     guard  the first and the last sixteen bytes of the region hold a live block, so a
 *            coalesce never reads outside the region
 *
 * Section 2.4 of docs/ALLOCATORS.md asks for an alignment of 1..8 on every returned
 * address. Every strategy of this runtime returns a base or block offset that is eight byte
 * aligned, which satisfies each of those alignments and is the strictly more aligned
 * address section 2.4 permits.
 * ------------------------------------------------------------------------------------- */

#define DRG_ALLOC_STRATEGY_ARENA 0
#define DRG_ALLOC_STRATEGY_POOL 1
#define DRG_ALLOC_STRATEGY_SLAB 2
#define DRG_ALLOC_STRATEGY_GENERAL 3

#define DRG_ALLOC_MAX_ALIGN 8
#define DRG_ALLOC_DESCRIPTOR_BYTES 16
#define DRG_ALLOC_WORD_BYTES 4
#define DRG_ALLOC_MIN_BLOCK 16
#define DRG_ALLOC_MIN_ALIGN 8

/* docs/ALLOCATORS.md section 2.1: the C99 spelling of the sixteen byte descriptor. A
 * runtime helper never dereferences the record directly, because every read and write of
 * the linear memory goes through the memory primitives, so the struct is the documented
 * shape of the record and the address the four entry points take. */

typedef struct drg_allocator {
  int32_t strategy;
  int32_t base;
  int32_t size;
  int32_t state;
} drg_allocator;

#define DRG_POOL_HEADER_BYTES 32
#define DRG_SLAB_STATE_BYTES 32
#define DRG_SLAB_CLASS_COUNT 8
#define DRG_SLAB_TABLE_BYTES 64
#define DRG_SLAB_HEADER_BYTES 96
#define DRG_SLAB_SLAB_HEADER_BYTES 32
#define DRG_SLAB_OBJECTS_PER_SLAB 8
#define DRG_SLAB_CEILING 2048
#define DRG_GENERAL_HEADER_BYTES 64
#define DRG_GENERAL_BIN_COUNT 9
#define DRG_GENERAL_GUARD_BYTES 16

/* Round n up to a multiple of the power of two a. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_align_up(int32_t n, int32_t a) {
  uint32_t ua = (uint32_t)a;
  return (int32_t)(((uint32_t)n + (ua - 1u)) & ~(ua - 1u));
}

/* The alignment rule of docs/ALLOCATORS.md section 2.4: zero means one, a power of two in
 * 1..8 is accepted, and anything else is the deterministic trap alloc: bad alignment. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_check_align(int32_t align) {
  if (align == 0) {
    return 1;
  }
  if (align < 1 || align > DRG_ALLOC_MAX_ALIGN) {
    drg_trap("alloc: bad alignment");
  }
  if ((align & (align - 1)) != 0) {
    drg_trap("alloc: bad alignment");
  }
  return align;
}

/* A region is valid when it starts at an eight byte aligned offset, has a non negative
 * length, and ends inside the linear memory. A descriptor or a state record outside the
 * memory is the alloc: bad region trap of docs/ALLOCATORS.md section 5.1. */
DRG_MAYBE_UNUSED static inline void drg_alloc_check_region(int32_t base, int32_t size) {
  if (base < 0 || size < 0 || (base & (DRG_ALLOC_MIN_ALIGN - 1)) != 0) {
    drg_trap("alloc: bad region");
  }
  if ((size_t)base + (size_t)size > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
}

/* The byte offset of a descriptor the caller addresses with a host pointer. The pointer is
 * turned into an integer before it is compared, so a pointer outside the linear memory
 * never takes part in a subtraction of unrelated pointers. */
DRG_MAYBE_UNUSED static inline int32_t drg_allocator_offset(const void *p) {
  uintptr_t origin = (uintptr_t)(const void *)drg_mem;
  uintptr_t here = (uintptr_t)p;
  if (p == NULL || here < origin || here > origin + drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  if (here - origin + (uintptr_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  return (int32_t)(here - origin);
}

/* The strategy tag of the descriptor at a, with the descriptor itself and its region
 * validated. docs/ALLOCATORS.md section 5.4 fixes this order of the checks. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_strategy(int32_t a) {
  int32_t strategy;
  if (a < 0 || (size_t)a + (size_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  strategy = drg_mem_load_i32(a);
  if (strategy < DRG_ALLOC_STRATEGY_ARENA || strategy > DRG_ALLOC_STRATEGY_GENERAL) {
    drg_trap("alloc: unknown strategy");
  }
  drg_alloc_check_region(drg_mem_load_i32(a + 4), drg_mem_load_i32(a + 8));
  return strategy;
}

/* Copy n bytes from src to dst through the memory primitives, whole words first and single
 * bytes after them, so the copy is bit exact on both backends. */
DRG_MAYBE_UNUSED static inline void drg_alloc_copy_bytes(int32_t dst, int32_t src, int32_t n) {
  int32_t remaining = n;
  int32_t to = dst;
  int32_t from = src;
  while (remaining >= DRG_ALLOC_WORD_BYTES) {
    drg_mem_store_i32(to, drg_mem_load_i32(from));
    to += DRG_ALLOC_WORD_BYTES;
    from += DRG_ALLOC_WORD_BYTES;
    remaining -= DRG_ALLOC_WORD_BYTES;
  }
  while (remaining > 0) {
    drg_mem_store_u8(to, drg_mem_load_u8(from));
    to += 1;
    from += 1;
    remaining -= 1;
  }
}

/* ---------------------------------------------------------------------------------------
 * Strategy 0: the bump arena, and the zero byte rule of docs/ALLOCATORS.md section 2.5
 * ------------------------------------------------------------------------------------- */

/* A zero byte request consumes one byte, so two requests never share an address. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_arena_alloc(int32_t size) {
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  return drg_arena_alloc_bytes(size < 1 ? 1 : size);
}

/* The bump arena releases whole suffixes only, so a free of a non zero block is the
 * arena: cannot free trap of docs/ALLOCATORS.md section 3.5. */
DRG_MAYBE_UNUSED static inline void drg_alloc_arena_free(int32_t p) {
  if (p == 0) {
    return;
  }
  drg_trap("arena: cannot free");
}

/* The suffix a reset would release: the bytes between p and the bump pointer. */
DRG_MAYBE_UNUSED static inline int32_t drg_alloc_arena_usable(int32_t p) {
  if (p < (int32_t)drg_heap_base || (uint32_t)p >= drg_heap_ptr) {
    drg_trap("alloc: invalid usable");
  }
  return (int32_t)(drg_heap_ptr - (uint32_t)p);
}

/* ---------------------------------------------------------------------------------------
 * Strategy 1: the fixed size pool of docs/ALLOCATORS.md section 3.1
 * ------------------------------------------------------------------------------------- */

/* The constructor writes the 32 byte state record at base, threads the whole block array
 * once in increasing index order, and returns the descriptor offset it took from the bump
 * arena. The block array of a fresh pool therefore hands out block 0 first. */
DRG_MAYBE_UNUSED static inline int32_t drg_pool_new(int32_t base, int32_t block_size,
                                                    int32_t capacity) {
  int32_t stride;
  int32_t total;
  int32_t i;
  int32_t descriptor;
  if (block_size < 0 || capacity < 0) {
    drg_trap("alloc: bad region");
  }
  stride = drg_alloc_align_up(block_size < 8 ? 8 : block_size, DRG_ALLOC_MIN_ALIGN);
  if (capacity > 0 &&
      stride > (INT32_MAX - DRG_POOL_HEADER_BYTES - DRG_ALLOC_MIN_ALIGN) / capacity) {
    drg_trap("alloc: bad region");
  }
  total = DRG_POOL_HEADER_BYTES + capacity * stride;
  drg_alloc_check_region(base, total);
  drg_mem_store_i32(base + 0, block_size);
  drg_mem_store_i32(base + 4, stride);
  drg_mem_store_i32(base + 8, capacity);
  drg_mem_store_i32(base + 12, capacity > 0 ? base + DRG_POOL_HEADER_BYTES : 0);
  drg_mem_store_i32(base + 16, 0);
  drg_mem_store_i32(base + 20, base + total);
  drg_mem_store_i32(base + 24, 0);
  drg_mem_store_i32(base + 28, 0);
  for (i = 0; i < capacity; i += 1) {
    int32_t block = base + DRG_POOL_HEADER_BYTES + i * stride;
    drg_mem_store_i32(block, i + 1 < capacity ? block + stride : 0);
    drg_mem_store_i32(block + 4, 0);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_POOL);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, total);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

/* The block offset of a pool payload, or 0 when p is not a payload of this pool. The check
 * is the arithmetic of docs/ALLOCATORS.md section 3.1: a payload of block i is
 * base + 32 + i * stride + 8. */
DRG_MAYBE_UNUSED static inline int32_t drg_pool_block_of(int32_t state, int32_t p) {
  int32_t stride = drg_mem_load_i32(state + 4);
  int32_t region_end = drg_mem_load_i32(state + 20);
  int32_t block;
  int32_t rel;
  if (p == 0 || stride < DRG_ALLOC_MIN_BLOCK) {
    return 0;
  }
  block = p - 8;
  rel = block - (state + DRG_POOL_HEADER_BYTES);
  if (rel < 0 || block + 8 > region_end) {
    return 0;
  }
  if ((rel % stride) != 0) {
    return 0;
  }
  return block;
}

DRG_MAYBE_UNUSED static inline int32_t drg_pool_alloc(int32_t state, int32_t size,
                                                      int32_t align) {
  int32_t stride = drg_mem_load_i32(state + 4);
  int32_t head = drg_mem_load_i32(state + 12);
  int32_t next;
  (void)align;
  (void)size;
  if (stride < DRG_ALLOC_MIN_BLOCK) {
    drg_trap("alloc: bad region");
  }
  if (head == 0) {
    drg_trap("pool: out of memory");
  }
  next = drg_mem_load_i32(head);
  drg_mem_store_i32(head + 4, 1);
  drg_mem_store_i32(state + 12, next);
  drg_mem_store_i32(state + 16, drg_mem_load_i32(state + 16) + 1);
  return head + 8;
}

DRG_MAYBE_UNUSED static inline void drg_pool_free(int32_t state, int32_t p) {
  int32_t block;
  if (p == 0) {
    return;
  }
  block = drg_pool_block_of(state, p);
  if (block == 0) {
    drg_trap("pool: invalid free");
  }
  if (drg_mem_load_i32(block + 4) == 0) {
    drg_trap("alloc: double free");
  }
  drg_mem_store_i32(block + 0, drg_mem_load_i32(state + 12));
  drg_mem_store_i32(block + 4, 0);
  drg_mem_store_i32(state + 12, block);
  drg_mem_store_i32(state + 16, drg_mem_load_i32(state + 16) - 1);
}

DRG_MAYBE_UNUSED static inline int32_t drg_pool_usable(int32_t state, int32_t p) {
  int32_t block = drg_pool_block_of(state, p);
  if (block == 0 || drg_mem_load_i32(block + 4) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return drg_mem_load_i32(state + 4) - 8;
}

/* ---------------------------------------------------------------------------------------
 * Strategy 2: the slab allocator of docs/ALLOCATORS.md section 3.2
 * ------------------------------------------------------------------------------------- */

/* The class index of a request that needs need bytes, of which eight are the object
 * header, or -1 when the request passes the 2048 byte ceiling. The class sizes are the
 * eight powers of two from 16 to 2048. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_class_of(int32_t need) {
  int32_t index = 0;
  int32_t size = 16;
  while (index < DRG_SLAB_CLASS_COUNT) {
    if (need <= size) {
      return index;
    }
    index += 1;
    size *= 2;
  }
  return -1;
}

/* The byte offset of object j of the slab at s in class c. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_object_at(int32_t s, int32_t j, int32_t c) {
  return s + DRG_SLAB_SLAB_HEADER_BYTES + j * (16 << c);
}

/* The slab of class c that holds the payload address p, or 0 when no slab of that class
 * holds a payload there. A slab chain is walked only when a free or a usable check needs
 * it, so an alloc of a class that has a free object stays O(1). */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_slab_of(int32_t state, int32_t p, int32_t c) {
  int32_t class_size = 16 << c;
  int32_t s = drg_mem_load_i32(state + 32 + c * 8);
  while (s != 0) {
    int32_t slab_size = drg_mem_load_i32(s + 4);
    if (p >= s + DRG_SLAB_SLAB_HEADER_BYTES && p < s + slab_size) {
      int32_t rel = p - (s + DRG_SLAB_SLAB_HEADER_BYTES);
      if (class_size > 8 && (rel % class_size) == 8) {
        return s;
      }
      return 0;
    }
    s = drg_mem_load_i32(s + 20);
  }
  return 0;
}

/* The slab that holds the payload address p, across the eight class chains, or 0. The
 * class that matched is written to class_out when the caller asks for it. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_find(int32_t state, int32_t p,
                                                     int32_t *class_out) {
  int32_t c;
  for (c = 0; c < DRG_SLAB_CLASS_COUNT; c += 1) {
    int32_t s = drg_slab_slab_of(state, p, c);
    if (s != 0) {
      if (class_out != NULL) {
        *class_out = c;
      }
      return s;
    }
  }
  return 0;
}

/* Carve one whole slab of class c at carve when the class has no free object, thread its
 * eight objects in increasing index order, push it at the head of its class chain, and
 * return the offset of its first free object. A carve that does not fit before region_end
 * traps with slab: out of memory. */
DRG_MAYBE_UNUSED static inline int32_t drg_slab_carve(int32_t state, int32_t c) {
  int32_t slab_size = DRG_SLAB_SLAB_HEADER_BYTES +
                      DRG_SLAB_OBJECTS_PER_SLAB * (16 << c);
  int32_t carve = drg_mem_load_i32(state + 8);
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t j;
  if (slab_size <= 0 || region_end < slab_size || carve > region_end - slab_size) {
    drg_trap("slab: out of memory");
  }
  drg_mem_store_i32(carve + 0, c);
  drg_mem_store_i32(carve + 4, slab_size);
  drg_mem_store_i32(carve + 8, carve + DRG_SLAB_SLAB_HEADER_BYTES);
  drg_mem_store_i32(carve + 12, 0);
  drg_mem_store_i32(carve + 16, 0);
  drg_mem_store_i32(carve + 20, drg_mem_load_i32(state + 32 + c * 8));
  drg_mem_store_i32(carve + 24, DRG_SLAB_OBJECTS_PER_SLAB);
  drg_mem_store_i32(carve + 28, 0);
  for (j = 0; j < DRG_SLAB_OBJECTS_PER_SLAB; j += 1) {
    int32_t object = drg_slab_object_at(carve, j, c);
    drg_mem_store_i32(object + 0, j + 1 < DRG_SLAB_OBJECTS_PER_SLAB
                                     ? drg_slab_object_at(carve, j + 1, c)
                                     : 0);
    drg_mem_store_i32(object + 4, 0);
  }
  drg_mem_store_i32(state + 32 + c * 8, carve);
  drg_mem_store_i32(state + 36 + c * 8, carve + DRG_SLAB_SLAB_HEADER_BYTES);
  drg_mem_store_i32(state + 8, carve + slab_size);
  drg_mem_store_i32(state + 12, drg_mem_load_i32(state + 12) + 1);
  return carve + DRG_SLAB_SLAB_HEADER_BYTES;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_alloc(int32_t state, int32_t size,
                                                      int32_t align) {
  int32_t c;
  int32_t object;
  int32_t next;
  int32_t slab;
  (void)align;
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  c = drg_slab_class_of((size < 1 ? 1 : size) + 8);
  if (c < 0) {
    drg_trap("alloc: out of memory");
  }
  object = drg_mem_load_i32(state + 36 + c * 8);
  if (object == 0) {
    object = drg_slab_carve(state, c);
  }
  next = drg_mem_load_i32(object + 0);
  drg_mem_store_i32(object + 4, 1);
  drg_mem_store_i32(state + 36 + c * 8, next);
  slab = drg_slab_slab_of(state, object + 8, c);
  if (slab != 0) {
    drg_mem_store_i32(slab + 12, drg_mem_load_i32(slab + 12) + 1);
  }
  return object + 8;
}

/* Push the object at p back at the head of the free list of its class, and reclaim the
 * whole slab when it is the most recent slab of its class and its end equals carve. */
DRG_MAYBE_UNUSED static inline void drg_slab_free(int32_t state, int32_t p) {
  int32_t c = 0;
  int32_t slab;
  if (p == 0) {
    return;
  }
  slab = drg_slab_find(state, p, &c);
  if (slab == 0) {
    drg_trap("alloc: invalid free");
  }
  if (drg_mem_load_i32(p - 4) == 0) {
    drg_trap("alloc: double free");
  }
  drg_mem_store_i32(p - 8, drg_mem_load_i32(state + 36 + c * 8));
  drg_mem_store_i32(p - 4, 0);
  drg_mem_store_i32(state + 36 + c * 8, p - 8);
  drg_mem_store_i32(slab + 12, drg_mem_load_i32(slab + 12) - 1);
  if (drg_mem_load_i32(slab + 12) == 0 &&
      drg_mem_load_i32(state + 32 + c * 8) == slab &&
      drg_mem_load_i32(state + 36 + c * 8) == 0 &&
      slab + drg_mem_load_i32(slab + 4) == drg_mem_load_i32(state + 8)) {
    drg_mem_store_i32(state + 32 + c * 8, drg_mem_load_i32(slab + 20));
    drg_mem_store_i32(state + 8, slab);
    drg_mem_store_i32(state + 12, drg_mem_load_i32(state + 12) - 1);
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_usable(int32_t state, int32_t p) {
  int32_t c = 0;
  int32_t slab;
  if (p == 0) {
    drg_trap("alloc: invalid usable");
  }
  slab = drg_slab_find(state, p, &c);
  if (slab == 0 || drg_mem_load_i32(p - 4) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return (16 << c) - 8;
}

DRG_MAYBE_UNUSED static inline int32_t drg_slab_new(int32_t base, int32_t size) {
  int32_t c;
  int32_t descriptor;
  if (base < 0 || size < DRG_SLAB_HEADER_BYTES) {
    drg_trap("alloc: bad region");
  }
  drg_alloc_check_region(base, size);
  drg_mem_store_i32(base + 0, base + DRG_SLAB_HEADER_BYTES);
  drg_mem_store_i32(base + 4, base + size);
  drg_mem_store_i32(base + 8, base + DRG_SLAB_HEADER_BYTES);
  drg_mem_store_i32(base + 12, 0);
  drg_mem_store_i32(base + 16, 0);
  drg_mem_store_i32(base + 20, 0);
  drg_mem_store_i32(base + 24, 0);
  drg_mem_store_i32(base + 28, 0);
  for (c = 0; c < DRG_SLAB_CLASS_COUNT; c += 1) {
    drg_mem_store_i32(base + 32 + c * 8, 0);
    drg_mem_store_i32(base + 36 + c * 8, 0);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_SLAB);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, size);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

/* ---------------------------------------------------------------------------------------
 * Strategy 3: the general purpose segregated free list allocator of section 3.3
 * ------------------------------------------------------------------------------------- */

/* The bin of a block size: bin 0 holds blocks up to 32 bytes, bin 1 up to 64, doubling to
 * bin 7 up to 4096, and bin 8 holds every larger block. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_bin_of(int32_t size) {
  int32_t bin = 0;
  int32_t limit = 32;
  while (bin < DRG_GENERAL_BIN_COUNT - 1) {
    if (size <= limit) {
      return bin;
    }
    bin += 1;
    limit *= 2;
  }
  return DRG_GENERAL_BIN_COUNT - 1;
}

/* Write the block header and footer of a block of size bytes at block. The low bit of
 * both words is the live flag. */
DRG_MAYBE_UNUSED static inline void drg_general_tag(int32_t block, int32_t size,
                                                    int32_t live) {
  int32_t word = live != 0 ? (size | 1) : size;
  drg_mem_store_i32(block, word);
  drg_mem_store_i32(block + size - DRG_ALLOC_WORD_BYTES, word);
}

/* Insert a free block of size bytes into its bin, in address order. The two link words of
 * the block are the two words after its header. */
DRG_MAYBE_UNUSED static inline void drg_general_insert(int32_t state, int32_t block,
                                                        int32_t size) {
  int32_t bin = drg_general_bin_of(size);
  int32_t head = drg_mem_load_i32(state + 16 + bin * 4);
  int32_t prev = 0;
  int32_t cur = head;
  while (cur != 0 && cur < block) {
    prev = cur;
    cur = drg_mem_load_i32(cur + 8);
  }
  drg_mem_store_i32(block + 4, prev);
  drg_mem_store_i32(block + 8, cur);
  if (cur != 0) {
    drg_mem_store_i32(cur + 4, block);
  }
  if (prev != 0) {
    drg_mem_store_i32(prev + 8, block);
  } else {
    drg_mem_store_i32(state + 16 + bin * 4, block);
  }
}

/* Unlink a free block of size bytes from its bin. */
DRG_MAYBE_UNUSED static inline void drg_general_unlink(int32_t state, int32_t block,
                                                       int32_t size) {
  int32_t bin = drg_general_bin_of(size);
  int32_t prev = drg_mem_load_i32(block + 4);
  int32_t next = drg_mem_load_i32(block + 8);
  if (prev != 0) {
    drg_mem_store_i32(prev + 8, next);
  } else {
    drg_mem_store_i32(state + 16 + bin * 4, next);
  }
  if (next != 0) {
    drg_mem_store_i32(next + 4, prev);
  }
  drg_mem_store_i32(block + 4, 0);
  drg_mem_store_i32(block + 8, 0);
}

/* The first free block of at least rsize bytes whose start is no lower than pos, from bin
 * bin upward, or 0 when no bin holds one. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_search(int32_t state, int32_t bin,
                                                           int32_t rsize, int32_t pos) {
  int32_t bi;
  for (bi = bin; bi < DRG_GENERAL_BIN_COUNT; bi += 1) {
    int32_t cur = drg_mem_load_i32(state + 16 + bi * 4);
    while (cur != 0) {
      if (cur >= pos && drg_mem_load_i32(cur) >= rsize) {
        return cur;
      }
      cur = drg_mem_load_i32(cur + 8);
    }
  }
  return 0;
}

/* The block start of a live payload p, validated against the region and its own boundary
 * tags, or 0 when p is not a live block of this allocator. The header word the validation
 * read is reported through header_out so the caller does not read it twice. */
DRG_MAYBE_UNUSED static inline int32_t drg_general_live_block(int32_t state, int32_t p,
                                                             int32_t *header_out) {
  int32_t region_base = drg_mem_load_i32(state + 0);
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t block;
  int32_t word;
  int32_t size;
  if (p == 0 || (p & (DRG_ALLOC_MIN_ALIGN - 1)) != 0) {
    return 0;
  }
  block = p - 8;
  if (block < region_base + DRG_GENERAL_GUARD_BYTES) {
    return 0;
  }
  if (block > region_end - DRG_ALLOC_MIN_BLOCK) {
    return 0;
  }
  word = drg_mem_load_i32(block);
  size = word & ~(int32_t)1;
  if (size < DRG_ALLOC_MIN_BLOCK || block + size > region_end) {
    return 0;
  }
  if (drg_mem_load_i32(block + size - DRG_ALLOC_WORD_BYTES) != word) {
    return 0;
  }
  if (header_out != NULL) {
    *header_out = word;
  }
  return block;
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_new(int32_t base, int32_t size) {
  int32_t region_base;
  int32_t region_end;
  int32_t inner_start;
  int32_t inner_size;
  int32_t bin;
  int32_t descriptor;
  if (base < 0 || size < DRG_GENERAL_HEADER_BYTES + 2 * DRG_GENERAL_GUARD_BYTES) {
    drg_trap("alloc: bad region");
  }
  drg_alloc_check_region(base, size);
  region_base = base + DRG_GENERAL_HEADER_BYTES;
  region_end = base + size;
  drg_mem_store_i32(base + 0, region_base);
  drg_mem_store_i32(base + 4, region_end);
  drg_mem_store_i32(base + 8, region_base);
  drg_mem_store_i32(base + 12, DRG_GENERAL_BIN_COUNT);
  for (bin = 0; bin < DRG_GENERAL_BIN_COUNT; bin += 1) {
    drg_mem_store_i32(base + 16 + bin * 4, 0);
  }
  drg_mem_store_i32(base + 52, 0);
  drg_mem_store_i32(base + 56, 0);
  drg_mem_store_i32(base + 60, 0);
  drg_general_tag(region_base, DRG_GENERAL_GUARD_BYTES, 1);
  drg_general_tag(region_end - DRG_GENERAL_GUARD_BYTES, DRG_GENERAL_GUARD_BYTES, 1);
  /* The whole space between the two guards starts as one free block, which is the block a
   * first allocation takes its bytes from. */
  inner_start = region_base + DRG_GENERAL_GUARD_BYTES;
  inner_size = region_end - DRG_GENERAL_GUARD_BYTES - inner_start;
  if (inner_size >= DRG_ALLOC_MIN_BLOCK) {
    drg_general_tag(inner_start, inner_size, 0);
    drg_general_insert(base, inner_start, inner_size);
    drg_mem_store_i32(base + 52, inner_size);
  }
  descriptor = drg_arena_alloc_bytes(DRG_ALLOC_DESCRIPTOR_BYTES);
  drg_mem_store_i32(descriptor + 0, DRG_ALLOC_STRATEGY_GENERAL);
  drg_mem_store_i32(descriptor + 4, base);
  drg_mem_store_i32(descriptor + 8, size);
  drg_mem_store_i32(descriptor + 12, base);
  return descriptor;
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_alloc(int32_t state, int32_t size,
                                                         int32_t align) {
  int32_t n = size < 1 ? 1 : size;
  int32_t rsize;
  int32_t block;
  int32_t blocksize;
  (void)align;
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  rsize = drg_alloc_align_up(n + 12 < DRG_ALLOC_MIN_BLOCK ? DRG_ALLOC_MIN_BLOCK : n + 12,
                             DRG_ALLOC_MIN_ALIGN);
  block = drg_general_search(state, drg_general_bin_of(rsize), rsize,
                             drg_mem_load_i32(state + 8));
  if (block == 0) {
    block = drg_general_search(state, drg_general_bin_of(rsize), rsize,
                               drg_mem_load_i32(state + 0));
  }
  if (block == 0) {
    drg_trap("alloc: out of memory");
  }
  blocksize = drg_mem_load_i32(block);
  drg_general_unlink(state, block, blocksize);
  drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - blocksize);
  if (blocksize - rsize >= DRG_ALLOC_MIN_BLOCK) {
    drg_general_tag(block, rsize, 1);
    drg_general_tag(block + rsize, blocksize - rsize, 0);
    drg_general_insert(state, block + rsize, blocksize - rsize);
    drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + (blocksize - rsize));
  } else {
    drg_general_tag(block, blocksize, 1);
  }
  drg_mem_store_i32(state + 8, block);
  return block + 8;
}

DRG_MAYBE_UNUSED static inline void drg_general_free(int32_t state, int32_t p) {
  int32_t region_end = drg_mem_load_i32(state + 4);
  int32_t header = 0;
  int32_t block;
  int32_t size;
  if (p == 0) {
    return;
  }
  block = drg_general_live_block(state, p, &header);
  if (block == 0) {
    drg_trap("alloc: invalid free");
  }
  if ((header & 1) == 0) {
    drg_trap("alloc: double free");
  }
  size = header & ~(int32_t)1;
  drg_mem_store_i32(block, size);
  drg_mem_store_i32(block + size - DRG_ALLOC_WORD_BYTES, size);
  if (block > drg_mem_load_i32(state + 0)) {
    int32_t before = drg_mem_load_i32(block - DRG_ALLOC_WORD_BYTES);
    if ((before & 1) == 0 && before >= DRG_ALLOC_MIN_BLOCK) {
      int32_t previous = block - before;
      drg_general_unlink(state, previous, before);
      drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - before);
      size += before;
      block = previous;
    }
  }
  if (block + size < region_end) {
    int32_t after = drg_mem_load_i32(block + size);
    if ((after & 1) == 0 && after >= DRG_ALLOC_MIN_BLOCK) {
      drg_general_unlink(state, block + size, after);
      drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) - after);
      size += after;
    }
  }
  drg_general_tag(block, size, 0);
  drg_general_insert(state, block, size);
  drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + size);
}

DRG_MAYBE_UNUSED static inline int32_t drg_general_usable(int32_t state, int32_t p) {
  int32_t header = 0;
  int32_t block = drg_general_live_block(state, p, &header);
  if (block == 0 || (header & 1) == 0) {
    drg_trap("alloc: invalid usable");
  }
  return (header & ~(int32_t)1) - 12;
}

/* ---------------------------------------------------------------------------------------
 * The four entry points of docs/ALLOCATORS.md section 2.2
 * ------------------------------------------------------------------------------------- */

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_alloc(drg_allocator *a, int32_t size,
                                                        int32_t align) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state;
  drg_alloc_check_align(align);
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  state = drg_mem_load_i32(offset + 12);
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    return drg_alloc_arena_alloc(size);
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    return drg_pool_alloc(state, size, align);
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    return drg_slab_alloc(state, size, align);
  }
  return drg_general_alloc(state, size, align);
}

DRG_MAYBE_UNUSED static inline void drg_alloc_free(drg_allocator *a, int32_t p) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  if (p == 0) {
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    drg_alloc_arena_free(p);
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    drg_pool_free(state, p);
    return;
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    drg_slab_free(state, p);
    return;
  }
  drg_general_free(state, p);
}

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_usable(drg_allocator *a, int32_t p) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    return drg_alloc_arena_usable(p);
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    return drg_pool_usable(state, p);
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    return drg_slab_usable(state, p);
  }
  return drg_general_usable(state, p);
}

DRG_MAYBE_UNUSED static inline int32_t drg_alloc_realloc(drg_allocator *a, int32_t p,
                                                         int32_t size, int32_t align) {
  int32_t offset = drg_allocator_offset(a);
  int32_t strategy = drg_alloc_strategy(offset);
  int32_t state = drg_mem_load_i32(offset + 12);
  int32_t old_usable;
  int32_t fresh;
  int32_t copy;
  drg_alloc_check_align(align);
  if (size < 0) {
    drg_trap("alloc: out of memory");
  }
  if (size == 0) {
    drg_alloc_free(a, p);
    return 0;
  }
  if (p == 0) {
    return drg_alloc_alloc(a, size, align);
  }
  if (strategy == DRG_ALLOC_STRATEGY_ARENA) {
    old_usable = drg_alloc_arena_usable(p);
    fresh = drg_alloc_arena_alloc(size);
    copy = old_usable < size ? old_usable : size;
    drg_alloc_copy_bytes(fresh, p, copy);
    return fresh;
  }
  if (strategy == DRG_ALLOC_STRATEGY_POOL) {
    /* A pool has one size by construction, so a live block keeps its address and reports
     * the stride it owns through drg_alloc_usable. The check rejects a dead block. */
    (void)drg_pool_usable(state, p);
    return p;
  }
  if (strategy == DRG_ALLOC_STRATEGY_SLAB) {
    /* The class of the request decides: a request of the same class keeps the object. */
    int32_t new_class;
    old_usable = drg_slab_usable(state, p);
    new_class = drg_slab_class_of(size + 8);
    if (new_class >= 0 && (16 << new_class) - 8 == old_usable) {
      return p;
    }
    fresh = drg_slab_alloc(state, size, align);
    copy = old_usable < size ? old_usable : size;
    drg_alloc_copy_bytes(fresh, p, copy);
    drg_slab_free(state, p);
    return fresh;
  }
  old_usable = drg_general_usable(state, p);
  {
    int32_t block = p - 8;
    int32_t blocksize = drg_mem_load_i32(block) & ~(int32_t)1;
    int32_t want = drg_alloc_align_up(size + 12 < DRG_ALLOC_MIN_BLOCK
                                          ? DRG_ALLOC_MIN_BLOCK
                                          : size + 12,
                                      DRG_ALLOC_MIN_ALIGN);
    if (want <= blocksize) {
      if (blocksize - want >= DRG_ALLOC_MIN_BLOCK) {
        drg_general_tag(block, want, 1);
        drg_general_tag(block + want, blocksize - want, 0);
        drg_general_insert(state, block + want, blocksize - want);
        drg_mem_store_i32(state + 52, drg_mem_load_i32(state + 52) + (blocksize - want));
      }
      return p;
    }
  }
  fresh = drg_general_alloc(state, size, align);
  copy = old_usable < size ? old_usable : size;
  drg_alloc_copy_bytes(fresh, p, copy);
  drg_general_free(state, p);
  return fresh;
}

/* The arena constructor of docs/ALLOCATORS.md section 3.5. The descriptor already carries
 * the region of the bump arena; the constructor only stamps the strategy tag and the empty
 * state word, so the arena and the three other policies sit behind one interface. */
DRG_MAYBE_UNUSED static inline int32_t drg_arena_allocator(int32_t a) {
  if (a < 0 || (size_t)a + (size_t)DRG_ALLOC_DESCRIPTOR_BYTES > drg_mem_bytes()) {
    drg_trap("alloc: bad region");
  }
  drg_mem_store_i32(a + 0, DRG_ALLOC_STRATEGY_ARENA);
  drg_mem_store_i32(a + 12, 0);
  return a;
}

/* -------------------------------------------------------------------------------------
 * Extended FFI helpers: view descriptors, NUL copy, and nullable pointers (#182)
 *
 * Implements the C99 runtime side of docs/FFI.md section 9 and docs/ABI.md section 5:
 *   - drg_fat_ptr is the two-word { u32 ptr, u32 len } view descriptor (size 8, align 4).
 *   - drg_utf8_valid checks strict RFC 3629 UTF-8 byte sequences.
 *   - drg_cstr_from_str copies exactly len bytes into a fresh arena buffer and appends a
 *     terminating NUL byte; a zero-length string yields a one-byte buffer holding '\0'.
 *   - drg_cstr_free validates the explicit release of a buffer returned by
 *     drg_cstr_from_str.
 *   - drg_opt_ptr_is_some / drg_opt_ptr_unwrap read (opt (ptr T)) values following the
 *     tagged union layout of docs/ABI.md section 4.4 and the alignment and non-null
 *     invariants of docs/ABI.md section 5.1.
 * ------------------------------------------------------------------------------------- */

typedef struct drg_fat_ptr {
  uint32_t ptr;
  uint32_t len;
} drg_fat_ptr;

DRG_MAYBE_UNUSED static inline int drg_utf8_valid(const uint8_t *bytes, size_t len) {
  size_t i = 0u;
  while (i < len) {
    uint8_t b0 = bytes[i];
    if (b0 <= 0x7Fu) {
      i += 1u;
    } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
      if (i + 1u >= len) {
        return 0;
      }
      if ((bytes[i + 1u] & 0xC0u) != 0x80u) {
        return 0;
      }
      i += 2u;
    } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
      uint8_t b1;
      uint8_t b2;
      if (i + 2u >= len) {
        return 0;
      }
      b1 = bytes[i + 1u];
      b2 = bytes[i + 2u];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) {
        return 0;
      }
      if (b0 == 0xE0u && b1 < 0xA0u) {
        return 0;
      }
      if (b0 == 0xEDu && b1 >= 0xA0u) {
        return 0;
      }
      i += 3u;
    } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
      uint8_t b1;
      uint8_t b2;
      uint8_t b3;
      if (i + 3u >= len) {
        return 0;
      }
      b1 = bytes[i + 1u];
      b2 = bytes[i + 2u];
      b3 = bytes[i + 3u];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) {
        return 0;
      }
      if (b0 == 0xF0u && b1 < 0x90u) {
        return 0;
      }
      if (b0 == 0xF4u && b1 >= 0x90u) {
        return 0;
      }
      i += 4u;
    } else {
      return 0;
    }
  }
  return 1;
}

DRG_MAYBE_UNUSED static inline drg_fat_ptr drg_fat_ptr_read(int32_t fat) {
  drg_fat_ptr desc;
  desc.ptr = drg_mem_load_u32(fat);
  desc.len = drg_mem_load_u32(drg_i32_add(fat, 4));
  if (desc.len > 0u) {
    if (desc.ptr == 0u || (uint64_t)desc.ptr + (uint64_t)desc.len > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: view descriptor out of bounds");
    }
  }
  return desc;
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_write(int32_t fat, drg_fat_ptr desc) {
  drg_mem_store_u32(fat, desc.ptr);
  drg_mem_store_u32(drg_i32_add(fat, 4), desc.len);
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_validate_str(drg_fat_ptr desc) {
  if (desc.len > 0u) {
    if (desc.ptr == 0u || (uint64_t)desc.ptr + (uint64_t)desc.len > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: str descriptor out of bounds");
    }
    if (!drg_utf8_valid(&drg_mem[(size_t)desc.ptr], (size_t)desc.len)) {
      drg_trap("ffi: str descriptor contains invalid UTF-8");
    }
  }
}

DRG_MAYBE_UNUSED static inline void drg_fat_ptr_validate_slice(drg_fat_ptr desc, uint32_t stride) {
  if (desc.len > 0u) {
    uint64_t extent = (uint64_t)desc.len * (uint64_t)stride;
    if (desc.ptr == 0u || extent > (uint64_t)drg_mem_bytes() ||
        (uint64_t)desc.ptr + extent > (uint64_t)drg_mem_bytes()) {
      drg_trap("ffi: slice descriptor out of bounds");
    }
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_cstr_from_str(int32_t fat) {
  drg_fat_ptr desc = drg_fat_ptr_read(fat);
  int32_t out_addr;
  drg_fat_ptr_validate_str(desc);
  if (desc.len >= UINT32_MAX || (uint64_t)desc.len + 1u > (uint64_t)INT32_MAX) {
    drg_trap("ffi: drg_cstr_from_str length overflow");
  }
  out_addr = drg_arena_alloc_bytes((int32_t)(desc.len + 1u));
  if (desc.len > 0u) {
    memcpy(&drg_mem[(size_t)out_addr], &drg_mem[(size_t)desc.ptr], (size_t)desc.len);
  }
  drg_mem[(size_t)out_addr + (size_t)desc.len] = 0u;
  return out_addr;
}

DRG_MAYBE_UNUSED static inline void drg_cstr_free(int32_t ptr) {
  if (ptr == 0 || ptr < (int32_t)DRG_HEAP_BASE || (size_t)ptr >= drg_mem_bytes()) {
    drg_trap("ffi: drg_cstr_free invalid pointer");
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_opt_ptr_is_some(int32_t opt_addr) {
  int32_t tag = drg_mem_load_i32(opt_addr);
  if (tag != 0 && tag != 1) {
    drg_trap("ffi: invalid opt pointer tag");
  }
  return tag;
}

DRG_MAYBE_UNUSED static inline int32_t drg_opt_ptr_unwrap(int32_t opt_addr, uint32_t align) {
  int32_t tag = drg_opt_ptr_is_some(opt_addr);
  int32_t ptr;
  if (tag == 0) {
    drg_trap("ffi: unwrap of none opt pointer");
  }
  ptr = drg_mem_load_i32(drg_i32_add(opt_addr, 4));
  if (ptr == 0 || ptr < (int32_t)DRG_HEAP_BASE || (size_t)ptr >= drg_mem_bytes()) {
    drg_trap("ffi: opt pointer payload is null or out of bounds");
  }
  return drg_ptr_addr(ptr, align);
}

/* ---------------------------------------------------------------------------------------
 * Isolated-arena actors, typed channels, and deterministic scheduler (issue #187)
 *
 * Cleanroom implementation of docs/ACTORS.md. Uses zero OS/thread headers and zero
 * setjmp/longjmp: the scheduler is an explicit single-threaded cooperative state machine
 * sharing the exact constants, handle encoding, memory layout, conc-err enum, tie-breaks,
 * seed rotation, and trace line format of the guest WebAssembly executor.
 * ------------------------------------------------------------------------------------- */

#define DRG_ACTOR_MAX_HANDLES  16u
#define DRG_CHAN_MAX_HANDLES   32u
#define DRG_CHAN_MAX_CAP       64u
#define DRG_SCHED_QUANTUM      1024u
#define DRG_ACTOR_MAX_PAYLOAD  256u

#define DRG_ACTOR_ARENA_BASE   32768u
#define DRG_ACTOR_ARENA_SIZE   1024u
#define DRG_ACTOR_HEAP_LIMIT   512u
#define DRG_ACTOR_FRAME_OFF    512u
#define DRG_CHAN_RING_BASE     49152u
#define DRG_ACTOR_TRACE_MAX    256u

#ifndef DRG_SCHED_QUANTUM_INIT
#define DRG_SCHED_QUANTUM_INIT DRG_SCHED_QUANTUM
#endif

#ifndef DRG_SCHED_SEED_INIT
#define DRG_SCHED_SEED_INIT 0u
#endif

#ifndef DRG_SCHED_FUEL_INIT
#define DRG_SCHED_FUEL_INIT 65536
#endif

#ifndef DRG_SCHED_TRACE_INIT
#define DRG_SCHED_TRACE_INIT 0
#endif

enum drg_conc_err {
  DRG_AC_OK             = 0,
  DRG_AC_FULL           = 1,
  DRG_AC_EMPTY          = 2,
  DRG_AC_CLOSED         = 3,
  DRG_AC_STOPPED        = 4,
  DRG_AC_BAD_HANDLE     = 5,
  DRG_AC_RESOURCE_LIMIT = 6,
  DRG_AC_INVALID_ARG    = 7,
  DRG_AC_ARENA_BOUNDS   = 8,
  DRG_AC_DEADLOCK       = 9,
  DRG_AC_FUEL_EXHAUSTED = 10
};

#define DRG_AC_AGAIN          (-1)

#define DRG_ACT_CREATED       0
#define DRG_ACT_READY         1
#define DRG_ACT_BLOCKED       2
#define DRG_ACT_TERMINAL      3

#define DRG_WAIT_NONE         0
#define DRG_WAIT_SEND         1
#define DRG_WAIT_RECV         2
#define DRG_WAIT_JOIN         3

#define DRG_STEP_DONE         0
#define DRG_STEP_YIELD        1
#define DRG_STEP_BLOCKED      2
#define DRG_STEP_STOPPED      3
#define DRG_STEP_TRAP         4

#define DRG_EV_SPAWN          0
#define DRG_EV_RUN            1
#define DRG_EV_YIELD          2
#define DRG_EV_BLOCK          3
#define DRG_EV_WAKE           4
#define DRG_EV_SEND           5
#define DRG_EV_RECV           6
#define DRG_EV_CLOSE          7
#define DRG_EV_STOP           8
#define DRG_EV_TERM           9
#define DRG_EV_TRAP           10
#define DRG_EV_QUIET          11

typedef struct drg_actor_slot {
  int32_t used;
  int32_t gen;
  int32_t state;
  int32_t entry;
  int32_t arg;
  int32_t result;
  int32_t mbox_tx;
  int32_t mbox_rx;
  int32_t stop_req;
  int32_t pc;
  int32_t wait_kind;
  int32_t wait_target;
  int32_t wait_ptr;
  int32_t wake_status;
  int32_t heap_ptr;
  int32_t quantum_left;
} drg_actor_slot;

typedef struct drg_chan_slot {
  int32_t used;
  int32_t gen;
  int32_t cap;
  int32_t head;
  int32_t count;
  int32_t tx_open;
  int32_t rx_open;
  int32_t stride;
} drg_chan_slot;

typedef struct drg_actor_trace_rec {
  int32_t step;
  int32_t event_flags;
  int32_t actor;
  int32_t fuel;
  int32_t value;
} drg_actor_trace_rec;

typedef struct drg_actor_sched_state {
  int32_t initialized;
  int32_t current_actor;
  int32_t fuel;
  int32_t quantum;
  int32_t seed;
  int32_t step;
  int32_t rq_head;
  int32_t rq_len;
  int32_t rq_dirty;
  int32_t last_err;
  int32_t trace_enabled;
  int32_t trace_count;
  int32_t entry_count;
  int32_t deadlock_mask;
  int32_t rq[DRG_ACTOR_MAX_HANDLES];
  drg_actor_slot actors[DRG_ACTOR_MAX_HANDLES];
  drg_chan_slot chans[DRG_CHAN_MAX_HANDLES];
  drg_actor_trace_rec trace[DRG_ACTOR_TRACE_MAX];
} drg_actor_sched_state;

DRG_MAYBE_UNUSED static drg_actor_sched_state drg_actor_state_g;
DRG_MAYBE_UNUSED static int32_t (*drg_actor_step_fn)(drg_actor_slot *act) = NULL;

DRG_MAYBE_UNUSED static inline void drg_actor_init(void) {
  if (!drg_actor_state_g.initialized) {
    memset(&drg_actor_state_g, 0, sizeof(drg_actor_state_g));
    drg_actor_state_g.initialized = 1;
    drg_actor_state_g.fuel = (int32_t)DRG_SCHED_FUEL_INIT;
    drg_actor_state_g.quantum = (int32_t)DRG_SCHED_QUANTUM_INIT;
    drg_actor_state_g.seed = (int32_t)DRG_SCHED_SEED_INIT;
    drg_actor_state_g.trace_enabled = (int32_t)DRG_SCHED_TRACE_INIT;
    memset(&drg_mem[DRG_ACTOR_ARENA_BASE], 0,
           (size_t)DRG_ACTOR_MAX_HANDLES * (size_t)DRG_ACTOR_ARENA_SIZE);
    memset(&drg_mem[DRG_CHAN_RING_BASE], 0,
           (size_t)DRG_CHAN_MAX_HANDLES * (size_t)DRG_CHAN_MAX_CAP * 4u);
  }
}

DRG_MAYBE_UNUSED static inline void drg_actor_reset(int32_t fuel, int32_t quantum,
                                                    int32_t seed, int32_t trace_enabled) {
  int32_t entry_count = drg_actor_state_g.entry_count;
  memset(&drg_actor_state_g, 0, sizeof(drg_actor_state_g));
  drg_actor_state_g.initialized = 1;
  drg_actor_state_g.fuel = fuel;
  drg_actor_state_g.quantum = quantum > 0 ? quantum : (int32_t)DRG_SCHED_QUANTUM;
  drg_actor_state_g.seed = seed;
  drg_actor_state_g.trace_enabled = trace_enabled ? 1 : 0;
  drg_actor_state_g.entry_count = entry_count;
  memset(&drg_mem[DRG_ACTOR_ARENA_BASE], 0,
         (size_t)DRG_ACTOR_MAX_HANDLES * (size_t)DRG_ACTOR_ARENA_SIZE);
  memset(&drg_mem[DRG_CHAN_RING_BASE], 0,
         (size_t)DRG_CHAN_MAX_HANDLES * (size_t)DRG_CHAN_MAX_CAP * 4u);
}

DRG_MAYBE_UNUSED static inline void drg_actor_trace_rec_push(int32_t event_code,
                                                             int32_t actor_handle,
                                                             int32_t has_val,
                                                             int32_t value) {
  if (!drg_actor_state_g.trace_enabled) {
    return;
  }
  if (drg_actor_state_g.trace_count < (int32_t)DRG_ACTOR_TRACE_MAX) {
    drg_actor_trace_rec *r = &drg_actor_state_g.trace[drg_actor_state_g.trace_count];
    r->step = drg_actor_state_g.step;
    r->event_flags = (event_code & 0xFF) | (has_val ? 0x100 : 0);
    r->actor = actor_handle;
    r->fuel = drg_actor_state_g.fuel;
    r->value = has_val ? value : 0;
    drg_actor_state_g.trace_count++;
  }
}

DRG_MAYBE_UNUSED static inline const char *drg_actor_event_name(int32_t code) {
  switch (code & 0xFF) {
    case DRG_EV_SPAWN: return "spawn";
    case DRG_EV_RUN:   return "run";
    case DRG_EV_YIELD: return "yield";
    case DRG_EV_BLOCK: return "block";
    case DRG_EV_WAKE:  return "wake";
    case DRG_EV_SEND:  return "send";
    case DRG_EV_RECV:  return "recv";
    case DRG_EV_CLOSE: return "close";
    case DRG_EV_STOP:  return "stop";
    case DRG_EV_TERM:  return "term";
    case DRG_EV_TRAP:  return "trap";
    case DRG_EV_QUIET: return "quiet";
    default:           return "quiet";
  }
}

DRG_MAYBE_UNUSED static inline void drg_actor_trace_write(FILE *fp) {
  int32_t i;
  if (fp == NULL) {
    return;
  }
  for (i = 0; i < drg_actor_state_g.trace_count; i++) {
    const drg_actor_trace_rec *r = &drg_actor_state_g.trace[i];
    if ((r->event_flags & 0x100) != 0) {
      fprintf(fp, "%d %s %d %d %d\n",
              (int)r->step, drg_actor_event_name(r->event_flags),
              (int)r->actor, (int)r->fuel, (int)r->value);
    } else {
      fprintf(fp, "%d %s %d %d -\n",
              (int)r->step, drg_actor_event_name(r->event_flags),
              (int)r->actor, (int)r->fuel);
    }
  }
}

DRG_MAYBE_UNUSED static inline uint32_t drg_actor_arena_base_of_slot(int32_t slot) {
  return DRG_ACTOR_ARENA_BASE + (uint32_t)slot * DRG_ACTOR_ARENA_SIZE;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_make_handle(int32_t slot, int32_t gen) {
  return gen * (int32_t)DRG_ACTOR_MAX_HANDLES + slot + 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_lookup_slot(int32_t handle) {
  int32_t idx;
  int32_t slot;
  int32_t gen;
  if (handle <= 0) {
    return -1;
  }
  idx = handle - 1;
  slot = idx % (int32_t)DRG_ACTOR_MAX_HANDLES;
  gen = idx / (int32_t)DRG_ACTOR_MAX_HANDLES;
  if (!drg_actor_state_g.actors[slot].used ||
      drg_actor_state_g.actors[slot].gen != gen) {
    return -1;
  }
  return slot;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_make_tx(int32_t slot, int32_t gen) {
  return gen * ((int32_t)DRG_CHAN_MAX_HANDLES * 2) + slot + 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_make_rx(int32_t slot, int32_t gen) {
  return gen * ((int32_t)DRG_CHAN_MAX_HANDLES * 2) + (int32_t)DRG_CHAN_MAX_HANDLES + slot + 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_lookup_tx(int32_t handle) {
  int32_t idx;
  int32_t rem;
  int32_t gen;
  if (handle <= 0) {
    return -1;
  }
  idx = handle - 1;
  rem = idx % ((int32_t)DRG_CHAN_MAX_HANDLES * 2);
  gen = idx / ((int32_t)DRG_CHAN_MAX_HANDLES * 2);
  if (rem >= (int32_t)DRG_CHAN_MAX_HANDLES) {
    return -1;
  }
  if (!drg_actor_state_g.chans[rem].used ||
      drg_actor_state_g.chans[rem].gen != gen) {
    return -1;
  }
  return rem;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_lookup_rx(int32_t handle) {
  int32_t idx;
  int32_t rem;
  int32_t slot;
  int32_t gen;
  if (handle <= 0) {
    return -1;
  }
  idx = handle - 1;
  rem = idx % ((int32_t)DRG_CHAN_MAX_HANDLES * 2);
  gen = idx / ((int32_t)DRG_CHAN_MAX_HANDLES * 2);
  if (rem < (int32_t)DRG_CHAN_MAX_HANDLES) {
    return -1;
  }
  slot = rem - (int32_t)DRG_CHAN_MAX_HANDLES;
  if (!drg_actor_state_g.chans[slot].used ||
      drg_actor_state_g.chans[slot].gen != gen) {
    return -1;
  }
  return slot;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_check_ptr(int32_t ptr, uint32_t size) {
  if (ptr == 0) {
    return DRG_AC_INVALID_ARG;
  }
  if (ptr < 0) {
    return DRG_AC_ARENA_BOUNDS;
  }
  if (drg_actor_state_g.current_actor > 0) {
    int32_t slot = drg_actor_lookup_slot(drg_actor_state_g.current_actor);
    uint32_t base;
    if (slot < 0) {
      return DRG_AC_BAD_HANDLE;
    }
    base = drg_actor_arena_base_of_slot(slot);
    if ((uint32_t)ptr < base || (uint64_t)(uint32_t)ptr + (uint64_t)size > (uint64_t)base + DRG_ACTOR_ARENA_SIZE) {
      return DRG_AC_ARENA_BOUNDS;
    }
    return DRG_AC_OK;
  }
  if ((uint64_t)(uint32_t)ptr + (uint64_t)size > (uint64_t)drg_mem_bytes()) {
    return DRG_AC_ARENA_BOUNDS;
  }
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline void drg_actor_write_i32(int32_t ptr, int32_t val) {
  memcpy(&drg_mem[(size_t)(uint32_t)ptr], &val, 4u);
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_read_i32(int32_t ptr) {
  int32_t val = 0;
  memcpy(&val, &drg_mem[(size_t)(uint32_t)ptr], 4u);
  return val;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_arena_alloc(int32_t size) {
  if (size < 0) {
    drg_trap("actor arena alloc negative size");
  }
  drg_actor_init();
  if (drg_actor_state_g.current_actor > 0) {
    int32_t slot = drg_actor_lookup_slot(drg_actor_state_g.current_actor);
    uint32_t base;
    uint32_t aligned;
    uint32_t end;
    if (slot < 0) {
      drg_trap("actor arena alloc invalid actor");
    }
    base = drg_actor_arena_base_of_slot(slot);
    aligned = ((uint32_t)drg_actor_state_g.actors[slot].heap_ptr + 7u) & ~7u;
    end = aligned + (uint32_t)size;
    if (end > DRG_ACTOR_HEAP_LIMIT || end < aligned) {
      drg_trap("actor arena overflow");
    }
    drg_actor_state_g.actors[slot].heap_ptr = (int32_t)end;
    return (int32_t)(base + aligned);
  }
  return drg_arena_alloc_bytes(size);
}

DRG_MAYBE_UNUSED static inline void drg_actor_rq_push(int32_t handle) {
  if (drg_actor_state_g.rq_len < (int32_t)DRG_ACTOR_MAX_HANDLES) {
    int32_t tail = (drg_actor_state_g.rq_head + drg_actor_state_g.rq_len) % (int32_t)DRG_ACTOR_MAX_HANDLES;
    drg_actor_state_g.rq[tail] = handle;
    drg_actor_state_g.rq_len++;
    drg_actor_state_g.rq_dirty = 1;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_rq_pop(void) {
  int32_t handle;
  if (drg_actor_state_g.rq_len <= 0) {
    return 0;
  }
  if (drg_actor_state_g.seed != 0 && drg_actor_state_g.rq_dirty && drg_actor_state_g.rq_len > 1) {
    uint32_t rot = (uint32_t)drg_actor_state_g.seed % (uint32_t)drg_actor_state_g.rq_len;
    uint32_t r;
    for (r = 0u; r < rot; r++) {
      int32_t h = drg_actor_state_g.rq[drg_actor_state_g.rq_head];
      int32_t tail;
      drg_actor_state_g.rq_head = (drg_actor_state_g.rq_head + 1) % (int32_t)DRG_ACTOR_MAX_HANDLES;
      drg_actor_state_g.rq_len--;
      tail = (drg_actor_state_g.rq_head + drg_actor_state_g.rq_len) % (int32_t)DRG_ACTOR_MAX_HANDLES;
      drg_actor_state_g.rq[tail] = h;
      drg_actor_state_g.rq_len++;
    }
    drg_actor_state_g.rq_dirty = 0;
  }
  handle = drg_actor_state_g.rq[drg_actor_state_g.rq_head];
  drg_actor_state_g.rq_head = (drg_actor_state_g.rq_head + 1) % (int32_t)DRG_ACTOR_MAX_HANDLES;
  drg_actor_state_g.rq_len--;
  return handle;
}

DRG_MAYBE_UNUSED static inline void drg_actor_wake_matching(int32_t kind, int32_t target,
                                                            int32_t status) {
  int32_t handles[DRG_ACTOR_MAX_HANDLES];
  int32_t count = 0;
  int32_t i;
  int32_t j;
  for (i = 0; i < (int32_t)DRG_ACTOR_MAX_HANDLES; i++) {
    drg_actor_slot *a = &drg_actor_state_g.actors[i];
    if (a->used && a->state == DRG_ACT_BLOCKED &&
        a->wait_kind == kind && a->wait_target == target) {
      handles[count++] = drg_actor_make_handle(i, a->gen);
    }
  }
  /* Insertion sort into ascending actor handle order (rule T2). */
  for (i = 1; i < count; i++) {
    int32_t key = handles[i];
    j = i - 1;
    while (j >= 0 && handles[j] > key) {
      handles[j + 1] = handles[j];
      j--;
    }
    handles[j + 1] = key;
  }
  for (i = 0; i < count; i++) {
    int32_t slot = drg_actor_lookup_slot(handles[i]);
    if (slot >= 0) {
      drg_actor_state_g.actors[slot].state = DRG_ACT_READY;
      drg_actor_state_g.actors[slot].wake_status = status;
      drg_actor_rq_push(handles[i]);
      drg_actor_trace_rec_push(DRG_EV_WAKE, handles[i], 0, 0);
    }
  }
}

DRG_MAYBE_UNUSED static inline void drg_chan_release_if_closed(int32_t slot) {
  drg_chan_slot *c = &drg_actor_state_g.chans[slot];
  if (c->used && !c->tx_open && !c->rx_open) {
    memset(&drg_mem[DRG_CHAN_RING_BASE + (uint32_t)slot * DRG_CHAN_MAX_CAP * 4u],
           0, (size_t)DRG_CHAN_MAX_CAP * 4u);
    c->used = 0;
    c->cap = 0;
    c->head = 0;
    c->count = 0;
    c->gen++;
  }
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_alloc_slot(int32_t cap, int32_t *out_tx,
                                                           int32_t *out_rx) {
  int32_t i;
  if (cap < 1 || cap > (int32_t)DRG_CHAN_MAX_CAP) {
    return DRG_AC_INVALID_ARG;
  }
  for (i = 0; i < (int32_t)DRG_CHAN_MAX_HANDLES; i++) {
    if (!drg_actor_state_g.chans[i].used) {
      drg_chan_slot *c = &drg_actor_state_g.chans[i];
      c->used = 1;
      c->cap = cap;
      c->head = 0;
      c->count = 0;
      c->tx_open = 1;
      c->rx_open = 1;
      c->stride = 4;
      memset(&drg_mem[DRG_CHAN_RING_BASE + (uint32_t)i * DRG_CHAN_MAX_CAP * 4u],
             0, (size_t)DRG_CHAN_MAX_CAP * 4u);
      *out_tx = drg_chan_make_tx(i, c->gen);
      *out_rx = drg_chan_make_rx(i, c->gen);
      return DRG_AC_OK;
    }
  }
  return DRG_AC_RESOURCE_LIMIT;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_new(int32_t cap, int32_t tx_ptr, int32_t rx_ptr) {
  int32_t rc;
  int32_t tx = 0;
  int32_t rx = 0;
  drg_actor_init();
  rc = drg_actor_check_ptr(tx_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  rc = drg_actor_check_ptr(rx_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(tx_ptr, 0);
  drg_actor_write_i32(rx_ptr, 0);
  rc = drg_chan_alloc_slot(cap, &tx, &rx);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(tx_ptr, tx);
  drg_actor_write_i32(rx_ptr, rx);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_send_nonblock(int32_t tx, int32_t payload_ptr) {
  int32_t slot;
  int32_t rc;
  drg_chan_slot *c;
  int32_t val;
  uint32_t ring_idx;
  uint32_t addr;
  drg_actor_init();
  slot = drg_chan_lookup_tx(tx);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  rc = drg_actor_check_ptr(payload_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  c = &drg_actor_state_g.chans[slot];
  if (!c->tx_open || !c->rx_open) {
    return DRG_AC_CLOSED;
  }
  if (c->count >= c->cap) {
    return DRG_AC_AGAIN;
  }
  val = drg_actor_read_i32(payload_ptr);
  ring_idx = (uint32_t)((c->head + c->count) % c->cap);
  addr = DRG_CHAN_RING_BASE + (uint32_t)slot * DRG_CHAN_MAX_CAP * 4u + ring_idx * 4u;
  memcpy(&drg_mem[addr], &val, 4u);
  c->count++;
  drg_actor_trace_rec_push(DRG_EV_SEND, drg_actor_state_g.current_actor, 1, val);
  drg_actor_wake_matching(DRG_WAIT_RECV, slot, DRG_AC_OK);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_send(int32_t tx, int32_t payload_ptr) {
  int32_t rc = drg_chan_send_nonblock(tx, payload_ptr);
  if (rc == DRG_AC_AGAIN) {
    return DRG_AC_DEADLOCK;
  }
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_try_send(int32_t tx, int32_t payload_ptr,
                                                         int32_t outcome_ptr) {
  int32_t rc;
  drg_actor_init();
  rc = drg_actor_check_ptr(outcome_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(outcome_ptr, 0);
  rc = drg_chan_send_nonblock(tx, payload_ptr);
  if (rc == DRG_AC_AGAIN) {
    return DRG_AC_FULL;
  }
  if (rc == DRG_AC_OK) {
    drg_actor_write_i32(outcome_ptr, 1);
  }
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_recv_nonblock(int32_t rx, int32_t out_ptr) {
  int32_t slot;
  int32_t rc;
  drg_chan_slot *c;
  uint32_t addr;
  int32_t val = 0;
  drg_actor_init();
  slot = drg_chan_lookup_rx(rx);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  rc = drg_actor_check_ptr(out_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  c = &drg_actor_state_g.chans[slot];
  if (c->count > 0) {
    addr = DRG_CHAN_RING_BASE + (uint32_t)slot * DRG_CHAN_MAX_CAP * 4u + (uint32_t)c->head * 4u;
    memcpy(&val, &drg_mem[addr], 4u);
    memset(&drg_mem[addr], 0, 4u);
    c->head = (c->head + 1) % c->cap;
    c->count--;
    drg_actor_write_i32(out_ptr, val);
    drg_actor_trace_rec_push(DRG_EV_RECV, drg_actor_state_g.current_actor, 1, val);
    drg_actor_wake_matching(DRG_WAIT_SEND, slot, DRG_AC_OK);
    return DRG_AC_OK;
  }
  drg_actor_write_i32(out_ptr, 0);
  if (!c->tx_open || !c->rx_open) {
    return DRG_AC_CLOSED;
  }
  return DRG_AC_AGAIN;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_recv(int32_t rx, int32_t out_ptr) {
  int32_t rc = drg_chan_recv_nonblock(rx, out_ptr);
  if (rc == DRG_AC_AGAIN) {
    return DRG_AC_DEADLOCK;
  }
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_try_recv(int32_t rx, int32_t out_ptr,
                                                         int32_t outcome_ptr) {
  int32_t rc;
  drg_actor_init();
  rc = drg_actor_check_ptr(outcome_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(outcome_ptr, 0);
  rc = drg_chan_recv_nonblock(rx, out_ptr);
  if (rc == DRG_AC_AGAIN) {
    return DRG_AC_EMPTY;
  }
  if (rc == DRG_AC_OK) {
    drg_actor_write_i32(outcome_ptr, 1);
  }
  return rc;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_close_tx(int32_t tx) {
  int32_t slot;
  drg_chan_slot *c;
  drg_actor_init();
  slot = drg_chan_lookup_tx(tx);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  c = &drg_actor_state_g.chans[slot];
  if (!c->tx_open) {
    return DRG_AC_CLOSED;
  }
  c->tx_open = 0;
  drg_actor_trace_rec_push(DRG_EV_CLOSE, drg_actor_state_g.current_actor, 1, tx);
  drg_actor_wake_matching(DRG_WAIT_RECV, slot, DRG_AC_CLOSED);
  drg_chan_release_if_closed(slot);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_close_rx(int32_t rx) {
  int32_t slot;
  drg_chan_slot *c;
  drg_actor_init();
  slot = drg_chan_lookup_rx(rx);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  c = &drg_actor_state_g.chans[slot];
  if (!c->rx_open) {
    return DRG_AC_CLOSED;
  }
  c->rx_open = 0;
  drg_actor_trace_rec_push(DRG_EV_CLOSE, drg_actor_state_g.current_actor, 1, rx);
  drg_actor_wake_matching(DRG_WAIT_SEND, slot, DRG_AC_CLOSED);
  drg_chan_release_if_closed(slot);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_chan_len(int32_t rx, int32_t res_ptr) {
  int32_t slot;
  int32_t rc;
  drg_actor_init();
  rc = drg_actor_check_ptr(res_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(res_ptr, 0);
  slot = drg_chan_lookup_rx(rx);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  drg_actor_write_i32(res_ptr, drg_actor_state_g.chans[slot].count);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_spawn(int32_t entry, int32_t cap,
                                                       int32_t arg_ptr, int32_t res_ptr) {
  int32_t rc;
  int32_t i;
  int32_t slot = -1;
  int32_t mbox_tx = 0;
  int32_t mbox_rx = 0;
  int32_t arg_val;
  int32_t handle;
  uint32_t base;
  drg_actor_slot *a;
  drg_actor_init();
  rc = drg_actor_check_ptr(res_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(res_ptr, 0);
  rc = drg_actor_check_ptr(arg_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  if (entry < 0 || entry >= drg_actor_state_g.entry_count) {
    return DRG_AC_INVALID_ARG;
  }
  if (cap < 1 || cap > (int32_t)DRG_CHAN_MAX_CAP) {
    return DRG_AC_INVALID_ARG;
  }
  for (i = 0; i < (int32_t)DRG_ACTOR_MAX_HANDLES; i++) {
    if (!drg_actor_state_g.actors[i].used) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    return DRG_AC_RESOURCE_LIMIT;
  }
  rc = drg_chan_alloc_slot(cap, &mbox_tx, &mbox_rx);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  arg_val = drg_actor_read_i32(arg_ptr);
  base = drg_actor_arena_base_of_slot(slot);
  memset(&drg_mem[base], 0, DRG_ACTOR_ARENA_SIZE);
  drg_actor_write_i32((int32_t)base, mbox_rx);
  a = &drg_actor_state_g.actors[slot];
  a->used = 1;
  a->state = DRG_ACT_READY;
  a->entry = entry;
  a->arg = arg_val;
  a->result = 0;
  a->mbox_tx = mbox_tx;
  a->mbox_rx = mbox_rx;
  a->stop_req = 0;
  a->pc = 0;
  a->wait_kind = DRG_WAIT_NONE;
  a->wait_target = 0;
  a->wait_ptr = 0;
  a->wake_status = DRG_AC_OK;
  a->heap_ptr = 8;
  a->quantum_left = drg_actor_state_g.quantum;
  handle = drg_actor_make_handle(slot, a->gen);
  drg_actor_rq_push(handle);
  drg_actor_write_i32(res_ptr, handle);
  drg_actor_trace_rec_push(DRG_EV_SPAWN, handle, 1, entry);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_self(int32_t res_ptr) {
  int32_t rc;
  drg_actor_init();
  rc = drg_actor_check_ptr(res_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(res_ptr, drg_actor_state_g.current_actor);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_stop(int32_t handle) {
  int32_t slot;
  drg_actor_slot *a;
  drg_actor_init();
  slot = drg_actor_lookup_slot(handle);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  a = &drg_actor_state_g.actors[slot];
  if (a->state == DRG_ACT_TERMINAL) {
    return DRG_AC_OK;
  }
  a->stop_req = 1;
  drg_actor_trace_rec_push(DRG_EV_STOP, handle, 0, 0);
  if (a->state == DRG_ACT_BLOCKED) {
    a->state = DRG_ACT_READY;
    a->wake_status = DRG_AC_STOPPED;
    drg_actor_rq_push(handle);
    drg_actor_trace_rec_push(DRG_EV_WAKE, handle, 0, 0);
  }
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_yield(void) {
  drg_actor_init();
  drg_actor_trace_rec_push(DRG_EV_YIELD, drg_actor_state_g.current_actor, 0, 0);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_sched_fuel(int32_t res_ptr) {
  int32_t rc;
  drg_actor_init();
  rc = drg_actor_check_ptr(res_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(res_ptr, drg_actor_state_g.fuel);
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline void drg_actor_finish(int32_t slot, int32_t handle,
                                                     int32_t result, int32_t ev) {
  drg_actor_slot *a = &drg_actor_state_g.actors[slot];
  uint32_t base = drg_actor_arena_base_of_slot(slot);
  a->state = DRG_ACT_TERMINAL;
  a->result = result;
  a->wait_kind = DRG_WAIT_NONE;
  if (a->mbox_tx > 0) {
    (void)drg_chan_close_tx(a->mbox_tx);
    a->mbox_tx = 0;
  }
  if (a->mbox_rx > 0) {
    (void)drg_chan_close_rx(a->mbox_rx);
    a->mbox_rx = 0;
  }
  memset(&drg_mem[base], 0, DRG_ACTOR_ARENA_SIZE);
  drg_actor_trace_rec_push(ev, handle, 1, result);
  drg_actor_wake_matching(DRG_WAIT_JOIN, handle, DRG_AC_OK);
  drg_actor_state_g.rq_dirty = 1;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_run_scheduler(int32_t target_handle) {
  int32_t target_slot = drg_actor_lookup_slot(target_handle);
  if (target_slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  while (drg_actor_state_g.actors[target_slot].state != DRG_ACT_TERMINAL) {
    int32_t h;
    int32_t slot;
    drg_actor_slot *a;
    int32_t rc;
    if (drg_actor_state_g.rq_len <= 0) {
      int32_t i;
      int32_t mask = 0;
      for (i = 0; i < (int32_t)DRG_ACTOR_MAX_HANDLES; i++) {
        if (drg_actor_state_g.actors[i].used &&
            drg_actor_state_g.actors[i].state == DRG_ACT_BLOCKED) {
          mask |= (1 << i);
        }
      }
      drg_actor_state_g.deadlock_mask = mask;
      drg_actor_state_g.last_err = DRG_AC_DEADLOCK;
      drg_actor_trace_rec_push(DRG_EV_QUIET, 0, 1, mask);
      return DRG_AC_DEADLOCK;
    }
    if (drg_actor_state_g.fuel <= 0) {
      drg_actor_state_g.last_err = DRG_AC_FUEL_EXHAUSTED;
      return DRG_AC_FUEL_EXHAUSTED;
    }
    h = drg_actor_rq_pop();
    slot = drg_actor_lookup_slot(h);
    if (slot < 0) {
      continue;
    }
    a = &drg_actor_state_g.actors[slot];
    if (a->state == DRG_ACT_TERMINAL) {
      continue;
    }
    if (a->stop_req) {
      drg_actor_state_g.step++;
      drg_actor_state_g.fuel--;
      drg_actor_finish(slot, h, DRG_AC_STOPPED, DRG_EV_TERM);
      continue;
    }
    drg_actor_state_g.step++;
    drg_actor_state_g.fuel--;
    drg_actor_state_g.current_actor = h;
    a->state = DRG_ACT_READY;
    drg_actor_trace_rec_push(DRG_EV_RUN, h, 1, a->entry);
    rc = (drg_actor_step_fn != NULL) ? drg_actor_step_fn(a) : DRG_STEP_DONE;
    drg_actor_state_g.current_actor = 0;
    if (a->stop_req && rc != DRG_STEP_DONE && rc != DRG_STEP_TRAP) {
      drg_actor_finish(slot, h, DRG_AC_STOPPED, DRG_EV_TERM);
    } else if (rc == DRG_STEP_DONE) {
      drg_actor_finish(slot, h, a->result, DRG_EV_TERM);
    } else if (rc == DRG_STEP_YIELD) {
      a->state = DRG_ACT_READY;
      drg_actor_rq_push(h);
      drg_actor_trace_rec_push(DRG_EV_YIELD, h, 0, 0);
    } else if (rc == DRG_STEP_BLOCKED) {
      a->state = DRG_ACT_BLOCKED;
      drg_actor_state_g.rq_dirty = 1;
      drg_actor_trace_rec_push(DRG_EV_BLOCK, h, 1, a->wait_target);
    } else if (rc == DRG_STEP_STOPPED) {
      drg_actor_finish(slot, h, DRG_AC_STOPPED, DRG_EV_TERM);
    } else {
      drg_actor_finish(slot, h, -1, DRG_EV_TRAP);
    }
  }
  return DRG_AC_OK;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_join_nonblock(int32_t handle, int32_t res_ptr) {
  int32_t rc;
  int32_t slot;
  drg_actor_init();
  rc = drg_actor_check_ptr(res_ptr, 4u);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  drg_actor_write_i32(res_ptr, 0);
  slot = drg_actor_lookup_slot(handle);
  if (slot < 0) {
    return DRG_AC_BAD_HANDLE;
  }
  if (drg_actor_state_g.actors[slot].state == DRG_ACT_TERMINAL) {
    drg_actor_write_i32(res_ptr, drg_actor_state_g.actors[slot].result);
    return DRG_AC_OK;
  }
  return DRG_AC_AGAIN;
}

DRG_MAYBE_UNUSED static inline int32_t drg_actor_join(int32_t handle, int32_t res_ptr) {
  int32_t rc = drg_actor_join_nonblock(handle, res_ptr);
  if (rc == DRG_AC_OK) {
    return DRG_AC_OK;
  }
  if (rc != DRG_AC_AGAIN) {
    return rc;
  }
  if (drg_actor_state_g.current_actor != 0) {
    return DRG_AC_DEADLOCK;
  }
  rc = drg_actor_run_scheduler(handle);
  if (rc != DRG_AC_OK) {
    return rc;
  }
  return drg_actor_join_nonblock(handle, res_ptr);
}

#endif /* DROGEN_RT_H */
