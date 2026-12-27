"""Exercise write-ahead recovery and timing leases without changing the host."""
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest

TOOLS = Path(__file__).resolve().parent
CPU = 'sys/devices/system/cpu'
RES = 'sys/fs/resctrl'
BOOT = 'proc/sys/kernel/random/boot_id'
STATE = 'run/kova-bench-mode/restore.json'
DROP = 'run/systemd/system.control/user.slice.d/50-AllowedCPUs.conf'
SCHEMA = 'L3:0=fffe\nMB:0=1024\n'
UNITS = {'user.slice': '0-8,10-11', 'system.slice': '', 'init.scope': '0-11', 'machine.slice': '0-9'}
LIMITS = {5: (2_500_000, 3_500_000), 11: (4_200_000, 4_900_000)}
VM = 'proc/sys/vm'
# Shimmed helpers run on this clock: only their own sleeps advance it, so a stall can't
# fire a timeout early and waiting one out costs no wall time.
VIRTUAL_TIME = '''
class VirtualTime:
    now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


time = VirtualTime()
'''


def buddyinfo(normal_free):
    """Free blocks by order: 5 free 2 MiB blocks in DMA and 256 in DMA32, then Normal's."""
    zones = [('DMA', [0] * 8 + [1, 1, 2]), ('DMA32', [9] * 9 + [256, 0]), ('Normal', normal_free)]
    return ''.join(f'Node 0, zone {name:>8} ' + ' '.join(f'{n:6}' for n in free) + ' \n' for name, free in zones)


PLENTY = buddyinfo([0] * 9 + [100, 300])  # 961 free 2 MiB blocks, over the helper's 512
FRAGMENTED = buddyinfo([74607, 32682, 26954, 26487, 16904, 9083, 4073, 1105, 6, 0, 0])  # 261


@unittest.skipIf(os.geteuid() == 0, 'the fake host is deliberately disabled for root')
class BenchMode(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='bench-mode-', dir=Path('/var') / 'tmp')))
        self.env = dict(os.environ, KOVA_BENCH_ROOT=str(self.root), KOVA_HEAVY_DIR=str(self.root / 'tokens'),
                        KOVA_BENCH_MODE='auto', PATH=f'{self.root}/bin:{os.environ["PATH"]}')
        self.env.pop('KOVA_HEAVY_QUIET', None)
        self.fixture = {
            BOOT: 'first-boot\n',
            f'{CPU}/online': '0-11\n',
            f'{CPU}/cpu5/topology/thread_siblings_list': '5,11\n',
            f'{CPU}/cpu5/cache/index3/id': '0\n',
            f'{RES}/.mount': 'resctrl\n',
            f'{RES}/info/L3/cbm_mask': 'ffff\n',
            f'{RES}/info/L3/min_cbm_bits': '2\n',
            f'{RES}/info/L3/num_closids': '16\n',
            f'{RES}/info/MB/bandwidth_gran': '1\n',
            f'{RES}/info/MB/min_bandwidth': '1\n',
            f'{RES}/info/MB/delay_linear': '0\n',
            f'{RES}/schemata': SCHEMA,
            'proc/buddyinfo': PLENTY,
            'systemd/machine.slice/ActiveState': 'active\n',
            DROP: '[Slice]\nAllowedCPUs=0-8,10-11\n',
        }
        for unit, mask in UNITS.items():
            self.fixture[f'systemd/{unit}/AllowedCPUs'] = mask + '\n'
        for i, (low, high) in LIMITS.items():
            for name, val in [('cpuinfo_min_freq', 400_000), ('cpuinfo_max_freq', 5_000_000),
                              ('scaling_min_freq', low), ('scaling_max_freq', high), ('related_cpus', i)]:
                self.fixture[f'{CPU}/cpu{i}/cpufreq/{name}'] = f'{val}\n'
        for path, value in self.fixture.items():
            self.write(path, value)
        (self.root / RES / 'mon_groups').mkdir()
        (self.root / VM).mkdir()
        (self.root / DROP).chmod(0o640)

    def write(self, path, value):
        dest = self.root / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(value)
        return dest

    def helper(self, *args, code=0):
        return self.command(TOOLS / 'bench-mode.sh', *args, code=code)

    def command(self, *args, code=0):
        result = subprocess.run(args, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, code, result.stderr)
        return result

    def spawn(self, *args):
        proc = self.enterContext(subprocess.Popen(args, env=self.env, stdout=subprocess.PIPE,
                                                  stderr=subprocess.DEVNULL, text=True))
        self.addCleanup(self.kill, proc)
        return proc

    @staticmethod
    def kill(proc):
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=10)

    def worker(self):
        p = self.spawn('setpriv', '--no-new-privs', 'sh', '-c', 'echo parked; exec sleep 60')
        self.assertEqual(p.stdout.readline(), 'parked\n')
        return p

    def on(self, worker, *args, helper=TOOLS / 'bench-mode.sh'):
        p = self.spawn(helper, 'on', str(worker.pid), *args)
        self.assertEqual(p.stdout.readline(), 'accepted\n')
        self.assertEqual(p.stdout.readline(), 'ready -\n')
        return p

    def assert_restored(self):
        for path, value in self.fixture.items():
            self.assertEqual((self.root / path).read_bytes(), value.encode(), path)
        self.assertEqual((self.root / DROP).stat().st_mode & 0o777, 0o640)
        for unit in UNITS.keys() - {'user.slice'}:
            self.assertFalse((self.root / 'run/systemd/system.control' / (unit + '.d')).exists())
        self.assertFalse((self.root / STATE).exists())
        self.assertEqual(list((self.root / RES).glob('kova-bench-*')), [])

    def assert_enabled(self, original_mb=1024):
        self.assertEqual((self.root / RES / 'schemata').read_text(), 'L3:0=003f\nMB:0=200\n')
        group, = (self.root / RES).glob('kova-bench-*')
        self.assertEqual((group / 'schemata').read_text(), f'L3:0=ffc0\nMB:0={original_mb}\n')
        self.assertEqual((group / 'cpus_list').read_text(), '5,11\n')
        for unit in UNITS:
            expect = [0, 1, 2, 3, 4, 6, 7, 8, 9, 10]
            if unit == 'user.slice':
                expect.remove(9)
            if unit == 'machine.slice':
                expect.remove(10)
            self.assertEqual((self.root / f'systemd/{unit}/AllowedCPUs').read_text(), ','.join(map(str, expect)) + '\n')
        for i in LIMITS:
            for bound in ('min', 'max'):
                self.assertEqual((self.root / f'{CPU}/cpu{i}/cpufreq/scaling_{bound}_freq').read_text(), '4000000\n')

    def test_arguments(self):
        for args in [(), ('--help',), ('off', '22'), ('on',), ('on', '1'), ('on', '-1'), ('on', '01'),
                     ('on', '9999999999'), ('on 22',), ('on', '22 tight'), ('status', '22')]:
            with self.subTest(args=args):
                self.assertIn('usage:', self.helper(*args, code=2).stderr)
        self.assertIn('worker', self.helper('on', str(os.getpid()), code=1).stderr)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
        self.assert_restored()

    def test_compacts_memory_before_the_lease(self):
        for info, dropped in [(PLENTY, False), (FRAGMENTED, True)]:
            with self.subTest(dropped=dropped):
                for name in ('compact_memory', 'drop_caches'):
                    (self.root / VM / name).unlink(missing_ok=True)
                self.fixture['proc/buddyinfo'] = info
                self.write('proc/buddyinfo', info)
                worker = self.worker()
                lease = self.on(worker)
                self.assertEqual((self.root / VM / 'compact_memory').read_text(), '1\n')
                drop = self.root / VM / 'drop_caches'
                self.assertEqual(drop.read_text() if drop.exists() else None, '1\n' if dropped else None)
                self.kill(worker)
                self.assertEqual(lease.wait(timeout=5), 0)
                self.assert_restored()

    def test_a_refused_on_does_not_compact_under_the_active_lease(self):
        worker = self.worker()
        lease = self.on(worker)
        (self.root / VM / 'compact_memory').unlink()
        self.assertIn('already has a session', self.helper('on', str(worker.pid), code=1).stderr)
        self.assertFalse((self.root / VM / 'compact_memory').exists())
        self.kill(worker)
        self.assertEqual(lease.wait(timeout=5), 0)
        self.assert_restored()

    def test_refuses_an_unrelated_supervisor(self):
        p = self.spawn('setpriv', '--no-new-privs', 'sh', '-c',
                       'sleep 60 & echo "$!"; wait')
        pid = int(p.stdout.readline())
        try:
            self.assertIn('invoking supervisor', self.helper('on', str(pid), code=1).stderr)
        finally:
            os.kill(pid, signal.SIGKILL)
        self.assert_restored()

    def test_refuses_untrusted_state(self):
        elsewhere = self.root / 'elsewhere'
        elsewhere.mkdir()
        state = (self.root / STATE).parent
        state.symlink_to(elsewhere)
        self.helper('status', code=1)
        self.assertEqual(list(elsewhere.iterdir()), [])
        state.unlink()
        state.mkdir(mode=0o700)
        target = self.write('elsewhere/target', 'unchanged\n')
        (state / 'lock').symlink_to(target)
        self.helper('status', code=1)
        (state / 'lock').unlink()
        (self.root / STATE).symlink_to(target)
        self.helper('off', code=1)
        self.assertEqual(target.read_text(), 'unchanged\n')

    def test_existing_mount_and_double_on_off(self):
        worker = self.worker()
        lease = self.on(worker, helper=self.busy_after_unmount())
        self.assertFalse((self.root / STATE).with_name('unbindable').exists())
        self.assertEqual(self.helper('status').stdout, 'lease-v1 on\n')
        self.assert_enabled()
        self.assertIn('already has a session', self.helper('on', str(worker.pid), code=1).stderr)
        self.assert_enabled()
        self.helper('off')
        self.helper('off')
        self.assert_restored()
        self.kill(worker)
        self.assertEqual(lease.wait(timeout=5), 0)

    def busy_after_unmount(self):
        return self.with_helper_shim('''
import errno

mount_now = Host.mount

def mount(self, source):
    pending = self.state / 'resctrl-pending'
    if source and pending.exists() and (left := int(text(pending))):
        put(pending, left - 1)
        raise OSError(errno.EBUSY, 'resctrl teardown pending')
    mount_now(self, source)
    if not source:
        put(pending, 2)

def unbindable(self):
    # Only the mount this helper made and identified, never a pre-existing one.
    put(self.state / 'unbindable', self.mount_info()[2])

Host.mount, Host.unbindable = mount, unbindable
''')

    def test_back_to_back_owned_mounts(self):
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        helper = self.busy_after_unmount()
        for _ in range(2):
            worker = self.worker()
            lease = self.on(worker, helper=helper)
            self.assert_enabled()
            self.assertTrue((self.root / RES / '.mount').read_text().startswith('kova-bench-'))
            self.assertEqual((self.root / RES / '.mount').read_text(),
                             (self.root / STATE).with_name('unbindable').read_text())
            self.kill(worker)
            self.assertEqual(lease.wait(timeout=5), 0)
            self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
            self.assert_restored()

    def test_resctrl_mount_retry_times_out_and_clears_journal(self):
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        pending = self.write(Path(STATE).with_name('resctrl-pending'), '1000\n')
        pending.parent.chmod(0o700)
        result = self.command(self.busy_after_unmount(), 'on', str(self.worker().pid), code=1)
        self.assertEqual(result.stdout, 'accepted\n')
        self.assertIn('resctrl teardown pending', result.stderr)
        left = int(pending.read_text())
        self.assertLess(left, 999)
        self.assertGreaterEqual(left, 979)  # one second, with at least 50 ms between attempts
        self.assert_restored()

    def test_busy_resctrl_names_the_namespace_holding_it(self):
        # systemd-hostnamed (PrivateNetwork=) kept a copy of an earlier bench-mode mount.
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        pending = self.write(Path(STATE).with_name('resctrl-pending'), '1000\n')
        pending.parent.chmod(0o700)
        held = '1510 1525 0:83 / /sys/fs/resctrl ro,noexec,relatime shared:1113 - resctrl kova-bench-641f rw\n'
        sysfs = '1525 1444 0:120 / /sys ro,nosuid,nodev,noexec,relatime shared:1106 - sysfs sysfs rw\n'
        for pid, namespace, cgroup, comm, mounts in [
                ('self', 1, '/init.scope', 'python3', sysfs),
                (1, 1, '/init.scope', 'systemd', sysfs + held),  # our own namespace is not a holder
                (2028761, 2, '/system.slice/systemd-hostnamed.service', 'systemd-hostnam', sysfs + held),
                (2028762, 2, '/system.slice/systemd-hostnamed.service', 'other', sysfs + held),
                (31337, 3, '/user.slice/user-1000.slice/session-2.scope', 'odd name;\x1b[2J', sysfs + held),
                (31338, 4, '/system.slice/box.scope/payload/fake\x1b.service', 'boxed', sysfs + held)]:
            self.write(f'proc/{pid}/mountinfo', mounts)
            self.write(f'proc/{pid}/cgroup', f'0::{cgroup}\n')
            self.write(f'proc/{pid}/comm', comm + '\n')
            (self.root / f'proc/{pid}/ns').mkdir()
            (self.root / f'proc/{pid}/ns/mnt').symlink_to(f'mnt:[{namespace}]')
        result = self.command(self.busy_after_unmount(), 'on', str(self.worker().pid), code=1)
        self.assertIn('resctrl teardown pending: resctrl is still mounted in another mount namespace, held by '
                      "'odd name;\\x1b[2J' (pid 31337, source kova-bench-641f), boxed (pid 31338, source "
                      'kova-bench-641f), systemd-hostnamed.service (pid 2028761, source kova-bench-641f); '
                      'end the holders and retry, or time with KOVA_BENCH_MODE=0', result.stderr)
        self.assert_restored()
        for pid in (31337, 31338):
            (self.root / f'proc/{pid}/mountinfo').write_text(sysfs)
        pending.write_text('1000\n')
        result = self.command(self.busy_after_unmount(), 'on', str(self.worker().pid), code=1)
        self.assertIn('held by systemd-hostnamed.service (pid 2028761, source kova-bench-641f); stop it with '
                      'sudo systemctl stop systemd-hostnamed.service', result.stderr)
        self.assert_restored()

    def test_resctrl_mount_does_not_retry_other_errno(self):
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        helper = self.with_helper_shim('''
attempted = False

def mount(self, source):
    global attempted
    assert source and not attempted, 'unexpected second mount call'
    attempted = True
    raise OSError(errno.EACCES, 'already mounted or mount point busy')

Host.mount = mount
''')
        result = self.command(helper, 'on', str(self.worker().pid), code=1)
        self.assertIn('already mounted or mount point busy', result.stderr)
        self.assert_restored()

    def test_interrupted_mount_recovers_by_source_tag(self):
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        helper = self.with_helper_shim('''
mount_now = Host.mount

def mount(self, source):
    mount_now(self, source)
    if source:
        interrupted(signal.SIGTERM, None)

Host.mount = mount
''')
        result = self.command(helper, 'on', str(self.worker().pid), code=1)
        self.assertIn('caught signal', result.stderr)
        self.assert_restored()

    def test_resctrl_mount_retry_stops_if_another_mount_appears(self):
        for elsewhere in (False, True):
            with self.subTest(elsewhere=elsewhere):
                self.fixture[f'{RES}/.mount'] = '\n' if elsewhere else 'resctrl\n'
                self.write(f'{RES}/.mount', '\n')
                helper = self.with_helper_shim(f'''
import errno

mount_info_now = Host.mount_info

def mount(self, source):
    assert source, 'must not unmount another mount'
    assert not mount_info_now(self) and not (self.root / 'other-mount').exists(), 'must not retry over another mount'
    marker = self.root / 'other-mount' if {elsewhere} else self.resctrl / '.mount'
    put(marker, 'resctrl')
    raise OSError(errno.EBUSY, 'another resctrl mount appeared')

def mount_info(self):
    require(not (self.root / 'other-mount').exists(), 'resctrl already mounted elsewhere')
    return mount_info_now(self)

Host.mount, Host.mount_info = mount, mount_info
''')
                result = self.command(helper, 'on', str(self.worker().pid), code=1)
                if elsewhere:
                    self.assertIn('resctrl already mounted elsewhere', result.stderr)
                    self.assertEqual((self.root / 'other-mount').read_text(), 'resctrl\n')
                else:
                    self.assertIn('another resctrl mount appeared', result.stderr)
                self.assert_restored()

    def test_padded_schemata_is_restored_verbatim(self):
        for name in ('L3_MON', 'SMBA'):
            (self.root / RES / 'info' / name).mkdir()
        self.write(f'{RES}/info/last_cmd_status', 'ok\n')
        for original in ('    L3:0=ffff  \n    MB:0=2048\n', 'SMBA:0=2048\n    MB:0=2048\n    L3:0=ffff\n'):
            with self.subTest(original=original):
                self.fixture[f'{RES}/schemata'] = original
                self.write(f'{RES}/schemata', original)
                worker = self.worker()
                lease = self.on(worker)
                self.assert_enabled(original_mb=2048)
                self.kill(worker)
                self.assertEqual(lease.wait(timeout=5), 0)
                self.assert_restored()

    def test_unsupported_resctrl_shape_reports_evidence_and_rolls_back(self):
        self.fixture[f'{RES}/.mount'] = '\n'
        self.write(f'{RES}/.mount', '\n')
        (self.root / RES / 'info/L3_MON').mkdir()
        worker = self.worker()
        cases = [
            ('schemata', '    MB:0=2048\n', 'no L3 allocation'),
            ('schemata', '    L3:0=ffff\n', 'no MB allocation'),
            ('schemata', '  L3:0=ffff ;1=ffff\n  MB:0=2048;1=2048\n', 'need one 16-way L3'),
            ('info/L3/cbm_mask', 'ff\n', 'need one 16-way L3'),
            ('info/L3/min_cbm_bits', '7\n', 'need one 16-way L3'),
        ]
        for name, value, reason in cases:
            with self.subTest(name=name, value=value):
                path = f'{RES}/{name}'
                original = self.fixture[path]
                self.fixture[path] = value
                self.write(path, value)
                try:
                    error = self.helper('on', str(worker.pid), code=1).stderr
                    self.assertIn(reason, error)
                    self.assertIn(f"schemata={self.fixture[f'{RES}/schemata']!r}", error)
                    self.assertIn("info/ directories=['L3', 'L3_MON', 'MB']", error)
                    for path_in_fixture, contents in self.fixture.items():
                        if path_in_fixture.startswith(f'{RES}/info/'):
                            name_in_info = path_in_fixture.removeprefix(f'{RES}/')
                            self.assertIn(f'{name_in_info}={contents.strip()!r}', error)
                    self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
                    self.assert_restored()
                finally:
                    self.fixture[path] = original
                    self.write(path, original)

    def test_rejects_malformed_schemata_before_writing(self):
        worker = self.worker()
        cases = [
            (SCHEMA + '  L3:0=ffff\n', 'duplicate L3 allocation'),
            (SCHEMA + '  MB:0=2048\n', 'duplicate MB allocation'),
            (SCHEMA.replace('0=fffe', '0=fffe;0=ffff'), 'duplicate L3 domain ID'),
            (SCHEMA.replace('0=1024', '0=1024;0=2048'), 'duplicate MB domain ID'),
            (SCHEMA.replace('fffe', ' '), 'invalid L3 value'),
            (SCHEMA.replace('1024', ''), 'invalid MB value'),
            (SCHEMA.replace('fffe', 'fffg'), 'invalid L3 value'),
            (SCHEMA.replace('1024', '1_024'), 'invalid MB value'),
            (SCHEMA.replace('L3:0', 'L3: 0'), 'invalid L3 domain ID'),
            (SCHEMA.replace('MB:0', 'MB:0 '), 'invalid MB domain ID'),
            (SCHEMA.replace('L3:0', 'L3:00'), 'invalid L3 domain ID'),
            (SCHEMA.replace('fffe', '10000'), 'L3 mask exceeds'),
            (SCHEMA.replace('1024', '4294967296'), 'MB value exceeds'),
            (SCHEMA.rstrip('\n'), 'needs a final newline'),
        ]
        for original, reason in cases:
            with self.subTest(original=original):
                self.fixture[f'{RES}/schemata'] = original
                path = self.write(f'{RES}/schemata', original)
                before = path.stat().st_mtime_ns
                result = self.helper('on', str(worker.pid), code=1)
                self.assertEqual(result.stdout, 'accepted\n')
                self.assertIn(reason, result.stderr)
                self.assertEqual(path.stat().st_mtime_ns, before)
                self.assert_restored()  # no journal: what status reads as off
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')

    def test_resctrl_evidence_does_not_follow_symlinks(self):
        root = self.root / RES
        outside = self.root / 'outside'
        (root / 'info/MB').rename(outside)
        (root / 'info/MB').symlink_to(outside)
        secret = self.write('outside/bandwidth_gran', 'not-for-evidence\n')
        for path in ('schemata', 'info/L3/num_closids'):
            (root / path).unlink()
            (root / path).symlink_to(secret)
        worker = self.worker()
        error = self.helper('on', str(worker.pid), code=1).stderr
        self.assertIn('schemata=unavailable', error)
        self.assertIn("info/ directories=['L3']", error)
        self.assertNotIn('info/L3/num_closids=', error)
        self.assertNotIn('info/MB/bandwidth_gran=', error)
        self.assertNotIn('not-for-evidence', error)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')

    def test_resctrl_evidence_is_bounded(self):
        worker = self.worker()
        self.write(f'{RES}/schemata', 'L3:0=ffff' + ' ' * 512 + 'schema-tail\n')
        self.write(f'{RES}/info/L3/num_closids', 'prefix-' + 'a' * 512 + 'file-tail\n')
        for i in range(20):
            (self.root / RES / 'info' / f'many-{i}').mkdir()
        error = self.helper('on', str(worker.pid), code=1).stderr
        self.assertIn("schemata='L3:0=ffff", error)
        self.assertNotIn('schema-tail', error)
        self.assertIn("info/L3/num_closids='prefix-", error)
        self.assertNotIn('file-tail', error)
        self.assertLessEqual(error.count('many-'), 16)
        self.assertIn(']...', error)
        for name in ('cbm_mask', 'min_cbm_bits', 'num_closids'):
            self.write(f'{RES}/info/L3/{name}', '\x01' * 4096)
        error = self.helper('on', str(worker.pid), code=1).stderr
        self.assertEqual(len(error.encode()), 4096 + len('bench-mode: \n'))
        self.assertTrue(error.endswith('...\n'))
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')

    def test_refuses_to_touch_existing_groups(self):
        self.write(f'{RES}/custom/schemata', 'L3:0=0001\n')
        self.assertIn('already has allocation', self.helper('on', str(self.worker().pid), code=1).stderr)
        self.assertEqual((self.root / RES / 'custom/schemata').read_text(), 'L3:0=0001\n')
        self.assert_restored()

    def test_stale_session_does_not_touch_replacement_mount(self):
        self.write(f'{RES}/.mount', '\n')
        worker = self.worker()
        self.kill(self.on(worker))
        self.assertEqual(self.helper('status').stdout, 'lease-v1 stale\n')
        self.assertIn('already has a session', self.helper('on', str(worker.pid), code=1).stderr)
        # An administrator has already removed our mount and mounted a new one.
        group, = (self.root / RES).glob('kova-bench-*')
        for path in group.iterdir():
            path.unlink()
        group.rmdir()
        self.fixture[f'{RES}/schemata'] = 'L3:0=ffff\nMB:0=900\n'
        self.write(f'{RES}/.mount', self.fixture[f'{RES}/.mount'])
        self.write(f'{RES}/schemata', self.fixture[f'{RES}/schemata'])
        self.helper('off')
        self.assert_restored()

    def test_journal_from_another_boot_is_not_replayed(self):
        self.kill(self.on(self.worker()))
        self.write(BOOT, 'different-boot\n')
        self.write(f'{RES}/schemata', 'admin setting\n')
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
        self.helper('off')
        self.assertEqual((self.root / RES / 'schemata').read_text(), 'admin setting\n')
        self.assertFalse((self.root / STATE).exists())

    def with_helper_shim(self, shim):
        script = (TOOLS / 'bench-mode.sh').read_text()
        # The shim's clock reaches only calls through the module: a bound import would wait in wall time.
        self.assertIn('\nimport time\n', script)
        self.assertNotRegex(script, r'from time import|import time as')
        hook = '\ndef main():'
        self.assertIn(hook, script)
        helper = self.write('bench-mode-shim.sh', script.replace(hook, '\n' + VIRTUAL_TIME + shim + hook, 1))
        helper.chmod(0o700)
        return helper

    def delayed_clocks(self, reads, *, stall_min_on=None):
        return self.with_helper_shim(f'''
import atexit

read_now, write_now = text, put
stall_min_on = {stall_min_on!r}
pending = {{}}  # requested values not yet published to the effective bounds in the files

def requested(path):
    return pending[path][0] if path in pending else int(read_now(path))

def put(path, value):
    if path.name == 'scaling_min_freq':
        require(value <= requested(path.with_name('scaling_max_freq')), 'min would exceed requested max')
    elif path.name == 'scaling_max_freq':
        require(value >= requested(path.with_name('scaling_min_freq')), 'max would be below requested min')
    else:
        return write_now(path, value)
    stall = path.name == 'scaling_min_freq' and value == FREQ and path.parent.parent.name == stall_min_on
    pending[path] = (value, None if stall else {reads!r})

def text(path):
    if path in pending:
        value, left = pending[path]
        if left == 0:
            del pending[path]
            write_now(path, value)
        elif left is not None:
            pending[path] = (value, left - 1)
    return read_now(path)

@atexit.register
def apply_late_requests():
    if stall_min_on is not None:
        for path, (value, _) in pending.items():
            write_now(path, value)
''')

    def test_clock_readback_lags_on_activation_and_restore(self):
        helper = self.delayed_clocks(2)
        for _ in range(2):
            worker = self.worker()
            lease = self.on(worker, helper=helper)
            self.assert_enabled()
            self.kill(worker)
            self.assertEqual(lease.wait(timeout=5), 0)
            self.assert_restored()

    def test_clock_readback_timeout_can_be_retried(self):
        self.kill(self.on(self.worker()))
        result = self.command(self.delayed_clocks(None), 'off', code=1)
        self.assertIn('clock: scaling_min_freq did not settle at 2500000 kHz on CPU 5', result.stderr)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 stale\n')
        self.helper('off')
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
        self.assert_restored()

    def assert_activation_timeout_rolls_back(self, cpu):
        helper = self.delayed_clocks(2, stall_min_on=f'cpu{cpu}')
        result = self.command(helper, 'on', str(self.worker().pid), code=1)
        self.assertIn(f'scaling_min_freq did not settle at 4000000 kHz on CPU {cpu}', result.stderr)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
        self.assert_restored()

    def test_activation_timeout_rolls_back_pending_clock_write(self):
        self.assert_activation_timeout_rolls_back(11)

    def test_activation_timeout_restores_max_below_bench_freq(self):
        self.assert_activation_timeout_rolls_back(5)

    def test_incomplete_recovery_can_be_retried(self):
        self.kill(self.on(self.worker()))
        bad = self.root / CPU / 'cpu11/cpufreq/scaling_min_freq'
        bad.chmod(0o400)
        self.assertIn('retry off', self.helper('off', code=1).stderr)
        self.assertEqual((self.root / RES / 'schemata').read_text(), SCHEMA)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 stale\n')
        bad.chmod(0o600)
        self.helper('off')
        self.assert_restored()

    def test_restore_readback_mismatch_can_be_retried(self):
        self.kill(self.on(self.worker()))  # pre-existing mount; unmount cannot reset it
        script = (TOOLS / 'bench-mode.sh').read_text()
        readback = 'self.resctrl_text(path)'
        self.assertEqual(script.count(readback), 1)
        wrong = self.write('bench-mode-wrong-readback.sh',
                           script.replace(readback, f"{readback}.replace('fffe', 'ffff')"))
        wrong.chmod(0o700)
        result = self.command(wrong, 'off', code=1)
        self.assertIn('resctrl did not restore the original schemata', result.stderr)
        self.assertEqual(self.helper('status').stdout, 'lease-v1 stale\n')
        self.helper('off')
        self.assertEqual(self.helper('status').stdout, 'lease-v1 off\n')
        self.assert_restored()

    def fake_cpu5(self):
        # heavy.sh pins timing to CPU 5 with taskset. The real one can't be used here: CPU 5 may be absent (a runner
        # with fewer CPUs), and a real timing lease takes it out of this cgroup whenever one starts on the host,
        # failing the pin mid-test. The fake accepts only CPU 5 and passes the pin on to the command as KOVA_PINNED.
        self.write('bin/taskset', '#!/bin/sh\n[ "$1" = -c ] && shift && { [ "$1" != -- ] || shift; } && [ "$1" = 5 ] &&'
                   ' shift && KOVA_PINNED=5 exec "$@"\necho "taskset: not CPU 5: $*" >&2\nexit 1\n').chmod(0o755)

    def heavy(self, mode, *args, code=0):
        self.fake_cpu5()
        return self.command(TOOLS / 'heavy.sh', mode, *args, code=code)

    def sudo(self, script='exec "$HELPER" "$@"\n'):
        self.write('bin/sudo', '#!/bin/sh\nshift 3\necho "$1" >> "$KOVA_BENCH_ROOT/sudo.log"\n' + script).chmod(0o755)
        self.env['HELPER'] = str(TOOLS / 'bench-mode.sh')

    def assert_sudo(self, calls):
        self.assertEqual((self.root / 'sudo.log').read_text().splitlines(), calls.split())

    def test_fallback_warns_once_and_preserves_exit_status(self):
        self.sudo('exit 1\n')
        result = self.heavy('measure', '--', 'sh', '-c', 'echo "$KOVA_PINNED"; exit 7', code=7)
        self.assertEqual(result.stdout, '5\n')
        self.assertEqual(result.stderr.count('CPU affinity only'), 1)
        self.assertNotIn('CPU affinity only', self.heavy('measure-quiet', '--', 'true').stderr)
        self.env['KOVA_BENCH_MODE'] = '1'
        self.assertIn('required', self.heavy('measure', '--', 'false', code=1).stderr)
        self.assert_restored()

    def test_does_not_activate_a_non_lease_helper(self):
        self.sudo('echo off\n')
        result = self.heavy('measure', '--', 'echo', 'timed')
        self.assertEqual(result.stdout, 'timed\n')
        self.assertIn('affinity only', result.stderr)
        self.assert_sudo('status')
        self.assert_restored()

    def test_sudo_denial_after_probe_falls_back_only_in_auto_mode(self):
        self.sudo('[ "$1" = status ] && echo lease-v1 off\n')
        self.assertIn('affinity only', self.heavy('measure', '--', 'echo', 'timed').stderr)
        self.env['KOVA_BENCH_MODE'] = '1'
        self.assertEqual(self.heavy('measure', '--', 'echo', 'not timed', code=1).stdout, '')
        self.assert_sudo('status on status on')
        self.assert_restored()

    def test_activation_failure_does_not_time_or_stop_another_lease(self):
        self.sudo('if [ "$1" = on ]; then echo accepted; exit 1; fi\necho lease-v1 off\n')
        result = self.heavy('measure', '--', 'echo', 'not timed', code=1)
        self.assertEqual(result.stdout, '')
        self.assertIn('nothing timed', result.stderr)
        self.assert_sudo('status on')
        self.assert_restored()

    def test_nested_timing_restores_on_command_failure(self):
        self.sudo()
        self.env['KOVA_BENCH_MODE'] = 'tight'
        for opt in (['measure'], ['measure-quiet'], ['measure-quiet', '--hold-tests']):
            with self.subTest(opt=opt):
                (self.root / 'sudo.log').unlink(missing_ok=True)
                result = self.heavy(*opt, '--', TOOLS / 'heavy.sh', 'measure', '--',
                                    'sh', '-c', 'cat "$KOVA_BENCH_ROOT/sys/fs/resctrl/schemata"; exit 9', code=9)
                self.assertEqual(result.stdout, 'L3:0=000f\nMB:0=100\n')
                self.assert_restored()
                self.assert_sudo('status on')

    def test_int_and_term_restore(self):
        self.fake_cpu5()
        self.sudo()
        for sig in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(sig=sig):
                p = self.spawn(TOOLS / 'heavy.sh', 'measure', '--', 'sh', '-c', 'echo running; exec sleep 60')
                self.assertEqual(p.stdout.readline(), 'running\n')
                p.send_signal(sig)
                self.assertEqual(p.wait(timeout=5), 128 + sig)
                self.assertEqual(p.stdout.read(), '')  # wait for the monitor to retire the worker
                self.wait_off()
        self.assert_sudo('status on status on')

    def wait_off(self):
        deadline = time.monotonic() + 5
        while self.helper('status').stdout != 'lease-v1 off\n':
            self.assertLess(time.monotonic(), deadline, 'lease did not retire')
            time.sleep(0.02)
        self.assert_restored()

    def test_monitor_sigkill_restores_without_wrapper_cleanup(self):
        self.fake_cpu5()
        self.sudo()
        p = self.spawn(TOOLS / 'heavy.sh', 'measure-quiet', '--', 'sh', '-c', 'echo "$PPID $$"; exec sleep 60')
        monitor, worker = map(int, p.stdout.readline().split())
        try:
            os.kill(monitor, signal.SIGKILL)
            self.assertEqual(p.wait(timeout=5), 137)
            self.wait_off()  # worker still alive in the fake host (there is no systemd scope)
        finally:
            os.kill(worker, signal.SIGKILL)
        self.assert_sudo('status on')

    def test_measured_command_timeout_restores(self):
        self.fake_cpu5()
        self.sudo()
        script = (TOOLS / 'heavy.sh').read_text()
        key = 'cap_seconds = 10 * 60 if hold_tests or not quiet else 2 * 60 * 60'
        self.assertEqual(script.count(key), 1)
        short = self.write('heavy-short.sh', script.replace(key, 'cap_seconds = 0.1'))
        short.chmod(0o700)
        self.command(short, 'measure', '--', 'sleep', '60', code=124)
        self.assert_sudo('status on')
        self.assert_restored()


if __name__ == '__main__':
    unittest.main()
