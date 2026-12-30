# SPDX-License-Identifier: AGPL-3.0-or-later
"""Incremental build cache benchmark for the drogen command line driver (#110).

For every Drogen source in the sample set the script measures two builds of the same
file with the same target:

  cold  the first build, which fills a fresh cache directory
  warm  the second build, which the cache serves without re-emitting the artifact

Every cold and every warm artifact is hashed with SHA-256 and the digests must agree,
so a cache hit is byte identical to the build it replaces.

Usage:
  python scripts/bench_cache.py [--drogen PATH] [--targets wasm,c,wat]
                                [--cold-repeats N] [--warm-repeats N]

The script exits with status 0 when every build succeeded and every pair of artifacts
was byte identical, and with status 1 otherwise.
"""

import argparse
import hashlib
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SOURCES = [
    "examples/math_utils.drg",
    "examples/loops.drg",
    "examples/crc32.drg",
    "examples/mini_vm.drg",
    "stdlib/core.drg",
    "stdlib/math.drg",
]

DEFAULT_TARGETS = ["wasm"]

# how long one build may take before the harness gives up on it, in seconds
BUILD_TIMEOUT = 600


def default_drogen(repo_root):
    """The standalone drogen image to benchmark, preferring the platform binary name."""
    for name in ("build/drogen.exe", "build/drogen"):
        candidate = repo_root / name
        if candidate.is_file():
            return candidate
    return repo_root / "build" / ("drogen.exe" if os.name == "nt" else "drogen")


def sha256_file(path):
    """The lower case hex SHA-256 digest of the bytes of PATH."""
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def run_build(drogen, source, target, output, cache_dir):
    """Build SOURCE for TARGET into OUTPUT with CACHE_DIR and return the wall time in ms."""
    command = [
        str(drogen),
        "build",
        str(source),
        "--target",
        target,
        "-o",
        str(output),
        "--cache-dir",
        str(cache_dir),
    ]
    started = time.perf_counter()
    completed = subprocess.run(
        command,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=BUILD_TIMEOUT,
        check=False,
    )
    elapsed_ms = (time.perf_counter() - started) * 1000.0
    if completed.returncode != 0:
        raise RuntimeError(
            "build of {} for {} failed with exit code {}: {}".format(
                source,
                target,
                completed.returncode,
                completed.stderr.decode("utf-8", "replace").strip(),
            )
        )
    if not output.is_file():
        raise RuntimeError(
            "build of {} for {} wrote no artifact at {}".format(source, target, output)
        )
    return elapsed_ms


def bench_one(drogen, repo_root, source, target, cold_repeats, warm_repeats, work_dir):
    """Measure COLD_REPEATS cold builds and WARM_REPEATS warm builds of SOURCE.

    Every cold build starts from an empty cache directory of its own, so each one really
    is a miss. The warm builds then run against the cache directory of the last cold
    build. Both timings are medians, which keeps one noisy sample from deciding a row.

    Returns a record dict with the timings, both digests, and whether they agree.
    """
    stem = Path(source).stem
    cold_samples = []
    cold_output = work_dir / "cold-{}-{}.out".format(stem, target)
    cache_dir = None
    for index in range(cold_repeats):
        cache_dir = work_dir / "cache-{}-{}-{}".format(stem, target, index)
        if cache_dir.exists():
            shutil.rmtree(cache_dir)
        if cold_output.exists():
            cold_output.unlink()
        cold_samples.append(
            run_build(drogen, repo_root / source, target, cold_output, cache_dir)
        )
    cold_digest = sha256_file(cold_output)

    warm_output = work_dir / "warm-{}-{}.out".format(stem, target)
    warm_samples = []
    for _ in range(warm_repeats):
        if warm_output.exists():
            warm_output.unlink()
        warm_samples.append(
            run_build(drogen, repo_root / source, target, warm_output, cache_dir)
        )
    warm_digest = sha256_file(warm_output)

    cold_ms = statistics.median(cold_samples)
    warm_ms = statistics.median(warm_samples)
    return {
        "source": source,
        "target": target,
        "cold_ms": cold_ms,
        "warm_ms": warm_ms,
        "cold_digest": cold_digest,
        "warm_digest": warm_digest,
        "identical": cold_digest == warm_digest,
        "speedup": (cold_ms / warm_ms) if warm_ms > 0 else float("inf"),
    }


def print_table(records):
    """Write the benchmark table to the standard output."""
    header = "{:<28} {:<7} {:>10} {:>10} {:>9}  {:<16} {}".format(
        "source", "target", "cold ms", "warm ms", "speedup", "sha256 (first 16)", "bytes"
    )
    print(header)
    print("-" * len(header))
    for record in records:
        print(
            "{:<28} {:<7} {:>10.1f} {:>10.1f} {:>8.2f}x  {:<16} {}".format(
                record["source"],
                record["target"],
                record["cold_ms"],
                record["warm_ms"],
                record["speedup"],
                record["cold_digest"][:16],
                "identical" if record["identical"] else "MISMATCH",
            )
        )


def print_summary(records):
    """Write the aggregate speedup of the run to the standard output."""
    total_cold = sum(record["cold_ms"] for record in records)
    total_warm = sum(record["warm_ms"] for record in records)
    overall = (total_cold / total_warm) if total_warm > 0 else float("inf")
    print("")
    print(
        "total: {:.1f} ms cold, {:.1f} ms warm, {:.2f}x overall".format(
            total_cold, total_warm, overall
        )
    )
    mismatched = [record for record in records if not record["identical"]]
    if mismatched:
        print("byte identity: FAILED for {} build(s)".format(len(mismatched)))
        for record in mismatched:
            print(
                "  {} [{}]: cold {} warm {}".format(
                    record["source"],
                    record["target"],
                    record["cold_digest"],
                    record["warm_digest"],
                )
            )
    else:
        print(
            "byte identity: every cold and warm artifact pair is identical "
            "({} of {})".format(len(records), len(records))
        )
    return len(mismatched) == 0


def main(argv=None):
    repo_root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        description="Measure cold and warm drogen build latency and verify byte identity."
    )
    parser.add_argument(
        "--drogen",
        default=None,
        help="path to the standalone drogen image (default: build/drogen)",
    )
    parser.add_argument(
        "--targets",
        default=",".join(DEFAULT_TARGETS),
        help="comma separated backend targets (default: wasm)",
    )
    parser.add_argument(
        "--cold-repeats",
        type=int,
        default=3,
        help="how many cold builds to time per source, each with an empty cache (default: 3)",
    )
    parser.add_argument(
        "--warm-repeats",
        type=int,
        default=3,
        help="how many warm builds to time per source (default: 3)",
    )
    parser.add_argument(
        "--sources",
        default=",".join(SOURCES),
        help="comma separated source paths relative to the repository root",
    )
    args = parser.parse_args(argv)

    drogen = Path(args.drogen).resolve() if args.drogen else default_drogen(repo_root)
    if not drogen.is_file():
        print(
            "bench_cache: no drogen image at {}\n"
            "build one with: DROGEN_OUT=build/drogen sbcl --non-interactive "
            "--load scripts/build-cli.lisp".format(drogen),
            file=sys.stderr,
        )
        return 1

    targets = [target.strip() for target in args.targets.split(",") if target.strip()]
    sources = [source.strip() for source in args.sources.split(",") if source.strip()]
    for source in sources:
        if not (repo_root / source).is_file():
            print("bench_cache: missing source {}".format(source), file=sys.stderr)
            return 1
    if args.cold_repeats < 1 or args.warm_repeats < 1:
        print(
            "bench_cache: --cold-repeats and --warm-repeats must be at least 1",
            file=sys.stderr,
        )
        return 1

    print("drogen image: {}".format(drogen))
    print(
        "sources: {}  targets: {}  cold repeats: {}  warm repeats: {}".format(
            len(sources), ",".join(targets), args.cold_repeats, args.warm_repeats
        )
    )
    print("")

    records = []
    work_dir = Path(tempfile.mkdtemp(prefix="drogen-bench-"))
    try:
        for source in sources:
            for target in targets:
                records.append(
                    bench_one(
                        drogen,
                        repo_root,
                        source,
                        target,
                        args.cold_repeats,
                        args.warm_repeats,
                        work_dir,
                    )
                )
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)

    print_table(records)
    print_summary(records)
    if not all(record["identical"] for record in records):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
