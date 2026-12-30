"""Native execution and snapshot comparison for the focused case runner."""

from contextlib import contextmanager
from functools import cached_property
import json
import os
from pathlib import Path
import re
import resource
import shutil
import sys
import time

import case_cache
import case_files
import case_program as program
from case_program import lines, words, plain, variable, status
from case_runtime import HEAP, SANITIZE, injected, lacks_full, leaves
import case_snapshot as snapshot


def copy_case(case, dest):
    # Only testdata and a dependency's repository contain links that are themselves fixture inputs.
    shutil.copytree(case, dest, symlinks=True)
    for path in dest.rglob('*'):
        rel = path.relative_to(dest)
        if path.is_symlink() and not {'testdata', 'repos'} & {*rel.parts}:
            path.unlink()
            shutil.copyfile(case / rel, path)
    stand_in = case / 'std-files.txt'
    if stand_in.is_file():
        fill_std(dest / stand_in.read_text().strip())
    return dest


def fill_std(library, std=Path(__file__).resolve().parents[2] / 'lib/std'):
    """Give `library`, a case's stand-in for std, an empty file for each source of std that it has none of."""
    for source in std.rglob('*.kova'):
        path = library / source.relative_to(std)
        if not source.name.endswith('.test.kova') and not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()


def quoted(arg):
    return arg if re.fullmatch(r'[a-zA-Z0-9._/:=-]+', arg) else "'" + arg.replace("'", "'\\''") + "'"


def variant(line):
    flags, env = [], {}
    for word in words(line):
        if variable(word):
            name, value = plain(word).split('=', 1)
            env[name] = value
        else:
            flags.append(plain(word))
    heap = flags[:1] == ['heap']
    if heap:
        if any(flag.startswith('--sanitize') for flag in flags):
            raise ValueError('use separate lines for the checking heap and sanitizers')
        flags = flags[1:] + [HEAP]
    kind = flags.pop(0) if flags and flags[0] in ('build', 'check', 'dev') else 'test'
    return kind, flags, env, heap


def hosts(case):
    if not (case / 'host.c').is_file():
        return []
    path = case / 'host.txt'
    flags = list(lines(path)) if path.exists() else ['--sanitize']
    if not flags or len(flags) != len(set(flags)) or set(flags) - {'--sanitize', '--sanitize=thread'}:
        raise ValueError('host.txt must name at least one sanitizer, each once')
    return flags


def release_plan(case):
    # This sweep uses the base snapshot, not a runtime-specific override.
    text = snapshot.runtime_snapshot((case / 'expected.txt').read_bytes())
    first = re.split(rb'\n(?:test: |run: |library: )', text, maxsplit=1)[0]
    summary, status = snapshot.default_result(first)
    if status != b'0':
        return summary, status, False
    sections = snapshot.sections(text)
    library = next((s for s in sections if s.startswith(b'\nlibrary: ')), b'')
    if (case / 'host.c').is_file() and b'\nhost:\n' in library:
        return summary, status, True
    # A new run without a snapshot still requires a build. Only a recorded
    # compiler rejection rules it out, not a program that itself exits 1.
    for line in lines(case / 'runs.txt'):
        header = f'\nrun: {line}\n'.encode()
        section = next((s for s in sections if s.startswith(header)), b'')
        if not snapshot.rejected_run(section):
            return summary, status, True
    return summary, status, False


def expected_actions(case, mode, *, snapshot_dir=None):
    """Independent of execution: the default snapshot exit, not the child, authorizes runs."""
    yield 'test_default', None
    if mode == 'release-compile':
        if release_plan(case)[2]:
            yield 'build', None
        return
    for line in lines(case / 'tests.txt'):
        kind, flags, _, _ = variant(line)
        if not leaves(mode, kind, flags):
            yield kind if kind in ('build', 'check') else 'test_variant', line
    if case_files.default_section(snapshot_dir or case, mode).rpartition(b'\n')[2] == b'exit: 0':
        for line in lines(case / 'runs.txt'):
            if not leaves(mode, 'run', *program.run_args(line)):
                yield 'run', line
        if mode == 'ordinary':
            for flag in hosts(case):
                yield 'host', None if flag == '--sanitize' else flag
    if mode != 'ordinary':
        return
    if (case / 'expected-doc.txt').is_file():
        yield 'doc', None
    if (case / 'docs.txt').is_file():
        yield 'doc', 'docs.txt'
    yield 'format', None


class NativeDecline(ValueError):
    def __init__(self, err, blocker):
        super().__init__(err.decode(errors='replace'))
        self.blocker = blocker.decode(errors='replace')


class Case:
    target_flags = ()
    emulated = False
    windows = False
    mobile = android = False

    def __init__(self, kova, case, work, env, actions, mode='ordinary', *, verify_lowered=False):
        self.verify_lowered = verify_lowered
        self.mode = mode
        self.kova, self.case, self.work = kova, case, work
        self.env, self.actions = env, actions
        self.notes = []  # what a passing case's log says beside its row
        self.target = case_files.target(case)
        self.name = case.name
        self.dev = self.name.startswith('dev_')
        # The default snapshot tries every fix on the original errors, and
        # the layout probe compares only formatting and types. Variants run normally.
        self.diagnostic_env = env | {'KOVA_INTERNAL_TIDY': '0'} if self.dev or self.name.startswith('fmt_') else env
        self.cwd = self.copy if self.dev else case
        internals = case / 'internals.txt'
        self.internals = ['--internals=' + internals.read_text().strip(' \n')] if internals.exists() else []

    @cached_property
    def copy(self):
        return copy_case(self.case, self.work / 'dev-copy' / self.name)

    @contextmanager
    def action(self, kind, line=None):
        action = {'kind': kind}
        if line is not None:
            action['variant'] = line
        self.actions.append(action)
        (self.work / 'active').write_text(f'{kind}: {line or self.name}')
        start, cpu = time.monotonic_ns(), resource.getrusage(resource.RUSAGE_CHILDREN)
        try:
            yield
        finally:
            end = resource.getrusage(resource.RUSAGE_CHILDREN)
            action['cost'] = dict(wall_us=(time.monotonic_ns() - start) // 1000,
                                  cpu_us=round(1e6 * (end.ru_utime + end.ru_stime - cpu.ru_utime - cpu.ru_stime)))

    def runtime(self, flags):
        return injected(self.mode, flags)

    def run_hosts(self):
        actual = bytearray()
        for flag in hosts(self.case):
            with self.action('host', None if flag == '--sanitize' else flag):
                actual.extend(program.host(self, self.cwd, flag))
        return bytes(actual)

    def release(self, flags):
        return [] if self.dev or '--release' in flags else ['--release']

    def io_notes(self, text):
        if (self.case / 'io-note.txt').is_file():
            return text
        return re.sub(rb'^note\[threaded-io\]: [^\n]*\n?(?:  [^\n]*\n?){0,9}', b'', text, count=1, flags=re.M)

    @staticmethod
    def reject_blocked(kind, code, err):
        if code == 125:
            pattern = rb'^(?:.+:\d+:\d+: )?native ' + kind.encode() + rb' blocked(?: in .+)?: .+'
            if match := re.search(pattern, err, re.M):
                raise NativeDecline(err, match[0])

    def command(self, argv, cwd, env):
        if census := env.get('KOVA_INTERNAL_FACTS_CENSUS'):
            # Even one formatter action may check twice. Keep the receipts
            # separate so an extra report cannot cover a missing invocation.
            calls = self.actions[-1].setdefault('commands', [])
            reports = Path(census) / self.name / f'{len(self.actions) - 1}.{len(calls)}'
            reports.mkdir(parents=True)
            env = dict(env, KOVA_INTERNAL_FACTS_CENSUS=str(reports))
            calls.append(dict(input=str(cwd), argv=list(map(str, argv[1:]))))
        return program.command(argv, cwd, env)

    def compiler_argv(self, argv):
        if self.verify_lowered:
            argv.insert(2, '--internal-verify-lowered')
        if self.verify_lowered or self.mode == 'release-compile':
            # Record the actual command, not the options requested by the caller.
            self.actions[-1]['compiler_flags'] = [arg for arg in argv if str(arg).startswith('--')]
        return argv

    def build(self, dest, source, package, flags, release, env):
        argv = [self.kova, 'build', '--out-dir=.', *(['--release'] if release else []), *flags, source]
        code, out, err = program.command(self.compiler_argv(argv), dest, env)
        banner, newline, rest = err.partition(b'\n')
        if newline and banner.startswith(b'package ') and banner.endswith(b' at ' + os.fsencode(package)):
            err = rest
        return code, out, err

    def test(self, kind, flags, env):
        if kind == 'build':
            dest = self.work / f'build-{len(self.actions)}'
            dest.mkdir()
            paths = [f for f in flags if not f.startswith('-')]
            source = os.path.join(self.cwd, paths[-1] if paths else self.target)
            return self.build(dest, source, self.cwd, [f for f in flags if f.startswith('-')], not self.dev, env)
        target = [] if any(not f.startswith('-') for f in flags) else [self.target]
        if kind == 'check':
            return program.command([self.kova, 'check', *self.release([]), *flags, *target], self.copy, env)
        release = [] if kind == 'dev' else self.release(flags)
        runtime = self.runtime(flags)
        argv = [self.kova, 'test', *release, *runtime, *self.internals, *flags, *self.target_flags, *target]
        times = self.work / f'fix-{len(self.actions)}'
        if '--fixes' in flags:
            argv.insert(-1, f'--internal-fix-times={times}')
        code, out, err = self.command(self.compiler_argv(argv), self.copy if kind == 'dev' else self.cwd, env)
        if times.is_file():
            self.actions[-1]['fix_rechecks'] = json.loads(times.read_bytes())
        self.reject_blocked('test', code, err)
        mode = ' --release' if '--release' in argv else ''
        prefix = '\n    replay: '
        # A replay names the injected sanitizer, but not the internal heap flag.
        extra = ' ' + SANITIZE if SANITIZE in runtime else ''
        if self.emulated:  # A replay names only a target other than the host.
            extra += ''.join(' ' + f for f in self.target_flags)
        launcher = f'{prefix}{quoted(str(self.kova))} test{mode}{extra} '
        out = out.replace(launcher.encode(), f'{prefix}<kova> test{mode} '.encode())
        return code, out, err

    def docs(self, updates):
        wanted = self.case / 'expected-doc.txt'
        if wanted.exists():
            with self.action('doc'):
                code, out, err = program.command([self.kova, 'doc', '--list'], self.cwd, self.env)
                if code or err:
                    raise ValueError(f'doc --list failed ({code}): {err!r}')
                snapshot.compare(wanted.name, wanted.read_bytes(), out)
        if not (self.case / 'docs.txt').is_file():
            return b''
        with self.action('doc', 'docs.txt'):
            parts = []
            for line in lines(self.case / 'docs.txt'):
                args = list(map(plain, words(line)))
                cwd = self.cwd
                banner = '$ kova doc ' + line
                if args[:1] == ['cd'] and args[2:3] == ['&&']:
                    cwd = cwd / args[1]
                    banner = f'$ cd {quoted(args[1])} && kova doc' + ''.join(' ' + quoted(a) for a in args[3:])
                    args = args[3:]
                code, out, err = program.command([self.kova, 'doc', *args], cwd, self.env)
                if code < 0:
                    raise ValueError(f'doc interrupted ({code})')
                parts.append(banner.encode() + b'\n' + out + (b'stderr:\n' if err else b'') + err + status(code))
            actual = b'\n'.join(parts)
            wanted = self.case / 'expected-docs.txt'
            if not wanted.exists():
                return b'\ndoc:\n' + actual
            if updates is not None:
                updates[wanted] = actual
            else:
                snapshot.compare(wanted.name, wanted.read_bytes(), actual)
            return b''

    def formatter(self, release):
        cwd = copy_case(self.case, self.work / self.name)
        sources = {str(p.relative_to(cwd)).encode(): p.read_bytes() for p in cwd.rglob('*.kova')
                   if 'testdata' not in p.relative_to(cwd).parts and p.is_file()}
        writes = self.dev or self.name.startswith('fmt_')
        argv = [self.kova, 'check', *([] if writes else ['--internal-format-probe']), self.target]
        env = self.diagnostic_env
        code, out, err = self.command(argv, cwd, env)
        if err or code < 0 or (not writes and code):
            raise ValueError(f'formatter failed ({code}): {out + err!r}')
        reported = {name for name in sources if re.search(rb'^' + re.escape(name) + rb':.*: error\[(?:format|untyped-local)\]: ', release, re.M)}
        if not writes:
            if sorted(out.splitlines(True)) != sorted(name + b'\n' for name in reported):
                raise ValueError(f'format probe listed {out!r}, expected {reported}')
            return b''
        changed = {}
        for name, original in sources.items():
            after = (cwd / os.fsdecode(name)).read_bytes()
            if after != original:
                changed[name] = after
        listed = set(re.findall(rb'^(?:formatted|typed)  (.*)$', out, re.M))
        if changed.keys() != listed or listed != reported:
            raise ValueError(f'formatter changed {list(changed)}, listed {listed}, expected {reported}')
        code, out, err = self.command(argv, cwd, env)
        if code < 0 or err or re.search(rb'^(?:formatted|typed)  ', out, re.M) or any(
                (cwd / os.fsdecode(name)).read_bytes() != text for name, text in (sources | changed).items()):
            raise ValueError(f'second format pass failed or rewrote a file: {out + err!r}')
        return b''.join(b'\nformat: ' + name + b'\n' + snapshot.hunks(sources[name], changed[name])
                        for name in sorted(changed))

    def run_lines(self):
        runs = self.case / 'runs.txt'
        for line in runs.read_bytes().decode().split('\n') if runs.exists() else ():
            if line.startswith('# cwd-symlink: '):
                name = line.removeprefix('# cwd-symlink: ')
                if not re.fullmatch(r'[a-zA-Z0-9_.-]+', name) or name in ('.', '..'):
                    raise ValueError(f'bad cwd link: {name}')
                link = Path(self.env['TMPDIR']) / name
                if not link.exists() or link.resolve() != self.cwd.resolve():
                    link.symlink_to(self.cwd)
            if line and not line.startswith('#'):
                yield line

    def release_compile(self):
        summary, status, build = release_plan(self.case)
        with self.action('test_default'):
            code, out, err = self.test('test', [], self.env)
        if err or code < 0 or str(code).encode() != status or snapshot.last_line(out) != summary:
            raise ValueError(f'kova test --release (exit {code}): {out + err!r}; '
                             f'expected {summary!r}, exit {status!r}')
        if build:
            with self.action('build'):
                dest = self.work / 'release-build'
                dest.mkdir()
                source = (self.case / self.target).resolve(strict=True)
                code, out, err = self.build(dest, source, source, [], True, self.env)
                self.reject_blocked('build', code, err)
                if code:
                    raise ValueError(f'kova build --release (exit {code}): {out + err!r}')

    def run(self, update=False):
        path, reason, wanted = case_files.snapshot_file(self.case, self.mode)
        if sys.platform == 'darwin' and (self.case / 'io-note.txt').is_file():
            # A threads-only host never announces a choice of I/O backend.
            wanted = snapshot.without_io_notes(wanted)
        updates = {} if update else None
        ordinary = self.mode == 'ordinary'
        if not ordinary:
            wanted = snapshot.runtime_snapshot(wanted)
        remaining = None

        def retained(kind, line, flags, args=()):
            nonlocal remaining
            if not leaves(self.mode, kind, flags, args):
                return False
            if remaining is None:
                remaining = iter(snapshot.sections(snapshot.runtime_snapshot(wanted)))
            # Consume each excluded occurrence once, in fixture order. The final
            # comparison still checks its position relative to executed actions.
            label = 'run' if kind == 'run' else 'test'
            header = f'\n{label}: {line}\n'.encode()
            for section in remaining:
                if section.startswith(header):
                    actual.extend(section)
                    if lacks_full(kind, args):
                        print(f'{self.name}: host lacks /dev/full; kept snapshot of {line}', file=sys.stderr)
                    return True
            raise ValueError(f'missing snapshot section: {line}')

        with self.action('test_default'):
            code, out, err = self.test('test', ['--fixes'], self.diagnostic_env)
            if err or code < 0:
                raise ValueError(f'kova test failed ({code}): {out + err!r}')
            snapshot.check_kind(self.name, out)
            release = b'' if self.dev else out.partition(b'\n\nfix of ')[0]
            actual = bytearray(snapshot.diagnostics(self.name, self.io_notes(out), True) + status(code))
        for line in lines(self.case / 'tests.txt'):
            kind, flags, env, heap = variant(line)
            if retained(kind, line, flags):
                continue
            with self.action(kind if kind in ('check', 'build') else 'test_variant', line):
                result, out, err = self.test(kind, flags, self.env | env)
                if result < 0:
                    raise ValueError(f'{kind} interrupted ({result})')
                if heap and result:
                    raise ValueError(f'checking-heap test failed: {out + err!r}')
                actual.extend(f'\ntest: {line}\n'.encode() + snapshot.diagnostics(self.name, self.io_notes(out), False)
                              + err + status(result))
        if code == 0:
            for line in self.run_lines():
                flags, args = program.run_args(line)
                if retained('run', line, flags, args):
                    continue
                with self.action('run', line):
                    actual.extend(f'\nrun: {line}\n'.encode() + program.program(self, self.cwd, line, flags, args))
            if ordinary:
                actual.extend(self.run_hosts())
            elif (self.case / 'host.c').is_file():
                _, marker, host = wanted.partition(b'\nlibrary: ')
                actual.extend(marker + host)
        if ordinary:
            actual.extend(self.docs(updates))
            with self.action('format'):
                actual.extend(self.formatter(release))
        if updates is not None:
            updates[path] = reason + actual
            for target, data in updates.items():
                if target.is_symlink():
                    raise ValueError(f'cannot update symlink {target.name}')
                target.write_bytes(data)
        elif not snapshot.matches(wanted, bytes(actual)):
            snapshot.compare('expected', wanted, bytes(actual))


def execute(kova, case, work, shared, mode, update=False, *, verify_lowered=False):
    tmp = work / 'tmp'
    tmp.mkdir()
    cc = os.environ.get('CC', '').split() or ['cc']
    row = {'case': case.name, 'class': case_files.case_class(case), 'status': 'not-run'}
    actions = []
    if reason := case_files.missing(case, tmp, cc):
        return row, actions, f'skip {case.name}: {reason}, which its `needs.txt` names; expected.txt kept'
    try:
        if mode == 'release-compile' and case.name.startswith('dev_'):
            case_files.target(case)
            return row, actions, ''
        if mode in ('checked-heap', 'sanitized-runtime') and not snapshot.executable(case):
            return row, actions, ''
        env = case_files.environment(case, tmp, cc)
        case_cache.share_cache(case, tmp, shared)
        job = Case(kova, case, work, env, actions, mode, verify_lowered=verify_lowered)
        if mode == 'release-compile':
            job.release_compile()
        else:
            job.run(update)
    except (OSError, ValueError) as exc:
        row['status'] = 'fail'
        if mode == 'release-compile' and isinstance(exc, NativeDecline):
            row.update(status='decline', first_blocker=exc.blocker)
        return row, actions, f'FAIL {case.name}: {exc}'
    row['status'] = 'pass'
    return row, actions, ''
