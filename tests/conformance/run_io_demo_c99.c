/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Execute the emitted C99 build of examples/io_demo.drg end-to-end.
 *
 * Build with -DDRG_UNIT=<quoted path of the emitted io_demo.c>. The emitted unit declares
 * its functions static, so the harness includes the unit directly instead of linking it,
 * and calls the generated functions by their emitted drg_fn_ names.
 *
 * With no arguments the harness writes the exact output lines of the four exported
 * functions, one per line:
 *
 *   hello(0)         hello
 *   world(0)         cafe-acute, five UTF-8 bytes
 *   numbers(42)      42, 3.500000, done
 *   numbers(-1)      -1, -2.250000, done
 *   numbers(2^53+1)  9007199254740993, 1.500000, done
 *   numbers(INT64_MIN) -9223372036854775808, 0.500000, done
 *
 * The CI step compares that output byte for byte with the output
 * tests/conformance/run_io_demo_wasm.mjs asserts on the WebAssembly backend, so both
 * backends are pinned to the same deterministic rendering of issue #74.
 *
 * With two arguments, exit <code>, the harness calls the exported exit-demo function so
 * the host process terminates with that exact exit code, which the CI step observes.
 */

#include "drogen_rt.h"

#include DRG_UNIT

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
  if (argc >= 3 && strcmp(argv[1], "exit") == 0) {
    int32_t code = (int32_t)atoi(argv[2]);
    drg_fn_exit_x002ddemo(code);
    return 0;
  }
  drg_fn_hello(0);
  drg_fn_world(0);
  drg_fn_numbers((int64_t)42, 3.5);
  drg_fn_numbers((int64_t)-1, -2.25);
  drg_fn_numbers((int64_t)9007199254740993LL, 1.5);
  drg_fn_numbers((int64_t)INT64_MIN, 0.5);
  return 0;
}
