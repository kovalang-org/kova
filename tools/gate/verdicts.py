"""Parse the producer's verdict, not just the exit status or a line prefix."""

from collections import Counter
import csv
import hashlib
import json
from pathlib import Path
import re
import subprocess


def completed(label, expected, actual):
    want, got = Counter(expected), Counter(actual)
    if not want:
        return [f'no {label} selected']
    if want != got:
        return [f'{label}: missing {list((want - got).elements())[:5]}, extra {list((got - want).elements())[:5]}']
    return []


def qualified_checks(report, keys):
    """Require the individual parity results, not just the totals in the log."""
    actual = []
    try:
        with report.open(newline='', encoding='utf-8') as file:
            for row in csv.DictReader(file, delimiter='\t', strict=True):
                key = row['case'], row['command'], row['fixture'], int(row['occurrence'])
                if (row['sidecars'] != 'absent' or row['streams_equal'] != 'True'
                        or (row['verdict'], row['stream']) not in (('equal', ''), ('unhandled', 'rows'))):
                    return [f'failed qualified check: {key}']
                actual.append(key)
    except (OSError, ValueError, TypeError, KeyError, csv.Error) as error:
        return [f'invalid check report: {error}']
    if actual != list(keys):
        return completed('qualified checks', keys, actual) or ['qualified checks out of order']
    return []


def command_output(log):
    # The first line of each command log is its invocation.
    return log.read_text().splitlines()[1:]


def file_listing(rows, relative):
    return [row for row in rows if row.startswith(f'{relative}: ')]


def unit_selection(source, rows, files):
    # A test missing from both discovery and execution must not silently
    # shrink the suite. Read the originals, not the compiler's working copy.
    if not files or len(set(files)) != len(files):
        return ['empty or duplicate unit test selection']
    tests = 0
    for relative in files:
        path = source / relative
        if not relative.endswith('.test.kova') or not path.is_file():
            return [f'invalid unit test file: {relative}']
        declared = []
        for line in path.read_text().splitlines():
            if re.match(r'^test\b', line):
                # Kova lists a name as it is written, escapes and all.
                match = re.match(r'^test "((?:[^"\\]|\\.)+)"', line)
                if not match:
                    return [f'unrecognized test declaration in {relative}: {line}']
                declared.append(f'{relative}: {match[1]}')
        if len(set(declared)) != len(declared):
            return [f'duplicate test declaration in {relative}']
        listed = file_listing(rows, relative)
        # A file can hold only what other tests use.
        if (declared or listed) and (errors := completed(f'tests in {relative}', declared, listed)):
            return errors
        tests += len(declared)
    return [] if tests else ['no test in the selected files']


def package_results(rows, lines, *, selector=None):
    selected = []
    # The log combines the catalog on stdout and the package banner on stderr.
    if rows and re.match(r'package \w+ at ', rows[0]):
        rows = rows[1:]
    for row in rows:
        path, sep, name = row.partition(': ')
        if not sep or not path.endswith('.test.kova'):
            return [f'invalid test listing: {row}']
        selected.append(f'pass  {path} "{name}"')
    errors = completed('package tests', selected, [s for s in lines if s.startswith(('pass  ', 'cached  ', 'FAIL  '))])
    n = len(selected)
    if selector is not None:
        summary = f'{n} of {n} tests ({selector}): {n} passed'
    else:
        summary = f"{n} test{'' if n == 1 else 's'}: {n} passed, 0 failed"
    errors += completed('test summary', [summary], [s for s in lines if re.match(r'^\s*\d+ (?:of |tests?:)', s)])
    return errors


def compiler_digest(path):
    with path.open('rb') as binary:
        return hashlib.file_digest(binary, 'sha256').hexdigest()


def verify_compilers(identities):
    for path, (digest, _) in identities.items():
        if compiler_digest(path) != digest:
            raise ValueError(f'compiler changed during the run: {path}')


def compiler(path, role):
    digest = compiler_digest(path)
    result = subprocess.run([path, '--version'], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            timeout=10, text=True, errors='replace')
    version = ' '.join(result.stdout.split())
    if result.returncode or not version:
        version = f'--version exit {result.returncode}: {version or "no output"}'
    return digest, f'compiler: {role} {path.name} sha256={digest} version={version}'


RECORDED = r'difftest: 128 seeds \(0\.\.127\), fast native = optimised native = recorded results; '
DIFFTEST = RECORDED + '0 mismatches'


def difftest(fresh=None, count=64):
    if fresh is not None:
        count = r'[1-9]\d*'
    return RECORDED + f'{count} memory programs from seed {fresh or 0}, fast native = optimised native; 0 mismatches'


def browser(sampled):
    """tools/browser_lane.py's parts: each one's verdict, by how its line starts."""
    return {'target cases: browser-wasm:': r'target cases: browser-wasm: \d+ passed, .+'
                                           + (r'; a sample: \d+ cases, .+' if sampled else ' not run'),
            'difftest:': difftest(count=16) + '; for browser-wasm',
            'browser programs:': r'browser programs: 14 in chrome and firefox, 0 unlike native',
            'playground compiler:': r'playground compiler: ok in chrome and firefox, within size limit',
            'browser pages:': r'browser pages: 2 in chrome and firefox, 0 wrong',
            'runtime conformance:': r'runtime conformance: \d+ passed, 0 built only, 0 failed, 0 not run'}


# The lines kept for judging a command and showing its receipts. Sampling changes counts, not prefixes.
BROWSER_PREFIXES = '|'.join(map(re.escape, browser(sampled=False)))
SUMMARY = re.compile(
    r'^\s*(?:command comparison:|command I/O:|command ratchet:|check inventory:|check no-crash:|compiler:|front-end:|native-probes:|program pairs:|std pack:|'
    r'(?:checked-heap |sanitized-runtime |written-static |release-compile |check )?cases:|'
    r'(?:orders|reuse|record-cost|test-passes): (?:passed\b|\d+ failed$)|record-cost: .*: lower the limit|checker-size: |written-static actions:|[\w-]+ (?:outcomes|runs): \d+ passed|[a-z]+-[a-z0-9_]+ cases: \d+|target (?:cases|host|pairs|probes|units|tls-suites|times):|'
    r'core compilers:|core casebook:|core: (?:\S+ pass in |\d+/\d+ sections passed)|'
    rf'facts census:|CLI smoke:|lsp:|difftest:|{BROWSER_PREFIXES}|'
    r'tls compiler:|\{"summary":|wycheproof:|x509_diff:|limbo:|openssl:|bogo:|'
    r'fuzz:|value-fuzz:|source-fuzz:|  replay: python3 tools/soundness/source_fuzz|known_answers:|ordinary:|mixed:|declines:|.*: (?:incomplete; rerun the same command|requested rows complete;)|'
    r'verdict:|\d+ verdicts:|\d+ programs in |execution:|coverage:|\d+ programs:|epoll:|bench:|wasm-gap:|skip |runtime (?:conformance|passed):|c-table-parity:|'
    r'near limit:|shared build: |FAIL |Ran \d+ tests? in |OK(?: \(|$)|FAILED \(|API\.txt: |check_docs: )')
# The compiler met something it can't check yet. The program may be right, so no
# snapshot may record it and no log may hold it.
UNCHECKED = '[cannot-check]'
# The lines of a failed command's log that say why, for the excerpt test.py and batch.py print.
FAILURE = re.compile(r'^\s*(?:FAIL\b|FAILED\b|replay: python3 tools/soundness/source_fuzz|ERROR\b|error(?:\[[^\]]*\])?:|\w+Error\b|(?:[^\n]+?:[0-9]+:[0-9]+: )?native (?:test|run|build) blocked\b|'
                     r'(?:thread \d+ )?panic|Traceback|fatal:|.*\bfailed\b)')


def excerpt(log, limit, pick=FAILURE):
    """Keep every stale comparison and at least one line of context, otherwise at most `limit` lines."""
    lines = [line.rstrip() for line in log.read_text(errors='replace').splitlines()
             if line.strip() and not line.startswith('$ ')]
    # A later mode can fail before reuse.py prints its verdict. Its error and the
    # totals of earlier modes can push every stale comparison out of the tail.
    stale = [line for line in lines if line.startswith('STALE ')]
    rest = [line for line in lines if not line.startswith('STALE ')]
    picked = [line for line in rest if pick.match(line)] if pick else []
    return stale + (picked or rest)[-max(1, limit - len(stale)):]


def require(lines, pattern, ok=lambda _: True, *, candidates=None):
    # Keep matching separate from rendering: REPORT.md uses the unmodified line.
    text = [line.strip() for line in lines]
    if candidates:
        text = [line for line in text if line.startswith(candidates)]
        if len(text) != 1:
            return f'expected one {candidates} verdict, got {len(text)}'
    matches = [match for line in text if (match := re.fullmatch(pattern, line))]
    if len(matches) != 1:
        return f'expected one verdict matching {pattern}, got {len(matches)}'
    if not ok(matches[0]):
        return f'red verdict: {matches[0][0]}'
    return None


def source_fuzz(lines, start, count):
    expected = rf'source-fuzz: seeds {start}\.\.{start + count - 1}: {count} passed, 0 failed'
    error = require(lines, expected, candidates='source-fuzz: seeds ')
    return [error] if error else []


def runtime_conformance(targets, lines):
    from runtime_conformance import cpu_stacks, suspends

    builds = [(suite, mode) for suite in ('conformance_test.c', 'library_test.c', 'stress_test.c')
              for mode in ('dev', 'dev-threads', 'release', 'release-threads')]
    builds.append(('absent_test.c', 'dev-threads'))
    expected = [f'runtime passed: {target} {suite} {mode}' for target in targets for suite, mode in builds]
    expected += [f'runtime passed: {target} suspend_test.c dev' for target in targets if suspends(target)]
    expected += [f'runtime passed: {target} stress_test.c cpu-stacks' for target in targets if cpu_stacks(target)]
    passed = [line.strip() for line in lines if line.strip().startswith('runtime passed:')]
    summary = f'runtime conformance: {len(expected)} passed, 0 built only, 0 failed, 0 not run'
    return completed('runtime builds', expected, passed) + [require(lines, summary, candidates='runtime conformance:')]


def core(lines, candidate, reference, clang):
    from core_casebook import receipts
    from core_check import SECTIONS

    assets = reference.resolve().with_name('kova-runtime').resolve()
    identity = (f'core compilers: native={compiler_digest(candidate)} llvm={compiler_digest(reference)} '
                f'clang={clang} assets={assets}')
    errors = completed('core compiler roles', [identity], [s for s in lines if s.startswith('core compilers:')])
    passed = [m[1] for s in lines if (m := re.fullmatch(r'core: (\S+) pass in [0-9]+\.[0-9]s', s))]
    errors += completed('core sections', SECTIONS.keys(), passed)
    errors += completed('core casebook', receipts(), [s for s in lines if s.startswith('core casebook:')])
    if error := require(lines, f'core: {len(SECTIONS)}/{len(SECTIONS)} sections passed'):
        errors.append(error)
    return errors


def c_table(target, lines):
    expected = f'c-table-parity: {target}: 2 tables, 0 different; target check matched'
    error = require(lines, re.escape(expected), candidates='c-table-parity:')
    return [error] if error else []


def hand_probes(lines):
    return require(lines, r'coverage: [1-9]\d* covered, 0 missing, 0 unexpected, 0 unexpected_runs, \d+ groups; .+',
                   candidates='coverage:')


def acceptance(log, compiler, sha, tier, verify, lines):
    """Check the action log, not just its final tally. Builds also run the static product."""
    expected = [(case, action) for case in ('hello', 'main_plain', 'math_crypto', 'wordfreq', 'shutdown')
                for action in ('run', 'test', 'build')]
    expected += [('process_self', action) for action in ('run', 'test:executable', 'build')]
    expected.append(('self_file', 'run'))
    try:
        records = [line for line in log.read_text().splitlines() if line.lstrip().startswith('{')]
        header, *rows, result = map(json.loads, records)
        if lines != records[-1:]:
            return ['expected one final native acceptance summary']
        driver = str(compiler.resolve())
        if (header['kova_sha256'] != compiler_digest(compiler) or header['source_git_sha'] != sha
                or header['tier'] != tier):
            return ['wrong native acceptance compiler, source or tier']
        if errors := completed('native actions', expected, [(r['case'], r['action']) for r in rows]):
            return errors
        for row in rows:
            case, action = row['case'], row['action'].partition(':')[0]
            calls = row['invocations']
            argv = calls[0]['argv']
            target = Path(argv[argv.index('--') - 1] if '--' in argv else argv[-1])
            if (row['verdict'] != 'pass' or row['no_c_tools'] is not True
                    or (target.parent if target.suffix == '.kova' else target).name != case
                    or argv[:2] != [driver, action]
                    or ('--release' in argv) != (tier == 'release')
                    or ('--internal-verify-lowered' in argv) != verify
                    or len(calls) != (2 if action == 'build' else 1) or not all(c['trace'] for c in calls)
                    or ('--name=executable' in argv) != (row['action'] == 'test:executable')
                    or (action == 'build' and (not row.get('elf') or calls[0]['status'] != 0))
                    or calls[-1]['status'] != (42 if case == 'main_plain' and action != 'test' else 0)
                    or (case == 'shutdown' and action != 'test'
                        and not any('--- SIGINT ' in line for line in calls[-1]['trace']))):
                return [f'invalid native acceptance action: {row["case"]} {action}']
        summary = result['summary']
        if (summary != {'pass': len(expected), 'pending': 0, 'fail': 0}
                or not all(type(n) is int for n in summary.values())):
            return [f'red native acceptance summary: {summary}']
    except (OSError, ValueError, TypeError, KeyError, IndexError) as error:
        return [f'invalid native acceptance log: {error}']
    return []


# The runner's line for a case whose `needs.txt` says it runs on other targets than the lane's
# (`targets: …`, `absent_need` in case_snapshot.py): a skip the case asks for, with its
# reason in that file. Any other skip is a prerequisite this machine lacks.
TARGET_SKIP = re.compile(r'skip (\S+): the build is for `[^`]+`, not `[^`]+`, which its `needs\.txt` names; expected\.txt kept')
# The runner's count of the skips, whatever the lane: not a lane's verdict, though it shares a prefix.
SKIPPED = re.compile(r'cases: (\d+) case\(s\) skipped for missing prerequisites, named above')


def target_skips(lines):
    """The cases `lines` show skipped by their `targets:` mark: their receipt rows are `not-run`, and green."""
    return {m[1] for line in lines if (m := TARGET_SKIP.fullmatch(line.strip()))}


def cases(lines, route, count, failed=0):
    prefix = (route + ' ' if route else '') + 'cases:'
    written_static = route == 'written-static'
    verdicts = []
    # Only a skip by a case's `targets:` mark is green; the runner's count of skips must be theirs.
    skips = [line.strip() for line in lines if line.lstrip().startswith('skip ')]
    counted = [int(m[1]) for line in lines if (m := SKIPPED.fullmatch(line.strip()))]
    if len(target_skips(skips)) != len(skips) or counted != ([len(skips)] if skips else []):
        verdicts.append('runner skipped cases; see log')
    lines = [line for line in lines if not SKIPPED.fullmatch(line.strip())]
    if written_static:
        # The total and outcome verdicts share a prefix. Match their distinct formats,
        # but still reject extra lines with that prefix, even malformed ones.
        shared = sum(line.lstrip().startswith(prefix) for line in lines)
        if shared != 2:
            verdicts.append(f'expected two {prefix} lines (total and outcomes), got {shared}')
    verdicts.append(require(lines, rf'{prefix} {count} cases?, {failed} failed',
                            candidates=None if written_static else prefix))
    if written_static:
        verdicts.extend([
            require(lines, rf'{prefix} (\d+) passed, 0 declined, {failed} failed, (\d+) not run',
                    lambda m: int(m[1]) + int(m[2]) + failed == count),
            require(lines, r'written-static actions: (\d+) passed, 0 declined, ' + (r'\d+' if failed else '0') + r' failed, \d+ not run; '
                    r'(\d+) musl, (\d+) glibc-linked', lambda m: int(m[1]) == int(m[2]) + int(m[3]),
                    candidates='written-static actions:'),
        ])
    return [v for v in verdicts if v]


# Pin the gate's coverage independently of the probe inventory.
EPOLL_RECEIPTS = {
    f'epoll-{fixture}-{tier}-' + ('' if workers == 'default' else workers + '-') + mode:
    f'epoll: {fixture} {tier} {workers} workers {mode}: pass'
    for fixture, counts in (('multi', ('2', '4')), ('lookup', ('default',)))
    for tier in ('dev', 'release')
    for workers in counts
    for mode in ('plain', 'heap', 'asan', 'tsan') + (('threaded',) if fixture == 'lookup' else ())
}
EPOLL_PASSES = Counter(EPOLL_RECEIPTS.values())


def probe_receipts(lines, timings, names, *, every=False, skipped=frozenset()):
    """Match the selected variants, not just a positive pass count; exactly those of `skipped` didn't run."""
    if not timings.is_file() or timings.is_symlink():
        return [f'missing probe timings: {timings}']
    rows = timings.read_text().splitlines()
    if not names or not rows or rows[0] != 'probe\tstatus\twall_s\tcpu_s' or len(rows) != len(names) + 1:
        return [f'expected timings for {len(names)} probes: {timings}']
    for name, row in zip(names, rows[1:]):
        status = 'skipped' if name in skipped else 'passed'
        if not re.fullmatch(re.escape(name) + rf'\t{status}\t\d+\.\d{{3}}\t\d+\.\d{{3}}', row):
            return [f'expected {status} timings for {name}, got {row!r}']
    timing = rf'native-probes: \d+\.\d+ s wall, \d+\.\d+ s CPU; timings: {re.escape(str(timings))}'
    if error := require(lines, timing):
        return [error]
    error = probes(lines, every=every, names=[n for n in names if n not in skipped], skipped=len(skipped))
    return [error] if error else []


def probes(lines, *, every=True, names=None, skipped=0):
    # The probe runner writes a timing line as well as a verdict.
    verdicts = [line for line in lines if not re.fullmatch(
        r'native-probes: \d+\.\d+ s wall, \d+\.\d+ s CPU; timings: .+', line.strip())]
    if error := require(verdicts, rf'native-probes: ([1-9]\d*) passed, 0 failed, {skipped} skipped',
                        lambda m: names is None or int(m[1]) == len(names), candidates='native-probes:'):
        return error
    expected = EPOLL_PASSES
    if not every:
        if names is None:
            return None
        expected = Counter(EPOLL_RECEIPTS[name] for name in names if name in EPOLL_RECEIPTS)
    actual = Counter(line for line in lines if line.lstrip().startswith('epoll:'))
    if actual != expected:
        return (f'epoll receipts: missing {sorted(expected - actual)}; '
                f'unexpected or duplicate {sorted(actual - expected)}')
    return None


CHECK_DOCS = r'check_docs: [1-9]\d* files, [1-9]\d* blocks checked, 0 failed'
OWNERSHIP = (r'fuzz: generator \S+, seeds (\d+)\.\.(\d+): ([1-9]\d*) programs, \d+ accepted '
             r'\([^\n]*\), 0 findings; \d+ CPU-s, \d+ s wall')
VALUE_FUZZ = (r'value-fuzz: generator \S+, seeds (\d+)\.\.(\d+): ([1-9]\d*) programs, \d+ passed, '
              r'\d+ declined \(known\), 0 findings, 0 slips; \d+ CPU-s, \d+ s wall')
DECLINES = r'declines: (\d+) programs: \1 declined as recorded, 0 not; \d+ CPU-s, \d+ s wall'
MIXED = r'mixed: seed (\d+): [1-9]\d* functions run, 0 finds, \d+ known; \d+ CPU-s, \d+ s wall'
KNOWN_ANSWERS = r'known_answers: [^\n]+: nothing wrong, one in \d+ programs, seed \d+'
TLS = {
    # These suites check exact pinned results and permit named exceptions. The
    # producer's exit status is mandatory even when the summary is well-formed.
    'wycheproof': r'wycheproof: [1-9]\d* tests in [1-9]\d* files, \d+ failed, \d+ skipped, '
                  r'\d+ acceptable listed, \d+ rejected before a call',
    'x509': r'x509_diff: [1-9]\d* certificates, \d+ differences, .+',
    'limbo': r'limbo: [1-9]\d* cases, \d+ passed, \d+ listed; \d+ where x509::verify disagrees with both Go and OpenSSL',
    'openssl': r'openssl: [1-9]\d* cases as openssl\.expected',
    'bogo': r'bogo: [1-9]\d* tests: [1-9]\d* passed, \d+ disabled, \d+ unimplemented \(exit 89\), 0 failed, as bogo\.expected',
}
# tools/tls_suites/fuzz.sh's targets, each with its line when it passes.
FUZZ_TARGETS = ('parse', 'pem', 'verify', 'client')


def fuzz(target):
    return rf'fuzz: {target}: [1-9]\d* cases from seed \d+, passed, \d+ CPU-s'


def unittest(lines):
    """Python's unittest: some tests ran, and all passed."""
    return (require(lines, r'Ran (\d+) tests? in .*', lambda m: int(m[1]) > 0, candidates='Ran ')
            or require(lines, r'OK(?: \(.*\))?', candidates='OK'))


def pack_diff(lines, rows, summary):
    """Each passing case compared every command. A silent fallback for a form or for release is red."""
    compared = Counter()
    hosted = written = functions = 0
    for line in lines:
        if m := re.fullmatch(r'std pack matched: (\S+) (\w+) hosted=(\d+) written=(\d+)', line.rstrip()):
            compared[m[1], m[2]] += 1
            hosted += int(m[3])
            written += int(m[4])
        elif m := re.fullmatch(r'std pack matched: (\S+) (release) functions=(\d+)', line.rstrip()):
            compared[m[1], m[2]] += 1
            functions += int(m[3])
    wanted = Counter((name, cmd) for name, row in rows.items() if row.get('status') == 'pass'
                     for cmd in ('build', 'run', 'test', 'release'))
    summary.append(f'std pack diff: {len(compared)} commands, {hosted} hosted and {written} written fragments matched, '
                   f'{functions} release functions told alike')
    failures = []
    if compared != wanted:
        failures.append(f'std pack diff: missing {wanted - compared}, unexpected {compared - wanted}')
    if not hosted or not written:
        failures.append('std pack diff: expected hits in both image forms')
    if not functions:
        failures.append('std pack diff: expected release builds to link functions')
    return failures
