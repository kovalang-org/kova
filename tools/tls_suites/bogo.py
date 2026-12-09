#!/usr/bin/env python3
"""bogo.sh's report: `bogo.py LIST RUN UNIMPLEMENTED > results`, where LIST is what the
runner's TestKovaList (bogo_list.go.in) printed, RUN the runner's `-pipe` output and
UNIMPLEMENTED the shim's lines, a flag each of the tests it exited 89 on. Prints the
counts, then each test that passed and each that failed, a line each, in name order; writes
`failures.txt` beside RUN, the runner's message for each that failed. Exits 1 where the
run and the list disagree on which tests ran."""

import collections
import os
import re
import sys


def main():
    list_path, run_path, unimplemented_path = sys.argv[1:4]
    tests = {}
    for line in open(list_path):
        fields = line.rstrip("\n").split("\t")
        if len(fields) == 7:
            name, side, protocol, version, disabled, error, alert = fields
            tests[name] = dict(group=f"{side} {protocol} {version}", disabled=disabled,
                               error=error, alert=alert)

    run = open(run_path).read()
    outcome = {}
    failures = []
    for block in re.split(r"\n(?=(?:PASSED|FAILED|UNIMPLEMENTED) \()", "\n" + run):
        m = re.match(r"(PASSED|FAILED|UNIMPLEMENTED) \(([^)]*)\)\n?", block)
        if m:
            outcome[m.group(2)] = m.group(1).lower()
            if m.group(1) == "FAILED":
                failures.append(block.strip())
    with open(os.path.join(os.path.dirname(run_path) or ".", "failures.txt"), "w") as f:
        f.write("\n\n".join(failures) + "\n")

    wrong = [n for n, t in tests.items() if (t["disabled"] == "-") != (n in outcome)]
    wrong += [n for n in outcome if n not in tests]
    if wrong:
        sys.exit(f"bogo.py: the runner ran a test the list disables or lacks, or not one it "
                 f"enables: {', '.join(sorted(wrong)[:10])}")

    unimplemented = collections.Counter()
    if os.path.exists(unimplemented_path):
        unimplemented.update(line.strip() for line in open(unimplemented_path))
    skipped = sum(1 for s in outcome.values() if s == "unimplemented")
    if sum(unimplemented.values()) != skipped:
        sys.exit(f"bogo.py: {skipped} tests unimplemented, {sum(unimplemented.values())} flags "
                 f"noted by the shim")

    groups = collections.defaultdict(collections.Counter)
    reasons = collections.Counter()
    coarse = 0
    for name, t in tests.items():
        state = "disabled" if t["disabled"] != "-" else outcome[name]
        groups[t["group"]][state] += 1
        if t["disabled"] != "-":
            reasons[t["disabled"]] += 1
        if state == "passed" and t["error"] != "-" and t["alert"] == "-":
            coarse += 1

    passed = sorted(n for n, s in outcome.items() if s == "passed")
    failed = sorted(n for n, s in outcome.items() if s == "failed")
    print(f"{len(tests)} tests: {len(passed)} passed, {sum(reasons.values())} disabled, "
          f"{sum(unimplemented.values())} unimplemented (exit 89), {len(failed)} failed")
    print("by side (the shim's), protocol and the runner's highest version:")
    states = ["passed", "disabled", "unimplemented", "failed"]
    for group in sorted(groups, key=lambda g: (g.split()[0] != "client", g.split()[1] != "TLS", g)):
        c = groups[group]
        print(f"  {group}: {sum(c.values())}: " + ", ".join(f"{c[s]} {s}" for s in states))
    print(f"passed on the error map alone (the runner checks no alert of its own): {coarse}")
    print("disabled, by reason (bogo_config.json):")
    for reason, n in sorted(reasons.items(), key=lambda r: (-r[1], r[0])):
        print(f"  {n} {reason}")
    print("unimplemented (exit 89), by the flag the shim stopped at (-server, -dtls, -quic before any):")
    for flag, n in sorted(unimplemented.items(), key=lambda f: (-f[1], f[0])):
        print(f"  {n} {flag}")
    for name in passed:
        print(f"passed {name}")
    for name in failed:
        print(f"failed {name}")


main()
