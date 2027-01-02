#!/usr/bin/env python3
"""The GitHub Actions workflow's side of a `main` or `full` run (.github/workflows/tests.yml): what the run needs
around tools/test.py, which plans, runs and judges it.

  tools/gate/workflow.py setup DIR      the host's packages (and on Linux its user manager); the bootstrap seed, and Go in DIR;
                                        on another branch, its commit as main (in a GitHub Actions job only)
  tools/gate/workflow.py archive-setup DIR   host tools for archive cases (no Zig or seed)
  tools/gate/workflow.py seed [FILE]    install the public seed, or verify and install a local seed offline
  tools/gate/workflow.py zig DIR        Zig alone, for the external Zig consumer (tests/probes/zig_interop.py)
  tools/gate/workflow.py report OUT     the job summary, and the artifact's files in OUT
  tools/gate/workflow.py status start|end   the job's commit status, on a whole run only

`setup` refuses a run of a lane alone (ONLY) that no job's machine runs (NO_JOB) before it installs anything,
naming the command that runs it. Then, on the machine's platform (PLATFORMS): the packages the run needs
that the image lacks, on Linux from apt, on macOS from Homebrew (GNU time and timeout, which preflight's TIME and
TIMEOUT name there); on Linux an AppArmor profile that lets bwrap make the user namespace of the build-cost replays' sandbox (bench/frozen/replay.py), which
Ubuntu 24.04 refuses a program without one (`kernel.apparmor_restrict_unprivileged_userns`), checked by running
bwrap, and a lingering user manager, so that `systemd-run --user --scope` can delegate the cgroup the case runner
needs (its variables written to GITHUB_ENV); Go from go.dev, for the TLS suites; Emscripten and node from their own releases, for a page's programs. `zig` takes Zig from the community
mirrors in random order, as ziglang.org asks of automated downloads, and from ziglang.org if none serves it. Each
archive is checked against its pinned SHA-256 before it is unpacked. Writes the bin folders to GITHUB_PATH. On a ref other than
main (GITHUB_REF), first makes the checkout's `main` at the commit checked out: test.py checks commits of main with
main's tools, so a run on another branch checks that branch as if it were main. It runs only in a GitHub Actions job
(GITHUB_ACTIONS) and never moves a `main` the checkout already has, so it can't move a developer's.

`report`: the run's receipt folder is the one folder under `<git common dir>/kova-test/<tier>/` (a hosted runner
starts with none). Appends REPORT.md's lane table and the sections of the lanes that didn't pass to
GITHUB_STEP_SUMMARY; copies REPORT.md, verdicts.json, plan.json, `result`, those lanes' logs and the compiler package products into OUT, laid out as
in the folder, so the report's links work there; writes `name=<tier>-<folder>` to GITHUB_OUTPUT, the artifact's name
(the folder is the commit, with `-<lane>` for `--only`).

`status`: a job of a whole run (no ONLY) marks the commit it tested (AT, else GITHUB_SHA) with commit statuses,
context `<tier> / <job name>`, linking to the run, so that GitHub's commit list shows ✓ only once every job passed
there. `start` reads the commit's statuses once and posts `pending` (WAITING) for each other job of the run whose
context has none yet, then its own `pending`; it never posts over a status already there. `end` posts the job's
verdict from the receipt folder's `result` (`success` for pass, `failure` naming the lanes that didn't pass), or
`error` when there is none (the job cancelled or timed out, Host tools failed, or test.py ended without one). A run of
one lane posts nothing: one lane's pass is not the commit's. It posts with GITHUB_TOKEN and never fails the job: a
status not posted is a warning in the log.
"""

import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import pinned  # noqa: E402
import target_cases  # noqa: E402
from target_cases import host_target  # noqa: E402

# The Zig of the interoperability check and bench/Containerfile.
ZIG = '0.17.1'
ZIG_MIRRORS = 'https://ziglang.org/download/community-mirrors.txt'
GO = '1.26.12'
# Emscripten 7.0.5, by its release's own name, and its archive's SHA-256: 0.3 GB, half a minute. A page's
# programs with C take it (preflight.py needs_emscripten).
EMSCRIPTEN = ('0c579737e35d4ae5609d3984dbda51ac113f7dff',
              '7f9040402eddaa48a673ba1d4268a83b3271222fe6534d7d579f8607e715ebd0')
# The node that runs a page's programs: the runner's own, 22, can't suspend C that waits (`WebAssembly.Suspending`).
NODE = '24.14.0'
NODES = {  # its name for each Linux runner's platform, and its archive's SHA-256
    'linux-x86_64': ('linux-x64', '41cd79bb7877c81605a9e68ec4c91547774f46a40c67a17e34d7179ef11729df'),
    'linux-arm64': ('linux-arm64', 'e7adfca03d9173276114a6f2219df1a7d25e1bfd6bbd771d3f839118a2053094'),
}
# Each runner's platform (target_cases.py's host_target): Zig's and Go's names for it, and their archives' SHA-256.
PLATFORMS = {
    'linux-x86_64': ('x86_64-linux', '3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a',
                     'linux-amd64', '625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f'),
    'linux-arm64': ('aarch64-linux', 'a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795',
                    'linux-arm64', 'f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428'),
    'macos-arm64': ('aarch64-macos', '75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d',
                    'darwin-arm64', '8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d'),
}
# The lanes no job of this workflow runs: a job runs the lanes its machine runs (tools/gate/batch.py not_here), and
# no hosted runner has the 16 KiB-page kernel of `linux-arm64-16k`.
NO_JOB = {'linux-arm64-16k'}
# What preflight and the tests need that the ubuntu-24.04 images lack.
# The probes `windows-object` and `windows-image` run `llvm-readobj`, of `llvm`.
PACKAGES = ['bubblewrap', 'lld', 'llvm', 'strace', 'time', 'zlib1g-dev', 'libsqlite3-dev']
BWRAP_PROFILE = '''abi <abi/4.0>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
}
'''
# tests.yml's job name on each machine (test_workflow.py checks the file's names against these): the statuses' contexts.
JOBS = {'linux-x86_64': 'x86-64 Linux', 'linux-arm64': 'arm64 Linux', 'macos-arm64': 'arm64 macOS'}
# GitHub keeps a commit status's description up to 140 characters.
DESCRIPTION_CHARS = 140
# A job's status until it starts, posted by the first of its run's jobs to start; a job replaced while waiting keeps it.
WAITING = 'waiting for its machine, unless a newer run replaced it'
# What the macOS image lacks: GNU time and timeout, and the OpenSSL 3 the macOS lane's TLS suites run.
BREW = ['coreutils', 'gnu-time', 'openssl@3']
BREW_ENV = {'HOMEBREW_NO_AUTO_UPDATE': '1', 'HOMEBREW_NO_INSTALL_UPGRADE': '1', 'HOMEBREW_NO_INSTALL_CLEANUP': '1'}
# x86-64 Linux, whose job runs the TLS suites, takes the same OpenSSL from Homebrew, which its image has off the PATH:
# the suites' expected files are OpenSSL 3.5's, and Ubuntu 24.04's is 3.0, which takes no ML-KEM group nor `-no_ems`,
# can't date a certificate in the past and words its alerts otherwise.
LINUXBREW = Path('/home/linuxbrew/.linuxbrew')
# GitHub keeps a step summary up to 1 MiB.
SUMMARY_BYTES = 900_000


def output(path_variable, line):
    with open(os.environ[path_variable], 'a') as out:
        out.write(line + '\n')


def fetch(url, sha256, into, **options):
    """The archive at `url` unpacked into `into`, less its top folder; whether it matched `sha256`."""
    with tempfile.TemporaryDirectory() as temp:
        try:
            archive = pinned.fetch(url, sha256, Path(temp) / 'archive', **options)
        except pinned.Failed as error:
            print(error, file=sys.stderr)
            return False
        into.mkdir(parents=True)
        subprocess.run(['tar', '-xf', archive, '-C', into, '--strip-components=1'], check=True)
        return True


def as_main(root=ROOT):
    """In a GitHub Actions job on a ref other than main, the checkout's `main` made at the commit checked out.

    Refuses anywhere but in a job. It only creates `main`, never moves one: the job's fresh checkout of another ref
    has none (actions/checkout makes only the branch it checks out), and a checkout that has one is not such."""
    ref = os.environ.get('GITHUB_REF', '')
    if os.environ.get('GITHUB_ACTIONS') != 'true' or not ref:
        raise SystemExit('workflow.py: setup prepares a GitHub Actions job (GITHUB_ACTIONS=true, GITHUB_REF set), '
                         'never another machine')
    if ref == 'refs/heads/main':
        return
    made = subprocess.run(['git', 'branch', 'main', 'HEAD'], cwd=root, capture_output=True, text=True)
    if made.returncode:
        raise SystemExit(f'workflow.py: a run on {ref} checks its commit as main, but `main` was not made there '
                         f'(it is never moved): {made.stderr.strip()}')


def restore_green(tier, green, sha):
    # A bisect can select a commit older than the last pass. Never route
    # backwards or against another branch; leave the all-routes fallback intact.
    if green and re.fullmatch('[0-9a-f]{40}', green) and not subprocess.run(
            ['git', 'merge-base', '--is-ancestor', green, sha], cwd=ROOT).returncode:
        subprocess.run(['git', 'update-ref', f'refs/kova-test/{tier}-green', green], cwd=ROOT, check=True)


def install_seed(archive=None):
    import seed_build as builder
    target = host_target()
    pin = builder.PUBLIC[target]
    url = (Path(archive).resolve().as_uri() if archive else
           f'https://github.com/kovalang-org/kova/releases/download/bootstrap-seed-{target}-{pin.source[:9]}/'
           f'kova-bootstrap-{target}.tar.gz')
    dest = Path.home() / '.local/share/kova/seeds' / pin.manifest
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
        staged = Path(temp) / 'seed'
        if not fetch(url, pin.archive, staged):
            raise SystemExit(f'could not verify bootstrap seed: {url}')
        manifest = builder.seed.verify(staged, pin.manifest)
        if manifest['source'] != pin.source:
            raise SystemExit('wrong bootstrap seed source')
        staged.rename(dest)
    print(f'bootstrap seed: {dest}')


def setup(directory, *, archive=False):
    if (only := os.environ.get('ONLY')) in NO_JOB:
        raise SystemExit(f'workflow.py: no job of this workflow runs {only} (no hosted runner has its kernel): it '
                         'runs only in the arm64 Linux VM, through tools/remote_run.py from a machine with a route '
                         f'to the Mac: KOVA_REMOTE_HOST=<the Mac> python3 tools/test.py full --only {only}')
    as_main()
    if green := os.environ.get('GREEN'):
        restore_green(os.environ['TIER'], green, tested_commit())
    if sys.platform == 'darwin':
        subprocess.run(['brew', 'install', '--quiet', *BREW], check=True, env=dict(os.environ, **BREW_ENV))
    else:
        if host_target() == 'linux-x86_64':
            subprocess.run([LINUXBREW / 'bin/brew', 'install', '--quiet', 'openssl@3'], check=True,
                           env=dict(os.environ, **BREW_ENV))
            output('GITHUB_PATH', str(LINUXBREW / 'opt/openssl@3/bin'))
        subprocess.run(['sudo', 'apt-get', 'update', '-qq'], check=True)
        packages = PACKAGES
        full_suites = not only and os.environ.get('SHARD') == 'suites' and os.environ['TIER'] == 'full'
        if only == 'core-acceptance' or full_suites:
            packages = [*packages, 'qemu-user']
        if only == 'wasm-gap' or full_suites:
            packages = [*packages, 'brotli']
        subprocess.run(['sudo', 'apt-get', 'install', '-y', '-qq', '--no-install-recommends', *packages], check=True)
        subprocess.run(['sudo', 'tee', '/etc/apparmor.d/bwrap'], input=BWRAP_PROFILE, text=True,
                       stdout=subprocess.DEVNULL, check=True)
        subprocess.run(['sudo', 'apparmor_parser', '--replace', '/etc/apparmor.d/bwrap'], check=True)
        subprocess.run(['bwrap', '--unshare-net', '--ro-bind', '/', '/', 'true'], check=True)
        uid = os.getuid()
        subprocess.run(['sudo', 'loginctl', 'enable-linger', os.environ['USER']], check=True)
        subprocess.run(['sudo', 'systemctl', 'start', f'user@{uid}.service'], check=True)
        output('GITHUB_ENV', f'XDG_RUNTIME_DIR=/run/user/{uid}')
        output('GITHUB_ENV', f'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{uid}/bus')

    directory = Path(directory)
    if archive:
        return install_go(directory)
    from batch import development_roles
    from preflight import needs_emscripten, shard_needs_go
    shard = os.environ.get('SHARD')
    if (not shard or shard == 'bootstrap') and development_roles(only):
        install_seed()
    probes = only in ('native-probes', 'facts-probes') or not only and (not shard or shard == 'probes')
    if host_target() == 'linux-x86_64' and (probes or only == 'android-x86_64'):
        select_ndk()
    if host_target() in NODES and needs_emscripten(only, shard):
        node = install_node(directory)
        if host_target() == 'linux-x86_64':
            install_emscripten(directory, node)
    if only in ('runtime-conformance', 'android-x86_64') or not shard_needs_go(shard):
        return 0
    return install_go(directory)


def select_ndk():
    # The image pins r27 even with the release NDK installed alongside it.
    import build_android
    ndk = Path(os.environ['ANDROID_HOME']) / 'ndk' / build_android.NDK_REVISION
    os.environ['ANDROID_NDK_HOME'] = str(ndk)
    build_android.toolchain(required_revision=build_android.NDK_REVISION)
    for key in ('ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT'):
        output('GITHUB_ENV', f'{key}={ndk}')


def install_go(directory):
    _, _, go_platform, go_sha256 = PLATFORMS[host_target()]
    go = directory / f'go-{GO}'
    if not fetch(f'https://go.dev/dl/go{GO}.{go_platform}.tar.gz', go_sha256, go):
        raise SystemExit(f'workflow.py: go {GO} did not download')
    output('GITHUB_PATH', str(go / 'bin'))
    return 0


def install_node(directory):
    platform, sha256 = NODES[host_target()]
    node = directory / 'node'
    if not fetch(f'https://nodejs.org/dist/v{NODE}/node-v{NODE}-{platform}.tar.xz', sha256, node):
        raise SystemExit(f'workflow.py: node {NODE} did not download')
    output('GITHUB_PATH', str(node / 'bin'))
    return node


def install_emscripten(directory, node):
    release, sha256 = EMSCRIPTEN
    home = directory / 'emscripten'
    if not fetch('https://storage.googleapis.com/webassembly/emscripten-releases-builds/linux/'
                 f'{release}/wasm-binaries.tar.xz', sha256, home):
        raise SystemExit('workflow.py: Emscripten did not download')
    (home / 'emscripten/.emscripten').write_text(
        f'LLVM_ROOT = {str(home / "bin")!r}\nBINARYEN_ROOT = {str(home)!r}\nNODE_JS = {str(node / "bin/node")!r}\n')
    output('GITHUB_PATH', str(home / 'emscripten'))


def zig(directory):
    directory = Path(directory)
    zig_platform, zig_sha256, _, _ = PLATFORMS[host_target()]
    name = f'zig-{zig_platform}-{ZIG}.tar.xz'
    try:
        with urllib.request.urlopen(ZIG_MIRRORS, timeout=30) as response:
            mirrors = [line.strip() for line in response.read().decode().splitlines() if line.strip()]
    except OSError as error:
        print(f'{ZIG_MIRRORS}: {error}', file=sys.stderr)
        mirrors = []
    random.shuffle(mirrors)
    home = directory / f'zig-{ZIG}'
    for base in [*mirrors, f'https://ziglang.org/download/{ZIG}']:
        # Few retries: the next mirror is the better one.
        if fetch(f'{base}/{name}?source=kova-ci', zig_sha256, home, retries=2):
            print(f'zig {ZIG}: {base}')
            break
        shutil.rmtree(home, ignore_errors=True)
    else:
        raise SystemExit(f'workflow.py: no source served {name}')
    output('GITHUB_PATH', str(home))
    return 0


def red_lanes(verdicts):
    return sorted(lane for lane, (verdict, _) in verdicts['lanes'].items() if verdict not in ('pass', 'skip'))


def summary(report, red):
    """REPORT.md's lane table and the sections of the `red` lanes."""
    head, _, verdicts = report.partition('\n## Verdict lines\n')
    sections = verdicts.split('\n### ')
    kept = [section for section in sections[1:] if section.split(':', 1)[0] in red]
    text = head.rstrip() + '\n' + ''.join(f'\n### {section.rstrip()}\n' for section in kept)
    if len(text.encode()) > SUMMARY_BYTES:
        text = text.encode()[:SUMMARY_BYTES].decode(errors='ignore') + '\n\n(cut: the whole report is in the artifact)\n'
    return text


def keep(folder, out):
    """Copy the artifact's files from the receipt `folder` into `out`: the report, verdicts, plan and result, and
    the package products, case lanes and soundness receipts, native acceptance traces and logs of the lanes that didn't pass.
    Return the names of the latter."""
    red = []
    if (folder / 'verdicts.json').is_file():
        verdicts = json.loads((folder / 'verdicts.json').read_text())
        red = red_lanes(verdicts)
        receipts = verdicts['receipts']  # relative to the folder
        # Keep the formatter builds, case lanes and soundness receipts, value reports and exec traces even on success.
        traces = {lane for lane in verdicts['lanes'] if lane.startswith('native-accept-')}
        from batch import CASE_LANES
        for lane in set(red) | traces | {*CASE_LANES, 'compiler-package', 'core-lox', 'facts', 'facts-matrix', 'facts-value', 'hand-probes', 'matrix'}:
            if (folder / receipts / lane).is_dir():
                shutil.copytree(folder / receipts / lane, out / receipts / lane)
        # Keep the shape reports without uploading every temporary build and cache.
        shapes = Path(receipts) / 'core-acceptance/receipts/acceptance.jsonl'
        if 'core-acceptance' not in red and (folder / shapes).is_file():
            (out / shapes).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(folder / shapes, out / shapes)
    for name in ('REPORT.md', 'verdicts.json', 'plan.json', 'result'):
        if (folder / name).is_file():
            shutil.copy2(folder / name, out / name)
    return red


def receipt_folders(tier):
    common = subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'],
                                     cwd=ROOT, text=True).strip()
    return [path for path in (Path(common) / 'kova-test' / tier).glob('*') if (path / 'plan.json').is_file()]


def artifact_output(tier, sha):
    if shard := os.environ.get('SHARD'):
        sha += '-' + shard
    return 'name=' + artifact(tier, sha)


WINDOWS = {'windows-x86_64': 'x86-64 Windows', 'windows-arm64': 'arm64 Windows'}


def windows(out):
    """The Windows jobs run outside test.py. Require every selected job, even one skipped after a failed build."""
    tier, only = os.environ['TIER'], os.environ.get('ONLY')
    target = os.environ['WINDOWS_TARGET']
    jobs = json.loads(os.environ['WINDOWS_JOBS'])
    required = {'windows-runtime': ['windows-runtime'], 'windows-cases': ['windows-cases'],
                'windows-compiler': ['windows-compiler', 'windows-check'],
                'windows-bootstrap': ['windows-compiler', 'windows-bootstrap']}
    if only:
        selected = ['windows-runtime', 'windows-cases'] if only == target else [only]
        required = {lane: required[lane] for lane in selected}
    folder = ROOT / '.git/kova-test' / tier / f'{tested_commit()}-{target}'
    folder.mkdir(parents=True)
    lanes, sections = {}, []
    for lane, names in required.items():
        results = {name: jobs.get(name, {}).get('result', 'missing') for name in names}
        verdict = 'pass' if all(value == 'success' for value in results.values()) else 'FAIL'
        lanes[lane] = [verdict, None]
        sections.append(f'### {lane}: {verdict}\n' + ''.join(f'- {k}: {v}\n' for k, v in results.items()))
    table = ''.join(f'| {lane} | {verdict} |\n' for lane, (verdict, _) in lanes.items())
    (folder / 'REPORT.md').write_text('# Windows\n\n| Lane | Verdict |\n|---|---|\n' + table
                                      + '\n## Verdict lines\n\n' + '\n'.join(sections))
    (folder / 'plan.json').write_text(json.dumps(required))
    verdicts = dict(lanes=lanes, receipts='logs')
    (folder / 'verdicts.json').write_text(json.dumps(verdicts))
    failed = bool(red_lanes(verdicts))
    (folder / 'result').write_text('fail\n' if failed else 'pass\n')
    report(out)
    return int(failed)


def report(out):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    tier = os.environ['TIER']
    folders = receipt_folders(tier)
    if len(folders) != 1:
        output('GITHUB_STEP_SUMMARY', f'# {tier}\n\ntools/test.py wrote no report; see the Run step\'s log.')
        output('GITHUB_OUTPUT', artifact_output(tier, os.environ['GITHUB_SHA']))
        return 0
    folder = folders[0]
    red = keep(folder, out)
    if (folder / 'REPORT.md').is_file():
        output('GITHUB_STEP_SUMMARY', summary((folder / 'REPORT.md').read_text(), red))
    else:
        output('GITHUB_STEP_SUMMARY', f'# {tier}\n\nThe run ended before its report; see the Run step\'s log.')
    output('GITHUB_OUTPUT', f'name={artifact(tier, folder.name)}')
    return 0


def artifact(tier, folder):
    """The report's name: `<tier>-<receipt folder>`; on a target's machine also its lane's name where the folder lacks
    it (a run --only a lane every machine runs), so that no two jobs of a run name theirs alike."""
    lane = target_cases.IN_PLACE_LANE
    return f'{tier}-{folder}' + (f'-{lane}' if lane and not folder.endswith(f'-{lane}') else '')


def commit_statuses(end, *, tier, platform, posted=(), result=None, red=(), job_status='', setup=''):
    """The statuses a job of a whole run posts, in order, as (context, state, description). At the start, `pending`
    for each other job of the run whose context has no status on the commit yet (`posted`: the contexts that have one;
    None if unknown, then for none), then its own. At the end its verdict, from the receipt folder's `result` (None if
    it wrote none), the lanes that didn't pass, `job.status` and the Host tools step's outcome."""
    contexts = {target: f'{tier} / {name}' for target, name in JOBS.items()}
    if tier == 'full':
        contexts['android-x86_64'] = 'full / x86-64 Android'
        contexts.update({target: f'{tier} / {name}' for target, name in WINDOWS.items()})
    if os.environ.get('NO_MAC') == 'true':  # tests.yml starts no macOS job: nothing would end its mark
        del contexts['macos-arm64']
    if os.environ.get('SPLIT') == 'true':
        from batch import SHARDS
        x86 = contexts.pop('linux-x86_64')
        # Workers cannot start until both installs exist. Mark them waiting
        # before either build can turn green, not during the later fan-out.
        contexts.update({name: f'{x86} / {name}' for name in SHARDS})
        platform = os.environ.get('SHARD') or platform
    own = contexts.pop(platform)
    if not end:  # the others' first, so that a job starting at the same moment likelier posts its own after them
        waiting = [] if posted is None else [context for context in contexts.values() if context not in posted]
        return [(context, 'pending', WAITING) for context in waiting] + [(own, 'pending', 'running')]
    if result == 'pass':
        return [(own, 'success', 'passed')]
    if result is not None:
        if not red:
            return [(own, 'failure', 'failed; see the run')]
        for kept in range(len(red), -1, -1):  # as many of the lanes as fit, the rest counted
            rest = [f'+{len(red) - kept} more'] if kept < len(red) else []
            if len(named := 'failed: ' + ', '.join(red[:kept] + rest)) <= DESCRIPTION_CHARS:
                return [(own, 'failure', named)]
    why = ('cancelled or timed out' if job_status == 'cancelled' else 'Host tools failed' if setup == 'failure'
           else 'tools/test.py wrote none; see the run')
    return [(own, 'error', f'no verdict: {why}')]


def tested_commit():
    """The commit the job tests: AT resolved in the checkout as test.py resolves it, else the commit checked out."""
    if at := os.environ.get('AT'):
        found = subprocess.run(['git', 'rev-parse', '--verify', '--quiet', '--end-of-options', f'{at}^{{commit}}'],
                               cwd=ROOT, capture_output=True, text=True)
        if found.returncode:
            raise ValueError(f'at {at}: not a commit of this checkout')
        return found.stdout.strip()
    return os.environ['GITHUB_SHA']


def github(path, body=None):
    """One request to the repository's REST API with the run's token (a POST of `body` if given), tried again once
    after a failure: its answer's JSON."""
    request = urllib.request.Request(
        f'{os.environ["GITHUB_API_URL"]}/repos/{os.environ["GITHUB_REPOSITORY"]}/{path}',
        body and json.dumps(body).encode(),
        headers={'Authorization': f'Bearer {os.environ["GITHUB_TOKEN"]}', 'Accept': 'application/vnd.github+json',
                 'X-GitHub-Api-Version': '2022-11-28'})
    for attempt in range(2):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())
        except OSError:
            if attempt:
                raise
            time.sleep(10)


def posted_contexts(sha):
    """The contexts with a status on the commit, from its combined status (each context's newest, up to 100 a page),
    or None if one page doesn't hold them all (a tier posts at most thirteen)."""
    combined = github(f'commits/{sha}/status?per_page=100')
    if combined['total_count'] > len(combined['statuses']):
        return None
    return {status['context'] for status in combined['statuses']}


def status(phase):
    if phase not in ('start', 'end'):
        raise SystemExit(__doc__)
    try:  # the tier's verdict stands whatever happens to its mark: the first request that fails ends the step
        if os.environ.get('ONLY'):
            print('a run of one lane: no commit status')
            return 0
        tier, end, sha = os.environ['TIER'], phase == 'end', tested_commit()
        result, red = None, []
        android = os.environ.get('GITHUB_JOB') == 'android'
        if end and android:
            result = 'pass' if os.environ['JOB_STATUS'] == 'success' else 'fail'
        elif end and len(folders := receipt_folders(tier)) == 1:
            if (folders[0] / 'result').is_file():
                result = (folders[0] / 'result').read_text().strip()
            if (folders[0] / 'verdicts.json').is_file():
                red = red_lanes(json.loads((folders[0] / 'verdicts.json').read_text()))
        server, repository = os.environ['GITHUB_SERVER_URL'], os.environ['GITHUB_REPOSITORY']
        run = f'{server}/{repository}/actions/runs/{os.environ["GITHUB_RUN_ID"]}'
        for context, state, description in commit_statuses(
                end, tier=tier, platform='android-x86_64' if android else os.environ.get('WINDOWS_TARGET') or host_target(),
                posted=() if end else posted_contexts(sha), result=result,
                red=red, job_status=os.environ.get('JOB_STATUS', ''), setup=os.environ.get('SETUP', '')):
            github(f'statuses/{sha}', {'state': state, 'context': context, 'description': description,
                                       'target_url': run})
            print(f'{sha} {context}: {state} ({description})')
    except Exception as error:
        print(f'::warning::commit status not posted: {type(error).__name__}: {error}')
    return 0


def main(argv):
    if argv == ['seed']:
        return install_seed()
    if argv[:1] == ['archive-setup'] and len(argv) == 2:
        return setup(argv[1], archive=True)
    if argv[:1] in (['setup'], ['seed'], ['zig'], ['report'], ['windows'], ['status']) and len(argv) == 2:
        return {'setup': setup, 'seed': install_seed, 'zig': zig, 'report': report, 'windows': windows, 'status': status}[argv[0]](argv[1])
    raise SystemExit(__doc__)


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
