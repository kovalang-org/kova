#!/usr/bin/env python3
"""The GitHub Actions workflow's side of a `main` or `full` run (.github/workflows/tests.yml): what the run needs
around tools/test.py, which plans, runs and judges it.

  tools/gate/workflow.py judged         whether another run's job already judged this commit with a whole `main`
  tools/gate/workflow.py setup DIR      the host's packages (and on Linux its user manager); Zig and Go in DIR;
                                        on another branch, its commit as main (in a GitHub Actions job only)
  tools/gate/workflow.py zig DIR        Zig alone, as setup installs it (the release workflow's build)
  tools/gate/workflow.py report OUT     the job summary, and the artifact's files in OUT

`judged` (a scheduled `main`): GitHub's API through GITHUB_TOKEN lists this workflow's newest 100 runs on GITHUB_SHA
on main (a run on another branch judges nothing of main's); another run titled `main` (a whole `main`, not `--only`
or `--at`) whose job named JOB (this one's, as `x86-64 Linux`) ended its Run step passed or failed judged it, so
this job ends at once. A job that was cancelled or ended this way judged nothing. On a tip unchanged for about two
days the judging run falls out of those 100, and one more `main` runs. An API error is a warning and the run goes
on: a redundant run costs less than a commit never judged. Writes `skip=true` or `skip=false` to GITHUB_OUTPUT.

`setup` refuses a run of a lane alone (ONLY) that no job's machine runs (NO_JOB), which every job would find
not run there and pass with nothing run. Then, on the machine's platform (PLATFORMS): the packages the run needs
that the image lacks, on Linux from apt, on macOS from Homebrew (GNU time and timeout, which preflight's TIME and
TIMEOUT name there); on Linux an AppArmor profile that lets bwrap make the user namespace of the build-cost replays' sandbox (bench/frozen/replay.py), which
Ubuntu 24.04 refuses a program without one (`kernel.apparmor_restrict_unprivileged_userns`), checked by running
bwrap, and a lingering user manager, so that `systemd-run --user --scope` can delegate the cgroup the case runner
needs (its variables written to GITHUB_ENV); Zig from the community mirrors in random order, as ziglang.org asks of
automated downloads, and from ziglang.org if none serves it; Go from go.dev, for the TLS suites. Each archive is
checked against its pinned SHA-256 before it is unpacked. Writes the bin folders to GITHUB_PATH. On a ref other than
main (GITHUB_REF), first makes the checkout's `main` at the commit checked out: test.py checks commits of main with
main's tools, so a run on another branch checks that branch as if it were main. It runs only in a GitHub Actions job
(GITHUB_ACTIONS) and never moves a `main` the checkout already has, so it can't move a developer's.

`report`: the run's receipt folder is the one folder under `<git common dir>/kova-test/<tier>/` (a hosted runner
starts with none). Appends REPORT.md's lane table and the sections of the lanes that didn't pass to
GITHUB_STEP_SUMMARY; copies REPORT.md, verdicts.json, plan.json, `result` and those lanes' logs into OUT, laid out as
in the folder, so the report's links work there; writes `name=<tier>-<folder>` to GITHUB_OUTPUT, the artifact's name
(the folder is the commit, with `-<lane>` for `--only`).
"""

import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
# The project's Zig, pinned there for the Mac and its VM too.
from remote_run import ZIG, ZIG_LINUX_ARM64_SHA256, ZIG_LINUX_X64_SHA256, ZIG_MACOS_SHA256  # noqa: E402
from target_cases import host_target  # noqa: E402

ZIG_MIRRORS = 'https://ziglang.org/download/community-mirrors.txt'
GO = '1.26.12'
# Each runner's platform (target_cases.py's host_target): Zig's and Go's names for it, and their archives' SHA-256.
PLATFORMS = {
    'linux-x86_64': ('x86_64-linux', ZIG_LINUX_X64_SHA256,
                     'linux-amd64', '625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f'),
    'linux-arm64': ('aarch64-linux', ZIG_LINUX_ARM64_SHA256,
                    'linux-arm64', 'f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428'),
    'macos-arm64': ('aarch64-macos', ZIG_MACOS_SHA256,
                    'darwin-arm64', '8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d'),
}
# The lanes no job of this workflow runs: a job runs the lanes its machine runs (tools/gate/batch.py not_here), and
# no hosted runner has the 16 KiB-page kernel of `linux-arm64-16k`.
NO_JOB = {'linux-arm64-16k'}
# What preflight and the tests need that the ubuntu-24.04 images lack.
PACKAGES = ['bubblewrap', 'lld', 'strace', 'time', 'zlib1g-dev', 'libsqlite3-dev']
BWRAP_PROFILE = '''abi <abi/4.0>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
}
'''
# What the macOS image lacks: GNU time and timeout, and the OpenSSL 3 the macOS lane's TLS suites run.
BREW = ['coreutils', 'gnu-time', 'openssl@3']
# GitHub keeps a step summary up to 1 MiB.
SUMMARY_BYTES = 900_000
API = 'https://api.github.com'


def output(path_variable, line):
    with open(os.environ[path_variable], 'a') as out:
        out.write(line + '\n')


def api(path):
    request = urllib.request.Request(API + path, headers={
        'Authorization': f'Bearer {os.environ["GITHUB_TOKEN"]}', 'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def judged_by(runs, jobs, this_run, name):
    """Whether one of `runs` (the API's run objects) other than `this_run` judged its commit with a whole `main`:
    its job called `name` ended its Run step passed or failed. `jobs(run_id)`: the API's job objects of a run."""
    for run in runs:
        if run['id'] == this_run or run['display_title'] != 'main':
            continue
        for job in jobs(run['id']):
            if job['name'] == name and any(step['name'] == 'Run' and step.get('conclusion') in ('success', 'failure')
                   for step in job.get('steps') or ()):
                return run['html_url']
    return None


def judged():
    repo, sha, workflow = os.environ['GITHUB_REPOSITORY'], os.environ['GITHUB_SHA'], os.environ['WORKFLOW']
    try:
        runs = api(f'/repos/{repo}/actions/workflows/{workflow}/runs?head_sha={sha}&branch=main&per_page=100')
        runs = runs['workflow_runs']
        by = judged_by(runs, lambda run: api(f'/repos/{repo}/actions/runs/{run}/jobs?per_page=100')['jobs'],
                       int(os.environ['GITHUB_RUN_ID']), os.environ['JOB'])
    except (OSError, ValueError, KeyError, TypeError) as error:  # urllib's errors are OSErrors
        print(f'::warning::could not ask whether {sha} is judged ({error}); running it')
        by = None
    print(f'{sha}: judged by {by}' if by else f'{sha}: not judged yet')
    output('GITHUB_OUTPUT', f'skip={str(bool(by)).lower()}')
    return 0


def fetch(url, sha256, into):
    """The archive at `url` unpacked into `into`, less its top folder; whether it matched `sha256`."""
    with tempfile.TemporaryDirectory() as temp:
        archive = Path(temp) / 'archive'
        if subprocess.run(['curl', '-fsSL', '--retry', '2', '-o', archive, url]).returncode:
            return False
        if hashlib.sha256(archive.read_bytes()).hexdigest() != sha256:
            print(f'{url}: does not match its pinned SHA-256', file=sys.stderr)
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


def setup(directory):
    if (only := os.environ.get('ONLY')) in NO_JOB:
        raise SystemExit(f'workflow.py: no job of this workflow runs {only} (no hosted runner has its kernel): it '
                         'runs only in the arm64 Linux VM, through tools/remote_run.py from a machine with a route '
                         f'to the Mac: KOVA_REMOTE_HOST=<the Mac> python3 tools/test.py full --only {only}')
    as_main()
    if sys.platform == 'darwin':
        subprocess.run(['brew', 'install', '--quiet', *BREW], check=True,
                       env=dict(os.environ, HOMEBREW_NO_AUTO_UPDATE='1', HOMEBREW_NO_INSTALL_UPGRADE='1',
                                HOMEBREW_NO_INSTALL_CLEANUP='1'))
    else:
        subprocess.run(['sudo', 'apt-get', 'update', '-qq'], check=True)
        subprocess.run(['sudo', 'apt-get', 'install', '-y', '-qq', '--no-install-recommends', *PACKAGES], check=True)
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
    zig(directory)
    _, _, go_platform, go_sha256 = PLATFORMS[host_target()]
    go = directory / f'go-{GO}'
    if not fetch(f'https://go.dev/dl/go{GO}.{go_platform}.tar.gz', go_sha256, go):
        raise SystemExit(f'workflow.py: go {GO} did not download')
    output('GITHUB_PATH', str(go / 'bin'))
    return 0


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
        if fetch(f'{base}/{name}?source=kova-ci', zig_sha256, home):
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
    the logs of the lanes that didn't pass, which it returns."""
    red = []
    if (folder / 'verdicts.json').is_file():
        verdicts = json.loads((folder / 'verdicts.json').read_text())
        red = red_lanes(verdicts)
        receipts = verdicts['receipts']  # relative to the folder
        for lane in red:
            if (folder / receipts / lane).is_dir():
                shutil.copytree(folder / receipts / lane, out / receipts / lane)
    for name in ('REPORT.md', 'verdicts.json', 'plan.json', 'result'):
        if (folder / name).is_file():
            shutil.copy2(folder / name, out / name)
    return red


def report(out):
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    tier = os.environ['TIER']
    common = subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'],
                                     cwd=ROOT, text=True).strip()
    folders = [path for path in (Path(common) / 'kova-test' / tier).glob('*') if (path / 'plan.json').is_file()]
    if len(folders) != 1:
        output('GITHUB_STEP_SUMMARY', f'# {tier}\n\ntools/test.py wrote no report; see the Run step\'s log.')
        output('GITHUB_OUTPUT', f'name={tier}-{os.environ["GITHUB_SHA"]}')
        return 0
    folder = folders[0]
    red = keep(folder, out)
    if (folder / 'REPORT.md').is_file():
        output('GITHUB_STEP_SUMMARY', summary((folder / 'REPORT.md').read_text(), red))
    else:
        output('GITHUB_STEP_SUMMARY', f'# {tier}\n\nThe run ended before its report; see the Run step\'s log.')
    output('GITHUB_OUTPUT', f'name={tier}-{folder.name}')
    return 0


def main(argv):
    if argv[:1] == ['judged'] and len(argv) == 1:
        return judged()
    if argv[:1] in (['setup'], ['zig'], ['report']) and len(argv) == 2:
        return {'setup': setup, 'zig': zig, 'report': report}[argv[0]](argv[1])
    raise SystemExit(__doc__)


if __name__ == '__main__':
    raise SystemExit(main(sys.argv[1:]))
