"""Host written-static pass: build each eligible run, then execute the file it produced."""

from collections import Counter
from functools import cached_property
import mmap
import os
from pathlib import Path
import re
import struct
import sys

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


def runs(case, lines):
    """Consume the oracle in order. Repeated identical commands can have different results."""
    text = snapshot.runtime_snapshot(case_files.snapshot(case))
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
        sanitized = any(flag.startswith('--sanitize') for flag in flags)
        missing = list(map(program.plain, args[-2:])) == ['>', '/dev/full'] and not Path('/dev/full').exists()
        yield line, flags, args, None if sanitized or missing or snapshot.rejected_run(section) else section[len(header):]
    if remaining:
        raise ValueError('unconsumed run snapshot')


class Decline(Exception):
    pass


# Replay diagnostics on the actual stderr (possibly a controlling terminal) before exec.
# Exec in place: the watchdog and signal scripts already supervise this process directly.
LAUNCH = '''import os, signal, sys
report, path, *args = sys.argv[1:]
if report:
    with open(report, 'rb') as f:
        sys.stderr.buffer.write(f.read())
        sys.stderr.buffer.flush()
for sig in (signal.SIGPIPE, signal.SIGXFSZ):
    signal.signal(sig, signal.SIG_DFL)
os.execv(path, [os.path.basename(path), *args])
'''


class Written(run_cases.Case):
    @cached_property
    def copy(self):
        return run_cases.copy_case(self.case, Path(self.env['TMPDIR']) / 'dev-copy' / self.name)

    def build_program(self, flags, env):
        number = sum(self.counts[key] for key in ('passed', 'failed', 'declined'))
        dest = Path(self.env['TMPDIR']) / f'written-{number}' / 'output'
        dest.mkdir(parents=True)
        argv = [self.kova, 'build', f'--out-dir={dest}', *self.release(flags), *flags, self.target]
        code, out, err = program.command(argv, self.cwd, env)
        if code == 125:
            match = re.search(rb'^(?:.+:\d+:\d+: )?native build blocked(?: in .+)?: .+$', err, re.M)
            if match:
                raise Decline(match[0].removeprefix(b'native build blocked: ').decode(errors='replace'))
        if code:
            raise ValueError(f'build failed ({code}): {out + err!r}')
        files = list(dest.iterdir())
        if len(files) != 1 or files[0].is_symlink() or not files[0].is_file():
            raise ValueError('expected one written executable')
        self.counts[link(files[0])] += 1
        report = ''
        if err:
            report = dest.parent / 'build.stderr'
            report.write_bytes(err)
        return [sys.executable, '-I', '-S', '-c', LAUNCH, report, files[0]]

    def execute(self, lane):
        self.counts = counts = lane['actions']
        failures = []
        for line, flags, args, wanted in runs(self.case, self.run_lines()):
            if wanted is None:
                counts['skipped'] += 1
                continue
            counts['failed'] += 1
            with self.action('run', line):
                try:
                    actual = program.program(self, self.cwd, line, flags, args, build=self.build_program)
                    if not snapshot.matches(wanted, actual):
                        snapshot.compare(line, wanted, actual)
                except Decline as exc:
                    counts['declined'] += 1
                    lane.setdefault('first_blocker', str(exc))
                except program.MissingInput as exc:
                    # A declined producer cannot supply its scratch input to a later action.
                    if not counts['declined'] or not Path(exc.filename).is_relative_to(self.env['TMPDIR']):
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


def detail(status='not-run'):
    return dict(status=status, actions=dict(passed=0, declined=0, failed=0, skipped=0, musl=0, glibc_linked=0))


def run(kova, case, work, shared):
    lane = detail()
    row = {'case': case.name, 'class': case_files.case_class(case), 'status': 'not-run', 'written_static': lane}
    actions = []
    tmp = work / 'tmp'
    tmp.mkdir()
    cc = os.environ.get('CC', '').split() or ['cc']
    if reason := case_files.missing(case, tmp, cc):
        return row, actions, f'skip {case.name}: {reason}, which its `needs.txt` names; expected.txt kept'
    try:
        if b'\nrun: ' in case_files.snapshot(case):
            env = case_files.environment(case, tmp, cc)
            case_cache.share_cache(case, tmp, shared)
            Written(kova, case, work, env, actions).execute(lane)
    except (OSError, ValueError) as exc:
        row['status'], lane['status'] = 'fail', 'failed'
        message = f'FAIL {case.name}: {exc}'
    else:
        message = ''
        if 'first_blocker' in lane:
            row['status'], lane['status'] = 'decline', 'declined'
        elif lane['actions']['passed']:
            row['status'], lane['status'] = 'pass', 'passed'
    if 'first_blocker' in lane:
        row['first_blocker'] = lane['first_blocker']
    return row, actions, message


def summary(details):
    cases = Counter(d['status'] for d in details)
    totals = Counter()
    for d in details:
        totals.update(d['actions'])
    return (f"written-static cases: {cases['passed']} passed, {cases['declined']} declined, "
            f"{cases['failed']} failed, {cases['not-run']} not run",
            f"written-static actions: {totals['passed']} passed, {totals['declined']} declined, "
            f"{totals['failed']} failed, {totals['skipped']} not run; {totals['musl']} musl, "
            f"{totals['glibc_linked']} glibc-linked")


def validate(case, row, skipped, actions):
    expected = [] if skipped else list(runs(case, program.lines(case / 'runs.txt')))
    active = [('run', line) for line, _, _, wanted in expected if wanted is not None]
    lane = row['written_static']
    counts = lane['actions']
    if (not isinstance(counts, dict) or actions != active or row['status'] != ('pass' if active else 'not-run')
            or lane['status'] != ('passed' if active else 'not-run') or 'first_blocker' in row or 'first_blocker' in lane
            or counts.keys() != detail()['actions'].keys() or any(type(n) is not int or n < 0 for n in counts.values())
            or counts['passed'] != len(active) or counts['skipped'] != len(expected) - len(active)
            or counts['failed'] or counts['declined'] or counts['musl'] + counts['glibc_linked'] != len(active)):
        raise ValueError(f'{case.name}: wrong written actions or status')
