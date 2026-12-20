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
    task_roots = {"kova_core_group_open", "kova_native_group_close", "kova_native_task_prepare",
                  "kova_native_task_enqueue", "kova_panic"}
    required = {
        "tasks": task_roots | {"kova_os_chan_new", "kova_os_chan_free", "kova_os_chan_send",
                               "kova_os_chan_sent", "kova_os_chan_receive", "kova_os_chan_received"},
        "child_panic": task_roots,
        "floats": {"kova_math_sin"},
        "numeric_dns": {"kova_native_os_net_listen", "kova_os_net_port", "kova_os_net_drop", "getaddrinfo"},
        "process": {"kova_native_os_env_into", "kova_native_os_process_start_ref", "kova_os_process_output",
                    "kova_os_child_drop", "posix_spawn"},
    }
    # An inline definition in the private header must not satisfy an assembly
    # alias, even if another runtime entry keeps the real definition alive.
    roots = {"kova_start"} | required.get(scenario, set())
    obj = subprocess.check_output(["readelf", "-Ws", exe.with_name("standin.o")], text=True,
                                  env={**os.environ, "LC_ALL": "C"})
    imports = {fields[7] for line in obj.splitlines()
               if len(fields := line.split()) >= 8 and fields[4] == "GLOBAL" and fields[6] == "UND"}
    missing = {root for root in roots if root.startswith("kova_")} - imports
    if missing:
        raise SystemExit(f"{exe}: stand-in did not import {sorted(missing)}")
    defined = {fields[7] for line in elf.splitlines()
               if len(fields := line.split()) >= 8 and fields[0].rstrip(":").isdigit()
               and fields[6].isdigit()}
    missing = roots - defined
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
