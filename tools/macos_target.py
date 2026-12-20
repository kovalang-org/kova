"""The deployment target shared by the compiler, release and runtime tools."""
from pathlib import Path
import re


def read_minimum(source):
    lines = [line for line in source.splitlines() if re.search(r'\bMACOS_MIN\b', line)]
    if len(lines) != 1 or not (match := re.fullmatch(r'pub const MACOS_MIN: String = "([1-9][0-9]*\.[0-9]+)"', lines[0])):
        raise ValueError('expected one literal MACOS_MIN in compiler/src/target/target.kova')
    return match[1]


MACOS_MIN = read_minimum((Path(__file__).resolve().parents[1] / 'compiler/src/target/target.kova').read_text())
