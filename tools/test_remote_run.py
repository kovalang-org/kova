import fcntl
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import remote_run as rr


def publish(runs, ready):
    rename = Path.rename

    def together(path, target):
        ready.wait(timeout=10)  # Every publisher has written its file before any rename.
        return rename(path, target)

    with patch.object(Path, 'rename', together), patch.object(rr, 'say'):
        sys.exit(rr.run_file(runs, b'#!/bin/sh\nexit 42\n', 'program', '0'))


class RunFile(unittest.TestCase):
    def test_exec_returns_only_written_outputs_even_on_failure(self):
        # Run the ssh command locally, with separate caller and host directories.
        with tempfile.TemporaryDirectory() as tmp:
            local = Path(tmp, 'local')
            local.mkdir()
            program = local / 'program'
            program.write_bytes(b'''#!/bin/sh
case "$1" in */local/*) exit 1;; esac
[ "$1" = "$4" ] && [ "$5" = unchanged ] || exit 2
printf 'stdout\\000'
printf 'stderr' >&2
printf 'result\\000' > "$1"
: > "$2"
exit 42
''')
            ssh = Path(tmp, 'ssh')
            ssh.write_text(f'''#!{sys.executable}
import os, shlex, sys
if sys.argv[-1] != 'true':
    # Skip the login shell and invoke its Python command directly.
    os.execv(sys.executable, shlex.split(sys.argv[-1])[5:])
''')
            ssh.chmod(0o755)
            outputs = [local / name for name in ('result file', 'empty', 'absent')]
            command = [sys.executable, rr.__file__, '--host', 'macos', '--exec', program]
            result = subprocess.run([*command, *outputs, outputs[0], 'unchanged'], capture_output=True,
                                    env=dict(os.environ, HOME=tmp, KOVA_REMOTE_HOST='local',
                                             PATH=tmp + os.pathsep + os.environ['PATH']))
            self.assertEqual(result.returncode, 42, result.stderr)
            self.assertEqual(result.stdout, b'stdout\0')
            self.assertIn(b'stderr', result.stderr)
            self.assertEqual(outputs[0].read_bytes(), b'result\0')
            self.assertEqual(outputs[1].read_bytes(), b'')
            self.assertFalse(outputs[2].exists())

    def test_concurrent_publishers_all_run_the_program(self):
        ctx = multiprocessing.get_context('spawn')
        ready = ctx.Barrier(4)
        with tempfile.TemporaryDirectory() as tmp:
            publishers = [ctx.Process(target=publish, args=(Path(tmp), ready)) for _ in range(ready.parties)]
            for process in publishers:
                process.start()
            for process in publishers:
                process.join()
            self.assertEqual([p.exitcode for p in publishers], [42] * len(publishers))


class HeavyQueue(unittest.TestCase):
    """The Mac's queue for heavy runs, with flock's locks as on the Mac: each open file holds its own."""

    def test_a_first_run_goes_ahead_of_a_waiting_one_but_not_a_running_one(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            runs, order, said = Path(tmp), [], []
            waiting = {'the Mac: in use by running': threading.Event()}

            def say(message):
                said.append(message)
                for start, event in waiting.items():
                    if message.startswith('waiting for ' + start):
                        event.set()

            def run(name, first):
                with rr.heavy(runs, name, first):
                    order.append(name)

            with patch.object(rr, 'say', say):
                running = rr.heavy(runs, 'running', False)
                later = threading.Thread(target=run, args=('later', False))
                later.start()
                self.assertTrue(waiting['the Mac: in use by running'].wait(10))
                first = threading.Thread(target=run, args=('first', True))
                first.start()
                # The first run waits holding first.lock.
                with open(runs / 'first.lock') as ahead:
                    for _ in range(1000):
                        try:
                            fcntl.flock(ahead, fcntl.LOCK_SH | fcntl.LOCK_NB)
                            fcntl.flock(ahead, fcntl.LOCK_UN)
                            threading.Event().wait(0.01)
                        except BlockingIOError:
                            break
                    else:
                        self.fail('the first run never queued')
                self.assertEqual(order, [])  # the running one isn't preempted
                running.close()
                first.join(10)
                later.join(10)
            self.assertEqual(order, ['first', 'later'])
            self.assertTrue(any(m.startswith('waiting for the Mac') for m in said))

    def test_a_free_mac_takes_any_run_at_once(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(rr, 'say') as say:
            for first in (False, True):
                rr.heavy(Path(tmp), 'run', first).close()
            say.assert_not_called()


class Stop(unittest.TestCase):
    def test_a_group_of_only_exited_members_is_stopped(self):
        # macOS's killpg of a group whose members have all exited, unreaped, fails with EPERM.
        child = subprocess.Popen([sys.executable, '-c', 'pass'], start_new_session=True)
        with patch.object(rr.os, 'killpg', side_effect=PermissionError) as killpg:
            rr.stop(child)
        self.assertEqual(2, killpg.call_count)  # TERM, then KILL
        self.assertEqual(0, child.wait(30))


class Build(unittest.TestCase):
    def test_the_checkout_builds_its_own_compiler_or_is_not_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo, runs, trace = Path(tmp, 'repo'), Path(tmp, 'runs'), Path(tmp, 'trace')
            runs.mkdir()

            def git(*args):
                return subprocess.run(['git', '-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@t', *args],
                                      check=True, capture_output=True, text=True).stdout.strip()

            repo.mkdir()
            git('init', '-q')
            git('commit', '-q', '--allow-empty', '-m', 'one')
            old = git('rev-parse', 'HEAD')
            (repo / 'tools').mkdir()
            (repo / rr.BUILDER).write_text(f'open({str(trace)!r}, "a").write("built ")\n')
            git('add', '.')
            git('commit', '-qm', 'two')
            new = git('rev-parse', 'HEAD')
            command = [sys.executable, '-c', f'open({str(trace)!r}, "a").write("ran ")']
            with patch.object(rr, 'say'):
                self.assertEqual(rr.checkout_build_run(repo / '.git', runs, new, True, command), 0)
                self.assertEqual(trace.read_text(), 'built ran ')
                with self.assertRaisesRegex(rr.NotRun, '--no-build'):
                    rr.checkout_build_run(repo / '.git', runs, old, True, command)
                self.assertEqual(rr.checkout_build_run(repo / '.git', runs, old, False, command), 0)
            self.assertEqual(trace.read_text(), 'built ran ran ')


if __name__ == '__main__':
    unittest.main()
