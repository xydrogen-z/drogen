/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of tests/conformance/fs_io/fs_io_demo.drg end-to-end
 * under strict -std=c99 -Wall -Wextra -Werror (issue #184, docs/FS_IO.md).
 *
 * Build with:
 *   gcc -std=c99 -Wall -Wextra -Werror -Iinclude \
 *     -DDRG_UNIT='"/tmp/fs_io_demo.c"' \
 *     tests/conformance/fs_io/run_fs_io_c99.c -o /tmp/run_fs_io_c99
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

static int32_t drg_read_i32_le(int32_t ptr) {
  uint32_t u = (uint32_t)drg_mem[(size_t)ptr + 0u] |
               ((uint32_t)drg_mem[(size_t)ptr + 1u] << 8) |
               ((uint32_t)drg_mem[(size_t)ptr + 2u] << 16) |
               ((uint32_t)drg_mem[(size_t)ptr + 3u] << 24);
  return (int32_t)u;
}

static int32_t drg_put_str(int32_t addr, const char *s) {
  size_t len = strlen(s);
  size_t i;
  for (i = 0; i < len; i += 1u) {
    drg_fn_mem_x002dput_x002dbyte(addr + (int32_t)i, (uint32_t)(uint8_t)s[i]);
  }
  return (int32_t)len;
}

static int cmp_str(const void *a, const void *b) {
  const char *sa = *(const char *const *)a;
  const char *sb = *(const char *const *)b;
  return strcmp(sa, sb);
}

int main(void) {
  const char *root = "drg_fs_io_test_root";
  const char *stream_file = "drg_fs_io_test_root/stream.txt";
  const char *append_file = "drg_fs_io_test_root/append.txt";
  const char *rename_dst = "drg_fs_io_test_root/renamed.txt";
  const char *sub_dir = "drg_fs_io_test_root/sub";
  const char *sub_file = "drg_fs_io_test_root/sub/item.txt";
  const char *missing = "drg_fs_io_test_root/does_not_exist";
  int32_t p_root = drg_fn_mem_x002dalloc(128);
  int32_t p_a = drg_fn_mem_x002dalloc(128);
  int32_t p_b = drg_fn_mem_x002dalloc(128);
  int32_t res = drg_fn_mem_x002dalloc(32);
  int32_t buf = drg_fn_mem_x002dalloc(256);
  int32_t l_root;
  int32_t l_a;
  int32_t l_b;
  int32_t h;
  int32_t h_stale;
  int32_t h_reused;
  int32_t dh;
  int32_t err;
  int32_t n;
  int32_t handles[DRG_FS_MAX_HANDLES];
  int open_count = 0;
  int i;
  char names_storage[8][64];
  char *names[8];
  int name_count = 0;

  /* Clean up any stale directory from a previous interrupted run. */
  l_root = drg_put_str(p_root, root);
  drg_fn_op_x002dremove(p_root, l_root, DRG_FS_RM_RECURSIVE);

  /* mkdir root */
  DRG_CHECK_I32(drg_fn_op_x002dmkdir(p_root, l_root, 7), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dmkdir(p_root, l_root, 7), DRG_IO_EXISTS);

  /* First handle allocated by fs-open must be 4. */
  l_a = drg_put_str(p_a, stream_file);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, l_a,
                                    DRG_FS_O_READ | DRG_FS_O_WRITE |
                                    DRG_FS_O_CREATE | DRG_FS_O_TRUNCATE,
                                    res),
                DRG_IO_OK);
  h = drg_read_i32_le(res);
  DRG_CHECK_I32(h, 4);
  DRG_CHECK_I32(drg_fn_op_x002dclose(h), DRG_IO_OK);
  /* Double close and stale handle must report DRG_IO_BADF. */
  DRG_CHECK_I32(drg_fn_op_x002dclose(h), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dread(h, buf, 8, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_read_i32_le(res), 0);

  /* Re-opening reuses slot 4 with bumped generation; old word stays invalid. */
  h_stale = h;
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, l_a, DRG_FS_O_READ, res), DRG_IO_OK);
  h_reused = drg_read_i32_le(res);
  drg_test_assertions += 1;
  if (h_reused == h_stale) {
    fprintf(stderr, "FAIL: reused handle kept stale word %d\n", (int)h_reused);
    drg_test_failures += 1;
  }
  DRG_CHECK_I32(drg_fn_op_x002dread(h_stale, buf, 8, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dclose(h_reused), DRG_IO_OK);

  /* End-to-end streaming demo from generated Drogen code: 597 = 5*100 + 'a'. */
  DRG_CHECK_I32(drg_fn_stream_x002ddemo(p_a, l_a), 597);

  /* Seek tests: SET, CUR, END, negative -> DRG_IO_RANGE. */
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, l_a, DRG_FS_O_READ, res), DRG_IO_OK);
  h = drg_read_i32_le(res);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 2, DRG_FS_SEEK_SET, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 2);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 1, DRG_FS_SEEK_CUR, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 3);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 0, DRG_FS_SEEK_END, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 5);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, -10, DRG_FS_SEEK_SET, res), DRG_IO_RANGE);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 0, 99, res), DRG_IO_INVAL);
  DRG_CHECK_I32(drg_fn_op_x002dread(h, buf, 16, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 0);
  DRG_CHECK_I32(drg_fn_op_x002dflush(h), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dclose(h), DRG_IO_OK);

  /* Append mode writes at EOF regardless of seek position. */
  l_b = drg_put_str(p_b, append_file);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b,
                                    DRG_FS_O_READ | DRG_FS_O_WRITE |
                                    DRG_FS_O_CREATE | DRG_FS_O_TRUNCATE |
                                    DRG_FS_O_APPEND,
                                    res),
                DRG_IO_OK);
  h = drg_read_i32_le(res);
  n = drg_put_str(buf, "ab");
  DRG_CHECK_I32(drg_fn_op_x002dwrite(h, buf, n, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 2);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 0, DRG_FS_SEEK_SET, res), DRG_IO_OK);
  n = drg_put_str(buf, "cd");
  DRG_CHECK_I32(drg_fn_op_x002dwrite(h, buf, n, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 2);
  DRG_CHECK_I32(drg_fn_op_x002dseek(h, 0, DRG_FS_SEEK_SET, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dread(h, buf, 16, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res), 4);
  DRG_CHECK_I32(memcmp(&drg_mem[(size_t)buf], "abcd", 4u), 0);
  DRG_CHECK_I32(drg_fn_op_x002dclose(h), DRG_IO_OK);

  /* Stat on file and directory. */
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_b, l_b, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res + 0), DRG_FS_KIND_FILE);
  DRG_CHECK_I32(drg_read_i32_le(res + 4), 4);
  DRG_CHECK_I32(drg_read_i32_le(res + 8), 0);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_root, l_root, res), DRG_IO_OK);
  DRG_CHECK_I32(drg_read_i32_le(res + 0), DRG_FS_KIND_DIR);

  /* Create subdir + file, verify readdir skips . and .., and io-range retry works. */
  l_a = drg_put_str(p_a, sub_dir);
  DRG_CHECK_I32(drg_fn_op_x002dmkdir(p_a, l_a, 7), DRG_IO_OK);
  l_a = drg_put_str(p_a, sub_file);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, l_a,
                                    DRG_FS_O_WRITE | DRG_FS_O_CREATE |
                                    DRG_FS_O_EXCLUSIVE,
                                    res),
                DRG_IO_OK);
  h = drg_read_i32_le(res);
  DRG_CHECK_I32(drg_fn_op_x002dclose(h), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, l_a,
                                    DRG_FS_O_WRITE | DRG_FS_O_CREATE |
                                    DRG_FS_O_EXCLUSIVE,
                                    res),
                DRG_IO_EXISTS);

  DRG_CHECK_I32(drg_fn_op_x002dopen(p_root, l_root,
                                    DRG_FS_O_READ | DRG_FS_O_DIRECTORY, res),
                DRG_IO_OK);
  dh = drg_read_i32_le(res);
  DRG_CHECK_I32(drg_fn_op_x002dread(dh, buf, 4, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dwrite(dh, buf, 4, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dseek(dh, 0, 0, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dflush(dh), DRG_IO_BADF);
  /* Tiny buffer returns DRG_IO_RANGE without consuming entry. */
  DRG_CHECK_I32(drg_fn_op_x002dreaddir(dh, buf, 1, res), DRG_IO_RANGE);
  DRG_CHECK_I32(drg_read_i32_le(res), 0);
  while (1) {
    err = drg_fn_op_x002dreaddir(dh, buf, 63, res);
    DRG_CHECK_I32(err, DRG_IO_OK);
    n = drg_read_i32_le(res);
    if (n == 0) {
      break;
    }
    if (name_count < 8) {
      memcpy(names_storage[name_count], &drg_mem[(size_t)buf], (size_t)n);
      names_storage[name_count][n] = '\0';
      names[name_count] = names_storage[name_count];
      name_count += 1;
    }
  }
  DRG_CHECK_I32(drg_fn_op_x002dclose(dh), DRG_IO_OK);
  DRG_CHECK_I32(name_count, 3);
  if (name_count == 3) {
    qsort(names, (size_t)name_count, sizeof(char *), cmp_str);
    DRG_CHECK_I32(strcmp(names[0], "append.txt"), 0);
    DRG_CHECK_I32(strcmp(names[1], "stream.txt"), 0);
    DRG_CHECK_I32(strcmp(names[2], "sub"), 0);
  }

  /* Rename file -> renamed.txt; rename over existing dir -> DRG_IO_EXISTS. */
  l_a = drg_put_str(p_a, append_file);
  l_b = drg_put_str(p_b, rename_dst);
  DRG_CHECK_I32(drg_fn_op_x002drename(p_a, l_a, p_b, l_b), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_a, l_a, res), DRG_IO_NOTFOUND);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_b, l_b, res), DRG_IO_OK);
  l_a = drg_put_str(p_a, sub_dir);
  DRG_CHECK_I32(drg_fn_op_x002drename(p_b, l_b, p_a, l_a), DRG_IO_EXISTS);
  l_a = drg_put_str(p_a, missing);
  DRG_CHECK_I32(drg_fn_op_x002drename(p_a, l_a, p_b, l_b), DRG_IO_NOTFOUND);

  /* Non-empty remove without recursive fails with DRG_IO_NOTEMPTY. */
  l_a = drg_put_str(p_a, sub_dir);
  DRG_CHECK_I32(drg_fn_op_x002dremove(p_a, l_a, DRG_FS_RM_FILE), DRG_IO_NOTEMPTY);
  DRG_CHECK_I32(drg_fn_op_x002dremove(p_a, l_a, 99), DRG_IO_INVAL);

  /* Standard streams. */
  DRG_CHECK_I32(drg_fn_op_x002dflush(DRG_FS_STDIN), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dflush(DRG_FS_STDOUT), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dflush(DRG_FS_STDERR), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dclose(DRG_FS_STDIN), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dclose(DRG_FS_STDOUT), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dclose(DRG_FS_STDERR), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dread(DRG_FS_STDOUT, buf, 4, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dwrite(DRG_FS_STDIN, buf, 4, res), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dseek(DRG_FS_STDIN, 0, DRG_FS_SEEK_SET, res), DRG_IO_RANGE);
  n = drg_put_str(buf, "");
  DRG_CHECK_I32(drg_fn_op_x002dwrite(DRG_FS_STDOUT, buf, n, res), DRG_IO_OK);

  /* Invalid handles, flags, OOB, empty path, embedded NUL, nametoolong. */
  DRG_CHECK_I32(drg_fn_op_x002dclose(0), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dclose(-5), DRG_IO_BADF);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b, 0, res), DRG_IO_INVAL);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b, DRG_FS_O_READ | DRG_FS_O_TRUNCATE, res),
                DRG_IO_INVAL);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b, DRG_FS_O_WRITE | DRG_FS_O_EXCLUSIVE, res),
                DRG_IO_INVAL);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, 0, DRG_FS_O_READ, res), DRG_IO_INVAL);
  drg_fn_mem_x002dput_x002dbyte(p_a, (uint32_t)'a');
  drg_fn_mem_x002dput_x002dbyte(p_a + 1, 0u);
  drg_fn_mem_x002dput_x002dbyte(p_a + 2, (uint32_t)'b');
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_a, 3, DRG_FS_O_READ, res), DRG_IO_INVAL);
  DRG_CHECK_I32(drg_fn_op_x002dopen(-1, 4, DRG_FS_O_READ, res), DRG_IO_OOB);
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b, DRG_FS_O_READ, (int32_t)drg_mem_bytes()),
                DRG_IO_OOB);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_b, l_b, (int32_t)drg_mem_bytes() - 8), DRG_IO_OOB);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_b, DRG_HOST_PATH_MAX + 1, res), DRG_IO_NAMETOOLONG);

  /* Exhaust handle table -> DRG_IO_TOOMANY. */
  for (i = 0; i < (int)(DRG_FS_MAX_HANDLES - DRG_FS_FIRST_HANDLE); i += 1) {
    err = drg_fn_op_x002dopen(p_b, l_b, DRG_FS_O_READ, res);
    DRG_CHECK_I32(err, DRG_IO_OK);
    handles[open_count] = drg_read_i32_le(res);
    open_count += 1;
  }
  DRG_CHECK_I32(drg_fn_op_x002dopen(p_b, l_b, DRG_FS_O_READ, res), DRG_IO_TOOMANY);
  DRG_CHECK_I32(drg_read_i32_le(res), 0);
  for (i = 0; i < open_count; i += 1) {
    DRG_CHECK_I32(drg_fn_op_x002dclose(handles[i]), DRG_IO_OK);
  }

  /* Recursive cleanup of root directory. */
  DRG_CHECK_I32(drg_fn_op_x002dremove(p_root, l_root, DRG_FS_RM_RECURSIVE), DRG_IO_OK);
  DRG_CHECK_I32(drg_fn_op_x002dstat(p_root, l_root, res), DRG_IO_NOTFOUND);

  if (drg_test_failures != 0) {
    fprintf(stderr, "C99 fs_io conformance tests failed: %d of %d assertions\n",
            drg_test_failures, drg_test_assertions);
    return 1;
  }
  printf("C99 fs_io conformance tests passed: %d assertions\n", drg_test_assertions);
  return 0;
}
