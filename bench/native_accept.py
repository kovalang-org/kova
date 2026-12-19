#!/usr/bin/env python3
"""Installed compiler smoke on x86-64 Linux. Requires Zig, strace and readelf.

JSON lines on stdout (installation log on stderr). Exit 0: all pass;
2: named native declines only; 1: any unexpected failure. tools/test.py's native-accept lanes run it; by
hand on a shared host (tools/shared_host.py), run it under heavy.sh test.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time

from common import ROOT, capture, executable
from kova_output import blockers, executable_path, test_report, without_package_banner
from source_layout import program_name, source_target

FIXTURES = Path(__file__).resolve().with_name('native_fixtures')
CASES = {p.name: p for p in (ROOT / 'tests/cases').glob('*/*') if p.is_dir()}
TIMEOUT = 45
EXEC = re.compile(r'^(\d+) +execve\("([^"\\]*)", (.*)\) += 0$')


def record(**fields):
    print(json.dumps(fields), flush=True)


def case_tests(name, exclude=None):
    transcript = (CASES[name] / 'expected.txt').read_text().split('\n\n', 1)[0]
    report = test_report(transcript.partition('\nexit: ')[0] + '\n')
    if report is None:
        raise ValueError(f'{name}: invalid test snapshot')
    return [row.label for row in report[1] if row.status == 'pass' and row.label != exclude]


def case_output(name, run):
    snapshot = (CASES[name] / 'expected.txt').read_text()
    section = snapshot.partition(f'\nrun: {run}\n')[2].split('\n\n', 1)[0]
    lines = section.splitlines()
    if (not lines or lines[0] != 'stdout:' or lines[-1] != 'exit: 0'
            or not all(line.startswith('| ') for line in lines[1:-1])):
        raise ValueError(f'{name}: expected a stdout-only run with status 0: {section}')
    return ''.join(line[2:] + '\n' for line in lines[1:-1])


def run_traced(tracer, argv, env, cwd, trace, interrupt=None):
    # Record attempts, not just successful execs, including execveat. Separate the
    # trace and the child's output; the latter is the program oracle.
    # Also suppress exit notices: a sibling exiting during exec can otherwise
    # split the exec line into unfinished/resumed pieces.
    command = [tracer, '-qq', '-f', '-s', '4096', '-e', 'trace=execve,execveat',
               '-e', 'signal=none', '-o', trace, '--', *argv]
    deadline = time.monotonic() + TIMEOUT
    with tempfile.TemporaryFile(dir=cwd) as out, tempfile.TemporaryFile(dir=cwd) as err:
        with sp.Popen(command, cwd=cwd, env=env, stdin=sp.DEVNULL, stdout=out, stderr=err,
                      start_new_session=True) as proc:
            try:
                if interrupt is not None:
                    while proc.poll() is None and time.monotonic() < deadline:
                        if b'listening\n' in os.pread(out.fileno(), 4096, 0):
                            # stdout comes from the program, not the kova driver or tracer.
                            for line in trace.read_text().splitlines():
                                match = EXEC.fullmatch(line)
                                if match and interrupt(match):
                                    os.kill(int(match[1]), signal.SIGINT)
                                    break
                            else:
                                raise ValueError('readiness without a traced program exec')
                            break
                        time.sleep(0.02)
                proc.wait(timeout=max(0, deadline - time.monotonic()))
            except (sp.TimeoutExpired, ValueError, ProcessLookupError) as exc:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                raise ValueError(f'traced command failed: {exc}') from exc
        out.seek(0)
        err.seek(0)
        return (proc.returncode, out.read().decode(errors='replace'), err.read().decode(errors='replace'))


def joined(trace):
    """The trace's lines, each call that strace split in two, as processes that exec at once
    (`kova test`'s tests) make it, joined again where it started: `PID call( <unfinished ...>`
    and `PID <... call resumed>) = 0`."""
    lines, pending = [], {}
    for line in trace:
        pid, _, rest = line.partition(' ')
        if rest.endswith(' <unfinished ...>'):
            pending[pid] = len(lines)
            lines.append(line.removesuffix(' <unfinished ...>'))
        elif rest.startswith('<... ') and ' resumed>' in rest and pid in pending:
            lines[pending.pop(pid)] += rest.partition(' resumed>')[2]
        else:
            lines.append(line)
    return lines


def exec_routes(trace, entry, tmp, name, shell):
    """Fail closed: an unrecognized exec (even a failed or opaque one) is not proof."""
    routes = []
    self_path = str(entry) if entry.parent == tmp.parent else None
    for line in joined(trace):
        if 'execve' not in line:  # strace may also report process exits
            continue
        match = EXEC.fullmatch(line)
        if not match:
            raise ValueError(f'unexpected exec attempt: {line}')
        _, filename, args = match.groups()
        if not routes and filename == str(entry):
            routes.append('entry')
        elif filename == '/proc/self/exe' and args.startswith('["kova:exec-helper", "--internal-native-helper", '):
            routes.append('fileless')
        elif filename == '/proc/self/exe' and args.startswith('["/proc/self/exe", "--internal-exec-file", '):
            routes.append('file-relay')
        elif shell and filename == self_path:
            routes.append('self')
        elif Path(filename).is_relative_to(tmp) and Path(filename).name == name:
            routes.append('written')
            self_path = filename
        elif shell and filename == str(shell):
            routes.append('sh')
        else:
            raise ValueError(f'unexpected executable: {filename}')
    if not routes or routes[0] != 'entry':
        raise ValueError('missing traced entry exec')
    return routes[1:]


def check_elf(reader, binary, env):
    elf = sp.check_output([reader, '-W', '-l', '-d', binary], env=env, text=True, timeout=TIMEOUT)
    if elf.count(' LOAD ') == 0 or re.search(r'^\s*INTERP\s|\(NEEDED\)', elf, re.M):
        raise ValueError(f'not a static ELF: {elf}')
    return 'readelf -W -l -d: LOAD present, no PT_INTERP or DT_NEEDED'


def test_labels(rc, out, err, tests, *, eligible=None):
    refusals = blockers(err, 'test')
    declined = rc == 125 and bool(refusals)
    report = test_report(out)
    if report is None:
        raise ValueError('invalid test report')
    counts, rows = report
    passed = [row.label for row in rows if row.status == 'pass' and not row.details]
    if (len(passed) != counts.total or counts.eligible != eligible
            or passed != [label for label in tests if label in passed]
            or (declined and len(passed) + len(refusals) != len(tests))
            or (not declined and (rc != 0 or passed != tests or err))):
        raise ValueError('test output/status differs from the oracle')
    return passed


class Acceptance:
    def __init__(self, root, kova, tracer, reader, tier):
        self.root, self.kova, self.tracer, self.reader, self.tier = root, kova, tracer, reader, tier
        # process_self calls sh. Nothing else is reachable by name, and the trace
        # also checks absolute paths; no inherited CC, LD_*, or KOVA_* overrides.
        self.path = root / 'path'
        self.path.mkdir()
        self.shell = self.path / 'sh'
        self.shell.symlink_to(executable('sh'))
        self.verdicts = []

    def action(self, module, action, *, output='', status=0, args=(), tests=None,
               selected=None, written=False, interrupt=False, allow_shell=False, self_execs=0, std_source=None):
        target = source_target(module)
        name = program_name(target)
        label = f'{action}:{selected}' if selected else action
        cwd = self.root / module.name / label
        cwd.mkdir(parents=True)
        env = {'PATH': str(self.path), 'LC_ALL': 'C', 'KOVA_TEST_FRESH': '1'}
        if std_source:
            env['KOVA_SELFHOST_STD_SOURCE'] = std_source
        for var in ('HOME', 'XDG_CACHE_HOME', 'TMPDIR'):
            directory = cwd / var
            directory.mkdir()  # every compiler action starts cold
            env[var] = str(directory)
        tmp = Path(env['TMPDIR'])
        flags = list(self.tier)
        if selected:
            flags.append(f'--name={selected}')
        binary = cwd / name
        row = dict(case=module.name, action=label, route='static' if action == 'build' else
                   ('self-file' if written else 'fileless'), invocations=[])

        def invoke(argv, *, launch=False):
            trace_path = cwd / f'exec-{len(row["invocations"])}.trace'
            target = (lambda m: m[2] == str(binary) or '"--internal-native-helper"' in m[3])
            rc, out, err = run_traced(self.tracer, argv, env, cwd, trace_path,
                                      target if launch and interrupt else None)
            trace = trace_path.read_text().splitlines()
            row['invocations'].append(dict(argv=list(map(str, argv)), status=rc, stdout=out,
                                           stderr=err, trace=trace))
            routes = exec_routes(trace, argv[0], tmp, 'tests' if tests is not None else name,
                                 self.shell if allow_shell else None)
            return rc, out, err, routes

        try:
            argv = [self.kova, action, *(['--out-dir=.'] if action == 'build' else []), *flags, target]
            if action == 'run' and args:
                argv.extend(['--', *args])
            rc, out, err, routes = invoke(argv, launch=action == 'run')
            err = without_package_banner(err, module, cwd)
            refusals = [reason for reason, _ in blockers(err, action)]
            declined = rc == 125 and bool(refusals)
            if action == 'test':
                n = len(test_labels(rc, out, err, tests, eligible=len(case_tests(module.name)) if selected else None))
                # A written image runs a relay and the file per test; in memory, one helper forks the run's tests.
                expected_routes = ['file-relay', 'written'] * n if written else ['fileless'] if n else []
                if routes != expected_routes:
                    raise ValueError(f'wrong test exec route: {routes}, expected {expected_routes}')
            elif action == 'run' and not declined:
                expected = ['file-relay', 'written'] if written else ['fileless']
                launch_routes = [r for r in routes if r not in ('sh', 'self')]
                if (rc != status or out != output or err or launch_routes != expected
                        or routes.count('self') != self_execs):
                    raise ValueError(f'run output/status or exec route differs from the oracle: {routes}')
            elif action == 'build' and not declined:
                if rc != 0 or err or routes or executable_path(out, cwd) != binary:
                    raise ValueError('unexpected build output, status or descendant exec')
                row['elf'] = check_elf(self.reader, binary, env)
                rc, out, err, routes = invoke([binary, *args], launch=True)
                if (rc != status or out != output or err or any(r not in ('self', 'sh') for r in routes)
                        or routes.count('self') != self_execs):
                    raise ValueError(f'static executable output/status or exec route differs from the oracle: {routes}')
            elif routes or out or binary.exists():
                raise ValueError('declined run/build unexpectedly executed or produced an executable')
            if action != 'build' and binary.exists():
                raise ValueError('run/test unexpectedly left a build output')
            row.update(verdict='pending' if declined else 'pass', blockers=refusals, no_c_tools=True)
        except (ValueError, OSError, sp.SubprocessError) as exc:
            row.update(verdict='fail', reason=str(exc))
        self.verdicts.append(row['verdict'])
        record(**row)

    def package(self, module, output, tests, **run):
        self.action(module, 'run', output=output, **run)
        self.action(module, 'test', tests=tests)
        self.action(module, 'build', output=output, **run)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--release', action='store_true', help='qualify the release program tier instead of dev')
    parser.add_argument('--optimize', choices=('Debug', 'ReleaseSafe'), default='Debug',
                        help='build the installed compiler in this mode (independent of --release)')
    parser.add_argument('--installed', type=Path, help='use a compiler already installed from this checkout')
    options = parser.parse_args()
    if (os.uname().sysname, os.uname().machine) != ('Linux', 'x86_64'):
        parser.error('native compiler acceptance requires x86-64 Linux')
    tracer, reader = map(executable, ('strace', 'readelf'))
    sha = capture('git', '-C', ROOT, 'rev-parse', 'HEAD')
    sp.run(['git', 'diff', '--quiet', 'HEAD', '--', 'build.zig', 'build_runtime.zig', 'build.zig.zon', 'src', 'lib', 'vendor', 'docs', 'tests/cases', FIXTURES], check=True, cwd=ROOT)
    with tempfile.TemporaryDirectory(prefix='kova-native-') as directory:
        root = Path(directory)
        # Installing builds the toolchain-shipped support; tracing starts at
        # the first invocation of the installed compiler.
        if options.installed:
            kova = options.installed.resolve(strict=True)
        else:
            prefix = root / 'install'
            sp.run([executable('zig'), 'build', '-j2', '--prefix', prefix, f'-Doptimize={options.optimize}'],
                   cwd=ROOT, check=True, stdout=sys.stderr)
            kova = prefix / 'bin/kova'
        with kova.open('rb') as binary:
            digest = hashlib.file_digest(binary, 'sha256').hexdigest()
        record(compiler_git_sha=sha, kova_sha256=digest, tier='release' if options.release else 'dev',
               compiler_optimize=options.optimize, path_entries=['sh'], cache='fresh per action')
        suite = Acceptance(root, kova, tracer, reader, ['--release'] if options.release else [])

        def stage(source):
            return shutil.copytree(source, root / 'fixtures' / source.name)

        suite.package(stage(CASES['hello']), 'hello, world\n', case_tests('hello'))
        suite.package(stage(CASES['main_plain']), '', case_tests('main_plain'), status=42)
        suite.package(stage(FIXTURES / 'math_crypto'), 'sin and SHA-256: ok\n',
                      ['main.test.kova "shipped math and crypto"'])
        wordfreq = stage(CASES['wordfreq'])
        suite.package(wordfreq, case_output('wordfreq', 'wordfreq sample.txt 5'),
                      case_tests('wordfreq'), args=[wordfreq / 'sample.txt', '5'])
        # The registration test is deliberately a C interop case; keep every
        # pure source and test of the real shutdown package, not a smaller stand-in.
        shutdown = stage(CASES['shutdown'])
        (shutdown / 'src/registration.test.kova').unlink()
        (shutdown / 'c.h').unlink()
        suite.package(shutdown, case_output('shutdown', 'shutdown & kill -INT'),
                      case_tests('shutdown', 'src/registration.test.kova "stop handlers use the alternate stack and restore the previous action"'),
                      interrupt=True)
        process_self = stage(CASES['process_self'])
        suite.action(process_self, 'run', args=['again'], written=True, allow_shell=True, self_execs=3,
                     output=case_output('process_self', 'process_self again'))
        suite.action(process_self, 'test', selected='executable', written=True,
                     tests=['src/self.test.kova "executable"'])
        suite.action(process_self, 'build', args=['again'], allow_shell=True, self_execs=3,
                     output=case_output('process_self', 'process_self again'))
        # Qualify the written run route independently of process_self's wider reach.
        suite.action(stage(FIXTURES / 'self_file'), 'run', written=True, output='own executable is a file\n')
        record(summary={v: suite.verdicts.count(v) for v in ('pass', 'pending', 'fail')})
        return 1 if 'fail' in suite.verdicts else 2 if 'pending' in suite.verdicts else 0


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # its programs may crash: a core limit of 1 byte (0 still pipes to systemd-coredump)
    try:
        sys.exit(main())
    except (ValueError, OSError, sp.SubprocessError) as exc:
        sys.exit(f'native compiler setup: {exc}')
