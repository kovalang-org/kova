#!/usr/bin/env python3
"""Run a static Kova stand-in and verify the ELF and its process result."""
from pathlib import Path
import os
import signal
import subprocess
import sys


def check(exe, extracted):
    scenario = exe.name.removesuffix("-release")
    elf = subprocess.check_output(["readelf", "-hlWdWs", exe], text=True,
                                  env={**os.environ, "LC_ALL": "C"})
    if "EXEC (Executable file)" not in elf or "INTERP" in elf or "(NEEDED)" in elf:
        raise SystemExit(f"{exe}: expected ET_EXEC with no PT_INTERP or DT_NEEDED\n{elf}")
    if exe.name.startswith("closure-"):
        # LLD supplies zero for CRT's static _DYNAMIC sentinel. The runtime's
        # optional weak split-stack hook is null as no split stack is linked.
        # A development runtime's PC-table bounds are null where nothing defines the section.
        allowed = {"_DYNAMIC": ("LOCAL", "HIDDEN"),
                   "__morestack_get_guard": ("WEAK", "DEFAULT"),
                   "__start_kova_pc": ("LOCAL", "HIDDEN"),
                   "__stop_kova_pc": ("LOCAL", "HIDDEN")}
        for line in elf.splitlines():
            fields = line.split()
            if len(fields) >= 8 and fields[6] == "UND" and allowed.get(fields[7]) != tuple(fields[4:6]):
                raise SystemExit(f"{exe}: unexpected undefined symbol: {line}")
        return
    required = {"tasks": {"kova_native_task_prepare", "kova_native_task_enqueue", "kova_os_chan_receive"},
                "child_panic": {"kova_panic", "kova_native_task_enqueue"},
                "floats": {"kova_math_sin"},
                "numeric_dns": {"kova_native_os_net_listen", "getaddrinfo"},
                "process": {"kova_native_os_env_into", "kova_native_os_process_start_ref", "posix_spawn"}}
    defined = {fields[7] for line in elf.splitlines()
               if len(fields := line.split()) >= 8 and fields[0].rstrip(":").isdigit()
               and fields[6].isdigit()}
    missing = ({"kova_start"} | required.get(scenario, set())) - defined
    if missing:
        raise SystemExit(f"{exe}: stand-in did not reach {sorted(missing)}")
    result = subprocess.run([exe.resolve()], capture_output=True, timeout=20,
                            env={**os.environ, "KOVA_STATIC_TEST": "inherited"})
    expected = {
        "exit42": (42, b"", b""),
        "child_panic": (-signal.SIGABRT, b"", b"panic: static child at standin.kova:1:1\n"),
        "floats": (0, b"12.38 -1.25e-3\n", b""),
    }.get(scenario, (0, b"", b""))
    actual = (result.returncode, result.stdout, result.stderr)
    if actual != expected:
        raise SystemExit(f"{exe.name}: expected {expected!r}, got {actual!r}")
    print(f"{exe.name}: status {actual[0]}, {exe.stat().st_size} bytes; no PT_INTERP/NEEDED; {extracted}")


if __name__ == "__main__":
    check(*(Path(arg) for arg in sys.argv[1:]))
