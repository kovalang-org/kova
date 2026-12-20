#!/usr/bin/env python3
"""Describe the inputs to the static linker, not just surviving sections.

Keep the six dev extraction logs as described in the static-runtime README.
Then run from the repository root:
  python3 tests/probes/static-runtime/inventory.py <kova-runtime> <six .extract.tsv paths>
Append --compare <six previous paths> to require the same members per link.
The input counts are over the *union* of their extracted members before GC;
stand-in C objects are excluded, but the directly linked CRT is included.
"""
import argparse
from collections import Counter, defaultdict
import csv
import os
from pathlib import Path
import re
import subprocess

ENV = {**os.environ, "LC_ALL": "C"}


def command(*args):
    return subprocess.check_output(args, text=True, env=ENV)


def symbols(path, *options):
    for line in command("nm", "-P", *options, path).splitlines():
        fields = line.split()
        if len(fields) >= 2 and len(fields[1]) == 1 and not line.endswith(":"):
            yield fields[0].split("@", 1)[0], fields[1]


def symbol_inventory(support):
    hosted = set()
    # The host linker can add optional profiling and transaction hooks.
    hooks = {"__gmon_start__", "_ITM_registerTMCloneTable", "_ITM_deregisterTMCloneTable"}
    for path in support.rglob("*.so"):
        hosted.update(name for name, bind in symbols(path, "-D", "-u")
                      if not (bind == "w" and name in hooks))
    pure = support / "x86_64-linux-musl"
    std_c = pure / "libkova-std.a"
    inputs = [std_c, *(pure / name for name in ("libkova-heap.a", "libc.a", "libzigc.a", "libcompiler_rt.a"))]
    support_defs = {path.name: {name for name, _ in symbols(path, "-g", "--defined-only")}
                    for path in inputs}
    modes = [pure / f"libkova-runtime-{mode}.a" for mode in ("dev", "release")]
    for path in modes:
        defs = {name for name, _ in symbols(path, "-g", "--defined-only")}
        providers = {path.name: defs, **support_defs}
        supplied = set.union(*providers.values())
        needed = {name for archive in (path, std_c) for name, bind in symbols(archive, "-u")
                  if bind == "U"} - defs - support_defs[std_c.name]
        missing = needed - supplied
        print(f"{path.name}: {len(needed)} external strong imports; {len(missing)} missing")
        if missing:
            raise SystemExit(sorted(missing))
    if hosted:
        print(f"Hosted checklist: {len(hosted)}")
        for name, defs in providers.items():
            found = hosted & defs
            print(f"  {name}: {len(found)}" + (f" ({', '.join(sorted(found))})" if 0 < len(found) < 30 else ""))
            hosted -= found
        print(f"  no definition needed: {', '.join(sorted(hosted))}")
        if hosted - {"gnu_dev_major", "gnu_dev_minor", "__morestack_get_guard"}:
            raise SystemExit("unexpected hosted imports without a static provider")


# readelf -SW has optional flag letters, which are blank for e.g. .debug_info.
SECTION = re.compile(r"^\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+(?:[0-9a-f]+\s+){4}([A-Za-z]*)\s+\d+\s+(\d+)\s+\d+$")
RELOCATION = re.compile(r"^\s*[0-9a-f]+\s+[0-9a-f]+\s+(R_\S+)")


def objects(path):
    """Yield (filename as LLD spells it, section table, relocations by section)."""
    key, sections, relocs = path, {}, defaultdict(Counter)
    for line in command("readelf", "-SWr", path).splitlines():
        if line.startswith("File: "):
            if sections:
                yield key, sections, relocs
            key, sections, relocs = line[6:], {}, defaultdict(Counter)
        elif (match := SECTION.match(line)):
            idx, name, kind, flags, info = match.groups()
            sections[int(idx)] = (name, kind, flags, int(info))
        elif line.startswith("Relocation section '"):
            rel_section = line.split("'", 2)[1]
        elif (match := RELOCATION.match(line)):
            relocs[rel_section][match[1]] += 1
    if sections:
        yield key, sections, relocs


def show(title, counts):
    print(title + ": " + ", ".join(f"{key}={counts[key]}" for key in sorted(counts)))


def extraction_maps(logs):
    maps = {}
    for log in logs:
        with open(log, newline="") as f:
            members = {row["extracted"] for row in csv.DictReader(f, delimiter="\t")}
        if not members:
            raise SystemExit(f"empty extraction map: {log}")
        maps[Path(log).name] = members
    expected = {f"{name}.extract.tsv" for name in ("exit42", "tasks", "child_panic", "floats", "numeric_dns", "process")}
    if maps.keys() != expected:
        raise SystemExit(f"expected six dev extraction maps; difference: {sorted(expected ^ maps.keys())}")
    return maps


def input_inventory(bundle, logs, compare):
    maps = extraction_maps(logs)
    previous = extraction_maps(compare) if compare else None
    wanted = defaultdict(set)
    for log in logs:
        name = Path(log).name
        extracted = maps[name]
        if previous:
            # Installs may move. Keep archive and member together, before GC.
            old = {Path(key).name for key in previous[name]}
            new = {Path(key).name for key in extracted}
            if old != new:
                raise SystemExit(f"{name}: extra {sorted(new - old)}, missing {sorted(old - new)}")
        counts = Counter(Path(s.rsplit("(", 1)[0]).name for s in extracted)
        if not counts["libkova-runtime-dev.a"] or not counts["libc.a"]:
            raise SystemExit(f"{name}: missing dev runtime or libc")
        show(f"{name} ({len(extracted)} extracted)", counts)
        exe = log.removesuffix(".extract.tsv")
        tls = [line.strip() for line in command("readelf", "-lW", exe).splitlines()
               if line.lstrip().startswith("TLS ")]
        print("  " + " ".join(tls))
        for key in extracted:
            archive = key.rsplit("(", 1)[0]
            if Path(archive).parent.resolve() != bundle:
                raise SystemExit(f"{name}: archive outside {bundle}: {archive}")
            wanted[archive].add(key)
    crt = str(bundle / "crt1.o")
    wanted[crt].add(crt)
    all_sections, alloc_sections, all_relocs, alloc_relocs = (Counter() for _ in range(4))
    for path, keys in sorted(wanted.items()):
        sections, alloc, relocs, alloc_rel = (Counter() for _ in range(4))
        for key, table, by_section in objects(path):
            if key not in keys:
                continue
            keys.remove(key)
            for name, kind, flags, info in table.values():
                sections[kind] += 1
                if "A" in flags:
                    family = name.split(".", 2)[1] if name.startswith(".") else name
                    alloc[f".{family}/{kind}/{flags}"] += 1
                if name in by_section:
                    relocs.update(by_section[name])
                    if "A" in table[info][2]:
                        alloc_rel.update(by_section[name])
        if keys:
            raise SystemExit(f"missing readelf members: {keys}")
        show(Path(path).name + " allocated relocations", alloc_rel)
        all_sections.update(sections)
        alloc_sections.update(alloc)
        all_relocs.update(relocs)
        alloc_relocs.update(alloc_rel)
    show(f"Union section types ({sum(all_sections.values())} non-null)", all_sections)
    show(f"Union allocated sections ({sum(alloc_sections.values())})", alloc_sections)
    show(f"Union relocations ({sum(all_relocs.values())})", all_relocs)
    show(f"Union allocated-section relocations ({sum(alloc_relocs.values())})", alloc_relocs)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("support", type=Path)
    parser.add_argument("logs", nargs=6)
    parser.add_argument("--compare", nargs=6)
    args = parser.parse_args()
    symbol_inventory(args.support)
    input_inventory((args.support / "x86_64-linux-musl").resolve(), args.logs, args.compare)
