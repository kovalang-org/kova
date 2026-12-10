#!/usr/bin/env python3
"""Check output bytes against known counts and across chunk configurations."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

def log(path, status, size, agent, hour):
    return f'host - - [01/Jun/2026:{hour:02d}:00:59 +0000] "GET {path} HTTP/1.1" {status} {size} "-" "{agent}"'.encode()


def expected(statuses, paths, hours, bots, malformed):
    lines = [f"status {i}xx %d %d" % statuses.get(i, (0, 0)) for i in range(1, 6)]
    lines += [f"path {path} {n}" for path, n in paths]
    lines += [f"hour {i} {hours.get(i, 0)}" for i in range(24)]
    lines += [f"bots {bots}", f"malformed {malformed}"]
    return ("\n".join(lines) + "\n").encode()


fixture = b"\n".join([
    log("/z", 200, 14, "BoT", 0) + b"\r",
    log("/a", 302, "-", "agent", 23),
    b"\xff" * 4097,
    b"",
    log("/short", 200, 1, "", 24),
    log("/short", 200, 1, "", 0).replace(b"host", b"\0host"),
    log("/z", 200, 1, r'crawler \"quoted\"', 0).replace(b'GET', b'custom-Method').replace(b'"-"', rb'"referrer \"quoted\""'),
    log('/bad"target', 200, 1, "", 0),
    log(r'/ok\"target', 503, 3, "", 0),
    log("/b", 418, 9999999999, "Spider", 23),
])
want = expected({2: (2, 15), 3: (1, 0), 4: (1, 9999999999), 5: (1, 3)},
                [("/z", 2), ("/a", 1), ("/b", 1), (r'/ok\"target', 1)], {0: 3, 23: 2}, 3, 5)
ties = [f"/{i:02d}" for i in range(22)]
rank_fixture = b"\n".join(log(path, 101, 0, "", 12) for path in reversed(ties))
CASES = [
    ("empty", b"", expected({}, [], {}, 0, 0)),
    ("fixture", fixture, want),
    ("final-lf", fixture + b"\n", want),
    ("bare-cr", log("/a", 200, 1, "", 0) + b"\r", expected({}, [], {}, 0, 1)),
    ("top-20", rank_fixture, expected({1: (22, 0)}, [(path, 1) for path in ties[:20]], {12: 22}, 0, 0)),
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("programs", nargs="*")
    parser.add_argument("--frozen", action="store_true", help="read and verify fixtures without writing them")
    args = parser.parse_args()
    for name, data, answer in CASES:
        filename = args.out / f"{name}.log"
        if args.frozen:
            if filename.read_bytes() != data:
                sys.exit(f"{filename}: fixtures differ from verifier")
        else:
            filename.write_bytes(data)
        for exe in args.programs:
            for n in (1, 3, 16):
                env = dict(os.environ, REGEX_LOGS_WORKERS=str(n))
                result = subprocess.run([exe, filename], env=env, capture_output=True, timeout=15)
                if (result.returncode, result.stdout, result.stderr) != (0, answer, b""):
                    sys.exit(f"{exe} ({n} workers): output differs for {name}: {result.stderr!r}")
    filename = args.out / 'top-20.log'
    for exe in args.programs:
        for invalid in ("", "0", "65537", "-1", "+1", "1_0", " 2"):
            result = subprocess.run([exe, filename], env=dict(os.environ, REGEX_LOGS_WORKERS=invalid),
                                    capture_output=True, timeout=15)
            if result.returncode != 2 or result.stdout:
                sys.exit(f"{exe}: accepted invalid worker count {invalid!r}")
        for argv, status in [([], 2), ([args.out / "does-not-exist.log"], 1)]:
            result = subprocess.run([exe, *argv], capture_output=True, timeout=15)
            if result.returncode != status or result.stdout:
                sys.exit(f"{exe}: wrong result for {argv!r}")
    if args.programs:
        print(f"Report fixtures and CLI checks passed for {len(args.programs)} implementations.")


if __name__ == "__main__":
    main()
