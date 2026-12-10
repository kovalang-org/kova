#!/usr/bin/env python3
"""Check a macOS release archive on a Mac without Xcode or the Command Line Tools, and that `kova` starts none of them.

    python3 tools/release/check_bare_mac.py ARCHIVE EXPECTED_VERSION

Every Mac has `cc`, `clang`, `ld`, `xcrun` and more in /usr/bin: stubs that start the tools of the developer
directory (Xcode's or the Command Line Tools') or, without one, show a dialog asking the user to install the
Command Line Tools, which a `kova` command must never do. A CI runner has Xcode, so this makes it bare first: it
renames /Applications/Xcode*.app, /Library/Developer and xcode-select's links (/var/select/developer_dir,
/var/db/xcode_select_link) aside, so that `xcode-select -p` finds no developer directory, as on a Mac that never
had one. Then it runs check.sh `bare`
there with an empty environment but HOME and the system's PATH, while Endpoint Security (`eslogger`) logs every
program started on the machine, and puts everything back. It fails when check.sh does, or when a process of a
`kova` (one it started, or theirs) started any program outside the check's directory, which holds the archive and
the programs `kova` builds: a /usr/bin stub, a developer tool, or anything else; and when Endpoint Security dropped
any event during the check, so that a pass can't come from events it never logged.

It moves Xcode, needs sudo and runs only in a GitHub Actions job (on a throwaway runner).
"""

import glob
import json
import os
import subprocess
import sys
import signal
import tempfile
import time
import uuid

HIDE = sorted(glob.glob('/Applications/Xcode*.app')) + [
    '/Library/Developer', '/private/var/select/developer_dir', '/private/var/db/xcode_select_link']
SUFFIX = '.hidden-by-check'


def sudo(*argv):
    subprocess.run(['sudo', *argv], check=True)


def wait_for(path, marker, seconds):
    """Starts a program whose arguments hold `marker`, until the log at `path` shows it or `seconds` pass."""
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        subprocess.run(['/bin/echo', marker], stdout=subprocess.DEVNULL, check=True)
        with open(path, errors='replace') as f:
            if marker in f.read():
                return
        time.sleep(0.2)


def events(path):
    with open(path, errors='replace') as f:
        for line in f:
            line = line.strip()
            if line:
                yield json.loads(line)


def started(path, start, end):
    """How many `kova` processes ran between the markers; the programs one of them or theirs started outside the
    directory the archive was unpacked in: (program, kova command); how many events Endpoint Security dropped between
    the markers (gaps in `global_seq_num`, which counts every message to eslogger); and whether both markers were seen."""
    tree = {}  # pid -> (the kova command it belongs to, the directory the archive was unpacked in)
    kovas, between, outside, dropped, seq = 0, False, [], 0, None
    for e in events(path):
        process, event = e['process'], e['event']
        pid, ppid = process['audit_token']['pid'], process['ppid']
        if between:
            dropped += e['global_seq_num'] - seq - 1
            seq = e['global_seq_num']
        if 'exec' in event:
            target = event['exec']['target']['executable']['path']
            args = event['exec'].get('args', [])
            if start in args and not between:
                between, seq = True, e['global_seq_num']
            elif end in args and between:
                return kovas, outside, dropped, True
            if not between:
                continue
            if pid in tree or ppid in tree:  # first: a kova outside the archive, started by one, is outside too
                root = tree.get(pid) or tree[ppid]
                tree[pid] = root
                if not target.startswith(root[1]):
                    outside.append((' '.join([target, *args[1:]]), root[0]))
                kovas += os.path.basename(target) == 'kova'
            elif os.path.basename(target) == 'kova':  # one check.sh started: WORK/kova-macos-arm64/kova
                kovas += 1
                tree[pid] = (' '.join(['kova', *args[1:]]), os.path.dirname(os.path.dirname(target)) + '/')
        elif 'fork' in event and pid in tree:
            tree[event['fork']['child']['audit_token']['pid']] = tree[pid]
        elif 'exit' in event:
            tree.pop(pid, None)
    return kovas, outside, dropped, False


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    archive, expected = os.path.abspath(sys.argv[1]), sys.argv[2]
    if os.environ.get('GITHUB_ACTIONS') != 'true' or sys.platform != 'darwin':
        sys.exit('check_bare_mac: this moves Xcode aside; it runs only on a macOS runner of GitHub Actions')
    scratch = tempfile.mkdtemp()
    log = os.path.join(scratch, 'exec.json')
    start, end = f'check-start-{uuid.uuid4()}', f'check-end-{uuid.uuid4()}'
    hidden, status = [], None
    # A step that times out or is cancelled gets SIGINT, then SIGTERM: both run the `finally` that puts Xcode back.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit('check_bare_mac: terminated'))
    with open(log, 'w') as out:
        # In a session of its own: eslogger logs nothing of its own process group, which would be ours.
        logger = subprocess.Popen(['sudo', 'eslogger', 'exec', 'fork', 'exit'], stdout=out, start_new_session=True)
    try:
        for path in HIDE:
            if os.path.lexists(path):
                sudo('mv', path, path + SUFFIX)
                hidden.append(path)
        print('hidden: ' + ', '.join(hidden), flush=True)
        wait_for(log, start, 30)
        if logger.poll() is not None:
            sys.exit(f'check_bare_mac: eslogger stopped ({logger.returncode})')
        env = {'HOME': os.environ['HOME'], 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
        try:
            status = subprocess.run(['sh', 'tools/release/check.sh', archive, expected, 'bare'], env=env,
                                    timeout=900).returncode
        except subprocess.TimeoutExpired:
            status = 'timed out after 15 minutes'
        wait_for(log, end, 30)
    finally:
        # Every one, whatever happened before (a move that failed half way included): the steps after need Xcode.
        lost = [path for path in HIDE if os.path.lexists(path + SUFFIX)
                and subprocess.run(['sudo', 'mv', path + SUFFIX, path]).returncode != 0]
        subprocess.run(['sudo', 'kill', '-INT', str(logger.pid)])
        try:
            logger.wait(30)
        except subprocess.TimeoutExpired:
            subprocess.run(['sudo', 'kill', '-KILL', str(logger.pid)])
        if lost or (hidden and subprocess.run(['xcode-select', '-p'], stdout=subprocess.DEVNULL).returncode != 0):
            raise RuntimeError(f'check_bare_mac: Xcode is not back (not moved back: {lost}); the steps after need it')
    try:
        kovas, outside, dropped, complete = started(log, start, end)
    except (ValueError, KeyError) as error:
        complete = error
    if complete is not True:
        with open(log, errors='replace') as f:
            print(f.read(3000))
        sys.exit(f'check_bare_mac: eslogger\'s log misses the start of the check or its end, or reads otherwise ({complete!r})')
    for program, root in outside:
        print(f'check_bare_mac: `{root}` started {program}', file=sys.stderr)
    if dropped:
        sys.exit(f'check_bare_mac: Endpoint Security dropped {dropped} events during the check, so it may have missed one')
    if status != 0:
        sys.exit(f'check_bare_mac: check.sh failed ({status})')
    if kovas == 0:
        sys.exit('check_bare_mac: eslogger logged no kova')
    if outside:
        sys.exit('check_bare_mac: kova started a program outside its archive and the programs it built')
    subprocess.run(['rm', '-rf', scratch], check=True)
    print(f'check_bare_mac: {kovas} kova processes started nothing outside their archive and the programs they built')


if __name__ == "__main__":
    main()
