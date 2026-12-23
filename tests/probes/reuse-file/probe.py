"""Run many processes at one reuse file. Each checks every byte of a file it uses, and fails if two processes' items
are mixed in it. The compiler package is built with `driver/` as its command, so the module is tested as it is there."""

import os
from pathlib import Path
import random
import resource
import shutil
import signal
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
LIMIT = 120  # seconds until a process that hasn't ended is taken to hang
HEAD, ROW, TAIL = 40, 8, 12  # src/reuse/file.kova


def build(kova, scratch):
    sys.path.insert(0, str(ROOT / 'tools'))
    import compiler_package
    import cread
    from target_cases import host_target
    package = scratch / 'package'
    compiler_package.copy(ROOT, package)
    shutil.copytree(HERE / 'driver', package / 'cmd/driver')
    manifest = package / 'kova.toml'
    text = manifest.read_text()
    expect('public = [' in text, 'kova.toml has no list of public modules')
    manifest.write_text(text.replace('public = [', 'public = ["reuse", ', 1))
    env = cread.tool_env(cread.compiler_env(ROOT, host_target(), env=os.environ))
    subprocess.run([kova, 'build', f'--out-dir={scratch}', package / 'cmd/driver'], check=True,
                   env={**os.environ, **env})
    return scratch / 'driver'


class Runs:
    def __init__(self, driver, scratch):
        self.driver, self.dir = driver, scratch / 'reuse'

    def start(self, room=None, **how):
        def limit():
            resource.setrlimit(resource.RLIMIT_FSIZE, (room, room))
        # Python ignores SIGXFSZ; the process must too, to see the write fail.
        return subprocess.Popen(
            [self.driver, f'dir={self.dir}', *(f'{k}={v}' for k, v in how.items())], stdout=subprocess.PIPE, text=True,
            restore_signals=False, preexec_fn=None if room is None else limit)

    def stopped(self, **how):
        """A process that fills, and has come to its step `stop`."""
        run = self.start(**how)
        for line in run.stdout:
            if line == 'stopped\n':
                return run
        raise SystemExit(f'{how}: ended before it stopped')

    def run(self, **how):
        return ended(self.start(**how))

    def names(self):
        return sorted(os.listdir(self.dir)) if self.dir.exists() else []

    def file(self):
        names = self.names()
        expect(len(names) == 1 and not names[0].endswith('.new'), names)
        return self.dir / names[0]

    def clear(self):
        shutil.rmtree(self.dir, ignore_errors=True)


def expect(ok, *what):
    if not ok:
        raise AssertionError(*what)


def ended(run, killed=False):
    out = run.communicate(timeout=LIMIT)[0].split('\n')[:-1]
    expect(run.returncode == 0 or killed and run.returncode == -signal.SIGKILL, run.returncode, out)
    return out


def kill(run):
    run.kill()
    run.communicate(timeout=LIMIT)


def one_filled(runs, crowd):
    """One of the crowd filled the file, and the others used it."""
    outs = [(run.pid, ended(run)) for run in crowd]
    writers = [pid for pid, out in outs if out == ['fill', 'published']]
    expect(len(writers) == 1, outs)
    expect(all(out == [f'used {writers[0]}'] for pid, out in outs if pid != writers[0]), outs)
    runs.file()


def at_once(runs):
    one_filled(runs, [runs.start(work=200) for _ in range(16)])


def killed_at_each_step(runs):
    items, size = 4, 100000  # each written as it is added, so a killed filler leaves part of a file
    for step in range(items + 2):
        runs.clear()
        filler = runs.stopped(items=items, bytes=size, stop=step)
        crowd = [runs.start(items=items, bytes=size) for _ in range(4)]
        time.sleep(0.05)
        kill(filler)
        if step <= items:
            one_filled(runs, crowd)
        else:
            expect(all(ended(run) == [f'used {filler.pid}'] for run in crowd))


def killed_at_any_time(runs):
    rng = random.Random(1)
    for _ in range(12):
        runs.clear()
        crowd = [runs.start(work=16, bytes=100000) for _ in range(12)]
        for run in rng.sample(crowd, 8):
            time.sleep(rng.random() / 100)
            run.kill()
        for run in crowd:
            ended(run, killed=True)
        out = runs.run(bytes=100000)
        expect(out == ['fill', 'published'] or out[0].startswith('used '), out)
        runs.file()


def gave_up(runs):
    filler = runs.start(work=400, end='give-up')
    expect(filler.stdout.readline() == 'fill\n')
    crowd = [runs.start() for _ in range(8)]
    time.sleep(0.05)
    ended(filler)
    # Those that began late may find nothing at all, and fill.
    outs = [ended(run) for run in crowd]
    expect(all(out == ['alone'] or out == ['fill', 'published'] or out[0].startswith('used ') for out in outs), outs)


def stopped_filler(runs):
    filler = runs.stopped(stop=2)
    filler.send_signal(signal.SIGSTOP)
    crowd = [runs.start(wait=300) for _ in range(6)]
    expect(all(ended(run) == ['alone'] for run in crowd))
    kill(filler)
    expect(runs.run() == ['fill', 'published'])


def damage(runs):
    runs.run()
    path = runs.file()
    whole = path.read_bytes()
    items, parts = 8, 2
    index = len(whole) - TAIL - 4 * parts - ROW * items
    places = {'format': 3, 'key': 20, 'item': HEAD + 9, 'last item': index - 1, 'index': index + 1,
              'checksum': index + 5, 'parts': len(whole) - TAIL - 1, 'tail': len(whole) - TAIL, 'hash': len(whole) - 1}
    cases = {name: whole[:at] + bytes([whole[at] ^ 4]) + whole[at + 1:] for name, at in places.items()}
    cases |= {'empty': b'', 'short': whole[:index], 'no end': whole[:-1], 'longer': whole + b'x',
              'zeros': whole[:4096] + bytes(len(whole) - 4096), 'zero item': whole[:4096] + bytes(4096) + whole[8192:]}
    for name, data in cases.items():
        runs.clear()
        runs.dir.mkdir()
        path.write_bytes(data)
        if 'item' in name:
            expect(runs.run() == ['damaged'], name)
            expect(runs.names() == [], name)
        one_filled(runs, [runs.start() for _ in range(4)])


def damaged_while_published(runs):
    """A process that found a damaged item removes the name just as another publishes there: a whole file may be lost,
    but nobody waits for good or reads a wrong byte."""
    runs.run()
    for _ in range(20):
        crowd = [runs.start(end=end) for end in ('damaged', '', 'damaged', '', 'damaged', '')]
        for run in crowd:
            out = ended(run)
            expect(out[-1] in ('damaged', 'published', 'alone') or out[-1].startswith('used '), out)
        expect(not [name for name in runs.names() if name.endswith('.new')], runs.names())
    runs.run()
    expect(runs.run()[0].startswith('used '))


def replaced(runs):
    runs.run()
    path = runs.file()
    expect(len(runs.run(end='replace')) == 1, 'a young file was replaced')
    for _ in range(5):
        past = time.time() - 7200
        os.utime(path, (past, past))
        crowd = [runs.start(end='replace', work=100) for _ in range(8)]
        outs = [(run.pid, ended(run)) for run in crowd]
        writers = [pid for pid, out in outs if out[1:] == ['fill', 'published']]
        expect(len(writers) == 1 and all(len(out) == 1 for pid, out in outs if pid != writers[0]), outs)
        expect(runs.run() == [f'used {writers[0]}'])
        runs.file()


def no_room(runs):
    """A file that can't grow past `room`, as on a full disk."""
    size = 8 * 5000
    for room in (0, 1, HEAD, 1000, size, size + HEAD + 10):
        runs.clear()
        expect(runs.run(room=room) == ['fill', 'failed'], room)
        expect(runs.names() == [], room)
    runs.run()
    path = runs.file()
    old = path.read_bytes()
    past = time.time() - 7200
    os.utime(path, (past, past))
    expect(runs.run(room=1000, end='replace')[1:] == ['fill', 'failed'])
    expect(runs.file().read_bytes() == old)


def not_writable(runs):
    if os.geteuid() == 0:
        print('not_writable: not run: root writes anywhere')
        return
    runs.dir.mkdir()
    runs.dir.chmod(0o555)
    try:
        expect(runs.run() == ['alone'])
        runs.dir.chmod(0o755)
        runs.run()
        runs.file().chmod(0o444)
        runs.dir.chmod(0o555)
        expect(runs.run(end='replace')[0].startswith('used '))
        expect(runs.run(end='damaged')[-1] == 'damaged')
    finally:
        runs.dir.chmod(0o755)


def main():
    kova, scratch = sys.argv[1], Path(sys.argv[2])
    runs = Runs(Path(os.environ.get('REUSE_DRIVER') or build(kova, scratch)), scratch)
    for check in (at_once, killed_at_each_step, killed_at_any_time, gave_up, stopped_filler, damage,
                  damaged_while_published, replaced, no_room, not_writable):
        runs.clear()
        began = time.monotonic()
        check(runs)
        print(f'{check.__name__}: passed in {time.monotonic() - began:.1f} s', flush=True)


main()
