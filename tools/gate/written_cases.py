"""Written-static pass: build each program, then execute it for each eligible run."""

from collections import Counter
from functools import cached_property
import hashlib
import mmap
import os
from pathlib import Path
import re
import stat
import struct
import sys
import tomllib

import case_cache
import case_files
import case_program as program
import case_snapshot as snapshot
import run_cases


def link(path):
    """Distinguish the native writer from a system link, not just static from dynamic."""
    with path.open('rb') as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as elf:
        def fields(fmt, at):
            try:
                return struct.unpack_from('<' + fmt, elf, at)
            except (struct.error, OverflowError) as exc:
                raise ValueError('truncated ELF') from exc

        kind, machine, entry, ph, sh = fields('HH4xQQQ', 16)
        ps, pn, ss, sn, strings = fields('5H', 54)
        if (elf[:6] != b'\x7fELF\x02\x01' or machine != 62 or kind not in (2, 3)
                or not entry or ps != 56 or not pn):
            raise ValueError('not an x86-64 executable')
        load, interp, tls, stack = 1, 3, 7, 0x6474e551
        executable = glibc = False
        native = kind == 2
        for i in range(pn):
            segment, flags, offset, address, size = fields('IIQQ8xQ', ph + i * ps)
            if segment == load and flags & 1 and address <= entry < address + size:
                executable = True
            if segment == interp:
                if offset + size > len(elf):
                    raise ValueError('truncated ELF interpreter')
                loader = elf[offset:offset + size]
                if glibc or not loader.startswith(b'/') or os.path.basename(loader) != b'ld-linux-x86-64.so.2\0':
                    raise ValueError('unknown ELF interpreter')
                glibc = True
            native &= segment in (load, tls, stack)
            if i == 0:
                native &= segment == load and not flags & 1 and offset == 0
        if not executable:
            raise ValueError('no executable entry point')
        if glibc:
            return 'glibc_linked'
        if not native or segment != stack:
            raise ValueError('unknown static ELF')
        if sh:
            if not 0 < strings < sn or ss != 64:
                raise ValueError('invalid section table')
            offset, size = fields('QQ', sh + strings * ss + 24)
            if size > 128 or offset + size > len(elf):
                raise ValueError('unknown section names')
            names = elf[offset:offset + size]
            sections = [names[fields('I', sh + i * ss)[0]:].partition(b'\0')[0] for i in range(1, sn)]
            if not re.fullmatch(rb'\.rodata\0\.text(\0\.data)?(\0\.tdata)?(\0\.tbss)?(\0\.bss)?\0\.symtab\0\.strtab\0\.shstrtab',
                                b'\0'.join(sections)):
                raise ValueError('unknown static ELF sections')
        return 'musl'


def runs(text, lines, native=False, *, host=None):
    """Consume the oracle in order. Repeated identical commands can have different results."""
    _, sep, rest = text.partition(b'\nrun: ')
    if not sep:
        return
    remaining = (sep + rest).partition(b'\nlibrary: ')[0]
    for line in lines:
        header = f'\nrun: {line}\n'.encode()
        if not remaining.startswith(header):
            raise ValueError(f'missing run snapshot: {line}')
        end = remaining.find(b'\nrun: ', 1)
        section, remaining = (remaining, b'') if end < 0 else (remaining[:end], remaining[end:])
        flags, args = program.run_args(line)
        sanitized = not native and any(flag.startswith('--sanitize') for flag in flags)
        missing = (list(map(program.plain, args[-2:])) == ['>', '/dev/full']
                   and not (Path('/dev/full').exists() if host is None else host.startswith('linux-')))
        yield line, flags, args, None if sanitized or missing or snapshot.rejected_run(section) else section[len(header):]
    if remaining:
        raise ValueError('unconsumed run snapshot')


def target_tests(case, text, target, *, native=None):
    """Only tests whose snapshot shows execution, in fixture order (including repeats). `emcc` compiles a page's C
    whatever `$CC` names: a line that differs from an earlier one by its `CC=` alone is skipped there."""
    if native is None:
        native = target == case_files.HOST
    ran = [('test', [], {})]
    default, *sections = re.split(rb'(?=\ntest: )', re.split(rb'\n(?:run|library): ', text, maxsplit=1)[0])
    if snapshot.ran_tests(default.rpartition(b'\nexit: ')[0]):
        yield None, 'test', ['--fixes'], {}, default
    for line in program.lines(case / 'tests.txt'):
        header = f'\ntest: {line}\n'.encode()
        if not sections or not sections[0].startswith(header):
            continue
        section = sections.pop(0)[len(header):]
        if not snapshot.ran_tests(section.rpartition(b'\nexit: ')[0]):
            continue
        kind, flags, env, _ = run_cases.variant(line)
        if kind not in ('build', 'check'):
            skipped = not native and any(f.startswith('--sanitize') for f in flags)
            if target == 'browser-wasm':
                same = kind, flags, {name: value for name, value in env.items() if name != 'CC'}
                skipped |= 'CC' in env and same in ran
                ran.append(same)
            yield line, kind, flags, env, None if skipped else section
    if sections:
        raise ValueError('unconsumed test snapshot')


def target_refusal(code, output, later=None):
    if code != 1:
        return
    errors = re.finditer(rb'^(?:[^:\n]+:\d+:\d+: )?(error(?:\[[-\w]+\])?: [^\n]*)', output, re.M)
    first = next(errors, None)
    if first and re.match(rb'error\[package-target\]: `--target=(?:android-(?:arm64|x86_64)|ios-arm64)` names a target this package is not for:', first[1]):
        raise Decline(first[0].decode(errors='replace'))
    if first and re.fullmatch(rb"error\[(?:not-supported|target-limit|target-lacks|not-built)\]: .*"
                              rb"|error\[c-header\]: '.+' not found", first[1]):
        # The first error decides a decline. Keep the rest for the stricter missing-SDK verdict.
        if later is not None:
            later.extend(error[0].decode(errors='replace') for error in errors)
        raise Decline(first[0].decode(errors='replace'))


def has_hosts(case, text):
    return (case / 'host.c').is_file() and b'\nhost:\n' in text.partition(b'\nlibrary: ')[2]


class Decline(Exception):
    pass


# Replay diagnostics on the actual stderr (possibly a controlling terminal) before exec.
# Exec in place: the watchdog and signal scripts already supervise this process directly.
LAUNCH = '''import os, signal, sys
report, file, *argv = sys.argv[1:]
if report:
    with open(report, 'rb') as f:
        sys.stderr.buffer.write(f.read())
        sys.stderr.buffer.flush()
for sig in (signal.SIGPIPE, signal.SIGXFSZ):
    signal.signal(sig, signal.SIG_DFL)
os.execvp(file, argv)
'''


def sets_release(case):
    return any(b'\n[release]' in path.read_bytes() for path in case.rglob('kova.toml'))


def contents(root):
    """A run can rewrite the case, its executable or the diagnostics replayed with it."""
    files = {}
    for path in root.rglob('*'):
        mode = path.lstat().st_mode
        if stat.S_ISREG(mode):
            with path.open('rb') as source:
                files[path] = mode, hashlib.file_digest(source, 'sha256').digest()
        elif stat.S_ISDIR(mode):
            files[path] = mode
        else:
            return None  # In particular, don't assume a link's target is unchanged.
    return files


class Written(run_cases.Case):
    unjudged = False  # Build and run everything, whatever comes of it: the runs are judged another time.
    developed = False  # A development build is held to a release build's snapshot.

    @cached_property
    def copy(self):
        return run_cases.copy_case(self.case, Path(self.env['TMPDIR']) / 'dev-copy' / self.name)

    def build_program(self, flags, env):
        # One case, target and mode per pass. Variables on a run line reach the compiler too.
        options = (*self.release(flags), *self.runtime(flags), *self.target_flags, *flags)
        try:
            launch, linkage, compiler_flags = self.program(options, env)
        except ValueError as exc:
            if self.mobile:
                raise RuntimeError(f'no device program: {exc}') from exc
            raise
        if linkage:
            self.counts[linkage] += 1
            if self.verify_lowered:
                self.actions[-1].update(link=linkage, compiler_flags=compiler_flags)
        return launch

    def program(self, options, env):
        key = options, frozenset(env.items())
        reuse = (self.reuse and '--no-cache' not in options and env.get('KOVA_CACHE') != '0'
                 and env.get('KOVA_INTERNAL_REUSE') == 'off')
        inputs = contents(self.cwd) if reuse else None
        if key in self.programs:
            before, folder, products, result = self.programs[key]
            if inputs == before and contents(folder) == products:
                return result
            del self.programs[key]
        folder, result = self.compile_program(options, env)
        # A development build may itself have rewritten the sources.
        if inputs is not None and inputs == contents(self.cwd) and (products := contents(folder)):
            self.programs[key] = inputs, folder, products, result
        return result

    def compile_program(self, options, env):
        number = sum(self.counts[key] for key in ('passed', 'failed', 'declined', 'skipped'))
        dest = Path(self.env['TMPDIR']) / f'written-{number}' / 'output'
        dest.mkdir(parents=True)
        argv = [self.kova, 'build', f'--out-dir={dest}', *options, self.target]
        code, out, err = program.command(self.compiler_argv(argv), self.cwd, env)
        if code == 125:
            match = re.search(rb'^(?:.+:\d+:\d+: )?native build blocked(?: in .+)?: .+$', err, re.M)
            if match:
                raise Decline(match[0].removeprefix(b'native build blocked: ').decode(errors='replace'))
        if self.target_flags:
            target_refusal(code, err, self.later_errors)
        if code or self.windows and re.search(rb'^(?:.*:\d+:\d+: )?error(?:\[.*?\])?: ', out + err, re.M):
            raise ValueError(f'build failed ({code}): {out + err!r}')
        files = list(dest.iterdir())
        if self.target_flags == ['--target=browser-wasm']:
            # A page, whose program is one of these.
            files = [file for file in files if file.name in ('app.wasm', 'app.c.js')]
        if len(files) != 1 or files[0].is_symlink() or not files[0].is_file():
            raise ValueError('expected one written executable')
        if self.windows and files[0].suffix != '.exe':
            raise ValueError(f'expected a Windows executable, got {files[0].name}')
        program_file = str(files[0])
        launch = [program_file, files[0].name]  # What to execute, and its arguments from the name on.
        linkage = None
        if self.emulated:
            # As `kova run` starts it: the words of the command, and qemu-user by way of `kova`, with the program's name.
            runner = os.environ['KOVA_INTERNAL_RUNNER'].split()
            launch = [runner[0], *runner, program_file]
            if os.path.basename(runner[0]).startswith('qemu-'):
                launch = [self.kova, self.kova, '--internal-exec-qemu', *runner, '-0', files[0].name, program_file]
        elif not self.target_flags:
            linkage = link(files[0])
        report = ''
        if err:
            report = dest.parent / 'build.stderr'
            report.write_bytes(err)
        command = [sys.executable, '-I', '-S', '-c', LAUNCH, report, *launch]
        return dest.parent, (command, linkage, self.actions[-1].get('compiler_flags'))

    @cached_property
    def sets_release(self):
        return sets_release(self.case)

    def leaves(self, line):
        """Whether the line of the case isn't for this pass: it is of what the case sets for a release build alone, or gives
        a program that runs on another machine a device of this one."""
        return (self.developed and ('KOVA_INTERNAL_OPT=' in (line or '') or self.sets_release)
                or self.windows and (line or '').endswith('> /dev/full'))

    def device_exits(self, expected, code=None, *, output=b''):
        if not self.mobile:
            return
        receipt = self.work / 'device-exits'
        exits = receipt.read_bytes() if receipt.exists() else b''
        receipt.unlink(missing_ok=True)
        if len(exits) != expected or code is not None and exits[0] != code:
            # A lost runner is a worker error, not a program failure an exception can cover.
            raise RuntimeError(f'expected {expected} device exits, got {list(exits)}; runner status {code}; '
                               f'output tail: {output[-2000:]!r}')

    def execute_tests(self, lane, tests, failures):
        for line, kind, flags, env, wanted in tests:
            if wanted is None or self.leaves(line):
                self.counts['skipped'] += 1
                continue
            self.counts['failed'] += 1
            with self.action('test_variant' if line else 'test_default', line):
                code, out, err = self.test(kind, flags, self.env | env)
                if self.unjudged:
                    self.counts['skipped'] += 1
                    self.counts['failed'] -= 1
                    continue
                shown = snapshot.diagnostics(self.name, self.io_notes(out), False) + err
                if self.emulated and not self.windows:
                    shown = re.sub(rb'^ *qemu: uncaught target signal \d+ \(.*\)(?: - core dumped)?(?:\n|\Z)',
                                   b'', shown, flags=re.M)
                try:
                    target_refusal(code, shown, self.later_errors)
                except Decline as exc:
                    self.device_exits(0, output=shown)
                    self.counts['declined'] += 1
                    lane.setdefault('blockers', []).append(str(exc))
                else:
                    if self.mobile:
                        # A compiler rejection has no launch. Only the exact listed diagnostic can excuse it.
                        error = re.search(rb'^.*?\b(error\[[-\w]+\]: .+)$', shown, re.M) if code == 1 else None
                        if error and not (self.work / 'device-exits').exists():
                            diagnostic = error[1]
                            if diagnostic.startswith(b'error[c-header]:'):
                                # The wrapper names the header, not the SDK restriction that rejected it.
                                diagnostic = next((line for line in shown.splitlines() if b': error: ' in line), diagnostic)
                            lane['build_error'] = diagnostic.decode(errors='replace')
                        else:
                            summary = snapshot.last_line(wanted.rpartition(b'\nexit: ')[0])
                            self.device_exits(int(summary.split()[0]), output=shown)
                    actual = shown + program.status(code)
                    if self.developed:
                        actual, wanted = snapshot.without_traces(actual), snapshot.without_traces(wanted)
                    if not snapshot.matches(wanted, actual):
                        try:
                            snapshot.compare(line or 'default tests', wanted, actual)
                        except ValueError as exc:
                            if not self.mobile:
                                raise
                            failures.append(str(exc))
                            continue
                    self.counts['passed'] += 1
                self.counts['failed'] -= 1

    def windows_host(self, text):
        """One unsanitized host. The first library snapshot gives its declarations, exports and run."""
        dest = self.work / 'library'
        dest.mkdir()
        source = (self.cwd / self.target).resolve()
        code, out, err = self.build(dest, source, source, self.target_flags, release=not self.dev, env=self.env)
        target_refusal(code, err)
        headers = list(dest.glob('*.h'))
        if code or len(headers) != 1:
            raise ValueError(f'DLL build failed ({code}): {out + err!r}')
        header, = headers
        dll, archive = header.with_suffix('.dll'), header.with_suffix('.lib')
        if not dll.is_file() or not archive.is_file() or list(dest.glob('*.a')):
            raise ValueError(f'wrong DLL products: {list(dest.iterdir())}')
        api = header.read_bytes()
        if api.splitlines()[1] != f'// Link {archive.name} and ship {dll.name}.'.encode():
            raise ValueError('missing DLL link instructions')
        library = text.partition(b'\nlibrary: ')[2].partition(b'\nlibrary: ')[0]
        declarations, _, wanted = library.partition(b'host:\n')
        if b'symbols: ' in declarations:
            expected = declarations.partition(b'| #ifndef ')[2].partition(b'symbols: ')[0]
            actual = program.quoted(api, self.env).partition(b'| #ifndef ')[2]
            if expected != actual:
                snapshot.compare('DLL header', expected, actual)
        code, out, err = program.command(['llvm-readobj', '--coff-exports', '--coff-imports', dll], dest, self.env)
        exports = sorted(re.findall(rb'Export \{\s+Ordinal: \d+\s+Name: (\S+)', out))
        imports = re.findall(rb'import \{\s+name: (\S+)', out.lower())
        if code or not imports or any(name.startswith(b'lib') for name in imports):
            raise ValueError(f'unexpected DLL imports: {imports}, {err!r}')
        if exports != program.header_functions(api):
            raise ValueError(f'DLL exports disagree with header: {exports}')
        # The relay carries the current directory as well as the executable. Keep the DLL in the former,
        # so cases building libraries of the same name cannot pick up each other's.
        exe = dest / 'host.exe'
        cc = self.env['CC'].split()
        headers_dir = Path(__file__).parent
        code, out, err = program.command([*cc, '-Wall', '-Wextra', '-Werror', '-static', '-Wl,--no-insert-timestamp',
                                          f'-ffile-prefix-map={headers_dir}=.', '-I', dest, '-I', headers_dir,
                                          'host.c', archive, '-lwinpthread', '-o', exe], self.cwd, self.env)
        if code:
            raise ValueError(f'host.c failed to compile: {out + err!r}')
        folder = dest / self.name
        folder.mkdir()
        dll.rename(folder / dll.name)
        result = program.command([*self.env['KOVA_INTERNAL_RUNNER'].split(), exe], folder, self.env)
        override = self.case / 'expected-host-windows.txt'
        if override.exists():
            wanted = override.read_bytes().partition(b'\n')[2]
        code, out, err = result
        return wanted, program.streams((code, out.replace(b'\r\n', b'\n'), err.replace(b'\r\n', b'\n')), self.env)

    def execute(self, lane, text, target, tests):
        native = target == case_files.HOST
        self.emulated = bool(target and not native)
        self.windows = bool(target) and target.startswith('windows-')
        self.android = bool(target) and target.startswith('android-')
        self.mobile = self.android or target == 'ios-arm64'
        self.counts = counts = lane['actions']
        failures = []
        if target:
            self.target_flags = [f'--target={target}']
            self.execute_tests(lane, tests, failures)
        declined_run = False
        self.programs = {}
        for line, flags, args, wanted in runs(text, self.run_lines(), native, host=target if self.mobile else None):
            if wanted is None or self.leaves(line):
                counts['skipped'] += 1
                continue
            counts['failed'] += 1
            with self.action('run', line):
                try:
                    actual = program.program(self, self.cwd, line, flags, args, build=self.build_program)
                    if self.unjudged:
                        counts['skipped'] += 1
                        counts['failed'] -= 1
                        continue
                    if self.developed:
                        actual, wanted = snapshot.without_traces(actual), snapshot.without_traces(wanted)
                    if not snapshot.matches(wanted, actual):
                        if target == 'ios-arm64':
                            lane['mismatch'] = f'{line}: {actual!r}'
                        snapshot.compare(line, wanted, actual)
                except Decline as exc:
                    declined_run = True
                    counts['declined'] += 1
                    lane.setdefault('blockers', []).append(str(exc))
                except program.MissingInput as exc:
                    # A declined producer, or one that hasn't run, cannot supply its scratch input to a later action.
                    if not (declined_run or self.unjudged) or not Path(exc.filename).is_relative_to(self.env['TMPDIR']):
                        raise
                    counts['skipped'] += 1
                except ValueError as exc:
                    failures.append(str(exc))
                    continue
                else:
                    counts['passed'] += 1
                counts['failed'] -= 1
        if failures:
            raise ValueError('\n'.join(failures))
        if target and has_hosts(self.case, text):
            if self.emulated and not self.windows:
                counts['skipped'] += 1
                return
            # Each host is timed, but the library snapshot has one outcome.
            counts['failed'] += 1
            try:
                if self.windows:
                    with self.action('host', None):
                        wanted, actual = self.windows_host(text)
                else:
                    wanted = text[text.index(b'\nlibrary: '):]
                    actual = self.run_hosts()
            except Decline as exc:
                counts['declined'] += 1
                lane.setdefault('blockers', []).append(str(exc))
            except run_cases.NativeDecline as exc:
                counts['declined'] += 1
                lane.setdefault('blockers', []).append(exc.blocker)
            else:
                if not self.unjudged and not snapshot.matches(wanted, actual):
                    snapshot.compare('C hosts', wanted, actual)
                counts['passed'] += 1
            counts['failed'] -= 1


def oracle(case, target=None, *, host=None):
    # An override is of the host system, not of Windows or mobile.
    portable = bool(target) and target.startswith(('windows-', 'android-', 'ios-'))
    text = (case / 'expected.txt').read_bytes() if portable else case_files.snapshot_file(case, host=host)[2]
    if (target or case_files.HOST).startswith(('macos-', 'browser-', 'windows-', 'android-', 'ios-')) and (case / 'io-note.txt').is_file():
        # A threads-only target never announces a choice of I/O backend.
        text = snapshot.without_io_notes(text)
    return snapshot.runtime_snapshot(text)


def detail(status='not-run'):
    return dict(status=status, actions=dict(passed=0, declined=0, failed=0, skipped=0, musl=0, glibc_linked=0))


def run(kova, case, work, shared, target=None, *, verify_lowered=False, unjudged=False,
        development=False, heap=False):
    lane = detail()
    row = {'case': case.name, 'class': case_files.case_class(case), 'status': 'not-run', 'written_static': lane}
    actions = []
    tmp = work / 'tmp'
    tmp.mkdir()
    cc = os.environ.get('CC', '').split() or ['cc']
    if reason := case_files.missing(case, tmp, cc, target or case_files.HOST):
        return row, actions, f'skip {case.name}: {reason}, which its `needs.txt` names; expected.txt kept'
    try:
        text = oracle(case, target)
        tests = list(target_tests(case, text, target)) if target else []
        if tests or b'\nrun: ' in text or (target and has_hosts(case, text)):
            env = case_files.environment(case, tmp, cc)
            shared_cache = case_cache.share_cache(case, tmp, shared)
            job = Written(kova, case, work, env, actions, verify_lowered=verify_lowered)
            job.unjudged = unjudged
            job.reuse = shared_cache and text.count(b'\nrun: ') > 1
            if heap:
                job.mode = 'checked-heap'
            if development and not job.dev:
                # A development build may rewrite its sources.
                job.dev, job.cwd, job.developed = True, job.copy, True
            job.later_errors = [] if target == 'browser-wasm' else None
            job.execute(lane, text, target, tests)
            if job.later_errors:
                row['later_errors'] = job.later_errors
    except (OSError, ValueError) as exc:
        row['status'], lane['status'] = 'fail', 'failed'
        message = f'FAIL {case.name}: {exc}'
    else:
        message = ''
        if 'blockers' in lane:
            row['status'], lane['status'] = 'decline', 'declined'
        elif lane['actions']['passed']:
            row['status'], lane['status'] = 'pass', 'passed'
    if 'blockers' in lane:
        row['blockers'] = lane.pop('blockers')
        row['first_blocker'] = row['blockers'][0]
    return row, actions, message


def summary(details, target=None):
    cases = Counter(d['status'] for d in details)
    totals = Counter()
    for d in details:
        totals.update(d['actions'])
    if target:
        return (f"{target} outcomes: {cases['passed']} passed, {cases['declined']} not yet, "
                f"{cases['failed']} failed, {cases['not-run']} not run",
                f"{target} runs: {totals['passed']} passed, {totals['declined']} not yet, "
                f"{totals['failed']} failed, {totals['skipped']} not run")
    return (f"written-static cases: {cases['passed']} passed, {cases['declined']} declined, "
            f"{cases['failed']} failed, {cases['not-run']} not run",
            f"written-static actions: {totals['passed']} passed, {totals['declined']} declined, "
            f"{totals['failed']} failed, {totals['skipped']} not run; {totals['musl']} musl, "
            f"{totals['glibc_linked']} glibc-linked")


def system_link(case):
    # A build leaves test files unread, so their imports of c and their
    # exports don't enter the program's C interface.
    for manifest in case.rglob('kova.toml'):
        c = tomllib.loads(manifest.read_text()).get('c', {})
        if c.get('sources') or c.get('libs'):
            return True
    for source in case.rglob('*.kova'):
        if not source.name.endswith('.test.kova') and re.search(rb'^(import c\b|(export )?c fn )', source.read_bytes(), re.M):
            return True
    return False


def plan(case, target, skipped, native):
    host = target if native or target and target.startswith(('android-', 'ios-')) else None
    text = b'' if skipped else oracle(case, target, host=host)
    expected = list(runs(text, program.lines(case / 'runs.txt'), native, host=host))
    active = [('run', line) for line, _, _, wanted in expected if wanted is not None]
    excluded = len(expected) - len(active)
    host_variants = []
    if target and not skipped:
        tests = list(target_tests(case, text, target, native=native))
        selected = [('test_variant' if line else 'test_default', line)
                    for line, _, _, _, wanted in tests if wanted is not None]
        excluded += len(tests) - len(selected)
        active = selected + active
        if has_hosts(case, text):
            if target.startswith('windows-'):
                active.append(('host', None))
            elif native:
                host_variants = [('host', None if flag == '--sanitize' else flag) for flag in run_cases.hosts(case)]
            else:
                excluded += 1
    return expected, active, excluded, host_variants


def runnable(case, target, *, native, development=False):
    _, active, _, hosts = plan(case, target, False, native)
    if hosts or ('host', None) in active:
        return True
    if target.startswith('windows-'):
        active = [(kind, line) for kind, line in active if not (line or '').endswith('> /dev/full')]
    if development and not case.name.startswith('dev_'):
        return any('KOVA_INTERNAL_OPT=' not in (line or '') for _, line in active) and not sets_release(case)
    return bool(active)


def validate(case, row, skipped, actions, target=None, *, verify_lowered=False):
    native = target == case_files.HOST
    expected, active, excluded, host_variants = plan(case, target, skipped, native)
    lane = row['written_static']
    counts = lane['actions']
    if (not isinstance(counts, dict) or counts.keys() != detail()['actions'].keys()
            or any(type(n) is not int or n < 0 for n in counts.values())):
        raise ValueError(f'{case.name}: invalid written counts')
    if verify_lowered:
        receipts = row['timing']['actions']
        outputs = (wanted for _, _, _, wanted in expected if wanted is not None)
        for action, wanted in zip(receipts, outputs, strict=True):
            code = action.get('exit')
            if type(code) is not int or not wanted.endswith(program.status(code)):
                raise ValueError(f'{case.name}: missing or wrong written exit')
        links = Counter(a.get('link') for a in receipts)
        if links != Counter(musl=counts['musl'], glibc_linked=counts['glibc_linked']):
            raise ValueError(f'{case.name}: inconsistent written links')
        if receipts:
            expected_link = 'glibc_linked' if system_link(case) else 'musl'
            if links[expected_link] != len(receipts):
                wrong = 'static' if expected_link == 'glibc_linked' else 'dynamic'
                raise ValueError(f'{case.name}: unexpected {wrong} executable')
    status, result = ('pass', 'passed') if active or host_variants else ('not-run', 'not-run')
    blocked = counts['declined']
    if target and blocked:
        status, result = 'decline', 'declined'
        reasons = row.get('blockers', [])
        if (len(reasons) != blocked or not all(isinstance(r, str) and r for r in reasons)
                or row.get('first_blocker') != reasons[0]):
            raise ValueError(f'{case.name}: missing or inconsistent target refusal')
    elif blocked or 'first_blocker' in row or 'blockers' in row:
        raise ValueError(f'{case.name}: unexpected refusal')
    # A failed action can stop the case early, but must still appear in order.
    failed = counts['failed']
    if target and failed:
        status, result = 'fail', 'failed'
        if not native and not target.startswith(('android-', 'ios-')):
            active = active[:len(actions)]
            excluded = min(excluded, counts['skipped'])
    # A declined producer can leave a later action without its scratch input.
    extra = counts['skipped'] - excluded
    outcomes = len(active) + bool(host_variants)
    if (actions != active + host_variants or row['status'] != status or lane['status'] != result
            or (failed and not target) or extra < 0 or (extra and not blocked)
            or counts['passed'] + blocked + failed + extra != outcomes
            or counts['musl'] + counts['glibc_linked'] != (0 if target else len(active))):
        raise ValueError(f'{case.name}: wrong written actions or status')
