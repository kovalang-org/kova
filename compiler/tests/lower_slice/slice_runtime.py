#!/usr/bin/env python3
"""Check the slice fixture's results and panics: slice_runtime.py PRODUCT..."""

from pathlib import Path
import subprocess
import sys

for path in sys.argv[1:]:
    product = Path(path).resolve()
    subprocess.run([product], check=True)
    reasons = (
        "slice [3..=1] starts after its end",
        "slice [6..=4] is out of range for a length of 4",
        "slice [1..=4] is out of range for a length of 4",
    )
    for count, reason in enumerate(reasons, 1):
        result = subprocess.run([product, *(["x"] * count)], capture_output=True, text=True)
        if result.returncode == 0 or f"panic: {reason} at " not in result.stderr:
            raise SystemExit(f"{path}: expected {reason}\n{result.stdout}{result.stderr}")
        print(f"{path}: {reason}")
