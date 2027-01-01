/* SPDX-License-Identifier: AGPL-3.0-or-later */

/* Round-trip test of the drogen --target c-lib exporter (#183, docs/BINDGEN.md 6.3).
 *
 * Build with -DDRG_LIB_HEADER="<quoted path of the generated header>". The header is
 * included twice and never wrapped in an extern "C" of this file, so the test proves both
 * the extern "C" wrapper of docs/BINDGEN.md section 4.2 and its include guard. The
 * exported functions are called through the drg_fn_ symbols the header declares, and
 * every result is compared with the value the same module returns under
 * drogen run --target wasm.
 */

#include DRG_LIB_HEADER
#include DRG_LIB_HEADER

#include <cstdio>

static int drg_checks = 0;
static int drg_failures = 0;

static void drg_check(const char *label, int actual, int expected) {
  drg_checks += 1;
  if (actual != expected) {
    std::fprintf(stderr, "FAIL: %s: expected %d, got %d\n", label, expected, actual);
    drg_failures += 1;
  }
}

int main() {
  drg_check("mix(2, 3)", drg_fn_mix(2, 3), 5);
  drg_check("bump(41)", drg_fn_bump(41), 42);
  if (drg_failures != 0) {
    std::fprintf(stderr, "c-lib C++ round trip: %d of %d checks failed\n",
                 drg_failures, drg_checks);
    return 1;
  }
  std::printf("c-lib C++ round trip passed: %d checks\n", drg_checks);
  return 0;
}
