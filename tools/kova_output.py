"""The CLI output contract for repo tools (design/tooling.md)."""

from collections import deque
from dataclasses import dataclass
from functools import cache
import os
from pathlib import Path
import re
import shutil
import subprocess


_DIAGNOSTIC = re.compile(r'^(?![ \t]).+?:\d+:\d+: (error|warning)\[([a-z0-9-]+)\]:', re.M)
BLOCKED = re.compile(r'^(?:[^\n]+?:\d+:\d+: )?native (test|run|build) blocked'
                     r'(?: in [^\n]+?)?: ([^\t\n]+)(?:\t([^\n]+))?$', re.M)
_HEADER = re.compile(r'^(pass|cached|FAIL)  (.+?) "([^\n]*)"$', re.M)
_SUMMARY = re.compile(r'^(\d+)(?: of (\d+))? tests?(?: \((.*)\))?: (\d+) passed'
                      r'(?:, (\d+) failed)?(?:, (\d+) cached)?$', re.M)
_WARNING_COUNT = re.compile(r'(\d+) warnings?')
_REPLAY = re.compile(r'^    replay: (.+)\n', re.M)
_ERROR_TRACE = re.compile(r'^      error trace:\n(?:        [^\n]+\n)+', re.M)
PANIC = re.compile(r'^(?:      )?panic: (.*?)(?: at (.+):(\d+):(\d+))?$', re.M)
ERROR_LEFT_TEST = re.compile(r'^      an error left the test through the `try`', re.M)
TIMED_OUT = '      test timed out'


def text(output):
    return output if isinstance(output, str) else output.decode('utf-8', 'surrogateescape')


def diagnostics(output, severity=None):
    return [code for level, code in _DIAGNOSTIC.findall(text(output)) if severity in (None, level)]


def diagnostic_codes(output, severity=None):
    return set(diagnostics(output, severity))


def blockers(output, command=None):
    return [(reason, label) for action, reason, label in BLOCKED.findall(text(output))
            if command in (None, action)]


# The errors that are the compiler's limits on a target, not the program's (tests/cases/README.md "Other targets"),
# each a part of the line and its end: `target_limits` in src/cases/actions.zig, which test_kova_output checks this
# copies.
TARGET_LIMITS = (('error[not-supported]: ', ''), ('error[target-limit]: ', ''), ("error[c-header]: '", "' not found"))


def target_refusal(returncode, output):
    """The first error line of a build the compiler ended (exit 1) at one of TARGET_LIMITS: "not yet" on a target
    whose code is still partial. None for another first error, no error or another status. As `targetRefusal` in
    src/cases/actions.zig."""
    if returncode != 1:
        return None
    first = next((line for line in text(output).split('\n') if 'error[' in line), None)
    if first is None:
        return None
    return first if any(part in first and first.endswith(end) for part, end in TARGET_LIMITS) else None


def without_package_banner(output, source, cwd):
    """Discard the leading package lookup note, not a program's output or another diagnostic."""
    directory = Path(cwd) / source
    if not output or not (directory / 'kova.toml').is_file():
        return output
    root = directory.resolve()
    if Path(cwd).resolve() == root:
        return output
    header = ('package ', f' at {root}', '\n')
    prefix, suffix, newline = header if isinstance(output, str) else tuple(map(os.fsencode, header))
    first, sep, rest = output.partition(newline)
    return rest if sep and first.startswith(prefix) and first.endswith(suffix) else output


@cache
def build_output_flags(kova):
    """Benchmark compatibility with compilers that predate --out-dir and path stdout."""
    if not shutil.which(kova):
        return ()
    help_text = subprocess.run([kova, '--help'], capture_output=True, timeout=10).stdout
    return ('--out-dir=.',) if b'--out-dir=DIR' in help_text else ()


# A row of `kova build --help`'s targets: four spaces, the target's name, its needs after two or more spaces.
_BUILT_TARGET = re.compile(r'^    ([a-z0-9]+-[a-z0-9_]+)  ', re.M)


def built_targets(kova):
    """The targets `kova build` here makes code for, as its usage lists them (`host.builds` in src/host/target.zig):
    this machine's own among them when `kova` makes code for it at all."""
    usage = subprocess.run([kova, 'build', '--help'], capture_output=True, timeout=10).stdout
    return tuple(_BUILT_TARGET.findall(text(usage)))


def published_paths(output, cwd):
    """Paths on successful build stdout. Split only on LF, not on spaces or other whitespace."""
    body = text(output)
    if not body:
        return []
    paths = body[:-1].split('\n') if body.endswith('\n') else []
    if not paths or any(not path or Path(path).is_absolute() for path in paths):
        raise ValueError(f'expected published build paths, got {body!r}')
    return [Path(cwd) / path for path in paths]


def executable_path(output, cwd):
    paths = published_paths(output, cwd)
    if len(paths) != 1 or not paths[0].is_file() or not os.access(paths[0], os.X_OK):
        raise ValueError(f'expected one published executable, got {paths!r}')
    return paths[0]


@dataclass(frozen=True)
class Summary:
    total: int
    passed: int
    failed: int
    cached: int
    eligible: int | None


def summary(output):
    matches = _SUMMARY.findall(text(output))
    if len(matches) != 1:
        return None
    total, eligible, scope, passed, failed, cached = matches[0]
    if bool(scope) != bool(eligible):
        return None
    total, passed, failed, cached = map(int, (total, passed, failed or 0, cached or 0))
    eligible = int(eligible) if eligible else None
    if passed + failed != total or cached > passed or (eligible is not None and total > eligible):
        return None
    return Summary(total, passed, failed, cached, eligible)


def test_counts(output, passed, failed=0, *, cached=None):
    counts = summary(output)
    return (counts is not None and (counts.passed, counts.failed) == (passed, failed)
            and (cached is None or counts.cached == cached))


@dataclass(frozen=True)
class TestRow:
    status: str
    file: str
    name: str
    details: tuple[str, ...]

    @property
    def label(self):
        return f'{self.file} "{self.name}"'


def has_test_rows(output, status=None):
    """Recognize rows in a corpus snapshot or incomplete transcript."""
    return any(status in (None, row[1]) for row in _HEADER.finditer(text(output)))


def test_report(output):
    """A complete stdout transcript, with no unframed lines."""
    output = text(output)
    if not output.endswith('\n') or (counts := summary(output)) is None:
        return None
    *lines, last = output[:-1].split('\n')
    if not _SUMMARY.fullmatch(last):
        return None
    rows = []
    lines = deque(lines)
    while lines and lines[0].startswith(('formatted  ', 'typed  ')):
        lines.popleft()
    # A development build's warnings come next, ended by their count (diag.zig, `render`).
    if lines and (first := _DIAGNOSTIC.match(lines[0])) and first[1] == 'warning':
        headers = 0
        while lines and not _WARNING_COUNT.fullmatch(lines[0]):
            if (header := _DIAGNOSTIC.match(lines.popleft())) and header[1] == 'error':
                return None
            headers += bool(header)
        if not lines or int(_WARNING_COUNT.fullmatch(lines.popleft())[1]) != headers:
            return None
    while lines:
        if not (header := _HEADER.fullmatch(lines.popleft())):
            return None
        detail = []
        while lines and lines[0].startswith('      '):
            detail.append(lines.popleft())
        if header[1] == 'FAIL' and lines and _REPLAY.fullmatch(lines[0] + '\n'):
            lines.popleft()
        rows.append(TestRow(*header.groups(), tuple(detail)))
    if (len(rows), sum(r.status == 'FAIL' for r in rows), sum(r.status == 'cached' for r in rows)) != (
            counts.total, counts.failed, counts.cached):
        return None
    return counts, rows


def selected_test_fragments(output):
    """Read the optional leading stderr note from --internal-test-fragments."""
    first, _, rest = output.partition('\n' if isinstance(output, str) else b'\n')
    count = re.fullmatch(r'native selected test: (\d+) emitted fragments', text(first))
    return (int(count[1]), rest) if count else (None, output)


def replay_commands(output):
    return _REPLAY.findall(text(output))


def comparable_test_output(output, *, scopes=False, error_traces=True):
    """Drop invocation-specific replay commands and, optionally, absolute scope paths."""
    body = _REPLAY.sub('', text(output))
    if not error_traces:
        # Reusing a development snapshot for a release test is the only caller that omits these.
        body = _ERROR_TRACE.sub('', body)
    if scopes:
        body = _SUMMARY.sub(lambda m: m[0].replace(f' ({m[3]})', '', 1) if m[3] else m[0], body)
    return body if isinstance(output, str) else body.encode('utf-8', 'surrogateescape')


def main():
    """Read the CLI contract from shell probes."""
    import argparse
    import sys

    cli = argparse.ArgumentParser(description=main.__doc__)
    cli.add_argument('report', type=Path)
    cmd = cli.add_subparsers(dest='view', required=True)
    counts = cmd.add_parser('counts')
    counts.add_argument('passed', type=int)
    counts.add_argument('failed', nargs='?', type=int, default=0)
    rows = cmd.add_parser('rows')
    rows.add_argument('--detail', action='append', default=[])
    rows.add_argument('--names', action='store_true')
    cmd.add_parser('replay')
    cmd.add_parser('errors')
    no_diagnostics = cmd.add_parser('no-diagnostics')
    no_diagnostics.add_argument('source', type=Path)
    args = cli.parse_args()
    data = args.report.read_bytes()
    if args.view == 'counts':
        if test_counts(data, args.passed, args.failed):
            return
    elif args.view == 'no-diagnostics':
        data = without_package_banner(data, args.source, Path.cwd())
        if not data:
            return
    elif args.view == 'errors':
        for code in diagnostics(data, 'error'):
            print(code)
        return
    elif args.view == 'replay':
        commands = replay_commands(data)
        if len(commands) == 1:
            print(commands[0])
            return
    elif report := test_report(data):
        for row in report[1]:
            if args.names:
                print(row.name)
            else:
                print(f'{row.status}  {row.label}')
                for line in row.details:
                    if line[6:].startswith(tuple(args.detail)):
                        print(line)
        return
    sys.stderr.buffer.write(data)
    cli.exit(1, f'unexpected kova output for {args.view}\n')


if __name__ == '__main__':
    main()
