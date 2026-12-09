#!/usr/bin/env python3
"""Check and execute generated rows with explicit native and sanitizer selections."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import diagnostic_codes  # noqa: E402


KOVA = Path(__file__).resolve().parents[3] / "zig-out/bin/kova"
# The compiler each backend lane builds with. The epoll backend is Linux's; elsewhere the runtime has the thread
# backend alone, which the ordinary compiler builds, so the one lane is threads and needs no kova-threads.
LANES = {"threads": "kova-threads", "epoll": "kova"} if sys.platform == "linux" else {"threads": "kova"}
SAN = re.compile(r"Sanitizer|runtime error:|can't read registers|Running thread .* was not suspended")


def invoke(argv, cwd, env, timeout):
    return subprocess.run(["timeout", "-k", "2", str(timeout), *map(str, argv)], cwd=cwd,
                          env=env, capture_output=True, text=True, errors="replace")


def lane_log(path, backend, sanitizer):
    return path / f"{backend}-{sanitizer}.log"


def record(log, child):
    print(f"$ {shlex.join(child.args)}\nstatus: {child.returncode}", file=log)
    for stream, text in (("stdout", child.stdout), ("stderr", child.stderr)):
        if text:
            print(f"{stream}:\n{text}", end="" if text.endswith("\n") else "\n", file=log)


def one(kova, timeout, path, row, backend, sanitizer, env):
    log = lane_log(path, backend, sanitizer)
    source = path / "main.kova"
    cmd = [kova, "check", source] if row["expect"].startswith("reject:") else [
        kova, "build", "--out-dir=.", "--sanitize" if sanitizer == "asan" else "--sanitize=thread", source,
    ]
    build = invoke(cmd, path, env, timeout)
    with log.open("w") as f:
        record(f, build)
    if row["expect"].startswith("reject:"):
        wanted = row["expect"].split(":", 1)[1]
        codes = diagnostic_codes(build.stdout + build.stderr, "error")
        return "reject" if build.returncode == 1 and codes == {wanted} else f"wrong-reject:{','.join(sorted(codes))}"
    if build.returncode:
        return f"build:{build.returncode}"
    if diagnostic_codes(build.stdout + build.stderr, "warning"):
        return "build-warning"
    exe = path / source.stem
    if row["scheduler"] in ("io", "mixed"):
        syms = invoke(["nm", "--defined-only", exe], path, env, timeout)
        if syms.returncode or (" kova_io_enqueue" in syms.stdout) != (backend == "epoll"):
            with log.open("a") as f:
                record(f, syms)
            return "wrong-backend"
    seeds = ("7", "7", "9", "9") if row["outcome"] == "trace" else (None,)
    traces = {}
    for seed in seeds:
        run = invoke([exe] + ([seed] if seed else []), path, env, timeout)
        with log.open("a") as f:
            record(f, run)
        if SAN.search(run.stderr):
            return "sanitizer"
        if row["expect"].startswith("panic:"):
            reason = row["expect"].split(":", 1)[1]
            return "panic" if (run.returncode in (-6, 134)
                               and f"panic: {reason} at " in run.stderr) else f"wrong-panic:{run.returncode}"
        if run.returncode or run.stderr:
            return f"run:{run.returncode}"
        if seed is None:
            if run.stdout != "matrix ok\n":
                return "wrong-output"
        else:
            lines = run.stdout.splitlines()
            if lines[-1:] != ["matrix ok"] or sorted(lines[:-1]) != sorted(
                f"{kind} {i}" for kind in ("sent", "received") for i in range(row["count"])
            ):
                return "wrong-trace"
            if traces.setdefault(seed, run.stdout) != run.stdout:
                return "nondeterministic"
    if seeds[0] is not None and len(set(traces.values())) == 1:
        return "seed-did-not-change-trace"
    return "pass"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument("--kova", type=Path, default=KOVA)
    p.add_argument("--only", default="", help="row ID substring")
    p.add_argument("--backend", choices=tuple(LANES), action="append")
    p.add_argument("--sanitizer", choices=("asan", "tsan"), action="append")
    p.add_argument("--timeout", type=int, default=120, help="seconds per build or execution")
    p.add_argument("-j", type=int, default=2)
    a = p.parse_args()
    root = a.directory.resolve()
    clang = shutil.which("clang")
    if not clang:
        p.error("clang is required")
    backends = a.backend or list(LANES)
    sanitizers = a.sanitizer or ["asan", "tsan"]
    env = dict(os.environ, CC=clang)
    kova = a.kova.resolve()
    rows = [(d, json.loads(d.read_text())) for d in sorted(root.glob("*/expect.json")) if a.only in d.parent.name]
    if not rows:
        p.error("no rows selected")

    # Variants of a row share the source and output files, so only parallelize across rows.
    def variants(item):
        expect, row = item
        verdict = row["expect"].split(":", 1)[0]
        settings = [("-", "-")] if verdict == "reject" else itertools.product(backends, sanitizers)
        results = []
        for backend, sanitizer in settings:
            # A rejected row is only checked, by the ordinary compiler.
            compiler = kova if backend == "-" else kova.with_name(LANES[backend])
            got = one(compiler, a.timeout, expect.parent, row, backend, sanitizer, env)
            results.append((expect.parent.name, backend, sanitizer, verdict, got))
        return results

    with ThreadPoolExecutor(max_workers=a.j) as pool:
        results = list(itertools.chain.from_iterable(pool.map(variants, rows)))
    (root / "results.tsv").write_text("row\tbackend\tsanitizer\texpected\tverdict\n" + "".join(
        "\t".join(r) + "\n" for r in results
    ))
    failed = [r for r in results if r[-1] != r[-2]]
    for r in failed:
        print("\t".join(r))
        row, backend, sanitizer, _, _ = r
        print(lane_log(root / row, backend, sanitizer).read_text(), end="")
    print(f"{len(rows)} task rows, {len(results)} checks: {len(results) - len(failed)} matched, {len(failed)} failed")
    return bool(failed)


if __name__ == "__main__":
    raise SystemExit(main())
